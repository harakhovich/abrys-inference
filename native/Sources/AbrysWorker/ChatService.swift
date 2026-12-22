import Foundation
import HTTPTypes
import NIOCore
import AbrysModels

/// One admitted request. The runtime stays `generating` until the caller stops
/// the generation and ends the session.
struct ChatStart: Sendable {
    let session: GenerationSession
    let modelID: String
    let requestID: String
    let createdAt: Int
    let includeUsage: Bool
    let maxOutputTokens: Int
    let generation: ChatGeneration
}

enum ChatStartOutcome: Sendable {
    case started(ChatStart)
    case rejected(HTTPResponse.Status, ErrorEnvelope)
    /// The caller went away before headers were written.
    case cancelled
}

enum ChatCompletionOutcome: Sendable {
    case completed(ChatCompletionResponse)
    case failed(ErrorEnvelope)
}

/// A live SSE body. `stop` cancels the producer and waits until the runtime has
/// returned to `ready`.
struct SSEGeneration: Sendable {
    let frames: AsyncStream<ByteBuffer>
    private let producer: Task<Void, Never>

    init(frames: AsyncStream<ByteBuffer>, producer: Task<Void, Never>) {
        self.frames = frames
        self.producer = producer
    }

    func stop() async {
        producer.cancel()
        await producer.value
    }
}

/// Validates model limits, admits the generation, formats the actual prompt,
/// and enforces the context window before any token is generated.
struct ChatService: Sendable {
    let runtime: ModelRuntime
    let models: [PinnedModel]
    let engine: any ChatEngine

    func start(_ request: ChatCompletionRequest) async -> ChatStartOutcome {
        let model: PinnedModel
        if let known = models.first(where: { $0.id == request.model }) {
            model = known
        } else if let installed = await runtime.modelSpec(modelID: request.model) {
            model = installed
        } else {
            return .rejected(.notFound, .unknownModel)
        }
        let requested = request.maxOutputTokens
            ?? min(ChatCompletionRequest.defaultMaxOutputTokens, model.maxOutputTokens)
        guard requested <= model.maxOutputTokens else {
            return .rejected(
                .badRequest,
                .invalidRequest(
                    "The output token limit is at most \(model.maxOutputTokens)."
                )
            )
        }
        if Task.isCancelled {
            return .cancelled
        }

        switch await runtime.beginGeneration(modelID: model.id) {
        case .unknownModel:
            return .rejected(.notFound, .unknownModel)
        case .notLoaded:
            return .rejected(.conflict, .modelNotLoaded)
        case .busy:
            return .rejected(.tooManyRequests, .busyGeneration)
        case .started(let session, let handle):
            do {
                let formatted = try await engine.format(
                    handle: handle,
                    messages: request.messages
                )
                if Task.isCancelled {
                    await runtime.endGeneration(session)
                    return .cancelled
                }
                let required = formatted.tokenCount + requested
                guard required <= model.contextWindow else {
                    await runtime.endGeneration(session)
                    return .rejected(
                        .badRequest,
                        .contextLengthExceeded(
                            promptTokens: formatted.tokenCount,
                            requestedTokens: requested,
                            contextWindow: model.contextWindow
                        )
                    )
                }
                let generation = try await engine.stream(
                    handle: handle,
                    formatted: formatted,
                    options: ChatOptions(
                        maxOutputTokens: requested,
                        temperature: request.temperature
                    )
                )
                if Task.isCancelled {
                    await generation.stop()
                    await runtime.endGeneration(session)
                    return .cancelled
                }
                return .started(ChatStart(
                    session: session,
                    modelID: model.id,
                    requestID: makeChatRequestID(),
                    createdAt: Int(Date().timeIntervalSince1970),
                    includeUsage: request.includeUsage,
                    maxOutputTokens: requested,
                    generation: generation
                ))
            } catch is CancellationError {
                await runtime.endGeneration(session)
                return .cancelled
            } catch {
                await runtime.endGeneration(session)
                if let engineError = error as? ChatEngineError {
                    switch engineError {
                    case .formatFailed:
                        return .rejected(
                            .badRequest,
                            .invalidRequest(
                                "The model template could not format these messages."
                            )
                        )
                    case .modelUnavailable, .cancelled, .incomplete,
                         .toolCallUnsupported, .unexpectedStopReason:
                        break
                    }
                }
                return .rejected(
                    .serviceUnavailable,
                    .engineUnavailable("The model engine did not start the generation.")
                )
            }
        }
    }

    /// Consume the same engine events as SSE, then build one non-streaming body.
    func complete(_ start: ChatStart) async throws -> ChatCompletionOutcome {
        var text = ""
        var completion: ChatEngineCompletion?
        var reason: ChatFinishReason?
        var failure: Error?

        do {
            loop: for try await event in start.generation.events {
                if Task.isCancelled { throw CancellationError() }
                switch event {
                case .text(let delta):
                    text += delta
                case .completed(let info, let finish):
                    completion = info
                    reason = finish
                    break loop
                }
            }
        } catch {
            failure = error
        }

        await start.generation.stop()
        await runtime.endGeneration(start.session)

        if Task.isCancelled { throw CancellationError() }
        if failure != nil {
            return .failed(.engineUnavailable("The generation failed."))
        }
        guard let completion, let reason else {
            return .failed(
                .engineUnavailable("The engine ended without a completion result.")
            )
        }
        return .completed(ChatCompletionResponse.make(
            id: start.requestID,
            model: start.modelID,
            created: start.createdAt,
            text: text,
            completion: completion,
            finishReason: reason
        ))
    }

    /// Emit text deltas, then the finish reason, then optional usage, then
    /// `[DONE]`. A failure or cancellation closes the body without `[DONE]`.
    func streamSSE(_ start: ChatStart) -> SSEGeneration {
        let (frames, continuation) = AsyncStream<ByteBuffer>.makeStream()
        let producer = Task {
            do {
                loop: for try await event in start.generation.events {
                    if Task.isCancelled { break loop }
                    switch event {
                    case .text(let delta):
                        guard !delta.isEmpty else { continue }
                        let chunk = ChatCompletionChunk.text(
                            id: start.requestID,
                            model: start.modelID,
                            created: start.createdAt,
                            content: delta
                        )
                        continuation.yield(ByteBuffer(bytes: try ChatSSE.frame(chunk)))
                    case .completed(let completion, let reason):
                        let finish = ChatCompletionChunk.finish(
                            id: start.requestID,
                            model: start.modelID,
                            created: start.createdAt,
                            reason: reason
                        )
                        continuation.yield(ByteBuffer(bytes: try ChatSSE.frame(finish)))
                        if start.includeUsage {
                            let usage = ChatCompletionChunk.usageChunk(
                                id: start.requestID,
                                model: start.modelID,
                                created: start.createdAt,
                                completion: completion
                            )
                            continuation.yield(
                                ByteBuffer(bytes: try ChatSSE.frame(usage))
                            )
                        }
                        continuation.yield(ByteBuffer(bytes: ChatSSE.done))
                        break loop
                    }
                }
            } catch {
                // The finish marker and `[DONE]` stay unsent on failure.
            }
            await start.generation.stop()
            await runtime.endGeneration(start.session)
            continuation.finish()
        }
        return SSEGeneration(frames: frames, producer: producer)
    }
}

func makeChatRequestID() -> String {
    "chatcmpl-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
}
