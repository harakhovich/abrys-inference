import CryptoKit
import Foundation
import XCTest

@testable import AbrysModels
@testable import AbrysWorker

final class ModelStoreTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("abrys-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true
        )
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testPinnedManifestIsValidAndSumsPinnedBytes() throws {
        for model in PinnedModel.pinned {
            try validateManifest(model)
            XCTAssertEqual(model.files.count, 9)
        }
        XCTAssertEqual(PinnedModel.qwen3_4b_4bit.downloadBytes, 2_278_969_756)
        XCTAssertEqual(PinnedModel.qwen3_0_6b_4bit.downloadBytes, 351_383_618)
        XCTAssertEqual(PinnedModel.pinned.map(\.id), ["qwen3-4b-4bit", "qwen3-0-6b-4bit"])
    }

    func testManifestRejectsUnsafePathsDuplicatesAndBadFiles() {
        let valid = PinnedFile(
            path: "config.json",
            size: 2,
            sha256: String(repeating: "a", count: 64)
        )
        let base = PinnedModel(
            id: "fixture",
            label: "Fixture",
            repository: "fixture/model",
            revision: "rev",
            license: "test",
            contextWindow: 8,
            maxOutputTokens: 4,
            files: [valid]
        )

        XCTAssertNoThrow(try validateManifest(base))
        XCTAssertTrue(isSafeRelativePath("nested/tokenizer.json"))
        for path in ["", "/abs", "../escape", "a/../b", "a//b", "a/./b", "a\0b"] {
            XCTAssertFalse(isSafeRelativePath(path), path)
        }

        let unsafe = PinnedModel(
            id: base.id, label: base.label, repository: base.repository,
            revision: base.revision, license: base.license,
            contextWindow: base.contextWindow, maxOutputTokens: base.maxOutputTokens,
            files: [PinnedFile(path: "../escape", size: 1, sha256: valid.sha256)]
        )
        XCTAssertThrowsError(try validateManifest(unsafe)) {
            XCTAssertEqual($0 as? ManifestError, .unsafePath("../escape"))
        }

        let duplicate = PinnedModel(
            id: base.id, label: base.label, repository: base.repository,
            revision: base.revision, license: base.license,
            contextWindow: base.contextWindow, maxOutputTokens: base.maxOutputTokens,
            files: [valid, valid]
        )
        XCTAssertThrowsError(try validateManifest(duplicate)) {
            XCTAssertEqual($0 as? ManifestError, .duplicatePath("config.json"))
        }

        let badDigest = PinnedModel(
            id: base.id, label: base.label, repository: base.repository,
            revision: base.revision, license: base.license,
            contextWindow: base.contextWindow, maxOutputTokens: base.maxOutputTokens,
            files: [PinnedFile(path: "config.json", size: 1, sha256: "ABC")]
        )
        XCTAssertThrowsError(try validateManifest(badDigest)) {
            XCTAssertEqual($0 as? ManifestError, .invalidDigest("config.json"))
        }

        let badSize = PinnedModel(
            id: base.id, label: base.label, repository: base.repository,
            revision: base.revision, license: base.license,
            contextWindow: base.contextWindow, maxOutputTokens: base.maxOutputTokens,
            files: [PinnedFile(path: "config.json", size: 0, sha256: valid.sha256)]
        )
        XCTAssertThrowsError(try validateManifest(badSize)) {
            XCTAssertEqual($0 as? ManifestError, .invalidSize("config.json"))
        }
    }

    func testPublishMovesVerifiedStagingIntoPlaceAtomically() throws {
        let (model, contents) = smallModel()
        let store = ModelStore(root: root)
        let staging = try writeStaging(model, contents: contents, jobID: "job-1")

        try store.verify(directory: staging, model: model)
        XCTAssertEqual(try store.publish(staging: staging, for: model), .installed)
        XCTAssertEqual(store.diskState(for: model), .installed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: store.installedDirectory(for: model).path
        ))

        let second = try writeStaging(model, contents: contents, jobID: "job-2")
        XCTAssertEqual(try store.publish(staging: second, for: model), .alreadyInstalled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.path))
    }

    func testVerifyRejectsDigestAndSizeMismatch() throws {
        let (model, contents) = smallModel()
        let store = ModelStore(root: root)
        let staging = try writeStaging(model, contents: contents, jobID: "job-1")

        try Data("{\"model\":\"fixturf\"}\n".utf8).write(
            to: store.fileURL(in: staging, file: model.files[0])
        )
        XCTAssertThrowsError(try store.verify(directory: staging, model: model)) {
            XCTAssertEqual($0 as? StoreError, .digestMismatch("config.json"))
        }
        XCTAssertEqual(store.diskState(for: model), .missing)

        try Data("short".utf8).write(
            to: store.fileURL(in: staging, file: model.files[0])
        )
        XCTAssertThrowsError(try store.verify(directory: staging, model: model)) {
            XCTAssertEqual($0 as? StoreError, .sizeMismatch("config.json"))
        }
    }

    func testPublishRefusesToOverwriteAnUnverifiedRevision() throws {
        let (model, contents) = smallModel()
        let store = ModelStore(root: root)
        let staging = try writeStaging(model, contents: contents, jobID: "job-1")

        let final = store.installedDirectory(for: model)
        try FileManager.default.createDirectory(at: final, withIntermediateDirectories: true)
        try Data("junk".utf8).write(to: final.appendingPathComponent("config.json"))
        XCTAssertEqual(store.diskState(for: model), .invalid)

        XCTAssertThrowsError(try store.publish(staging: staging, for: model)) {
            XCTAssertEqual($0 as? StoreError, .publishedConflict)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: final.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: staging.path))
    }

    func testDiskStateIsInvalidWhenAPinnedFileIsMissing() throws {
        let (model, contents) = smallModel()
        let store = ModelStore(root: root)
        let staging = try writeStaging(model, contents: contents, jobID: "job-1")
        XCTAssertEqual(try store.publish(staging: staging, for: model), .installed)

        try FileManager.default.removeItem(
            at: store.installedDirectory(for: model).appendingPathComponent("nested/tokenizer.json")
        )
        XCTAssertEqual(store.diskState(for: model), .invalid)
    }

    func testCleanupRemovesOnlyStagingTrees() throws {
        let (model, contents) = smallModel()
        let store = ModelStore(root: root)
        let staging = try writeStaging(model, contents: contents, jobID: "job-1")
        XCTAssertEqual(try store.publish(staging: staging, for: model), .installed)

        let abandoned = store.stagingDirectory(for: model, jobID: "abandoned")
        try FileManager.default.createDirectory(at: abandoned, withIntermediateDirectories: true)
        try Data("partial".utf8).write(to: abandoned.appendingPathComponent("config.json"))

        store.removeAbandonedStaging(for: model)
        XCTAssertFalse(FileManager.default.fileExists(atPath: abandoned.path))
        XCTAssertEqual(store.diskState(for: model), .installed)
    }

    func testRemoveInstalledIsIdempotent() throws {
        let (model, contents) = smallModel()
        let store = ModelStore(root: root)
        let staging = try writeStaging(model, contents: contents, jobID: "job-1")
        _ = try store.publish(staging: staging, for: model)

        XCTAssertTrue(try store.removeInstalled(for: model))
        XCTAssertEqual(store.diskState(for: model), .missing)
        XCTAssertFalse(try store.removeInstalled(for: model))
    }

    func testStoreLeaseBlocksConflictingModesUntilReleased() throws {
        let (model, _) = smallModel()
        let store = ModelStore(root: root)

        let shared = try XCTUnwrap(store.acquireLease(for: model, mode: .shared))
        let secondShared = try XCTUnwrap(store.acquireLease(for: model, mode: .shared))
        XCTAssertNil(store.acquireLease(for: model, mode: .exclusive))

        shared.release()
        XCTAssertNil(store.acquireLease(for: model, mode: .exclusive))
        secondShared.release()

        let exclusive = try XCTUnwrap(store.acquireLease(for: model, mode: .exclusive))
        XCTAssertNil(store.acquireLease(for: model, mode: .shared))
        exclusive.release()

        let afterRelease = try XCTUnwrap(store.acquireLease(for: model, mode: .shared))
        afterRelease.release()
        afterRelease.release()
    }

    // MARK: - Fixtures

    private func smallModel() -> (PinnedModel, [String: Data]) {
        let contents = [
            "config.json": Data("{\"model\":\"fixture\"}\n".utf8),
            "nested/tokenizer.json": Data("tokenizer\n".utf8),
        ]
        let files = contents.map { path, data in
            PinnedFile(path: path, size: data.count, sha256: sha256(data))
        }
        .sorted { $0.path < $1.path }
        let model = PinnedModel(
            id: "fixture-model",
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

    private func writeStaging(
        _ model: PinnedModel,
        contents: [String: Data],
        jobID: String
    ) throws -> URL {
        let store = ModelStore(root: root)
        try store.prepareStaging(for: model, jobID: jobID)
        let staging = store.stagingDirectory(for: model, jobID: jobID)
        for file in model.files {
            try store.prepareDestination(in: staging, file: file)
            try contents[file.path]!.write(to: store.fileURL(in: staging, file: file))
        }
        return staging
    }

    private func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
