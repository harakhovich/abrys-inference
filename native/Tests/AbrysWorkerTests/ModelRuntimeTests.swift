import CryptoKit
import Foundation
import XCTest

@testable import AbrysModels
@testable import AbrysWorker

final class ModelRuntimeTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("abrys-runtime-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true
        )
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testLoadMakesOneModelReadyAndUnloadKeepsTheFiles() async throws {
        let (model, contents) = fixture()
        let store = ModelStore(root: root)
        try install(model, contents: contents, store: store)
        let loader = FakeLoader()
        let runtime = ModelRuntime(store: store, models: [model], loader: loader)
        let initial = await runtime.snapshot()
        XCTAssertEqual(initial, .unloaded)

        guard case .ready(let loaded) = await runtime.load(modelID: model.id) else {
            return XCTFail("the installed model did not load")
        }
        XCTAssertEqual(loaded, ModelRuntimeResponse(id: model.id, runtimeState: .ready))
        let ready = await runtime.snapshot()
        XCTAssertEqual(ready.state, .ready)
        XCTAssertEqual(ready.modelID, model.id)
        XCTAssertNotNil(ready.loadedAt)

        let calls = await loader.calls()
        XCTAssertEqual(calls.map(\.modelID), [model.id])
        XCTAssertEqual(calls.first?.directory, store.installedDirectory(for: model))

        let manager = DownloadManager(
            store: store,
            models: [model],
            origin: URL(string: "http://127.0.0.1:1")!
        )
        let catalog = await manager.modelCatalog(runtime: ready)
        XCTAssertEqual(catalog.models.first?.runtimeState, .ready)
        XCTAssertEqual(catalog.models.first?.diskState, .installed)

        let health = HealthResponse.make(ready)
        XCTAssertEqual(health.inference, .init(state: "ready", reason: nil))
        let list = OpenAIModelList.make(ready)
        XCTAssertEqual(list.object, "list")
        XCTAssertEqual(list.data.map(\.id), [model.id])
        XCTAssertEqual(list.data.first?.object, "model")
        XCTAssertEqual(list.data.first?.ownedBy, "abrys")

        // A repeat load is idempotent and does not load a second container.
        guard case .ready(let repeated) = await runtime.load(modelID: model.id) else {
            return XCTFail("a repeated load was not idempotent")
        }
        XCTAssertEqual(repeated.runtimeState, .ready)
        let callsAfterRepeat = await loader.calls().count
        XCTAssertEqual(callsAfterRepeat, 1)

        guard case .unloaded(let unloaded) = await runtime.unload(modelID: model.id) else {
            return XCTFail("the model did not unload")
        }
        XCTAssertEqual(unloaded, ModelRuntimeResponse(id: model.id, runtimeState: .unloaded))
        let idle = await runtime.snapshot()
        XCTAssertEqual(idle, .unloaded)
        XCTAssertEqual(store.diskState(for: model), .installed)
        XCTAssertEqual(OpenAIModelList.make(idle).data.count, 0)
        XCTAssertEqual(
            HealthResponse.make(idle).inference,
            .init(state: "unavailable", reason: "model_not_loaded")
        )

        // Unload is idempotent.
        guard case .unloaded = await runtime.unload(modelID: model.id) else {
            return XCTFail("a repeated unload was not idempotent")
        }
        let lease = try XCTUnwrap(store.acquireLease(for: model, mode: .exclusive))
        lease.release()
    }

    func testLoadRequiresThePinnedInstalledSnapshot() async throws {
        let (model, contents) = fixture()
        let store = ModelStore(root: root)
        let loader = FakeLoader()
        let runtime = ModelRuntime(store: store, models: [model], loader: loader)

        guard case .notInstalled = await runtime.load(modelID: model.id) else {
            return XCTFail("a missing model was accepted")
        }
        let missingCalls = await loader.calls().count
        XCTAssertEqual(missingCalls, 0)
        let missingSnapshot = await runtime.snapshot()
        XCTAssertEqual(missingSnapshot, .unloaded)

        let final = store.installedDirectory(for: model)
        try FileManager.default.createDirectory(at: final, withIntermediateDirectories: true)
        try Data("junk".utf8).write(to: final.appendingPathComponent(model.files[0].path))
        XCTAssertEqual(store.diskState(for: model), .invalid)
        guard case .notInstalled = await runtime.load(modelID: model.id) else {
            return XCTFail("an invalid install was accepted")
        }
        let invalidCalls = await loader.calls().count
        XCTAssertEqual(invalidCalls, 0)
        XCTAssertEqual(contents.count, model.files.count)
    }

    func testUnknownModelIsTypedForLoadAndUnload() async {
        let (model, _) = fixture()
        let runtime = ModelRuntime(
            store: ModelStore(root: root),
            models: [model],
            loader: FakeLoader()
        )
        guard case .unknownModel = await runtime.load(modelID: "nope") else {
            return XCTFail("an unknown model was accepted for load")
        }
        guard case .unknownModel = await runtime.unload(modelID: "nope") else {
            return XCTFail("an unknown model was accepted for unload")
        }
        guard case .unknownModel = await runtime.beginRemoval(modelID: "nope") else {
            return XCTFail("an unknown model was accepted for removal")
        }
    }

    func testFailedLoadRestoresUnloadedAndReleasesTheLease() async throws {
        let (model, contents) = fixture()
        let store = ModelStore(root: root)
        try install(model, contents: contents, store: store)
        let loader = FakeLoader()
        await loader.setFailure(FixtureError.loadFailed)
        let runtime = ModelRuntime(store: store, models: [model], loader: loader)

        guard case .failed = await runtime.load(modelID: model.id) else {
            return XCTFail("the failed load reported success")
        }
        let afterFailure = await runtime.snapshot()
        XCTAssertEqual(afterFailure, .unloaded)
        XCTAssertEqual(store.diskState(for: model), .installed)
        let lease = try XCTUnwrap(store.acquireLease(for: model, mode: .exclusive))
        lease.release()
    }

    func testCancelledLoadRestoresUnloaded() async throws {
        let (model, contents) = fixture()
        let store = ModelStore(root: root)
        try install(model, contents: contents, store: store)
        let runtime = ModelRuntime(store: store, models: [model], loader: SlowLoader())

        let task = Task { await runtime.load(modelID: model.id) }
        try await waitUntil("the load did not start") {
            await runtime.snapshot().state == .loading
        }
        task.cancel()
        guard case .cancelled = await task.value else {
            return XCTFail("a cancelled load reported another outcome")
        }
        let afterCancel = await runtime.snapshot()
        XCTAssertEqual(afterCancel, .unloaded)
        let lease = try XCTUnwrap(store.acquireLease(for: model, mode: .exclusive))
        lease.release()
    }

    func testCancelledLoadDiscardsTheContainerAfterTheLoaderReturns() async throws {
        let (model, contents) = fixture()
        let store = ModelStore(root: root)
        try install(model, contents: contents, store: store)
        let gate = Gate()
        let loader = FakeLoader()
        await loader.setGate(gate)
        let runtime = ModelRuntime(store: store, models: [model], loader: loader)

        let task = Task { await runtime.load(modelID: model.id) }
        try await waitUntil("the load did not start") {
            await runtime.snapshot().state == .loading
        }
        task.cancel()
        await gate.open()
        guard case .cancelled = await task.value else {
            return XCTFail("a cancelled load published the model")
        }
        let afterDiscard = await runtime.snapshot()
        XCTAssertEqual(afterDiscard, .unloaded)
        let lease = try XCTUnwrap(store.acquireLease(for: model, mode: .exclusive))
        lease.release()
    }

    func testLoadReservesLoadingBeforeItAwaits() async throws {
        let (model, contents) = fixture()
        let store = ModelStore(root: root)
        try install(model, contents: contents, store: store)
        let gate = Gate()
        let loader = FakeLoader()
        await loader.setGate(gate)
        let runtime = ModelRuntime(store: store, models: [model], loader: loader)
        let manager = DownloadManager(
            store: store,
            models: [model],
            origin: URL(string: "http://127.0.0.1:1")!
        )

        let task = Task { await runtime.load(modelID: model.id) }
        try await waitUntil("the load did not start") {
            await runtime.snapshot().state == .loading
        }
        let loading = await runtime.snapshot()
        XCTAssertEqual(loading.modelID, model.id)
        let catalog = await manager.modelCatalog(runtime: loading)
        XCTAssertEqual(catalog.models.first?.runtimeState, .loading)
        XCTAssertEqual(
            HealthResponse.make(loading).inference,
            .init(state: "unavailable", reason: "model_loading")
        )
        XCTAssertEqual(OpenAIModelList.make(loading).data.count, 0)

        guard case .busy = await runtime.load(modelID: model.id) else {
            return XCTFail("a concurrent load was accepted")
        }
        guard case .busy = await runtime.unload(modelID: model.id) else {
            return XCTFail("an unload during load was accepted")
        }
        guard case .busy = await runtime.beginRemoval(modelID: model.id) else {
            return XCTFail("a removal during load was accepted")
        }

        await gate.open()
        guard case .ready = await task.value else {
            return XCTFail("the load did not finish")
        }
        let finished = await runtime.snapshot()
        XCTAssertEqual(finished.state, .ready)
    }

    func testDifferentModelRequiresUnloadFirst() async throws {
        let (first, firstContents) = fixture(id: "model-a")
        let (second, secondContents) = fixture(id: "model-b")
        let store = ModelStore(root: root)
        try install(first, contents: firstContents, store: store)
        try install(second, contents: secondContents, store: store)
        let loader = FakeLoader()
        let runtime = ModelRuntime(store: store, models: [first, second], loader: loader)

        guard case .ready = await runtime.load(modelID: first.id) else {
            return XCTFail("the first model did not load")
        }
        guard case .busy = await runtime.load(modelID: second.id) else {
            return XCTFail("a second model replaced the loaded model")
        }
        guard case .busy = await runtime.unload(modelID: second.id) else {
            return XCTFail("an unload for another model was accepted")
        }
        guard case .unloaded = await runtime.unload(modelID: first.id) else {
            return XCTFail("the loaded model did not unload")
        }
        guard case .ready = await runtime.load(modelID: second.id) else {
            return XCTFail("the next model did not load after unload")
        }
        let modelIDs = await loader.calls().map(\.modelID)
        XCTAssertEqual(modelIDs, [first.id, second.id])
    }

    func testRemovalIsBusyWhileTheModelIsReady() async throws {
        let (model, contents) = fixture()
        let store = ModelStore(root: root)
        try install(model, contents: contents, store: store)
        let runtime = ModelRuntime(store: store, models: [model], loader: FakeLoader())

        guard case .ready = await runtime.load(modelID: model.id) else {
            return XCTFail("the model did not load")
        }
        guard case .busy = await runtime.beginRemoval(modelID: model.id) else {
            return XCTFail("removal of the loaded model was accepted")
        }

        guard case .unloaded = await runtime.unload(modelID: model.id) else {
            return XCTFail("the model did not unload")
        }
        guard case .allowed(let lease) = await runtime.beginRemoval(modelID: model.id) else {
            return XCTFail("removal of the unloaded model was rejected")
        }
        lease.release()
    }

    func testRemovalOfAnotherModelIsAllowedWhileOneIsLoaded() async throws {
        let (first, firstContents) = fixture(id: "model-a")
        let (second, secondContents) = fixture(id: "model-b")
        let store = ModelStore(root: root)
        try install(first, contents: firstContents, store: store)
        try install(second, contents: secondContents, store: store)
        let runtime = ModelRuntime(
            store: store,
            models: [first, second],
            loader: FakeLoader()
        )

        guard case .ready = await runtime.load(modelID: first.id) else {
            return XCTFail("the first model did not load")
        }
        guard case .allowed(let lease) = await runtime.beginRemoval(modelID: second.id) else {
            return XCTFail("removal of an unloaded model was rejected")
        }
        lease.release()
        XCTAssertEqual(store.diskState(for: second), .installed)
    }

    func testRemovalIsBusyWhileAnotherHolderHasTheSharedLease() async throws {
        let (model, contents) = fixture()
        let store = ModelStore(root: root)
        try install(model, contents: contents, store: store)
        let runtime = ModelRuntime(store: store, models: [model], loader: FakeLoader())

        // A second open file description behaves like another worker process.
        let shared = try XCTUnwrap(store.acquireLease(for: model, mode: .shared))
        guard case .busy = await runtime.beginRemoval(modelID: model.id) else {
            return XCTFail("removal ignored a shared lease")
        }
        shared.release()
        guard case .allowed(let exclusive) = await runtime.beginRemoval(modelID: model.id) else {
            return XCTFail("removal was still blocked after the lease closed")
        }
        exclusive.release()
    }

    func testHealthAndModelListEncodeFixedJSONShapes() throws {
        let ready = RuntimeSnapshot(
            state: .ready,
            modelID: "qwen3-4b-4bit",
            loadedAt: 1_700_000_000
        )
        XCTAssertEqual(
            String(decoding: try encodeJSON(HealthResponse.make(ready)), as: UTF8.self),
            #"{"hardware":{"state":"unknown"},"inference":{"state":"ready"},"#
                + #""protocolVersion":1,"status":"ok","workerVersion":"0.1.1"}"#
        )
        XCTAssertEqual(
            String(decoding: try encodeJSON(OpenAIModelList.make(ready)), as: UTF8.self),
            #"{"data":[{"created":1700000000,"id":"qwen3-4b-4bit","#
                + #""object":"model","owned_by":"abrys"}],"object":"list"}"#
        )
        XCTAssertEqual(
            String(decoding: try encodeJSON(HealthResponse.make(.unloaded)), as: UTF8.self),
            #"{"hardware":{"state":"unknown"},"inference":{"reason":"model_not_loaded","#
                + #""state":"unavailable"},"protocolVersion":1,"status":"ok","#
                + #""workerVersion":"0.1.1"}"#
        )
        XCTAssertEqual(
            String(decoding: try encodeJSON(OpenAIModelList.make(.unloaded)), as: UTF8.self),
            #"{"data":[],"object":"list"}"#
        )
    }

    // MARK: - Fixtures

    enum FixtureError: Error {
        case loadFailed
    }

    struct FakeHandle: LoadedModelHandle {
        let modelID: String
    }

    actor FakeLoader: ModelLoader {
        struct Call: Sendable {
            let modelID: String
            let directory: URL
        }

        private var recorded: [Call] = []
        private var failure: Error?
        private var gate: Gate?

        func setFailure(_ error: Error) {
            failure = error
        }

        func setGate(_ gate: Gate) {
            self.gate = gate
        }

        func calls() -> [Call] {
            recorded
        }

        func load(modelID: String, directory: URL) async throws -> any LoadedModelHandle {
            recorded.append(Call(modelID: modelID, directory: directory))
            if let gate {
                await gate.wait()
            }
            if let failure {
                throw failure
            }
            return FakeHandle(modelID: modelID)
        }
    }

    /// Blocks a fake load until the test opens it.
    actor Gate {
        private var isOpen = false
        private var waiting: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            guard !isOpen else { return }
            await withCheckedContinuation { continuation in
                waiting.append(continuation)
            }
        }

        func open() {
            isOpen = true
            for continuation in waiting {
                continuation.resume()
            }
            waiting.removeAll()
        }
    }

    struct SlowLoader: ModelLoader {
        func load(modelID: String, directory: URL) async throws -> any LoadedModelHandle {
            while !Task.isCancelled {
                try await Task.sleep(for: .milliseconds(10))
            }
            throw CancellationError()
        }
    }

    private func waitUntil(
        _ message: String,
        timeout: TimeInterval = 2,
        _ condition: () async -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail(message)
    }

    private func fixture(id: String = "fixture-model") -> (PinnedModel, [String: Data]) {
        let contents = [
            "config.json": Data("{\"model\":\"fixture\"}\n".utf8),
            "nested/tokenizer.json": Data("tokenizer\n".utf8),
        ]
        let files = contents.map { path, data in
            PinnedFile(path: path, size: data.count, sha256: sha256(data))
        }
        .sorted { $0.path < $1.path }
        let model = PinnedModel(
            id: id,
            label: "Fixture",
            repository: "fixture/model",
            revision: "rev",
            license: "test",
            contextWindow: 8,
            maxOutputTokens: 4,
            files: files
        )
        return (model, contents)
    }

    private func install(
        _ model: PinnedModel,
        contents: [String: Data],
        store: ModelStore
    ) throws {
        try store.prepareStaging(for: model, jobID: "job-\(model.id)")
        let staging = store.stagingDirectory(for: model, jobID: "job-\(model.id)")
        for file in model.files {
            try store.prepareDestination(in: staging, file: file)
            try contents[file.path]!.write(to: store.fileURL(in: staging, file: file))
        }
        try store.verify(directory: staging, model: model)
        _ = try store.publish(staging: staging, for: model)
    }

    private func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
