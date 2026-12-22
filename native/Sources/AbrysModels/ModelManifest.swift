import Foundation

/// One immutable file in a model revision. Hub snapshots have no SHA-256 for
/// small non-LFS files, so the digest is optional there; those files are
/// verified by size only.
public struct PinnedFile: Sendable, Equatable {
    public let path: String
    public let size: Int
    public let sha256: String?
}

/// One immutable catalog entry. Paths come only from this value, never from HTTP.
public struct PinnedModel: Sendable, Equatable {
    public let id: String
    public let label: String
    public let repository: String
    public let revision: String
    public let license: String
    public let contextWindow: Int
    public let maxOutputTokens: Int
    public let files: [PinnedFile]
    /// Hub installs download through `downloadSnapshot`; pinned installs keep
    /// the existing deterministic file-by-file download path.
    public var usesSnapshot: Bool = false

    public var downloadBytes: Int {
        files.reduce(0) { $0 + $1.size }
    }
}

public enum ManifestError: Error, Equatable, CustomStringConvertible {
    case noFiles
    case unsafePath(String)
    case duplicatePath(String)
    case invalidDigest(String)
    case invalidSize(String)

    public var description: String {
        switch self {
        case .noFiles: "The manifest has no files."
        case .unsafePath(let path): "The manifest path is unsafe: \(path)"
        case .duplicatePath(let path): "The manifest path repeats: \(path)"
        case .invalidDigest(let path): "The manifest digest is invalid: \(path)"
        case .invalidSize(let path): "The manifest size is invalid: \(path)"
        }
    }
}

/// Pure validation. Run it once at worker startup and in tests.
public func validateManifest(_ model: PinnedModel) throws {
    guard !model.files.isEmpty else { throw ManifestError.noFiles }
    var seen = Set<String>()
    for file in model.files {
        guard isSafeRelativePath(file.path) else {
            throw ManifestError.unsafePath(file.path)
        }
        guard seen.insert(file.path).inserted else {
            throw ManifestError.duplicatePath(file.path)
        }
        if let digest = file.sha256, !isLowercaseHexDigest(digest) {
            throw ManifestError.invalidDigest(file.path)
        }
        guard file.size > 0 else {
            throw ManifestError.invalidSize(file.path)
        }
    }
}

public func isSafeRelativePath(_ path: String) -> Bool {
    guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\0") else {
        return false
    }
    let components = path.split(separator: "/", omittingEmptySubsequences: false)
    return components.allSatisfy { component in
        !component.isEmpty && component != "." && component != ".."
    }
}

public func isLowercaseHexDigest(_ digest: String) -> Bool {
    guard digest.utf8.count == 64 else { return false }
    return digest.utf8.allSatisfy { byte in
        (byte >= 48 && byte <= 57) || (byte >= 97 && byte <= 102)
    }
}

public extension PinnedModel {
    /// The same tokenizer files are present byte-for-byte in both pinned revisions.
    private static let qwen3TokenizerFiles = [
        PinnedFile(
            path: "added_tokens.json",
            size: 707,
            sha256: "c0284b582e14987fbd3d5a2cb2bd139084371ed9acbae488829a1c900833c680"
        ),
        PinnedFile(
            path: "special_tokens_map.json",
            size: 613,
            sha256: "76862e765266b85aa9459767e33cbaf13970f327a0e88d1c65846c2ddd3a1ecd"
        ),
        PinnedFile(
            path: "tokenizer_config.json",
            size: 9_706,
            sha256: "253153d0738ceb4c668d2eff957714dd2bea0b56de772a9fdccd96cbf517e6a0"
        ),
        PinnedFile(
            path: "merges.txt",
            size: 1_671_853,
            sha256: "8831e4f1a044471340f7c0a83d7bd71306a5b867e95fd870f74d0c5308a904d5"
        ),
        PinnedFile(
            path: "vocab.json",
            size: 2_776_833,
            sha256: "ca10d7e9fb3ed18575dd1e277a2579c16d108e32f27439684afa0e10b1440910"
        ),
        PinnedFile(
            path: "tokenizer.json",
            size: 11_422_654,
            sha256: "aeb13307a71acd8fe81861d94ad54ab689df773318809eed3cbe794b4492dae4"
        ),
    ]

    /// `mlx-community/Qwen3-4B-4bit` at commit 4dcb3d1.
    /// Sizes and SHA-256 values come from the Hugging Face tree API (LFS files)
    /// and from the small pinned files downloaded and hashed once.
    public static let qwen3_4b_4bit = Self(
        id: "qwen3-4b-4bit",
        label: "Qwen3 4B (4-bit)",
        repository: "mlx-community/Qwen3-4B-4bit",
        revision: "4dcb3d101c2a062e5c1d4bb173588c54ea6c4d25",
        license: "Apache-2.0",
        contextWindow: 4_096,
        maxOutputTokens: 1_024,
        files: [
            PinnedFile(
                path: "config.json",
                size: 937,
                sha256: "b5efdcf3b0035a3638e7228dad4d85f5c4a23f156eb7cdb0b44c8366a5d34d9b"
            ),
        ] + qwen3TokenizerFiles + [
            PinnedFile(
                path: "model.safetensors.index.json",
                size: 63_924,
                sha256: "f7825defe5865d179c3b593173d37056be5f202dcb7153985cf74e75ecf1628b"
            ),
            PinnedFile(
                path: "model.safetensors",
                size: 2_263_022_529,
                sha256: "e240c0bdc0ebb0681bf0da0f98d9719fd6ebe269a3633f81542c13e81345651d"
            ),
        ]
    )

    /// `mlx-community/Qwen3-0.6B-4bit` at commit 73e3e38.
    public static let qwen3_0_6b_4bit = Self(
        id: "qwen3-0-6b-4bit",
        label: "Qwen3 0.6B (4-bit)",
        repository: "mlx-community/Qwen3-0.6B-4bit",
        revision: "73e3e38d981303bc594367cd910ea6eb48349da8",
        license: "Apache-2.0",
        contextWindow: 4_096,
        maxOutputTokens: 1_024,
        files: [
            PinnedFile(
                path: "config.json",
                size: 937,
                sha256: "15d3ac26c043ae477273ed5802ee0f0b33bb14f18c9d3dd70910c02d906e3f1f"
            ),
        ] + qwen3TokenizerFiles + [
            PinnedFile(
                path: "model.safetensors.index.json",
                size: 49_731,
                sha256: "7b294141456f6904936db03c00bca50fb5f6198f652fe8483f9cd2a1018accfb"
            ),
            PinnedFile(
                path: "model.safetensors",
                size: 335_450_584,
                sha256: "392e8d466d56100ada00eb82031fb854297fc9e389b7d303eba3af114e87bce2"
            ),
        ]
    )

    public static let pinned: [Self] = [.qwen3_4b_4bit, .qwen3_0_6b_4bit]
}
