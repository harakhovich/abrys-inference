import CryptoKit
import Foundation

public enum StoreError: Error, Equatable, CustomStringConvertible {
    case missingFile(String)
    case unexpectedType(String)
    case sizeMismatch(String)
    case digestMismatch(String)
    case publishedConflict
    case insufficientDisk(required: Int, available: Int)
    case unsafeModelID(String)
    case fileSystem(String)

    public var description: String {
        switch self {
        case .missingFile(let path): "The store file is missing: \(path)"
        case .unexpectedType(let path): "The store path is not a regular file: \(path)"
        case .sizeMismatch(let path): "The store file size does not match: \(path)"
        case .digestMismatch(let path): "The store file digest does not match: \(path)"
        case .publishedConflict: "The store already holds an unverified revision."
        case .insufficientDisk(let required, let available):
            "The store needs \(required) bytes but only \(available) are available."
        case .unsafeModelID(let id): "The model ID is unsafe: \(id)"
        case .fileSystem(let message): "The store filesystem failed: \(message)"
        }
    }
}

public enum PublishResult: Sendable, Equatable {
    case installed
    case alreadyInstalled
}

/// The app-local store. Paths derive only from the pinned manifest.
public struct ModelStore: Sendable {
    public let root: URL

    public init(root: URL) {
        self.root = root
        try? FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true
        )
    }

    public func modelDirectory(for model: PinnedModel) -> URL {
        root
            .appendingPathComponent("models", isDirectory: true)
            .appendingPathComponent(model.id, isDirectory: true)
    }

    public func installedDirectory(for model: PinnedModel) -> URL {
        modelDirectory(for: model)
            .appendingPathComponent(model.revision, isDirectory: true)
    }

    public func stagingDirectory(for model: PinnedModel, jobID: String) -> URL {
        modelDirectory(for: model)
            .appendingPathComponent(".staging-\(jobID)", isDirectory: true)
    }

    /// Leases live outside the pinned revision, so removing files cannot
    /// release a lease that another process holds.
    public func leaseURL(for model: PinnedModel) -> URL {
        root
            .appendingPathComponent("locks", isDirectory: true)
            .appendingPathComponent("\(model.id).lease")
    }

    public func acquireLease(for model: PinnedModel, mode: StoreLeaseMode) -> StoreLease? {
        do {
            try FileManager.default.createDirectory(
                at: leaseURL(for: model).deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
        } catch {
            return nil
        }
        return StoreLease.acquire(path: leaseURL(for: model), mode: mode)
    }

    public func fileURL(in directory: URL, file: PinnedFile) -> URL {
        directory.appendingPathComponent(file.path)
    }

    /// Create the parent directory for one manifest file inside a staging tree.
    public func prepareDestination(in staging: URL, file: PinnedFile) throws {
        let destination = fileURL(in: staging, file: file)
        do {
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
        } catch {
            throw StoreError.fileSystem(error.localizedDescription)
        }
    }

    public func prepareStaging(for model: PinnedModel, jobID: String) throws {
        let staging = stagingDirectory(for: model, jobID: jobID)
        do {
            try FileManager.default.createDirectory(
                at: modelDirectory(for: model),
                withIntermediateDirectories: true
            )
            if FileManager.default.fileExists(atPath: staging.path) {
                try FileManager.default.removeItem(at: staging)
            }
            try FileManager.default.createDirectory(
                at: staging,
                withIntermediateDirectories: true
            )
        } catch {
            throw StoreError.fileSystem(error.localizedDescription)
        }
    }

    public func removeStaging(for model: PinnedModel, jobID: String) {
        let staging = stagingDirectory(for: model, jobID: jobID)
        try? FileManager.default.removeItem(at: staging)
    }

    /// Remove abandoned staging trees. The revision directory is never touched.
    public func removeAbandonedStaging(for model: PinnedModel) {
        let directory = modelDirectory(for: model)
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        ) else {
            return
        }
        for entry in entries where entry.lastPathComponent.hasPrefix(".staging-") {
            try? FileManager.default.removeItem(at: entry)
        }
    }

    /// `installed` requires every pinned file with the pinned size.
    /// Digests are checked during install, not on every catalog read.
    public func diskState(for model: PinnedModel) -> DiskState {
        let directory = installedDirectory(for: model)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(
            atPath: directory.path,
            isDirectory: &isDirectory
        ) else {
            return .missing
        }
        guard isDirectory.boolValue else { return .invalid }
        for file in model.files {
            let path = fileURL(in: directory, file: file).path
            guard let values = try? URL(fileURLWithPath: path).resourceValues(
                forKeys: [.isRegularFileKey, .fileSizeKey]
            ), values.isRegularFile == true, values.fileSize == file.size else {
                return .invalid
            }
        }
        return .installed
    }

    public func verify(file: PinnedFile, in directory: URL) throws {
        let url = fileURL(in: directory, file: file)
        let values = try resourceValues(for: file, at: url)
        guard values.fileSize == file.size else {
            throw StoreError.sizeMismatch(file.path)
        }
        guard let expected = file.sha256 else { return }
        guard try sha256Hex(ofFileAt: url) == expected else {
            throw StoreError.digestMismatch(file.path)
        }
    }

    public func verifySize(file: PinnedFile, in directory: URL) throws {
        let url = fileURL(in: directory, file: file)
        let values = try resourceValues(for: file, at: url)
        guard values.fileSize == file.size else {
            throw StoreError.sizeMismatch(file.path)
        }
    }

    /// Verify the final shape without hashing every byte again.
    public func verifyPresence(directory: URL, model: PinnedModel) throws {
        for file in model.files {
            let url = fileURL(in: directory, file: file)
            let values = try resourceValues(for: file, at: url)
            guard values.fileSize == file.size else {
                throw StoreError.sizeMismatch(file.path)
            }
        }
    }

    private func resourceValues(
        for file: PinnedFile,
        at url: URL
    ) throws -> URLResourceValues {
        let values: URLResourceValues
        do {
            values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        } catch {
            throw StoreError.missingFile(file.path)
        }
        guard values.isRegularFile == true else {
            throw StoreError.unexpectedType(file.path)
        }
        return values
    }

    /// Verify every staged file before the atomic rename.
    public func verify(directory: URL, model: PinnedModel) throws {
        for file in model.files {
            try verify(file: file, in: directory)
        }
    }

    /// Atomic move from staging into the revision directory on the same volume.
    public func publish(staging: URL, for model: PinnedModel) throws -> PublishResult {
        let final = installedDirectory(for: model)
        if FileManager.default.fileExists(atPath: final.path) {
            guard diskState(for: model) == .installed else {
                throw StoreError.publishedConflict
            }
            try? FileManager.default.removeItem(at: staging)
            return .alreadyInstalled
        }
        do {
            try FileManager.default.moveItem(at: staging, to: final)
        } catch {
            throw StoreError.fileSystem(error.localizedDescription)
        }
        return .installed
    }

    /// Remove only the pinned install. Idempotent when the revision is absent.
    public func removeInstalled(for model: PinnedModel) throws -> Bool {
        let directory = installedDirectory(for: model)
        guard FileManager.default.fileExists(atPath: directory.path) else {
            return false
        }
        do {
            try FileManager.default.removeItem(at: directory)
        } catch {
            throw StoreError.fileSystem(error.localizedDescription)
        }
        return true
    }

    /// Dynamic installs keep their own metadata beside the model directories.
    /// The pinned catalog never depends on this directory.
    public func metadataDirectory() -> URL {
        root.appendingPathComponent("metadata", isDirectory: true)
    }

    public func metadataURL(for modelID: String) -> URL {
        metadataDirectory().appendingPathComponent("\(modelID).json")
    }

    public func saveMetadata(for model: PinnedModel) throws {
        guard isSafeModelID(model.id) else {
            throw StoreError.unsafeModelID(model.id)
        }
        let directory = metadataDirectory()
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
            let data = try encodeJSON(StoredModel(model: model))
            try data.write(to: metadataURL(for: model.id), options: .atomic)
        } catch let error as StoreError {
            throw error
        } catch {
            throw StoreError.fileSystem(error.localizedDescription)
        }
    }

    public func removeMetadata(for modelID: String) {
        guard isSafeModelID(modelID) else { return }
        try? FileManager.default.removeItem(at: metadataURL(for: modelID))
    }

    public func loadInstalledModel(id: String) -> PinnedModel? {
        guard isSafeModelID(id),
              let data = try? Data(contentsOf: metadataURL(for: id)),
              let model = (try? JSONDecoder().decode(StoredModel.self, from: data))?.model,
              model.id == id,
              diskState(for: model) == .installed
        else { return nil }
        return model
    }

    /// Read every valid dynamic install record. A malformed record is ignored,
    /// so one bad file cannot hide the rest of the offline inventory.
    public func loadInstalledModels() -> [PinnedModel] {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: metadataDirectory(),
            includingPropertiesForKeys: nil
        ) else {
            return []
        }
        return entries
            .filter { $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .compactMap { loadInstalledModel(id: $0.deletingPathExtension().lastPathComponent) }
    }

    public func availableBytes() -> Int? {
        guard let values = try? root.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey]
        ), let capacity = values.volumeAvailableCapacityForImportantUsage else {
            return nil
        }
        return Int(capacity)
    }
}

public func sha256Hex(ofFileAt url: URL) throws -> String {
    let handle: FileHandle
    do {
        handle = try FileHandle(forReadingFrom: url)
    } catch {
        throw StoreError.missingFile(url.lastPathComponent)
    }
    defer { try? handle.close() }
    var hasher = SHA256()
    while true {
        let chunk: Data
        do {
            chunk = try handle.read(upToCount: 1 << 20) ?? Data()
        } catch {
            throw StoreError.fileSystem(error.localizedDescription)
        }
        if chunk.isEmpty { break }
        hasher.update(data: chunk)
    }
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
}
