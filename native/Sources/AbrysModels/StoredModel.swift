import Foundation

/// The on-disk record that lets an explicit Hub install survive a restart
/// without contacting Hugging Face. Write it after verification, before
/// publishing the files. Inventory checks both the record and the files.
public struct StoredModel: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    public struct File: Codable, Equatable, Sendable {
        let path: String
        let size: Int
        let sha256: String?
    }

    public let version: Int
    public let id: String
    public let label: String
    public let repository: String
    public let revision: String
    public let license: String
    public let contextWindow: Int
    public let maxOutputTokens: Int
    public let files: [File]

    public init(model: PinnedModel) {
        version = Self.currentVersion
        id = model.id
        label = model.label
        repository = model.repository
        revision = model.revision
        license = model.license
        contextWindow = model.contextWindow
        maxOutputTokens = model.maxOutputTokens
        files = model.files.map {
            File(path: $0.path, size: $0.size, sha256: $0.sha256)
        }
    }

    public var model: PinnedModel? {
        guard version == Self.currentVersion,
              isSafeModelID(id),
              isValidRepository(repository),
              isValidRevision(revision),
              contextWindow > 0,
              maxOutputTokens > 0,
              !files.isEmpty
        else {
            return nil
        }
        let pinnedFiles = files.map {
            PinnedFile(path: $0.path, size: $0.size, sha256: $0.sha256)
        }
        let result = PinnedModel(
            id: id,
            label: label,
            repository: repository,
            revision: revision,
            license: license,
            contextWindow: contextWindow,
            maxOutputTokens: maxOutputTokens,
            files: pinnedFiles,
            usesSnapshot: true
        )
        guard (try? validateManifest(result)) != nil else { return nil }
        return result
    }
}

/// IDs are used as path components, so the grammar is deliberately narrow.
public func isSafeModelID(_ id: String) -> Bool {
    guard !id.isEmpty, id.utf8.count <= 128 else { return false }
    guard id.first != "-", id.last != "-" else { return false }
    return id.utf8.allSatisfy { byte in
        (byte >= 48 && byte <= 57) || (byte >= 97 && byte <= 122) || byte == 45
    }
}

/// `namespace/name` with no extra components and no path traversal.
public func isValidRepository(_ repository: String) -> Bool {
    let parts = repository.split(separator: "/", omittingEmptySubsequences: false)
    guard parts.count == 2 else { return false }
    return parts.allSatisfy { part in
        !part.isEmpty
            && part != "."
            && part != ".."
            && part.utf8.allSatisfy { byte in
                (byte >= 48 && byte <= 57)
                    || (byte >= 65 && byte <= 90)
                    || (byte >= 97 && byte <= 122)
                    || byte == 45
                    || byte == 46
                    || byte == 95
            }
    }
}

/// A branch, tag, or commit. Slashes are legal in Hugging Face refs.
public func isValidRevision(_ revision: String) -> Bool {
    guard !revision.isEmpty, revision.utf8.count <= 128 else { return false }
    guard !revision.hasPrefix("/"), !revision.hasSuffix("/") else { return false }
    let components = revision.split(separator: "/", omittingEmptySubsequences: false)
    guard components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
        return false
    }
    return revision.utf8.allSatisfy { byte in
        (byte >= 48 && byte <= 57)
            || (byte >= 65 && byte <= 90)
            || (byte >= 97 && byte <= 122)
            || byte == 45
            || byte == 46
            || byte == 47
            || byte == 95
    }
}

public func isCommitHash(_ revision: String) -> Bool {
    guard revision.utf8.count == 40 else { return false }
    return revision.utf8.allSatisfy { byte in
        (byte >= 48 && byte <= 57) || (byte >= 97 && byte <= 102)
    }
}

/// A deterministic, path-safe ID for a Hub repository revision.
public func dynamicModelID(repository: String, revision: String) -> String {
    let lowercased = repository.lowercased()
    var base = ""
    var previousDash = false
    for byte in lowercased.utf8 {
        let isAllowed =
            (byte >= 48 && byte <= 57) || (byte >= 97 && byte <= 122)
        if isAllowed {
            base.append(Character(UnicodeScalar(byte)))
            previousDash = false
        } else if !previousDash {
            base.append("-")
            previousDash = true
        }
    }
    while base.hasSuffix("-") { base.removeLast() }
    if base.isEmpty { base = "model" }
    if base.utf8.count > 96 {
        base = String(base.prefix(96))
        while base.hasSuffix("-") { base.removeLast() }
    }
    var suffix = ""
    for byte in revision.lowercased().utf8 where suffix.utf8.count < 12 {
        let isAllowed =
            (byte >= 48 && byte <= 57) || (byte >= 97 && byte <= 122)
        if isAllowed {
            suffix.append(Character(UnicodeScalar(byte)))
        }
    }
    if suffix.isEmpty { suffix = "rev" }
    return "\(base)-\(suffix)"
}
