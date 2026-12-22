import CryptoKit
import Foundation
import XCTest

@testable import AbrysModels
@testable import AbrysWorker

final class HubModelTests: XCTestCase {
    private let revision = "73e3e38d981303bc594367cd910ea6eb48349da8"
    private let repository = "mlx-community/Qwen3-0.6B-4bit"

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("abrys-hub-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true
        )
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testSearchIsBoundedToSupportedQwen3Snapshots() async throws {
        let fixture = try makeFixture()
        defer { fixture.server.stop() }
        let hub = HubModelService(origin: fixture.origin)

        let result = try await hub.search(
            query: "Qwen3",
            quantization: "4bit",
            maxDownloadBytes: nil
        )
        XCTAssertEqual(result.models.count, 1)
        let model = try XCTUnwrap(result.models.first)
        XCTAssertEqual(model.repository, repository)
        XCTAssertEqual(model.revision, revision)
        XCTAssertEqual(model.label, "Qwen3-0.6B-4bit")
        XCTAssertEqual(model.downloadBytes, fixture.totalBytes)

        let tooSmall = try await hub.search(
            query: "Qwen3",
            quantization: nil,
            maxDownloadBytes: fixture.totalBytes - 1
        )
        XCTAssertEqual(tooSmall.models.count, 0)

        let eightBit = try await hub.search(
            query: "Qwen3",
            quantization: "8bit",
            maxDownloadBytes: nil
        )
        XCTAssertEqual(
            eightBit.models.map(\.repository),
            ["mlx-community/Qwen3-0.6B-8bit"]
        )

        // The GGUF and non-mlx repositories in the fixture response are skipped.
        let all = try await hub.search(
            query: "Qwen3",
            quantization: nil,
            maxDownloadBytes: nil
        )
        XCTAssertEqual(
            all.models.map(\.repository),
            [repository, "mlx-community/Qwen3-0.6B-8bit"]
        )
    }

    func testInstallPlanUsesStableIDSafePathsAndLFSDigests() async throws {
        let fixture = try makeFixture()
        defer { fixture.server.stop() }
        let hub = HubModelService(origin: fixture.origin)

        let plan = try await hub.installPlan(
            repository: repository,
            revision: revision
        )
        XCTAssertEqual(plan.id, "mlx-community-qwen3-0-6b-4bit-73e3e38d9813")
        XCTAssertTrue(plan.usesSnapshot)
        XCTAssertEqual(plan.revision, revision)
        XCTAssertEqual(plan.downloadBytes, fixture.totalBytes)
        XCTAssertEqual(plan.files.map(\.path), fixture.paths.sorted())
        XCTAssertEqual(
            plan.files.first(where: { $0.path == "model.safetensors" })?.sha256,
            fixture.weightsSHA
        )
        XCTAssertNil(
            plan.files.first(where: { $0.path == "config.json" })?.sha256
        )

        do {
            _ = try await hub.installPlan(
                repository: "mlx-community/Qwen3-VL-4B",
                revision: revision
            )
            XCTFail("a multimodal Qwen3 repo was accepted")
        } catch let error as HubModelError {
            guard case .unsupportedModel = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }

        do {
            _ = try await hub.installPlan(
                repository: "someone/Qwen3-4B",
                revision: revision
            )
            XCTFail("a non-mlx-community repo was accepted")
        } catch let error as HubModelError {
            XCTAssertEqual(error, .invalidRepository)
        }
    }

    func testInstallPlanRejectsUnsupportedFormats() async throws {
        let fixture = try makeFixture(secondTree: unsupportedTree)
        defer { fixture.server.stop() }
        let hub = HubModelService(origin: fixture.origin)

        do {
            _ = try await hub.installPlan(
                repository: "mlx-community/Qwen3-0.6B-GGUF",
                revision: revision
            )
            XCTFail("a GGUF repository was accepted")
        } catch let error as HubModelError {
            guard case .unsupportedModel = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }
    }

    func testSnapshotInstallPublishesMetadataAndReloadsOffline() async throws {
        let fixture = try makeFixture()
        defer { fixture.server.stop() }
        let hub = HubModelService(origin: fixture.origin)
        let plan = try await hub.installPlan(
            repository: repository,
            revision: revision
        )

        let store = ModelStore(root: root)
        let manager = DownloadManager(
            store: store,
            models: [],
            origin: fixture.origin
        )
        guard case .started(let started) = await manager.start(model: plan) else {
            return XCTFail("the install did not start")
        }
        XCTAssertEqual(started.modelId, plan.id)
        let done = try await waitForTerminal(manager, jobID: started.jobId)
        XCTAssertEqual(done.state, .complete, "\(done.error?.message ?? "")")
        XCTAssertNil(done.error)
        XCTAssertEqual(store.diskState(for: plan), .installed)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: store.metadataURL(for: plan.id).path
        ))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: store.stagingDirectory(for: plan, jobID: started.jobId).path
        ))

        // A restart reads metadata only. This manager and runtime point at a
        // dead origin, so any accidental Hub request would fail the test.
        let restored = store.loadInstalledModels()
        XCTAssertEqual(restored.map(\.id), [plan.id])
        let offlineOrigin = URL(string: "http://127.0.0.1:1")!
        let restarted = DownloadManager(
            store: store,
            models: restored,
            origin: offlineOrigin
        )
        let runtime = ModelRuntime(
            store: store,
            models: restored,
            loader: TestLoader()
        )
        let catalog = await restarted.modelCatalog(runtime: .unloaded)
        let installed = catalog.models.filter { $0.diskState == .installed }
        XCTAssertEqual(installed.map(\.id), [plan.id])
        guard case .ready = await runtime.load(modelID: plan.id) else {
            return XCTFail("the restored model did not load")
        }

        guard case .removed(let removed) = await manager.removeFiles(modelID: plan.id) else {
            return XCTFail("the installed model was not removed")
        }
        XCTAssertTrue(removed)
        XCTAssertEqual(store.diskState(for: plan), .missing)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: store.metadataURL(for: plan.id).path
        ))
        XCTAssertTrue(store.loadInstalledModels().isEmpty)
    }

    func testChatAdmissionSeesModelsRegisteredAfterStartup() async throws {
        let fixture = try makeFixture()
        defer { fixture.server.stop() }
        let hub = HubModelService(origin: fixture.origin)
        let plan = try await hub.installPlan(
            repository: repository,
            revision: revision
        )
        let runtime = ModelRuntime(
            store: ModelStore(root: root),
            models: [],
            loader: TestLoader()
        )
        await runtime.register(model: plan)
        let chat = ChatService(
            runtime: runtime,
            models: [],
            engine: NoopChatEngine()
        )
        let request = try ChatCompletionRequest.parse(
            Data(
                #"{"model":"\#(plan.id)","messages":[{"role":"user","content":"hi"}]}"#.utf8
            )
        )

        guard case .rejected(let status, let error) = await chat.start(request) else {
            return XCTFail("an unloaded registered model was admitted")
        }
        XCTAssertEqual(status, .conflict)
        XCTAssertEqual(error.error.code, "model_not_loaded")
    }

    // MARK: - Fixtures

    struct Fixture {
        let server: FixtureServer
        let origin: URL
        let totalBytes: Int
        let paths: [String]
        let weightsSHA: String
    }

    private func makeFixture(secondTree: [[String: Any]]? = nil) throws -> Fixture {
        let contents: [(String, Data)] = [
            ("config.json", Data("{\"model_type\":\"qwen3\"}\n".utf8)),
            ("tokenizer.json", Data("{\"version\":\"fixture\"}\n".utf8)),
            ("tokenizer_config.json", Data("{\"model\":\"fixture\"}\n".utf8)),
            (
                "model.safetensors.index.json",
                Data("{\"weight_map\":{\"w\":\"model.safetensors\"}}\n".utf8)
            ),
            (
                "model.safetensors",
                Data(repeating: 0x4d, count: 1024)
            ),
        ]
        let weights = contents.first { $0.0 == "model.safetensors" }!.1
        let weightsSHA = sha256(weights)

        var tree: [[String: Any]] = contents.map { path, data in
            var entry: [String: Any] = [
                "type": "file",
                "path": path,
                "size": data.count,
            ]
            if path == "model.safetensors" {
                entry["lfs"] = [
                    "oid": weightsSHA,
                    "size": data.count,
                    "pointerSize": 134,
                ]
            }
            return entry
        }
        tree.append([
            "type": "file",
            "path": "README.md",
            "size": 10,
        ])

        var responses: [String: FixtureServer.Response] = [:]
        let models: [[String: Any]] = [
            [
                "id": repository,
                "sha": revision,
                "pipeline_tag": "text-generation",
            ],
            [
                "id": "mlx-community/Qwen3-0.6B-GGUF",
                "sha": revision,
                "pipeline_tag": "text-generation",
            ],
            [
                "id": "mlx-community/Qwen3-0.6B-8bit",
                "sha": revision,
                "pipeline_tag": "text-generation",
            ],
            [
                "id": "mlx-community/Qwen3-Embedding-0.6B-4bit",
                "sha": revision,
                "pipeline_tag": "text-generation",
            ],
            [
                "id": "someone/Qwen3-0.6B-4bit",
                "sha": revision,
                "pipeline_tag": "text-generation",
            ],
        ]
        responses["/api/models"] = .init(
            body: try JSONSerialization.data(withJSONObject: models),
            chunkDelayMilliseconds: nil
        )
        responses[treePath(repository)] = .init(
            body: try JSONSerialization.data(withJSONObject: tree),
            chunkDelayMilliseconds: nil
        )
        responses[treePath("mlx-community/Qwen3-0.6B-GGUF")] = .init(
            body: try JSONSerialization.data(
                withJSONObject: secondTree ?? [["type": "file", "path": "model.gguf", "size": 4]]
            ),
            chunkDelayMilliseconds: nil
        )
        responses[treePath("mlx-community/Qwen3-0.6B-8bit")] = .init(
            body: try JSONSerialization.data(withJSONObject: tree),
            chunkDelayMilliseconds: nil
        )

        for (path, data) in contents {
            responses[resolvePath(repository, path)] = .init(
                body: data,
                chunkDelayMilliseconds: nil
            )
        }
        responses[resolvePath("mlx-community/Qwen3-0.6B-8bit", "config.json")] = .init(
            body: contents.first { $0.0 == "config.json" }!.1,
            chunkDelayMilliseconds: nil
        )

        let server = try FixtureServer(responses: responses)
        let totalBytes = contents.reduce(0) { $0 + $1.1.count }
        return Fixture(
            server: server,
            origin: URL(string: "http://127.0.0.1:\(server.port)")!,
            totalBytes: totalBytes,
            paths: contents.map(\.0),
            weightsSHA: weightsSHA
        )
    }

    private var unsupportedTree: [[String: Any]] {
        [["type": "file", "path": "model.gguf", "size": 4]]
    }

    private func treePath(_ repository: String) -> String {
        "/api/models/\(repository)/tree/\(revision)"
    }

    private func resolvePath(_ repository: String, _ path: String) -> String {
        "/\(repository)/resolve/\(revision)/\(path)"
    }

    private func waitForTerminal(
        _ manager: DownloadManager,
        jobID: String,
        timeout: TimeInterval = 10
    ) async throws -> DownloadJobStatus {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let job = await manager.status(jobID: jobID), job.isTerminal {
                return job
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        let last = await manager.status(jobID: jobID)
        throw PollError.timeout(last)
    }

    private enum PollError: Error {
        case timeout(DownloadJobStatus?)
    }

    private func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

private struct TestHandle: LoadedModelHandle {
    let modelID: String
}

private struct TestLoader: ModelLoader {
    func load(modelID: String, directory: URL) async throws -> any LoadedModelHandle {
        TestHandle(modelID: modelID)
    }
}

private struct NoopChatEngine: ChatEngine {
    func format(
        handle: any LoadedModelHandle,
        messages: [ChatMessage]
    ) async throws -> FormattedChat {
        throw CancellationError()
    }

    func stream(
        handle: any LoadedModelHandle,
        formatted: FormattedChat,
        options: ChatOptions
    ) async throws -> ChatGeneration {
        throw CancellationError()
    }
}
