import Foundation
import AbrysModels

struct ChatUsage: Encodable, Equatable, Sendable {
    let promptTokens: Int
    let completionTokens: Int
    let totalTokens: Int

    private enum CodingKeys: String, CodingKey {
        case promptTokens = "prompt_tokens"
        case completionTokens = "completion_tokens"
        case totalTokens = "total_tokens"
    }

    init(_ completion: ChatEngineCompletion) {
        promptTokens = completion.promptTokens
        completionTokens = completion.completionTokens
        totalTokens = completion.totalTokens
    }
}

/// Non-streaming OpenAI chat completion shape. Usage always comes from the
/// engine, never from the number of text chunks.
struct ChatCompletionResponse: Encodable, Equatable, Sendable {
    struct Message: Encodable, Equatable, Sendable {
        let role: String
        let content: String
    }

    struct Choice: Encodable, Equatable, Sendable {
        let index: Int
        let message: Message
        let finishReason: String

        private enum CodingKeys: String, CodingKey {
            case index, message
            case finishReason = "finish_reason"
        }
    }

    let id: String
    let object: String
    let created: Int
    let model: String
    let choices: [Choice]
    let usage: ChatUsage

    static func make(
        id: String,
        model: String,
        created: Int,
        text: String,
        completion: ChatEngineCompletion,
        finishReason: ChatFinishReason
    ) -> Self {
        Self(
            id: id,
            object: "chat.completion",
            created: created,
            model: model,
            choices: [
                Choice(
                    index: 0,
                    message: Message(role: "assistant", content: text),
                    finishReason: finishReason.rawValue
                )
            ],
            usage: ChatUsage(completion)
        )
    }
}

/// One server-sent event. The finish chunk has an empty delta; the optional
/// usage chunk has no choices.
struct ChatCompletionChunk: Encodable, Equatable, Sendable {
    struct Delta: Encodable, Equatable, Sendable {
        let content: String?
    }

    struct Choice: Encodable, Equatable, Sendable {
        let index: Int
        let delta: Delta
        let finishReason: String?

        private enum CodingKeys: String, CodingKey {
            case index, delta
            case finishReason = "finish_reason"
        }
    }

    let id: String
    let object: String
    let created: Int
    let model: String
    let choices: [Choice]
    let usage: ChatUsage?

    static func text(
        id: String,
        model: String,
        created: Int,
        content: String
    ) -> Self {
        Self(
            id: id,
            object: "chat.completion.chunk",
            created: created,
            model: model,
            choices: [
                Choice(index: 0, delta: Delta(content: content), finishReason: nil)
            ],
            usage: nil
        )
    }

    static func finish(
        id: String,
        model: String,
        created: Int,
        reason: ChatFinishReason
    ) -> Self {
        Self(
            id: id,
            object: "chat.completion.chunk",
            created: created,
            model: model,
            choices: [
                Choice(
                    index: 0,
                    delta: Delta(content: nil),
                    finishReason: reason.rawValue
                )
            ],
            usage: nil
        )
    }

    static func usageChunk(
        id: String,
        model: String,
        created: Int,
        completion: ChatEngineCompletion
    ) -> Self {
        Self(
            id: id,
            object: "chat.completion.chunk",
            created: created,
            model: model,
            choices: [],
            usage: ChatUsage(completion)
        )
    }
}

enum ChatSSE {
    static let done = Data("data: [DONE]\n\n".utf8)

    static func frame<T: Encodable>(_ value: T) throws -> Data {
        var data = Data("data: ".utf8)
        data.append(try encodeJSON(value))
        data.append(Data("\n\n".utf8))
        return data
    }
}
