import Foundation
import HuggingFace

/// Search is bounded so one request cannot fan out without limit.
public let maximumHubSearchCandidates = 24
public let maximumHubSearchResults = 12

public enum HubModelError: Error, Equatable, CustomStringConvertible {
    case invalidQuery
    case invalidRepository
    case invalidRevision
    case modelNotFound
    case unsupportedModel(String)
    case hubUnavailable(String)

    public var description: String {
        switch self {
        case .invalidQuery: "The search query is invalid."
        case .invalidRepository: "The repository is not a supported public mlx-community model."
        case .invalidRevision: "The repository revision is invalid."
        case .modelNotFound: "The repository was not found."
        case .unsupportedModel(let reason): "The repository is not a supported Qwen3 text model: \(reason)"
        case .hubUnavailable(let reason): "The Hugging Face Hub request failed: \(reason)"
        }
    }
}

/// Public Hub requests use no credentials or shared cache.
public func makeHubClient(origin: URL) -> HubClient {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = 30
    configuration.timeoutIntervalForResource = 24 * 60 * 60
    let session = URLSession(configuration: configuration)
    return HubClient(
        session: session,
        host: origin,
        bearerToken: nil,
        cache: nil
    )
}

/// Online Hub access for search and explicit installs. Downloads reuse the
/// existing store verification and atomic publish through `DownloadManager`.
public struct HubModelService: Sendable {
    private let client: HubClient

    public init(origin: URL) {
        client = makeHubClient(origin: origin)
    }

    public func search(
        query: String,
        quantization: String?,
        maxDownloadBytes: Int?
    ) async throws -> HubSearchResponse {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.utf8.count <= 100 else { throw HubModelError.invalidQuery }
        let search = trimmed.isEmpty ? "Qwen3" : trimmed
        let normalizedQuantization = quantization.map(normalizeQuantization)
        let requestedQuantization = normalizedQuantization.flatMap {
            $0.isEmpty ? nil : $0
        }

        let page: PaginatedResponse<Model>
        do {
            page = try await client.listModels(
                search: search,
                author: "mlx-community",
                sort: "downloads",
                direction: .descending,
                limit: maximumHubSearchCandidates,
                pipelineTag: "text-generation",
                expand: [.known(.sha)]
            )
        } catch {
            throw mapHubError(error)
        }

        var results: [HubSearchModel] = []
        var seen = Set<String>()
        for candidate in page.items {
            guard results.count < maximumHubSearchResults else { break }
            let repository = candidate.id
            guard (try? validateSupportedRepository(repository.rawValue)) != nil,
                  seen.insert(repository.rawValue).inserted,
                  candidate.pipelineTag == nil || candidate.pipelineTag == "text-generation",
                  requestedQuantization == nil
                    || normalizeQuantization(repository.name).contains(requestedQuantization!)
            else {
                continue
            }

            let revision = candidate.sha ?? "main"
            guard isValidRevision(revision) else { continue }
            let plan: PinnedModel
            do {
                plan = try await makePlan(repository: repository, revision: revision)
            } catch {
                // A candidate whose tree, config, or format is unsupported is
                // simply not installable; keep the rest of the bounded search.
                continue
            }
            if let maxDownloadBytes, plan.downloadBytes > maxDownloadBytes {
                continue
            }
            results.append(
                HubSearchModel(
                    repository: plan.repository,
                    revision: plan.revision,
                    label: plan.label,
                    downloadBytes: plan.downloadBytes
                )
            )
        }
        return HubSearchResponse(models: results)
    }

    /// Resolve the repository to an exact revision and build the immutable
    /// install plan from its tree and config.
    public func installPlan(repository: String, revision: String) async throws -> PinnedModel {
        guard isValidRepository(repository) else {
            throw HubModelError.invalidRepository
        }
        let repo = try validateSupportedRepository(repository)
        guard isValidRevision(revision) else {
            throw HubModelError.invalidRevision
        }

        let resolvedRevision: String
        if isCommitHash(revision) {
            resolvedRevision = revision
        } else {
            do {
                let info = try await client.getModel(repo, revision: revision)
                guard let sha = info.sha, isCommitHash(sha) else {
                    throw HubModelError.hubUnavailable("The revision did not resolve to a commit.")
                }
                if let pipelineTag = info.pipelineTag, pipelineTag != "text-generation" {
                    throw HubModelError.unsupportedModel("pipeline \(pipelineTag)")
                }
                resolvedRevision = sha
            } catch let error as HubModelError {
                throw error
            } catch {
                throw mapHubError(error)
            }
        }
        return try await makePlan(repository: repo, revision: resolvedRevision)
    }

    // MARK: - Planning

    private func makePlan(repository: Repo.ID, revision: String) async throws -> PinnedModel {
        _ = try validateSupportedRepository(repository.rawValue)

        let tree: [Git.TreeEntry]
        do {
            tree = try await client.listFiles(
                in: repository,
                revision: revision,
                recursive: true
            )
        } catch {
            throw mapHubError(error)
        }

        let files = try supportedFiles(from: tree)
        let configData: Data
        do {
            configData = try await client.downloadContentsOfFile(
                at: "config.json",
                from: repository,
                revision: revision
            )
        } catch {
            throw HubModelError.unsupportedModel("config.json could not be read")
        }
        guard let config = try? JSONDecoder().decode(ModelConfig.self, from: configData) else {
            throw HubModelError.unsupportedModel("config.json is not valid JSON")
        }
        guard config.modelType == "qwen3" else {
            throw HubModelError.unsupportedModel("model_type is not qwen3")
        }
        guard config.visionConfig == nil, config.audioConfig == nil else {
            throw HubModelError.unsupportedModel("multimodal config")
        }

        let id = dynamicModelID(
            repository: repository.rawValue,
            revision: revision
        )
        let model = PinnedModel(
            id: id,
            label: repository.name,
            repository: repository.rawValue,
            revision: revision,
            license: "unknown",
            contextWindow: 4_096,
            maxOutputTokens: 1_024,
            files: files,
            usesSnapshot: true
        )
        try validateManifest(model)
        return model
    }

    private func supportedFiles(from tree: [Git.TreeEntry]) throws -> [PinnedFile] {
        let required: Set<String> = [
            "config.json",
            "tokenizer.json",
            "tokenizer_config.json",
        ]
        let optional: Set<String> = [
            "added_tokens.json",
            "special_tokens_map.json",
            "merges.txt",
            "vocab.json",
            "generation_config.json",
            "chat_template.jinja",
        ]
        let unsupportedExtensions = [
            ".bin", ".pt", ".pth", ".gguf", ".npz", ".msgpack",
            ".h5", ".onnx", ".ckpt", ".pkl", ".joblib",
        ]

        var byPath: [String: Git.TreeEntry] = [:]
        for entry in tree where entry.type == .file {
            guard isSafeRelativePath(entry.path) else {
                throw HubModelError.unsupportedModel("unsafe file path")
            }
            byPath[entry.path] = entry

            let lowered = entry.path.lowercased()
            if unsupportedExtensions.contains(where: { lowered.hasSuffix($0) }) {
                throw HubModelError.unsupportedModel("unsupported format \(entry.path)")
            }
            if lowered.hasSuffix(".safetensors"),
               entry.path != "model.safetensors",
               !isSafetensorsShard(entry.path)
            {
                throw HubModelError.unsupportedModel("unsupported weight file \(entry.path)")
            }
        }

        for path in required where byPath[path] == nil {
            throw HubModelError.unsupportedModel("missing \(path)")
        }

        let hasSingle = byPath["model.safetensors"] != nil
        let hasIndex = byPath["model.safetensors.index.json"] != nil
        let shards = byPath.keys.filter(isSafetensorsShard).sorted()
        // The pinned Qwen3 template carries both a redundant index and the
        // single weights file, so both are valid together.
        guard hasSingle || !shards.isEmpty else {
            throw HubModelError.unsupportedModel("no safetensors weights")
        }
        guard !(hasSingle && !shards.isEmpty && !hasIndex) else {
            throw HubModelError.unsupportedModel("ambiguous weight layout")
        }

        var allowed = required.union(optional)
        if hasSingle { allowed.insert("model.safetensors") }
        if hasIndex { allowed.insert("model.safetensors.index.json") }
        allowed.formUnion(shards)

        var files: [PinnedFile] = []
        for path in allowed.sorted() {
            guard let entry = byPath[path] else { continue }
            let isWeight = path.hasSuffix(".safetensors")
            let sha = entry.lfs?.oid.flatMap { isLowercaseHexDigest($0) ? $0 : nil }
            if isWeight, sha == nil {
                throw HubModelError.unsupportedModel("weight \(path) has no LFS digest")
            }
            guard let size = entry.effectiveSize, size > 0 else {
                throw HubModelError.unsupportedModel("unknown size for \(path)")
            }
            files.append(PinnedFile(path: path, size: size, sha256: sha))
        }
        return files
    }

    // MARK: - Repository policy

    private func validateSupportedRepository(_ raw: String) throws -> Repo.ID {
        guard isValidRepository(raw), let repository = Repo.ID(rawValue: raw) else {
            throw HubModelError.invalidRepository
        }
        guard repository.namespace == "mlx-community" else {
            throw HubModelError.invalidRepository
        }
        guard repository.name.hasPrefix("Qwen3") else {
            throw HubModelError.unsupportedModel("not a Qwen3 repository")
        }
        let components = repository.name
            .split(separator: "-")
            .map { $0.lowercased() }
        let nonGenerative: Set<String> = [
            "vl", "audio", "omni", "vision", "tts",
            "embedding", "embed", "reranker", "rerank", "reward", "classifier", "guard",
        ]
        guard components.allSatisfy({ !nonGenerative.contains($0) }) else {
            throw HubModelError.unsupportedModel("non-generative Qwen3 variant")
        }
        return repository
    }
}

/// The subset of `config.json` needed to reject non-Qwen3 and multimodal
/// repositories before their weights are downloaded.
private struct ModelConfig: Decodable {
    let modelType: String?
    let visionConfig: Present?
    let audioConfig: Present?

    struct Present: Decodable {
        init(from decoder: Decoder) throws {}
    }

    private enum CodingKeys: String, CodingKey {
        case modelType = "model_type"
        case visionConfig = "vision_config"
        case audioConfig = "audio_config"
    }
}

private func mapHubError(_ error: Error) -> HubModelError {
    if let error = error as? HTTPClientError,
       case .responseError(let response, _) = error,
       response.statusCode == 404
    {
        return .modelNotFound
    }
    return .hubUnavailable(error.localizedDescription)
}

private func normalizeQuantization(_ value: String) -> String {
    value.lowercased().filter { $0.isLetter || $0.isNumber }
}

private func isSafetensorsShard(_ path: String) -> Bool {
    guard path.hasPrefix("model-"), path.hasSuffix(".safetensors") else {
        return false
    }
    let middle = path.dropFirst("model-".count).dropLast(".safetensors".count)
    let parts = middle.split(separator: "-")
    guard parts.count == 3, parts[1] == "of" else { return false }
    guard parts[0].count == 5, parts[2].count == 5 else { return false }
    return parts[0].allSatisfy(\.isNumber) && parts[2].allSatisfy(\.isNumber)
}
