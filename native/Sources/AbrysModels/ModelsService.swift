import Foundation

/// A native operation failed before a job could carry the failure itself.
public struct ModelsServiceError: Error, Equatable, Sendable, CustomStringConvertible {
    public let code: String
    public let message: String

    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }

    public var description: String { message }

    public static func invalidRequest(_ message: String) -> Self {
        Self(code: "invalid_request", message: message)
    }

    public static func invalidStoreRoot() -> Self {
        Self(
            code: "invalid_store_root",
            message: "The store root must be an absolute path."
        )
    }

    public static func hub(_ error: HubModelError) -> Self {
        switch error {
        case .invalidQuery, .invalidRepository, .invalidRevision:
            return Self(code: "invalid_request", message: error.description)
        case .modelNotFound:
            return Self(code: "model_not_found", message: error.description)
        case .unsupportedModel:
            return Self(code: "unsupported_model", message: error.description)
        case .hubUnavailable:
            return Self(code: "hub_unavailable", message: error.description)
        }
    }

    public static func from(_ outcome: StartDownloadOutcome) -> Self? {
        switch outcome {
        case .started, .active, .installed:
            return nil
        case .busy:
            return Self(code: "busy", message: "Another download is active.")
        case .invalidInstall:
            return Self(
                code: "invalid_install",
                message: "The installed revision is invalid. Remove its files first."
            )
        case .insufficientDisk(let required, let available):
            return Self(
                code: "insufficient_disk",
                message: "The download needs \(required) bytes; \(available) are available."
            )
        case .storeFailed:
            return Self(
                code: "store_error",
                message: "The install metadata could not be written."
            )
        case .unknownModel:
            return Self(code: "unknown_model", message: "The model is not in the catalog.")
        }
    }
}

/// The socket-free model-management surface. Search, recommendation, catalog,
/// listing, and install all run in-process; the one-shot command and the
/// persistent worker both use this library.
public actor ModelsService {
    public let store: ModelStore
    public let hub: HubModelService
    public let manager: DownloadManager
    public let origin: URL

    private let hardwareOverride: HardwareProfile?
    private var activeJobID: String?

    public init(
        storeRoot: URL,
        origin: URL = downloadOrigin(),
        hardware: HardwareProfile? = nil
    ) throws {
        guard isValidStoreRoot(storeRoot.path) else {
            throw ModelsServiceError.invalidStoreRoot()
        }
        let store = ModelStore(root: storeRoot)
        for model in PinnedModel.pinned {
            try validateManifest(model)
        }
        let pinnedIDs = Set(PinnedModel.pinned.map(\.id))
        let restored = store.loadInstalledModels().filter {
            !pinnedIDs.contains($0.id)
        }
        let models = PinnedModel.pinned + restored
        self.store = store
        self.origin = origin
        self.hub = HubModelService(origin: origin)
        self.manager = DownloadManager(
            store: store,
            models: models,
            origin: origin
        )
        self.hardwareOverride = hardware
    }

    /// The full catalog: pinned entries plus verified dynamic installs.
    public func catalog() async -> ModelCatalog {
        await manager.modelCatalog(runtime: .unloaded)
    }

    /// The offline inventory. Only entries whose pinned files are present.
    public func installed() async -> InstalledModelsResponse {
        let catalog = await catalog()
        return InstalledModelsResponse(
            models: catalog.models.filter { $0.diskState == .installed }
        )
    }

    /// Search the Hub. The default `automatic` mode applies a conservative
    /// hardware and disk heuristic. `custom` and `off` never read hardware.
    public func search(
        query: String,
        quantization: String? = nil,
        maxDownloadBytes: Int? = nil,
        recommendation: RecommendationMode = .automatic
    ) async throws -> HubSearchResponse {
        if let maxDownloadBytes, maxDownloadBytes < 1 {
            throw ModelsServiceError.invalidRequest(
                "maxDownloadBytes must be a positive integer."
            )
        }
        let response: HubSearchResponse
        do {
            response = try await hub.search(
                query: query,
                quantization: quantization,
                maxDownloadBytes: maxDownloadBytes
            )
        } catch let error as HubModelError {
            throw ModelsServiceError.hub(error)
        }
        switch recommendation {
        case .automatic:
            let profile = hardwareOverride ?? HardwareProfile.detect(store: store)
            return RecommendationHeuristic.recommend(response, profile: profile)
        case .custom, .off:
            // The caller's explicit filters are already applied by the Hub
            // search. These modes deliberately skip memory heuristics.
            return HubSearchResponse(models: response.models)
        }
    }

    /// Resolve an explicit Hub install, run it to a terminal state, and report
    /// progress frames through the callback.
    public func install(
        repository: String,
        revision: String,
        progress: @Sendable (DownloadJobStatus) async -> Void
    ) async throws -> DownloadJobStatus {
        let plan: PinnedModel
        do {
            plan = try await hub.installPlan(repository: repository, revision: revision)
        } catch let error as HubModelError {
            throw ModelsServiceError.hub(error)
        }
        let outcome = await manager.start(model: plan)
        return try await run(outcome, progress: progress)
    }

    /// Install a model that is already in the catalog (pinned or restored
    /// dynamic metadata) without contacting the Hub.
    public func download(
        modelId: String?,
        progress: @Sendable (DownloadJobStatus) async -> Void
    ) async throws -> DownloadJobStatus {
        let id: String
        if let modelId {
            id = modelId
        } else {
            let catalog = await catalog()
            guard let first = catalog.models.first else {
                throw ModelsServiceError(
                    code: "unknown_model",
                    message: "The catalog is empty."
                )
            }
            id = first.id
        }
        let outcome = await manager.start(modelID: id)
        return try await run(outcome, progress: progress)
    }

    /// Remove the files of one installed model. The exclusive store lease
    /// blocks removal while another process loads or installs the same model,
    /// so a loaded model reports busy instead of losing its files. An unknown
    /// or already-removed model is a completed no-op.
    public func remove(modelID: String) async throws -> RemoveFilesResponse {
        let model: PinnedModel?
        if let pinned = PinnedModel.pinned.first(where: { $0.id == modelID }) {
            model = pinned
        } else {
            model = store.loadInstalledModel(id: modelID)
        }
        guard let model else {
            return RemoveFilesResponse(removed: false)
        }
        guard let lease = store.acquireLease(for: model, mode: .exclusive) else {
            throw ModelsServiceError(
                code: "busy",
                message: "The model files are in use."
            )
        }
        defer { lease.release() }
        switch await manager.removeFiles(modelID: modelID) {
        case .removed(let removed):
            return RemoveFilesResponse(removed: removed)
        case .unknownModel:
            return RemoveFilesResponse(removed: false)
        case .busy:
            throw ModelsServiceError(
                code: "busy",
                message: "The model files are in use."
            )
        case .failed:
            throw ModelsServiceError(
                code: "store_error",
                message: "The store could not remove the files."
            )
        }
    }

    /// Ask the active job to stop. The caller should then wait for the
    /// terminal snapshot so staging cleanup finishes before exit.
    public func cancelActive() async -> String? {
        guard let jobID = activeJobID else { return nil }
        _ = await manager.cancel(jobID: jobID)
        return jobID
    }

    public func jobStatus(jobID: String) async -> DownloadJobStatus? {
        await manager.status(jobID: jobID)
    }

    /// Poll the actor-owned job until it is terminal. Progress is reported when
    /// the state changes or when the byte count moves by at least one percent
    /// (or 8 MiB for large downloads).
    public func waitForTerminal(
        jobID: String,
        progress: @Sendable (DownloadJobStatus) async -> Void
    ) async -> DownloadJobStatus? {
        var previous: DownloadJobStatus?
        while !Task.isCancelled {
            guard let job = await manager.status(jobID: jobID) else {
                return nil
            }
            let changed = previous.map { old in
                old.state != job.state
                    || progressStep(old: old, new: job)
            } ?? true
            if changed {
                await progress(job)
                previous = job
            }
            if job.isTerminal {
                if activeJobID == jobID {
                    activeJobID = nil
                }
                return job
            }
            do {
                try await Task.sleep(for: .milliseconds(50))
            } catch {
                return await manager.status(jobID: jobID)
            }
        }
        return await manager.status(jobID: jobID)
    }

    private func run(
        _ outcome: StartDownloadOutcome,
        progress: @Sendable (DownloadJobStatus) async -> Void
    ) async throws -> DownloadJobStatus {
        let job: DownloadJobStatus
        switch outcome {
        case .started(let started), .active(let started):
            job = started
        case .installed(let installed):
            await progress(installed)
            return installed
        case .busy, .unknownModel, .invalidInstall, .insufficientDisk, .storeFailed:
            throw ModelsServiceError.from(outcome)
                ?? ModelsServiceError(
                    code: "download_failed",
                    message: "The download did not start."
                )
        }
        activeJobID = job.jobId
        guard let terminal = await waitForTerminal(jobID: job.jobId, progress: progress) else {
            throw ModelsServiceError(
                code: "download_failed",
                message: "The download job disappeared."
            )
        }
        return terminal
    }

    private func progressStep(old: DownloadJobStatus, new: DownloadJobStatus) -> Bool {
        guard new.downloadedBytes > old.downloadedBytes else { return false }
        let step = max(8 * 1_024 * 1_024, new.totalBytes / 100)
        return new.downloadedBytes - old.downloadedBytes >= step
    }
}
