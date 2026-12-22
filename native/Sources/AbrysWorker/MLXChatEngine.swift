import Foundation
import MLX
import MLXLMCommon

/// Runs the pinned MLX snapshot.
///
/// The tokenizer renders the full conversation with the checkpoint template.
/// The pinned Qwen3 revision guards its generation prefix with
/// `enable_thinking is false`, so the worker requests non-thinking output.
/// Other templates ignore an unused context value.
struct MLXChatEngine: ChatEngine {
    func format(
        handle: any LoadedModelHandle,
        messages: [ChatMessage]
    ) async throws -> FormattedChat {
        guard let model = handle as? MLXLoadedModel else {
            throw ChatEngineError.modelUnavailable
        }
        do {
            return try await model.container.perform { context in
                let raw: [Message] = messages.map { message in
                    ["role": message.role.rawValue, "content": message.content]
                }
                let additionalContext: [String: any Sendable] = [
                    "enable_thinking": false
                ]
                let tokens = try context.tokenizer.applyChatTemplate(
                    messages: raw,
                    tools: nil,
                    additionalContext: additionalContext
                )
                return FormattedChat(tokens: tokens)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ChatEngineError.formatFailed
        }
    }

    func stream(
        handle: any LoadedModelHandle,
        formatted: FormattedChat,
        options: ChatOptions
    ) async throws -> ChatGeneration {
        guard let model = handle as? MLXLoadedModel else {
            throw ChatEngineError.modelUnavailable
        }
        let parameters = GenerateParameters(
            maxTokens: options.maxOutputTokens,
            temperature: options.temperature ?? 0.6
        )

        let source: MLXGenerationSource
        do {
            source = try await model.container.perform { context in
                let input = LMInput(tokens: MLXArray(formatted.tokens))
                let iterator = try TokenIterator(
                    input: input,
                    model: context.model,
                    parameters: parameters
                )
                let (events, task) = generateTask(
                    promptTokenCount: formatted.tokenCount,
                    modelConfiguration: context.configuration,
                    tokenizer: context.tokenizer,
                    iterator: iterator
                )
                return MLXGenerationSource(events: events, task: task)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ChatEngineError.incomplete
        }

        let (events, continuation) = AsyncThrowingStream<ChatEngineEvent, Error>
            .makeStream()
        let consumer = Task {
            var completion: ChatEngineCompletion?
            var reason: ChatFinishReason?
            var failure: Error?

            do {
                loop: for await item in source.events {
                    if Task.isCancelled { throw CancellationError() }
                    switch item {
                    case .chunk(let text):
                        if !text.isEmpty {
                            continuation.yield(.text(text))
                        }
                    case .info(let info):
                        guard let finish = finishReason(info.stopReason) else {
                            failure = ChatEngineError.cancelled
                            break loop
                        }
                        completion = ChatEngineCompletion(
                            promptTokens: info.promptTokenCount,
                            completionTokens: info.generationTokenCount
                        )
                        reason = finish
                        break loop
                    case .toolCall:
                        failure = ChatEngineError.toolCallUnsupported
                        break loop
                    }
                }
            } catch {
                failure = error
            }

            if let completion, let reason, !Task.isCancelled {
                // Let the engine task synchronize before the runtime goes ready.
                await source.task.value
                continuation.yield(.completed(completion, reason))
                continuation.finish()
            } else {
                source.task.cancel()
                await source.task.value
                continuation.finish(throwing: failure ?? CancellationError())
            }
        }
        continuation.onTermination = { termination in
            if case .cancelled = termination {
                consumer.cancel()
            }
        }

        return ChatGeneration(events: events) {
            consumer.cancel()
            await consumer.value
        }
    }
}

private struct MLXGenerationSource: Sendable {
    let events: AsyncStream<Generation>
    let task: Task<Void, Never>
}

/// Only `stop` and `length` are success. The engine's `cancelled` never maps to
/// a finish reason, so a stopped stream cannot look complete.
private func finishReason(_ reason: GenerateStopReason) -> ChatFinishReason? {
    switch reason {
    case .stop: .stop
    case .length: .length
    case .cancelled: nil
    @unknown default: nil
    }
}
