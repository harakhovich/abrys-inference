import Foundation

struct ChatRequestError: Error, Equatable, CustomStringConvertible {
    let message: String

    var description: String { message }
}

/// One text-only `/v1/chat/completions` body.
///
/// Decoding is strict: unknown top-level, message, and stream-option keys are
/// rejected instead of dropped. Model-specific output limits are checked after
/// the pinned catalog supplies the limit.
struct ChatCompletionRequest: Sendable, Equatable {
    static let defaultMaxOutputTokens = 512

    let model: String
    let messages: [ChatMessage]
    let stream: Bool
    let maxOutputTokens: Int?
    let temperature: Float?
    let includeUsage: Bool

    static func parse(_ data: Data) throws -> Self {
        do {
            return try JSONDecoder().decode(Self.self, from: data)
        } catch let error as ChatRequestError {
            throw error
        } catch {
            throw ChatRequestError(
                message: "The request body is not valid for this endpoint."
            )
        }
    }
}

extension ChatCompletionRequest: Decodable {
    private static let allowedKeys: Set<String> = [
        "model",
        "messages",
        "stream",
        "max_tokens",
        "max_completion_tokens",
        "temperature",
        "stream_options",
    ]

    private struct AnyKey: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }

        init(_ stringValue: String) {
            self.stringValue = stringValue
        }

        init?(stringValue: String) {
            self.init(stringValue)
        }

        init?(intValue: Int) {
            return nil
        }
    }

    private struct RawMessage: Decodable {
        let role: String
        let content: String

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: AnyKey.self)
            for key in container.allKeys
            where key.stringValue != "role" && key.stringValue != "content" {
                throw ChatRequestError(
                    message: "The \(key.stringValue) message option is not supported."
                )
            }
            guard let role = try container.decodeIfPresent(
                String.self,
                forKey: AnyKey("role")
            ) else {
                throw ChatRequestError(message: "Every message needs a role.")
            }
            guard let content = try container.decodeIfPresent(
                String.self,
                forKey: AnyKey("content")
            ) else {
                throw ChatRequestError(message: "Only text message content is supported.")
            }
            self.role = role
            self.content = content
        }
    }

    private struct StreamOptions: Decodable {
        let includeUsage: Bool

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: AnyKey.self)
            for key in container.allKeys where key.stringValue != "include_usage" {
                throw ChatRequestError(
                    message: "The \(key.stringValue) stream option is not supported."
                )
            }
            includeUsage = try container.decodeIfPresent(
                Bool.self,
                forKey: AnyKey("include_usage")
            ) ?? false
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: AnyKey.self)
        for key in container.allKeys where !Self.allowedKeys.contains(key.stringValue) {
            throw ChatRequestError(
                message: "The \(key.stringValue) option is not supported."
            )
        }

        guard let model = try container.decodeIfPresent(String.self, forKey: AnyKey("model")),
              !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            throw ChatRequestError(message: "The model field is required.")
        }
        self.model = model

        guard let rawMessages = try container.decodeIfPresent(
            [RawMessage].self,
            forKey: AnyKey("messages")
        ), !rawMessages.isEmpty else {
            throw ChatRequestError(message: "At least one message is required.")
        }
        messages = try rawMessages.map { raw in
            guard let role = ChatMessage.Role(rawValue: raw.role) else {
                throw ChatRequestError(
                    message: "The \(raw.role) role is not supported."
                )
            }
            return ChatMessage(role: role, content: raw.content)
        }

        stream = try container.decodeIfPresent(
            Bool.self,
            forKey: AnyKey("stream")
        ) ?? false

        let hasMaxTokens = container.contains(AnyKey("max_tokens"))
        let hasMaxCompletionTokens = container.contains(
            AnyKey("max_completion_tokens")
        )
        guard !(hasMaxTokens && hasMaxCompletionTokens) else {
            throw ChatRequestError(
                message: "Send max_tokens or max_completion_tokens, not both."
            )
        }
        let maxTokens = try container.decodeIfPresent(
            Int.self,
            forKey: AnyKey("max_tokens")
        )
        let maxCompletionTokens = try container.decodeIfPresent(
            Int.self,
            forKey: AnyKey("max_completion_tokens")
        )
        if let limit = maxTokens ?? maxCompletionTokens {
            guard limit >= 1 else {
                throw ChatRequestError(
                    message: "The output token limit must be positive."
                )
            }
        }
        maxOutputTokens = maxTokens ?? maxCompletionTokens

        if let temperature = try container.decodeIfPresent(
            Float.self,
            forKey: AnyKey("temperature")
        ) {
            guard temperature.isFinite, (0...2).contains(temperature) else {
                throw ChatRequestError(
                    message: "The temperature must be between 0 and 2."
                )
            }
            self.temperature = temperature
        } else {
            self.temperature = nil
        }

        let streamOptions = try container.decodeIfPresent(
            StreamOptions.self,
            forKey: AnyKey("stream_options")
        )
        guard streamOptions == nil || stream else {
            throw ChatRequestError(
                message: "stream_options requires stream=true."
            )
        }
        includeUsage = streamOptions?.includeUsage ?? false
    }
}
