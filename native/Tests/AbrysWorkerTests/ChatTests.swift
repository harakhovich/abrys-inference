import CryptoKit
import Foundation
import HTTPTypes
import Hummingbird
import NIOCore
import XCTest

@testable import AbrysModels
@testable import AbrysWorker

final class ChatTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("abrys-chat-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true
        )
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Request contract

    func testRequestPreservesMessageOrderAndDefaults() throws {
        let request = try parse("""
        {
          "model": "fixture-model",
          "messages": [
            {"role": "system", "content": "system"},
            {"role": "user", "content": "user"},
            {"role": "assistant", "content": "assistant"}
          ]
        }
        """)
        XCTAssertEqual(request.model, "fixture-model")
        XCTAssertEqual(
            request.messages.map(\.role),
            [.system, .user, .assistant]
        )
        XCTAssertEqual(
            request.messages.map(\.content),
            ["system", "user", "assistant"]
        )
        XCTAssertFalse(request.stream)
        XCTAssertNil(request.maxOutputTokens)
        XCTAssertNil(request.temperature)
        XCTAssertFalse(request.includeUsage)
        XCTAssertEqual(ChatCompletionRequest.defaultMaxOutputTokens, 512)

        let streaming = try parse("""
        {
          "model": "fixture-model",
          "messages": [{"role": "user", "content": "hello"}],
          "stream": true,
          "stream_options": {"include_usage": true},
          "max_completion_tokens": 7,
          "temperature": 0.25
        }
        """)
        XCTAssertTrue(streaming.stream)
        XCTAssertTrue(streaming.includeUsage)
        XCTAssertEqual(streaming.maxOutputTokens, 7)
        XCTAssertEqual(streaming.temperature, 0.25)
    }

    func testRequestRejectsUnsupportedOptions() {
        let bodies = [
            #"{"model":"m","messages":[{"role":"user","content":"hi"}],"tools":[]}"#,
            #"{"model":"m","messages":[{"role":"user","content":"hi"}],"n":1}"#,
            #"{"model":"m","messages":[{"role":"user","content":"hi"}],"response_format":{"type":"json_object"}}"#,
            #"{"model":"m","messages":[{"role":"user","content":[{"type":"text","text":"hi"}]}]}"#,
            #"{"model":"m","messages":[{"role":"tool","content":"hi"}]}"#,
            #"{"model":"m","messages":[{"role":"user","content":"hi","name":"x"}]}"#,
            #"{"model":"m","messages":[{"role":"user","content":"hi"}],"max_tokens":4,"max_completion_tokens":4}"#,
            #"{"model":"m","messages":[{"role":"user","content":"hi"}],"max_tokens":null,"max_completion_tokens":4}"#,
            #"{"model":"m","messages":[{"role":"user","content":"hi"}],"stream":false,"stream_options":{"include_usage":true}}"#,
            #"{"model":"m","messages":[{"role":"user","content":"hi"}],"stream":true,"stream_options":{"include_usage":true,"extra":1}}"#,
            #"{"model":"m","messages":[{"role":"user","content":"hi"}],"temperature":3}"#,
            #"{"model":"m","messages":[{"role":"user","content":"hi"}],"max_tokens":0}"#,
            #"{"model":"m","messages":[{"role":"user","content":"hi"}],"stream":"yes"}"#,
            #"{"model":"m","messages":[]}"#,
            #"{"messages":[{"role":"user","content":"hi"}]}"#,
            #"{"model":"m","messages":[{"role":"user","content":"hi"}],"stop":["x"]}"#,
            "[]",
        ]
        for body in bodies {
            XCTAssertThrowsError(try parse(body), body)
        }
    }

    func testNonStreamingResponseUsesEngineUsage() throws {
        let completion = ChatEngineCompletion(promptTokens: 4, completionTokens: 3)
        let response = ChatCompletionResponse.make(
            id: "chatcmpl-test",
            model: "fixture-model",
            created: 1_700_000_000,
            text: "Hello",
            completion: completion,
            finishReason: .stop
        )
        XCTAssertEqual(
            String(decoding: try encodeJSON(response), as: UTF8.self),
            #"{"choices":[{"finish_reason":"stop","index":0,"message":{"content":"Hello","role":"assistant"}}],"#
                + #""created":1700000000,"id":"chatcmpl-test","model":"fixture-model","object":"chat.completion","#
                + #""usage":{"completion_tokens":3,"prompt_tokens":4,"total_tokens":7}}"#
        )
    }

    // MARK: - Streaming

    func testSSEEmitsTextFinishUsageThenDone() async throws {
        let model = fixture()
        let runtime = try await loadedRuntime(model)
        let engine = FakeChatEngine()
        await engine.setPlan(
            text: ["Hel", "lo"],
            outcome: .complete,
            completionTokens: 2,
            reason: .stop
        )
        let chat = ChatService(runtime: runtime, models: [model], engine: engine)
        let request = try parse("""
        {
          "model": "fixture-model",
          "messages": [
            {"role": "system", "content": "be brief"},
            {"role": "user", "content": "hello"}
          ],
          "stream": true,
          "stream_options": {"include_usage": true}
        }
        """)

        guard case .started(let start) = await chat.start(request) else {
            return XCTFail("the streaming request was not admitted")
        }
        let frames = try await collectFrames(chat.streamSSE(start))
        XCTAssertEqual(frames.count, 5)
        XCTAssertTrue(frames[0].hasPrefix("data: {"))
        XCTAssertTrue(frames[0].contains(#""content":"Hel""#))
        XCTAssertFalse(frames[0].contains("finish_reason"))
        XCTAssertTrue(frames[1].contains(#""content":"lo""#))
        XCTAssertTrue(frames[2].contains(#""delta":{}"#))
        XCTAssertTrue(frames[2].contains(#""finish_reason":"stop""#))
        XCTAssertTrue(frames[3].contains(#""choices":[]"#))
        XCTAssertTrue(frames[3].contains(#""total_tokens":6"#))
        XCTAssertEqual(frames[4], "data: [DONE]\n\n")
        XCTAssertEqual(frames.last, "data: [DONE]\n\n")

        let ready = await runtime.snapshot()
        XCTAssertEqual(ready.state, .ready)
        let stats = await engine.stats()
        XCTAssertEqual(stats.formatCalls, 1)
        XCTAssertEqual(stats.streamCalls, 1)
        XCTAssertEqual(stats.stopCalls, 1)
        XCTAssertEqual(stats.messages, [
            ChatMessage(role: .system, content: "be brief"),
            ChatMessage(role: .user, content: "hello"),
        ])
    }

    func testSSEWithoutUsageOmitsUsageChunkButStillEndsWithDone() async throws {
        let model = fixture()
        let runtime = try await loadedRuntime(model)
        let engine = FakeChatEngine()
        await engine.setPlan(text: ["ok"], outcome: .complete, reason: .length)
        let chat = ChatService(runtime: runtime, models: [model], engine: engine)
        let request = try parse("""
        {"model":"fixture-model","messages":[{"role":"user","content":"hi"}],"stream":true}
        """)

        guard case .started(let start) = await chat.start(request) else {
            return XCTFail("the streaming request was not admitted")
        }
        let frames = try await collectFrames(chat.streamSSE(start))
        XCTAssertEqual(frames.count, 3)
        XCTAssertTrue(frames[1].contains(#""finish_reason":"length""#))
        XCTAssertEqual(frames[2], "data: [DONE]\n\n")
    }

    func testCancellationStopsGenerationWithoutDoneAndReadyReturns() async throws {
        let model = fixture()
        let runtime = try await loadedRuntime(model)
        let engine = FakeChatEngine()
        await engine.setPlan(text: ["one"], outcome: .waitForCancellation)
        let chat = ChatService(runtime: runtime, models: [model], engine: engine)
        let request = try parse("""
        {"model":"fixture-model","messages":[{"role":"user","content":"hi"}],"stream":true}
        """)

        guard case .started(let start) = await chat.start(request) else {
            return XCTFail("the streaming request was not admitted")
        }
        let sse = chat.streamSSE(start)
        let reader = FrameReader(sse.frames)
        let first = try await withTimeout(2) { await reader.next() }
        XCTAssertTrue(try XCTUnwrap(first).contains(#""content":"one""#))

        await sse.stop()
        let afterCancel = try await withTimeout(2) { await reader.next() }
        XCTAssertNil(afterCancel)

        let ready = await runtime.snapshot()
        XCTAssertEqual(ready.state, .ready)
        let stats = await engine.stats()
        XCTAssertEqual(stats.stopCalls, 1)

        // The next request is admitted after the cancelled one.
        await engine.setPlan(text: ["two"], outcome: .complete)
        guard case .started(let next) = await chat.start(request) else {
            return XCTFail("the worker did not recover after cancellation")
        }
        await next.generation.stop()
        await runtime.endGeneration(next.session)
    }

    func testEngineFailureNeverSendsDone() async throws {
        let model = fixture()
        let runtime = try await loadedRuntime(model)
        let engine = FakeChatEngine()
        await engine.setPlan(text: ["partial"], outcome: .fail)
        let chat = ChatService(runtime: runtime, models: [model], engine: engine)
        let request = try parse("""
        {"model":"fixture-model","messages":[{"role":"user","content":"hi"}],"stream":true}
        """)

        guard case .started(let start) = await chat.start(request) else {
            return XCTFail("the streaming request was not admitted")
        }
        let frames = try await collectFrames(chat.streamSSE(start))
        XCTAssertEqual(frames.count, 1)
        XCTAssertTrue(frames[0].contains(#""content":"partial""#))
        XCTAssertFalse(frames.contains("data: [DONE]\n\n"))
        let ready = await runtime.snapshot()
        XCTAssertEqual(ready.state, .ready)
    }

    func testStreamingWriteFailureStopsGenerationWithoutDone() async throws {
        let model = fixture()
        let runtime = try await loadedRuntime(model)
        let engine = FakeChatEngine()
        await engine.setPlan(text: ["one", "two"], outcome: .waitForCancellation)
        let chat = ChatService(runtime: runtime, models: [model], engine: engine)
        let request = try parse("""
        {"model":"fixture-model","messages":[{"role":"user","content":"hi"}],"stream":true}
        """)

        guard case .started(let start) = await chat.start(request) else {
            return XCTFail("the streaming request was not admitted")
        }
        let response = makeStreamingResponse(chat.streamSSE(start))
        let state = WriterState(failAfter: 1)
        let body = response.body
        try await body.write(FakeWriter(state: state))

        XCTAssertEqual(state.frames.count, 1)
        XCTAssertTrue(state.frames[0].contains(#""content":"one""#))
        XCTAssertFalse(state.frames.joined().contains("[DONE]"))
        XCTAssertTrue(state.finished)
        let ready = await runtime.snapshot()
        XCTAssertEqual(ready.state, .ready)
        let stats = await engine.stats()
        XCTAssertEqual(stats.stopCalls, 1)
    }

    // MARK: - Admission and context

    func testFormattedContextOverflowIsRejectedBeforeStreaming() async throws {
        let model = fixture(contextWindow: 16, maxOutputTokens: 8)
        let runtime = try await loadedRuntime(model)
        let engine = FakeChatEngine()
        await engine.setFormattedTokenCount(12)
        let chat = ChatService(runtime: runtime, models: [model], engine: engine)
        let request = try parse("""
        {"model":"fixture-model","messages":[{"role":"user","content":"hi"}],"stream":true}
        """)

        guard case .rejected(let status, let error) = await chat.start(request) else {
            return XCTFail("an over-context request was admitted")
        }
        XCTAssertEqual(status.code, 400)
        XCTAssertEqual(error.error.code, "context_length_exceeded")
        XCTAssertTrue(error.error.message.contains("12"))
        XCTAssertTrue(error.error.message.contains("16"))
        let ready = await runtime.snapshot()
        XCTAssertEqual(ready.state, .ready)
        let stats = await engine.stats()
        XCTAssertEqual(stats.formatCalls, 1)
        XCTAssertEqual(stats.streamCalls, 0)
    }

    func testSecondGenerationIsBusyAndUnloadStaysBusy() async throws {
        let model = fixture()
        let runtime = try await loadedRuntime(model)
        let engine = FakeChatEngine()
        await engine.setPlan(text: ["x"], outcome: .waitForCancellation)
        let chat = ChatService(runtime: runtime, models: [model], engine: engine)
        let request = try parse("""
        {"model":"fixture-model","messages":[{"role":"user","content":"hi"}],"stream":true}
        """)

        guard case .started(let first) = await chat.start(request) else {
            return XCTFail("the first generation was not admitted")
        }
        let generating = await runtime.snapshot()
        XCTAssertEqual(generating.state, .generating)

        guard case .rejected(let status, let error) = await chat.start(request) else {
            return XCTFail("a second generation was admitted")
        }
        XCTAssertEqual(status.code, 429)
        XCTAssertEqual(error.error.code, "busy")
        guard case .busy = await runtime.unload(modelID: model.id) else {
            return XCTFail("unload during generation was not busy")
        }

        await first.generation.stop()
        await runtime.endGeneration(first.session)
        let ready = await runtime.snapshot()
        XCTAssertEqual(ready.state, .ready)

        await engine.setPlan(text: ["y"], outcome: .complete)
        guard case .started(let second) = await chat.start(request) else {
            return XCTFail("the next generation was not admitted")
        }
        await second.generation.stop()
        await runtime.endGeneration(second.session)
    }

    func testChatRejectsUnloadedAndUnknownModelsAndInvalidLimit() async throws {
        let model = fixture(maxOutputTokens: 8)
        let store = ModelStore(root: root)
        let loader = FakeLoader()
        let runtime = ModelRuntime(store: store, models: [model], loader: loader)
        let engine = FakeChatEngine()
        let chat = ChatService(runtime: runtime, models: [model], engine: engine)

        let tooMany = try parse("""
        {"model":"fixture-model","messages":[{"role":"user","content":"hi"}],"max_tokens":9}
        """)
        guard case .rejected(let limitStatus, let limitError) = await chat.start(tooMany) else {
            return XCTFail("a limit above the model maximum was admitted")
        }
        XCTAssertEqual(limitStatus.code, 400)
        XCTAssertEqual(limitError.error.code, "invalid_request")

        let valid = try parse("""
        {"model":"fixture-model","messages":[{"role":"user","content":"hi"}]}
        """)
        guard case .rejected(let loadStatus, let loadError) = await chat.start(valid) else {
            return XCTFail("a chat request loaded a model implicitly")
        }
        XCTAssertEqual(loadStatus.code, 409)
        XCTAssertEqual(loadError.error.code, "model_not_loaded")

        let unknown = try parse("""
        {"model":"other-model","messages":[{"role":"user","content":"hi"}]}
        """)
        guard case .rejected(let unknownStatus, let unknownError) = await chat.start(unknown) else {
            return XCTFail("an unknown model was admitted")
        }
        XCTAssertEqual(unknownStatus.code, 404)
        XCTAssertEqual(unknownError.error.code, "unknown_model")
        let stats = await engine.stats()
        XCTAssertEqual(stats.formatCalls, 0)
    }

    func testNonStreamingUsesTheSameEngineCompletion() async throws {
        let model = fixture()
        let runtime = try await loadedRuntime(model)
        let engine = FakeChatEngine()
        await engine.setPlan(
            text: ["a", "b"],
            outcome: .complete,
            completionTokens: 5,
            reason: .length
        )
        let chat = ChatService(runtime: runtime, models: [model], engine: engine)
        let request = try parse("""
        {"model":"fixture-model","messages":[{"role":"user","content":"hi"}]}
        """)

        guard case .started(let start) = await chat.start(request) else {
            return XCTFail("the request was not admitted")
        }
        guard case .completed(let response) = try await chat.complete(start) else {
            return XCTFail("the non-streaming request failed")
        }
        XCTAssertEqual(response.choices.first?.message.content, "ab")
        XCTAssertEqual(response.choices.first?.finishReason, "length")
        XCTAssertEqual(response.usage.promptTokens, 4)
        XCTAssertEqual(response.usage.completionTokens, 5)
        XCTAssertEqual(response.usage.totalTokens, 9)
        let ready = await runtime.snapshot()
        XCTAssertEqual(ready.state, .ready)
    }

    func testNonStreamingFailureRestoresReadyWithoutSuccess() async throws {
        let model = fixture()
        let runtime = try await loadedRuntime(model)
        let engine = FakeChatEngine()
        await engine.setPlan(text: ["partial"], outcome: .fail)
        let chat = ChatService(runtime: runtime, models: [model], engine: engine)
        let request = try parse("""
        {"model":"fixture-model","messages":[{"role":"user","content":"hi"}]}
        """)

        guard case .started(let start) = await chat.start(request) else {
            return XCTFail("the request was not admitted")
        }
        guard case .failed(let error) = try await chat.complete(start) else {
            return XCTFail("a failed generation produced a completion")
        }
        XCTAssertEqual(error.error.code, "engine_unavailable")
        let ready = await runtime.snapshot()
        XCTAssertEqual(ready.state, .ready)
        let stats = await engine.stats()
        XCTAssertEqual(stats.stopCalls, 1)
    }

    // MARK: - Fixtures

    enum FixtureError: Error {
        case loadFailed
        case engineFailed
        case timedOut
    }

    struct TestTimeout: Error {}

    struct FakeHandle: LoadedModelHandle {
        let modelID: String
    }

    struct FakeLoader: ModelLoader {
        func load(modelID: String, directory: URL) async throws -> any LoadedModelHandle {
            FakeHandle(modelID: modelID)
        }
    }

    enum FakeOutcome: Sendable {
        case complete
        case fail
        case waitForCancellation
    }

    struct EngineStats: Sendable {
        let formatCalls: Int
        let streamCalls: Int
        let stopCalls: Int
        let messages: [ChatMessage]
    }

    final class WriterState: @unchecked Sendable {
        let failAfter: Int
        var frames: [String] = []
        var finished = false

        init(failAfter: Int) {
            self.failAfter = failAfter
        }
    }

    struct FakeWriter: ResponseBodyWriter {
        let state: WriterState

        mutating func write(_ buffer: ByteBuffer) async throws {
            guard state.frames.count < state.failAfter else {
                throw FixtureError.engineFailed
            }
            state.frames.append(
                String(decoding: buffer.readableBytesView, as: UTF8.self)
            )
        }

        consuming func finish(_ trailingHeaders: HTTPFields?) async throws {
            state.finished = true
        }
    }

    /// Test-only reader. The test calls `next` serially.
    final class FrameReader: @unchecked Sendable {
        private var iterator: AsyncStream<ByteBuffer>.Iterator

        init(_ stream: AsyncStream<ByteBuffer>) {
            iterator = stream.makeAsyncIterator()
        }

        func next() async -> String? {
            guard let frame = await iterator.next() else { return nil }
            return String(decoding: frame.readableBytesView, as: UTF8.self)
        }
    }

    actor FakeChatEngine: ChatEngine {
        private var text: [String] = []
        private var outcome: FakeOutcome = .complete
        private var completionTokens = 2
        private var reason: ChatFinishReason = .stop
        private var formattedTokenCount = 4
        private var formatCalls = 0
        private var streamCalls = 0
        private var stopCalls = 0
        private var messages: [ChatMessage] = []

        func setPlan(
            text: [String],
            outcome: FakeOutcome,
            completionTokens: Int = 2,
            reason: ChatFinishReason = .stop
        ) {
            self.text = text
            self.outcome = outcome
            self.completionTokens = completionTokens
            self.reason = reason
        }

        func setFormattedTokenCount(_ count: Int) {
            formattedTokenCount = count
        }

        func stats() -> EngineStats {
            EngineStats(
                formatCalls: formatCalls,
                streamCalls: streamCalls,
                stopCalls: stopCalls,
                messages: messages
            )
        }

        func format(
            handle: any LoadedModelHandle,
            messages: [ChatMessage]
        ) async throws -> FormattedChat {
            formatCalls += 1
            self.messages = messages
            return FormattedChat(
                tokens: Array(repeating: 1, count: formattedTokenCount)
            )
        }

        func stream(
            handle: any LoadedModelHandle,
            formatted: FormattedChat,
            options: ChatOptions
        ) async throws -> ChatGeneration {
            streamCalls += 1
            let text = self.text
            let outcome = self.outcome
            let reason = self.reason
            let completion = ChatEngineCompletion(
                promptTokens: formatted.tokenCount,
                completionTokens: completionTokens
            )
            let (events, continuation) = AsyncThrowingStream<ChatEngineEvent, Error>
                .makeStream()
            let task = Task {
                do {
                    for chunk in text {
                        try Task.checkCancellation()
                        continuation.yield(.text(chunk))
                    }
                    switch outcome {
                    case .complete:
                        try Task.checkCancellation()
                        continuation.yield(.completed(completion, reason))
                    case .fail:
                        throw FixtureError.engineFailed
                    case .waitForCancellation:
                        while !Task.isCancelled {
                            try await Task.sleep(for: .milliseconds(5))
                        }
                        throw CancellationError()
                    }
                } catch {
                    // A failed or cancelled fake stream sends no completion.
                }
                continuation.finish()
            }
            return ChatGeneration(events: events) {
                task.cancel()
                await task.value
                await self.markStopped()
            }
        }

        private func markStopped() {
            stopCalls += 1
        }
    }

    private func parse(_ json: String) throws -> ChatCompletionRequest {
        try ChatCompletionRequest.parse(Data(json.utf8))
    }

    private func withTimeout<T: Sendable>(
        _ seconds: Double,
        _ body: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await body() }
            group.addTask {
                try await Task.sleep(for: .milliseconds(Int(seconds * 1_000)))
                throw TestTimeout()
            }
            guard let result = try await group.next() else {
                throw FixtureError.timedOut
            }
            group.cancelAll()
            return result
        }
    }

    private func collectFrames(_ sse: SSEGeneration) async throws -> [String] {
        try await withTimeout(2) {
            var frames: [String] = []
            for await frame in sse.frames {
                frames.append(String(decoding: frame.readableBytesView, as: UTF8.self))
            }
            return frames
        }
    }

    private func fixture(
        id: String = "fixture-model",
        contextWindow: Int = 32,
        maxOutputTokens: Int = 8
    ) -> PinnedModel {
        let contents = ["config.json": Data("{\"model\":\"fixture\"}\n".utf8)]
        let files = contents.map { path, data in
            PinnedFile(path: path, size: data.count, sha256: sha256(data))
        }
        .sorted { $0.path < $1.path }
        return PinnedModel(
            id: id,
            label: "Fixture",
            repository: "fixture/model",
            revision: "rev",
            license: "test",
            contextWindow: contextWindow,
            maxOutputTokens: maxOutputTokens,
            files: files
        )
    }

    private func loadedRuntime(_ model: PinnedModel) async throws -> ModelRuntime {
        let store = ModelStore(root: root)
        try install(model, store: store)
        let runtime = ModelRuntime(store: store, models: [model], loader: FakeLoader())
        guard case .ready = await runtime.load(modelID: model.id) else {
            throw FixtureError.loadFailed
        }
        return runtime
    }

    private func install(_ model: PinnedModel, store: ModelStore) throws {
        let jobID = "job-\(model.id)"
        try store.prepareStaging(for: model, jobID: jobID)
        let staging = store.stagingDirectory(for: model, jobID: jobID)
        for file in model.files {
            try store.prepareDestination(in: staging, file: file)
            try Data("{\"model\":\"fixture\"}\n".utf8)
                .write(to: store.fileURL(in: staging, file: file))
        }
        try store.verify(directory: staging, model: model)
        _ = try store.publish(staging: staging, for: model)
    }

    private func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
