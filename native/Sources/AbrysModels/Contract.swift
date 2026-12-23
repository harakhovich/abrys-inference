import Foundation

public let nativeProtocolVersion = 1
public let nativeWorkerVersion = "0.1.1"
public let maximumHandshakeBytes = 64 * 1024

public struct WorkerHandshake: Decodable, Sendable {
    public let protocolVersion: Int
    public let token: String
    public let storeRoot: String
}

public struct WorkerSession: Sendable {
    public let token: String
    public let storeRoot: String
}

public enum HandshakeError: Error, Equatable, CustomStringConvertible {
    case tooLarge
    case malformed
    case unsupportedProtocolVersion
    case invalidToken
    case invalidStoreRoot

    public var description: String {
        switch self {
        case .tooLarge: "The startup line is too large."
        case .malformed: "The startup line is not valid JSON."
        case .unsupportedProtocolVersion: "The startup protocol version is not supported."
        case .invalidToken: "The startup token is invalid."
        case .invalidStoreRoot: "The startup store root is not an absolute path."
        }
    }
}

/// Decode the single host-to-worker line. Errors never include the line or the token.
public func decodeWorkerSession(from line: String) throws -> WorkerSession {
    guard line.utf8.count <= maximumHandshakeBytes else {
        throw HandshakeError.tooLarge
    }
    guard let handshake = try? JSONDecoder().decode(WorkerHandshake.self, from: Data(line.utf8)) else {
        throw HandshakeError.malformed
    }
    guard handshake.protocolVersion == nativeProtocolVersion else {
        throw HandshakeError.unsupportedProtocolVersion
    }
    guard isValidToken(handshake.token) else {
        throw HandshakeError.invalidToken
    }
    guard isValidStoreRoot(handshake.storeRoot) else {
        throw HandshakeError.invalidStoreRoot
    }
    return WorkerSession(token: handshake.token, storeRoot: handshake.storeRoot)
}

/// Match the bearer token grammar in the TypeScript client.
public func isValidToken(_ token: String) -> Bool {
    guard !token.isEmpty else { return false }
    let allowed = Set(
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._~+/-".unicodeScalars
    )
    var sawPadding = false
    var sawPayload = false
    for scalar in token.unicodeScalars {
        if scalar == "=" {
            sawPadding = true
            continue
        }
        if sawPadding || !allowed.contains(scalar) {
            return false
        }
        sawPayload = true
    }
    return sawPayload
}

public func isValidStoreRoot(_ storeRoot: String) -> Bool {
    storeRoot.hasPrefix("/") && !storeRoot.contains("\0")
}

public func encodeJSON<T: Encodable>(_ value: T) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(value)
}

public struct ReadyFrame: Encodable, Equatable, Sendable {
    public let type: String
    public let protocolVersion: Int
    public let port: Int

    public static func make(port: Int) -> Self {
        .init(type: "ready", protocolVersion: nativeProtocolVersion, port: port)
    }
}

public struct HealthResponse: Encodable, Equatable, Sendable {
    public struct Hardware: Encodable, Equatable, Sendable {
        public let state: String
    }

    /// `reason` is present only while inference is unavailable.
    public struct Inference: Encodable, Equatable, Sendable {
        public let state: String
        public let reason: String?
    }

    public let status: String
    public let protocolVersion: Int
    public let workerVersion: String
    public let hardware: Hardware
    public let inference: Inference

    /// This slice has no Metal probe, so hardware stays `unknown`. Inference
    /// readiness follows the one loaded model.
    public static func make(_ snapshot: RuntimeSnapshot) -> Self {
        let (state, reason): (String, String?) = switch snapshot.state {
        case .ready, .generating: ("ready", nil)
        case .unloaded: ("unavailable", "model_not_loaded")
        case .loading: ("unavailable", "model_loading")
        case .unloading: ("unavailable", "model_unloading")
        }
        return Self(
            status: "ok",
            protocolVersion: nativeProtocolVersion,
            workerVersion: nativeWorkerVersion,
            hardware: Hardware(state: "unknown"),
            inference: Inference(state: state, reason: reason)
        )
    }
}

/// OpenAI list shape for `GET /v1/models`. Only a ready model is listed.
public struct OpenAIModelList: Encodable, Equatable, Sendable {
    public struct Entry: Encodable, Equatable, Sendable {
        let id: String
        let object: String
        let created: Int
        let ownedBy: String

        private enum CodingKeys: String, CodingKey {
            case id, object, created
            case ownedBy = "owned_by"
        }
    }

    public let object: String
    public let data: [Entry]

    public static func make(_ snapshot: RuntimeSnapshot) -> Self {
        let isLoaded = snapshot.state == .ready || snapshot.state == .generating
        guard isLoaded, let modelID = snapshot.modelID else {
            return Self(object: "list", data: [])
        }
        return Self(
            object: "list",
            data: [
                Entry(
                    id: modelID,
                    object: "model",
                    created: snapshot.loadedAt ?? 0,
                    ownedBy: "abrys"
                )
            ]
        )
    }
}

/// The body of a management load or unload result.
public struct ModelRuntimeResponse: Encodable, Equatable, Sendable {
    public let id: String
    public let runtimeState: RuntimeState

    public init(id: String, runtimeState: RuntimeState) {
        self.id = id
        self.runtimeState = runtimeState
    }
}

public enum Fit: String, Encodable, Equatable, Sendable {
    case unknown
}

public enum DiskState: String, Encodable, Equatable, Sendable {
    case missing
    case downloading
    case installed
    case invalid
}

public enum RuntimeState: String, Encodable, Equatable, Sendable {
    case unloaded
    case loading
    case ready
    case generating
    case unloading
}

/// A coherent view of the runtime for health, catalog, and `/v1/models`.
public struct RuntimeSnapshot: Sendable, Equatable {
    public let state: RuntimeState
    public let modelID: String?
    /// Unix seconds when the loaded model became ready.
    public let loadedAt: Int?

    public init(state: RuntimeState, modelID: String?, loadedAt: Int?) {
        self.state = state
        self.modelID = modelID
        self.loadedAt = loadedAt
    }

    public static let unloaded = RuntimeSnapshot(
        state: .unloaded,
        modelID: nil,
        loadedAt: nil
    )
}


public struct ModelStatus: Encodable, Equatable, Sendable {
    public let id: String
    public let label: String
    /// Stable install identity: the repository and its exact revision.
    /// Callers match discovery candidates against the inventory with this
    /// pair, never with the display label.
    public let repository: String
    public let revision: String
    public let downloadBytes: Int
    public let fit: Fit
    public let contextWindow: Int
    public let maxOutputTokens: Int
    public let diskState: DiskState
    public let runtimeState: RuntimeState
    public let download: ModelDownload
}

/// The catalog always carries the key. It encodes as `null` when idle.
public enum ModelDownload: Encodable, Equatable, Sendable {
    case none
    case active(ModelDownloadSummary)

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .none:
            try container.encodeNil()
        case .active(let summary):
            try container.encode(summary)
        }
    }
}

public struct ModelCatalog: Encodable, Equatable, Sendable {
    public let models: [ModelStatus]
}

/// One installable public Hub snapshot. `downloadBytes` is the sum of the
/// supported template files, or nil when a size is unknown.
public struct HubSearchModel: Encodable, Equatable, Sendable {
    public let repository: String
    public let revision: String
    public let label: String
    public let downloadBytes: Int?
    /// Present only for an automatic search. `estimated_fit` means the runtime
    /// and disk numbers are heuristic rather than measured.
    public let fit: String?
    public let estimatedRuntimeBytes: Int?

    public init(
        repository: String,
        revision: String,
        label: String,
        downloadBytes: Int?,
        fit: String? = nil,
        estimatedRuntimeBytes: Int? = nil
    ) {
        self.repository = repository
        self.revision = revision
        self.label = label
        self.downloadBytes = downloadBytes
        self.fit = fit
        self.estimatedRuntimeBytes = estimatedRuntimeBytes
    }
}

public struct HubSearchResponse: Encodable, Equatable, Sendable {
    public let models: [HubSearchModel]
    /// Present only when the caller asked for an automatic search.
    public let recommendation: RecommendationInfo?

    public init(
        models: [HubSearchModel],
        recommendation: RecommendationInfo? = nil
    ) {
        self.models = models
        self.recommendation = recommendation
    }
}

/// The offline inventory. It is derived from local metadata and files only.
public struct InstalledModelsResponse: Encodable, Equatable, Sendable {
    public let models: [ModelStatus]

    public init(models: [ModelStatus]) {
        self.models = models
    }
}

public struct ErrorEnvelope: Encodable, Equatable, Sendable {
    public struct Body: Encodable, Equatable, Sendable {
        public let message: String
        public let type: String
        public let code: String
    }

    public let error: Body

    public static func make(
        code: String,
        message: String,
        type: String = "invalid_request_error"
    ) -> Self {
        Self(error: Body(message: message, type: type, code: code))
    }

    public static let unauthorized = Self.make(
        code: "unauthorized",
        message: "Unauthorized"
    )

    public static let unknownModel = Self.make(
        code: "unknown_model",
        message: "The model is not in the pinned catalog."
    )

    public static let unknownJob = Self.make(
        code: "unknown_job",
        message: "The download job is not known."
    )

    public static let busy = Self.make(
        code: "busy",
        message: "Another download is active."
    )

    public static let busyModel = Self.make(
        code: "busy",
        message: "The worker is busy with another model operation."
    )

    public static let modelNotInstalled = Self.make(
        code: "model_not_installed",
        message: "The model is not installed."
    )

    public static let modelNotLoaded = Self.make(
        code: "model_not_loaded",
        message: "The requested model is not loaded."
    )

    public static let busyGeneration = Self.make(
        code: "busy",
        message: "This model already has an active generation.",
        type: "rate_limit_error"
    )

    public static func invalidRequest(_ message: String) -> Self {
        Self.make(code: "invalid_request", message: message)
    }

    public static func contextLengthExceeded(
        promptTokens: Int,
        requestedTokens: Int,
        contextWindow: Int
    ) -> Self {
        Self.make(
            code: "context_length_exceeded",
            message: "The formatted prompt has \(promptTokens) tokens and the request "
                + "asks for \(requestedTokens) output tokens; the context limit is "
                + "\(contextWindow)."
        )
    }

    public static func engineUnavailable(_ message: String) -> Self {
        Self.make(
            code: "engine_unavailable",
            message: message,
            type: "server_error"
        )
    }

    public static func insufficientDisk(required: Int, available: Int) -> Self {
        Self.make(
            code: "insufficient_disk",
            message: "The download needs \(required) bytes; \(available) are available.",
            type: "server_error"
        )
    }

    public static func hubUnavailable(_ message: String) -> Self {
        Self.make(
            code: "hub_unavailable",
            message: message,
            type: "server_error"
        )
    }

    public static func unsupportedModel(_ message: String) -> Self {
        Self.make(
            code: "unsupported_model",
            message: message
        )
    }

    public static func storeError(_ message: String) -> Self {
        Self.make(
            code: "store_error",
            message: message,
            type: "server_error"
        )
    }
}

public func isAuthorized(authorization: String?, token: String) -> Bool {
    guard let authorization else { return false }
    return constantTimeEquals(
        Array(authorization.utf8),
        Array("Bearer \(token)".utf8)
    )
}

public func constantTimeEquals(_ lhs: [UInt8], _ rhs: [UInt8]) -> Bool {
    let sameCount = lhs.count == rhs.count
    var difference = UInt8(0)
    let count = max(lhs.count, rhs.count)
    for index in 0..<count {
        let left = index < lhs.count ? lhs[index] : 0
        let right = index < rhs.count ? rhs[index] : 0
        difference |= left ^ right
    }
    return sameCount && difference == 0
}
