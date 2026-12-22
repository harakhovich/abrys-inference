import Foundation

public enum DownloadJobState: String, Encodable, Equatable, Sendable {
    case queued
    case downloading
    case verifying
    case complete
    case cancelled
    case failed
}

public struct DownloadJobError: Encodable, Equatable, Sendable {
    public let code: String
    public let message: String
}

/// One immutable view of an explicit download job.
public struct DownloadJobStatus: Encodable, Equatable, Sendable {
    public let jobId: String
    public let modelId: String
    public var state: DownloadJobState
    public var downloadedBytes: Int
    public let totalBytes: Int
    public var error: DownloadJobError?

    public var isTerminal: Bool {
        switch state {
        case .complete, .cancelled, .failed: true
        case .queued, .downloading, .verifying: false
        }
    }

    private enum CodingKeys: String, CodingKey {
        case jobId, modelId, state, downloadedBytes, totalBytes, error
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(jobId, forKey: .jobId)
        try container.encode(modelId, forKey: .modelId)
        try container.encode(state, forKey: .state)
        try container.encode(downloadedBytes, forKey: .downloadedBytes)
        try container.encode(totalBytes, forKey: .totalBytes)
        if let error {
            try container.encode(error, forKey: .error)
        } else {
            try container.encodeNil(forKey: .error)
        }
    }
}

/// The compact shape inside a model list entry. Encodes as null when idle.
public struct ModelDownloadSummary: Encodable, Equatable, Sendable {
    public let jobId: String
    public let state: DownloadJobState
    public let downloadedBytes: Int
    public let totalBytes: Int
}

public enum StartDownloadOutcome: Sendable {
    case started(DownloadJobStatus)
    case active(DownloadJobStatus)
    case installed(DownloadJobStatus)
    case busy
    case invalidInstall
    case unknownModel
    case insufficientDisk(required: Int, available: Int)
    case storeFailed
}

public enum CancelDownloadOutcome: Sendable {
    case requested(DownloadJobStatus)
    case terminal(DownloadJobStatus)
    case unknownJob
}

public enum RemoveFilesOutcome: Sendable {
    case removed(removed: Bool)
    case busy
    case unknownModel
    case failed
}

public struct RemoveFilesResponse: Encodable, Equatable, Sendable {
    public let removed: Bool

    public init(removed: Bool) {
        self.removed = removed
    }
}
