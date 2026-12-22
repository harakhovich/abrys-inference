import Foundation
import XCTest

@testable import AbrysModels

final class RecommendationTests: XCTestCase {
    private let gib = 1_024 * 1_024 * 1_024
    private let mib = 1_024 * 1_024

    func testBudgetUsesConservativeMemoryAndMetalFloor() {
        let profile = HardwareProfile(
            physicalMemoryBytes: 16 * gib,
            metalRecommendedWorkingSetBytes: 12 * gib,
            availableDiskBytes: 500 * gib
        )
        XCTAssertEqual(
            RecommendationHeuristic.memoryBudget(profile),
            min(
                16 * gib * RecommendationHeuristic.physicalMemoryNumerator
                    / RecommendationHeuristic.physicalMemoryDenominator,
                12 * gib * RecommendationHeuristic.metalNumerator
                    / RecommendationHeuristic.metalDenominator
            )
        )

        let withoutMetal = HardwareProfile(
            physicalMemoryBytes: 8 * gib,
            metalRecommendedWorkingSetBytes: nil,
            availableDiskBytes: nil
        )
        XCTAssertEqual(
            RecommendationHeuristic.memoryBudget(withoutMetal),
            8 * gib * RecommendationHeuristic.physicalMemoryNumerator
                / RecommendationHeuristic.physicalMemoryDenominator
        )
    }

    func testAutomaticFiltersRanksAndMarksEstimates() throws {
        let profile = HardwareProfile(
            physicalMemoryBytes: 8 * gib,
            metalRecommendedWorkingSetBytes: nil,
            availableDiskBytes: 500 * gib
        )
        let budget = RecommendationHeuristic.memoryBudget(profile)
        // 1.5 GiB weights fit; 4 GiB weights exceed the 4 GiB budget.
        let response = HubSearchResponse(models: [
            model("small", bytes: gib + gib / 2),
            model("large", bytes: 4 * gib),
            model("unknown", bytes: nil),
        ])

        let recommended = RecommendationHeuristic.recommend(response, profile: profile)
        XCTAssertEqual(recommended.models.map(\.label), ["small"])
        XCTAssertEqual(recommended.models.first?.fit, "estimated_fit")
        XCTAssertEqual(
            recommended.models.first?.estimatedRuntimeBytes,
            RecommendationHeuristic.estimatedRuntimeBytes(downloadBytes: gib + gib / 2)
        )
        let info = try XCTUnwrap(recommended.recommendation)
        XCTAssertEqual(info.mode, .automatic)
        XCTAssertTrue(info.estimated)
        XCTAssertEqual(info.memoryBudgetBytes, budget)
        XCTAssertEqual(info.includedCandidates, 1)
        XCTAssertEqual(info.excludedCandidates, 2)
    }

    func testAutomaticRejectsCandidatesWithoutEnoughDisk() {
        let profile = HardwareProfile(
            physicalMemoryBytes: 32 * gib,
            metalRecommendedWorkingSetBytes: 20 * gib,
            availableDiskBytes: 100 * mib
        )
        let response = HubSearchResponse(models: [
            model("small", bytes: 100 * mib),
        ])
        let recommended = RecommendationHeuristic.recommend(response, profile: profile)
        XCTAssertTrue(recommended.models.isEmpty)
        XCTAssertEqual(recommended.recommendation?.excludedCandidates, 1)
    }

    func testServiceCatalogAndInstalledInventoryAreOffline() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("abrys-service-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = try ModelsService(
            storeRoot: root,
            origin: URL(string: "http://127.0.0.1:1")!
        )
        let catalog = await service.catalog()
        XCTAssertEqual(catalog.models.map(\.id), ["qwen3-4b-4bit", "qwen3-0-6b-4bit"])
        XCTAssertTrue(catalog.models.allSatisfy { $0.diskState == .missing })
        let installed = await service.installed()
        XCTAssertTrue(installed.models.isEmpty)
    }

    func testRuntimeEstimateIncludesContextReserve() {
        let weights = 1_000 * mib
        XCTAssertEqual(
            RecommendationHeuristic.estimatedRuntimeBytes(downloadBytes: weights),
            weights + weights * RecommendationHeuristic.runtimeOverheadNumerator
                / RecommendationHeuristic.runtimeOverheadDenominator
                + RecommendationHeuristic.contextReserveBytes
        )
        XCTAssertEqual(
            RecommendationHeuristic.estimatedDiskBytes(downloadBytes: weights),
            weights + weights / 10 + RecommendationHeuristic.diskHeadroomBytes
        )
    }

    private func model(_ label: String, bytes: Int?) -> HubSearchModel {
        HubSearchModel(
            repository: "mlx-community/\(label)",
            revision: "rev",
            label: label,
            downloadBytes: bytes
        )
    }
}
