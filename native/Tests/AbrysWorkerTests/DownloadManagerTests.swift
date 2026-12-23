import CryptoKit
import Foundation
import XCTest

@testable import AbrysModels
@testable import AbrysWorker

final class DownloadManagerTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("abrys-download-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true
        )
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testDownloadVerifiesInstallsAndReusesCompletedJob() async throws {
        let contents = [
            "config.json": Data("{\"model\":\"fixture\"}\n".utf8),
            "tokenizer.json": Data("tokenizer\n".utf8),
        ]
        let model = makeModel(contents)
        let server = try FixtureServer(responses: responses(model, contents))
        defer { server.stop() }
        let store = ModelStore(root: root)
        let manager = DownloadManager(
            store: store,
            models: [model],
            origin: origin(server)
        )

        guard case .started(let started) = await manager.start(modelID: model.id) else {
            return XCTFail("the download did not start")
        }
        XCTAssertEqual(started.state, .queued)
        XCTAssertEqual(started.totalBytes, model.downloadBytes)
        XCTAssertEqual(started.downloadedBytes, 0)

        let done = try await waitForTerminal(manager, jobID: started.jobId)
        XCTAssertEqual(done.state, .complete)
        XCTAssertNil(done.error)
        XCTAssertEqual(done.downloadedBytes, model.downloadBytes)
        XCTAssertEqual(store.diskState(for: model), .installed)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: store.stagingDirectory(for: model, jobID: started.jobId).path
        ))

        let catalog = await manager.modelCatalog(runtime: .unloaded)
        XCTAssertEqual(catalog.models.count, 1)
        XCTAssertEqual(catalog.models[0].diskState, .installed)
        XCTAssertEqual(catalog.models[0].download, .none)

        guard case .installed(let installed) = await manager.start(modelID: model.id) else {
            return XCTFail("the installed model did not return a completed job")
        }
        XCTAssertEqual(installed.jobId, "installed-\(model.id)")
        XCTAssertEqual(installed.state, .complete)
        XCTAssertEqual(installed.downloadedBytes, model.downloadBytes)

        let history = await manager.status(jobID: started.jobId)
        XCTAssertEqual(history?.state, .complete)

        guard case .removed(let removed) = await manager.removeFiles(modelID: model.id) else {
            return XCTFail("the installed files were not removed")
        }
        XCTAssertTrue(removed)
        XCTAssertEqual(store.diskState(for: model), .missing)
        guard case .removed(let removedAgain) = await manager.removeFiles(modelID: model.id) else {
            return XCTFail("the second removal failed")
        }
        XCTAssertFalse(removedAgain)
    }

    func testRetryCompletesAfterDigestFailure() async throws {
        let body = Data("expected fixture bytes\n".utf8)
        let corruptBody = Data("corrupt fixture bytes!\n".utf8)
        XCTAssertEqual(body.count, corruptBody.count)
        let contents = ["model.bin": body]
        let model = makeModel(contents)
        let path = responsePath(model, "model.bin")
        var served = responses(model, contents)
        served[path] = .init(
            body: corruptBody,
            chunkDelayMilliseconds: nil
        )
        let server = try FixtureServer(responses: served)
        defer { server.stop() }
        let store = ModelStore(root: root)
        let manager = DownloadManager(
            store: store,
            models: [model],
            origin: origin(server)
        )

        guard case .started(let started) = await manager.start(modelID: model.id) else {
            return XCTFail("the download did not start")
        }
        let failed = try await waitForTerminal(manager, jobID: started.jobId)
        XCTAssertEqual(failed.state, .failed)
        XCTAssertEqual(failed.error?.code, "verification_failed")
        XCTAssertEqual(store.diskState(for: model), .missing)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: store.stagingDirectory(for: model, jobID: started.jobId).path
        ))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: store.installedDirectory(for: model).path
        ))

        server.setResponse(.init(body: body, chunkDelayMilliseconds: nil), for: path)
        try await checkSuccessfulRetry(manager, store: store, model: model, after: failed)
    }

    func testRetryCompletesAfterCancellingAnActiveDownload() async throws {
        let body = Data(repeating: 0x5a, count: 200 * 1024)
        let contents = ["model.bin": body]
        let model = makeModel(contents)
        let path = responsePath(model, "model.bin")
        var served = responses(model, contents)
        served[path] = .init(body: body, chunkDelayMilliseconds: 20)
        let server = try FixtureServer(responses: served)
        defer { server.stop() }
        let store = ModelStore(root: root)
        let manager = DownloadManager(
            store: store,
            models: [model],
            origin: origin(server)
        )

        guard case .started(let started) = await manager.start(modelID: model.id) else {
            return XCTFail("the download did not start")
        }
        guard case .active(let repeated) = await manager.start(modelID: model.id) else {
            return XCTFail("a repeated request did not return the active job")
        }
        XCTAssertEqual(repeated.jobId, started.jobId)

        let progressing = try await waitForProgress(manager, jobID: started.jobId)
        XCTAssertEqual(progressing.state, .downloading)
        XCTAssertGreaterThan(progressing.downloadedBytes, 0)
        XCTAssertLessThan(progressing.downloadedBytes, model.downloadBytes)

        guard case .requested = await manager.cancel(jobID: started.jobId) else {
            return XCTFail("cancellation was not requested")
        }
        let cancelled = try await waitForTerminal(manager, jobID: started.jobId)
        XCTAssertEqual(cancelled.state, .cancelled)
        XCTAssertNil(cancelled.error)
        XCTAssertEqual(store.diskState(for: model), .missing)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: store.stagingDirectory(for: model, jobID: started.jobId).path
        ))

        guard case .terminal(let terminal) = await manager.cancel(jobID: started.jobId) else {
            return XCTFail("cancelling a terminal job did not return it")
        }
        XCTAssertEqual(terminal.state, .cancelled)

        let catalog = await manager.modelCatalog(runtime: .unloaded)
        XCTAssertEqual(catalog.models[0].diskState, .missing)
        XCTAssertEqual(catalog.models[0].download, .none)

        server.setResponse(.init(body: body, chunkDelayMilliseconds: nil), for: path)
        try await checkSuccessfulRetry(manager, store: store, model: model, after: cancelled)
    }

    func testInvalidInstallRefusesDownloadWithoutStartingJob() async throws {
        let contents = ["config.json": Data("{\"a\":1}\n".utf8)]
        let model = makeModel(contents)
        let store = ModelStore(root: root)
        let final = store.installedDirectory(for: model)
        try FileManager.default.createDirectory(at: final, withIntermediateDirectories: true)
        try Data("junk".utf8).write(to: final.appendingPathComponent("config.json"))
        let manager = DownloadManager(
            store: store,
            models: [model],
            origin: URL(string: "https://huggingface.co")!
        )
        guard case .invalidInstall = await manager.start(modelID: model.id) else {
            return XCTFail("an invalid install was accepted")
        }
        let status = await manager.status(jobID: model.id)
        XCTAssertNil(status)
    }

    func testUnknownIDsAreTyped() async {
        let manager = DownloadManager(
            store: ModelStore(root: root),
            models: [],
            origin: URL(string: "https://huggingface.co")!
        )
        guard case .unknownModel = await manager.start(modelID: "nope") else {
            return XCTFail("an unknown model was accepted")
        }
        let missing = await manager.status(jobID: "nope")
        XCTAssertNil(missing)
        guard case .unknownJob = await manager.cancel(jobID: "nope") else {
            return XCTFail("an unknown job was accepted")
        }
        guard case .unknownModel = await manager.removeFiles(modelID: "nope") else {
            return XCTFail("an unknown model was accepted for removal")
        }
    }

    private func checkSuccessfulRetry(
        _ manager: DownloadManager,
        store: ModelStore,
        model: PinnedModel,
        after previous: DownloadJobStatus
    ) async throws {
        guard case .started(let retry) = await manager.start(modelID: model.id) else {
            return XCTFail("the retry did not start")
        }
        XCTAssertNotEqual(retry.jobId, previous.jobId)
        let done = try await waitForTerminal(manager, jobID: retry.jobId)
        XCTAssertEqual(done.state, .complete)
        XCTAssertNil(done.error)
        XCTAssertEqual(done.downloadedBytes, model.downloadBytes)
        try store.verify(directory: store.installedDirectory(for: model), model: model)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: store.stagingDirectory(for: model, jobID: retry.jobId).path
        ))

        let catalog = await manager.modelCatalog(runtime: .unloaded)
        let installed = try XCTUnwrap(catalog.models.first { $0.id == model.id })
        XCTAssertEqual(installed.diskState, .installed)
        XCTAssertEqual(installed.download, .none)
        let history = await manager.status(jobID: previous.jobId)
        XCTAssertEqual(history?.state, previous.state)
        XCTAssertEqual(history?.error?.code, previous.error?.code)
    }

    // MARK: - Fixtures

    private func makeModel(_ contents: [String: Data]) -> PinnedModel {
        PinnedModel(
            id: "fixture-model",
            label: "Fixture",
            repository: "fixture/model",
            revision: "rev",
            license: "test",
            contextWindow: 8,
            maxOutputTokens: 4,
            files: contents
                .map { path, data in
                    PinnedFile(path: path, size: data.count, sha256: sha256(data))
                }
                .sorted { $0.path < $1.path }
        )
    }

    private func responses(
        _ model: PinnedModel,
        _ contents: [String: Data]
    ) -> [String: FixtureServer.Response] {
        var responses: [String: FixtureServer.Response] = [:]
        for file in model.files {
            responses[responsePath(model, file.path)] = .init(
                body: contents[file.path]!,
                chunkDelayMilliseconds: nil
            )
        }
        return responses
    }

    private func responsePath(_ model: PinnedModel, _ path: String) -> String {
        "/\(model.repository)/resolve/\(model.revision)/\(path)"
    }

    private func origin(_ server: FixtureServer) -> URL {
        URL(string: "http://127.0.0.1:\(server.port)")!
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

    private func waitForProgress(
        _ manager: DownloadManager,
        jobID: String,
        timeout: TimeInterval = 5
    ) async throws -> DownloadJobStatus {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let job = await manager.status(jobID: jobID), job.downloadedBytes > 0 {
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
