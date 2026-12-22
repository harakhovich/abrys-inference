import CryptoKit
import Foundation
import XCTest

@testable import AbrysModels

/// Removal is lease-aware and idempotent. Identity comes from the repository
/// and the exact revision, never from the display label.
final class ModelRemovalTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("abrys-removal-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true
        )
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testRemoveDeletesInstalledFilesAndIsIdempotent() async throws {
        let model = fixtureModel()
        let store = ModelStore(root: root)
        try store.saveMetadata(for: model)
        try writeInstalledFiles(model)
        let service = try makeService()

        let removed = try await service.remove(modelID: model.id)
        XCTAssertEqual(removed, RemoveFilesResponse(removed: true))
        XCTAssertEqual(store.diskState(for: model), .missing)
        XCTAssertNil(store.loadInstalledModel(id: model.id))

        let again = try await service.remove(modelID: model.id)
        XCTAssertEqual(again, RemoveFilesResponse(removed: false))
    }

    func testRemoveOfUnknownModelIsACompletedNoOp() async throws {
        let service = try makeService()
        let removed = try await service.remove(modelID: "no-such-model")
        XCTAssertEqual(removed, RemoveFilesResponse(removed: false))
    }

    func testRemoveIsBusyWhileAnotherProcessHoldsTheLease() async throws {
        let model = fixtureModel()
        let store = ModelStore(root: root)
        try store.saveMetadata(for: model)
        try writeInstalledFiles(model)
        let service = try makeService()
        guard let lease = store.acquireLease(for: model, mode: .exclusive) else {
            return XCTFail("the fixture lease was not acquired")
        }
        defer { lease.release() }
        do {
            _ = try await service.remove(modelID: model.id)
            XCTFail("a leased model was removed")
        } catch let error as ModelsServiceError {
            XCTAssertEqual(error.code, "busy")
        }
        XCTAssertEqual(store.diskState(for: model), .installed)
    }

    func testCatalogCarriesStableRepositoryAndRevisionIdentity() async throws {
        let model = fixtureModel()
        let store = ModelStore(root: root)
        try store.saveMetadata(for: model)
        try writeInstalledFiles(model)
        let service = try makeService()
        let catalog = await service.catalog()
        let restored = try XCTUnwrap(catalog.models.first { $0.id == model.id })
        XCTAssertEqual(restored.repository, model.repository)
        XCTAssertEqual(restored.revision, model.revision)
        XCTAssertEqual(restored.diskState, .installed)
        let pinned = try XCTUnwrap(catalog.models.first { $0.id == "qwen3-4b-4bit" })
        XCTAssertEqual(pinned.repository, PinnedModel.qwen3_4b_4bit.repository)
        XCTAssertEqual(pinned.revision, PinnedModel.qwen3_4b_4bit.revision)
    }

    // MARK: - Fixtures

    private func makeService() throws -> ModelsService {
        try ModelsService(storeRoot: root, origin: URL(string: "http://127.0.0.1:1")!)
    }

    private func fixtureModel() -> PinnedModel {
        let data = Data("{\"fixture\":true}\n".utf8)
        return PinnedModel(
            id: "fixture-model",
            label: "Fixture",
            repository: "fixture/model",
            revision: "fixture-revision",
            license: "test",
            contextWindow: 8,
            maxOutputTokens: 4,
            files: [
                PinnedFile(
                    path: "config.json",
                    size: data.count,
                    sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                ),
            ]
        )
    }

    private func writeInstalledFiles(_ model: PinnedModel) throws {
        let directory = ModelStore(root: root).installedDirectory(for: model)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for file in model.files {
            // The inventory checks sizes; digests are verified during install.
            try Data(repeating: 0x61, count: file.size)
                .write(to: directory.appendingPathComponent(file.path))
        }
    }
}