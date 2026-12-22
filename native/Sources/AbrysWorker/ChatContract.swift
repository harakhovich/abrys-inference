import Foundation

/// One text-only chat message. The HTTP boundary accepts only these roles and
/// string content. Message order is preserved from the request.
struct ChatMessage: Sendable, Equatable {
    enum Role: String, Sendable, CaseIterable {
        case system
        case user
        case assistant
    }

    let role: Role
    let content: String
}

/// Options that reach the engine after the HTTP request is validated.
struct ChatOptions: Sendable, Equatable {
    let maxOutputTokens: Int
    /// `nil` keeps the checkpoint's default sampling temperature.
    let temperature: Float?
}

/// The prompt after the tokenizer chat template has rendered it. Token IDs are
/// plain values, so they can cross the container boundary.
struct FormattedChat: Sendable, Equatable {
    let tokens: [Int]

    var tokenCount: Int { tokens.count }
}

enum ChatFinishReason: String, Sendable, Equatable {
    case stop
    case length
}

/// Actual engine counts for one generation.
struct ChatEngineCompletion: Sendable, Equatable {
    let promptTokens: Int
    let completionTokens: Int

    var totalTokens: Int { promptTokens + completionTokens }
}

enum ChatEngineEvent: Sendable, Equatable {
    case text(String)
    case completed(ChatEngineCompletion, ChatFinishReason)
}

enum ChatEngineError: Error, Equatable, CustomStringConvertible {
    case modelUnavailable
    case formatFailed
    case cancelled
    case incomplete
    case toolCallUnsupported
    case unexpectedStopReason

    var description: String {
        switch self {
        case .modelUnavailable: "The loaded model cannot run text generation."
        case .formatFailed: "The model template could not format the messages."
        case .cancelled: "The generation was cancelled before it finished."
        case .incomplete: "The engine ended without a completion result."
        case .toolCallUnsupported: "The model returned a tool call."
        case .unexpectedStopReason: "The engine returned an unknown stop reason."
        }
    }
}

/// Renders messages with the loaded tokenizer and streams one generation.
///
/// The runtime admits one generation before `format` runs. The engine never
/// owns runtime state.
protocol ChatEngine: Sendable {
    func format(
        handle: any LoadedModelHandle,
        messages: [ChatMessage]
    ) async throws -> FormattedChat

    func stream(
        handle: any LoadedModelHandle,
        formatted: FormattedChat,
        options: ChatOptions
    ) async throws -> ChatGeneration
}

/// One live engine stream plus a stop operation.
///
/// `stop` cancels the engine task and waits until it has released the model.
/// Call it on success, failure, cancellation, and disconnect.
final class ChatGeneration: Sendable {
    let events: AsyncThrowingStream<ChatEngineEvent, Error>
    private let stopTask: @Sendable () async -> Void

    init(
        events: AsyncThrowingStream<ChatEngineEvent, Error>,
        stop: @escaping @Sendable () async -> Void
    ) {
        self.events = events
        self.stopTask = stop
    }

    func stop() async {
        await stopTask()
    }
}
