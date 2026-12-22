import Foundation

#if canImport(Metal)
import Metal
#endif

/// How the native library treats hardware fit while searching.
///
/// - `automatic` estimates memory and disk needs, filters candidates that do
///   not fit a conservative budget, and ranks the rest by download size.
/// - `custom` applies only the caller's query, quantization, and size filters.
/// - `off` performs the same plain search as the management HTTP route.
public enum RecommendationMode: String, Codable, Sendable {
    case automatic
    case custom
    case off
}

/// A conservative view of the machine and the model store volume.
public struct HardwareProfile: Sendable, Equatable {
    public let physicalMemoryBytes: Int
    public let metalRecommendedWorkingSetBytes: Int?
    public let availableDiskBytes: Int?

    public init(
        physicalMemoryBytes: Int,
        metalRecommendedWorkingSetBytes: Int?,
        availableDiskBytes: Int?
    ) {
        self.physicalMemoryBytes = physicalMemoryBytes
        self.metalRecommendedWorkingSetBytes = metalRecommendedWorkingSetBytes
        self.availableDiskBytes = availableDiskBytes
    }

    /// Read the machine once per request. The Metal working set is optional so
    /// the library still works where Metal is unavailable.
    public static func detect(store: ModelStore) -> HardwareProfile {
        let physical = Int(clamping: ProcessInfo.processInfo.physicalMemory)
        var metal: Int?
        #if canImport(Metal)
        if let device = MTLCreateSystemDefaultDevice() {
            let workingSet = device.recommendedMaxWorkingSetSize
            if workingSet > 0, workingSet <= UInt64(Int.max) {
                metal = Int(workingSet)
            }
        }
        #endif
        return HardwareProfile(
            physicalMemoryBytes: physical,
            metalRecommendedWorkingSetBytes: metal,
            availableDiskBytes: store.availableBytes()
        )
    }
}

/// The estimate returned with an automatic search. The values are deliberately
/// labelled as estimates: weights are known from the Hub tree, but activation
/// buffers and KV-cache growth are approximated.
public struct RecommendationInfo: Encodable, Equatable, Sendable {
    public let mode: RecommendationMode
    public let estimated: Bool
    public let basis: String
    public let physicalMemoryBytes: Int
    public let metalRecommendedWorkingSetBytes: Int?
    public let availableDiskBytes: Int?
    public let memoryBudgetBytes: Int
    public let includedCandidates: Int
    public let excludedCandidates: Int

    public init(
        mode: RecommendationMode,
        estimated: Bool,
        basis: String,
        physicalMemoryBytes: Int,
        metalRecommendedWorkingSetBytes: Int?,
        availableDiskBytes: Int?,
        memoryBudgetBytes: Int,
        includedCandidates: Int,
        excludedCandidates: Int
    ) {
        self.mode = mode
        self.estimated = estimated
        self.basis = basis
        self.physicalMemoryBytes = physicalMemoryBytes
        self.metalRecommendedWorkingSetBytes = metalRecommendedWorkingSetBytes
        self.availableDiskBytes = availableDiskBytes
        self.memoryBudgetBytes = memoryBudgetBytes
        self.includedCandidates = includedCandidates
        self.excludedCandidates = excludedCandidates
    }
}

public enum HardwareFit: String, Encodable, Sendable {
    case estimatedFit = "estimated_fit"
}

/// Conservative integer arithmetic keeps the heuristic independent of the
/// host's floating-point settings.
public enum RecommendationHeuristic {
    /// Half of physical memory leaves room for macOS and other applications.
    public static let physicalMemoryNumerator = 1
    public static let physicalMemoryDenominator = 2
    /// Stay below Metal's own recommended working set.
    public static let metalNumerator = 85
    public static let metalDenominator = 100
    /// Approximate runtime overhead over the weight file.
    public static let runtimeOverheadNumerator = 20
    public static let runtimeOverheadDenominator = 100
    /// A fixed KV-cache and allocator reserve for the pinned 4K context.
    public static let contextReserveBytes = 512 * 1_024 * 1_024
    /// Keep free space after the install; staging is renamed, not copied.
    public static let diskHeadroomBytes = 128 * 1_024 * 1_024
    public static let diskHeadroomNumerator = 10
    public static let diskHeadroomDenominator = 100

    public static func memoryBudget(_ profile: HardwareProfile) -> Int {
        var budget = profile.physicalMemoryBytes
            * physicalMemoryNumerator
            / physicalMemoryDenominator
        if let metal = profile.metalRecommendedWorkingSetBytes {
            let metalBudget = metal * metalNumerator / metalDenominator
            budget = min(budget, metalBudget)
        }
        return max(0, budget)
    }

    /// Weight files plus estimated activations and KV cache.
    public static func estimatedRuntimeBytes(downloadBytes: Int) -> Int {
        let overhead = downloadBytes
            * runtimeOverheadNumerator
            / runtimeOverheadDenominator
        let (sum, overflow) = downloadBytes.addingReportingOverflow(overhead)
        let (total, overflow2) = sum.addingReportingOverflow(contextReserveBytes)
        return overflow || overflow2 ? Int.max : total
    }

    public static func estimatedDiskBytes(downloadBytes: Int) -> Int {
        let proportional = downloadBytes
            * diskHeadroomNumerator
            / diskHeadroomDenominator
        let (withHeadroom, overflow) = downloadBytes.addingReportingOverflow(proportional)
        let (total, overflow2) = withHeadroom.addingReportingOverflow(diskHeadroomBytes)
        return overflow || overflow2 ? Int.max : total
    }

    public static func fits(_ model: HubSearchModel, profile: HardwareProfile) -> Bool {
        guard let downloadBytes = model.downloadBytes else { return false }
        let runtime = estimatedRuntimeBytes(downloadBytes: downloadBytes)
        guard runtime <= memoryBudget(profile) else { return false }
        if let disk = profile.availableDiskBytes {
            guard estimatedDiskBytes(downloadBytes: downloadBytes) <= disk else {
                return false
            }
        }
        return true
    }

    /// Return a filtered and ranked response with per-model estimates. The
    /// input order is the Hub's download ranking; compatible candidates are
    /// re-ranked by size so the largest model that fits is recommended first.
    public static func recommend(
        _ response: HubSearchResponse,
        profile: HardwareProfile
    ) -> HubSearchResponse {
        let budget = memoryBudget(profile)
        var included: [HubSearchModel] = []
        var excluded = 0
        for model in response.models {
            guard fits(model, profile: profile) else {
                excluded += 1
                continue
            }
            guard let downloadBytes = model.downloadBytes else {
                excluded += 1
                continue
            }
            included.append(
                HubSearchModel(
                    repository: model.repository,
                    revision: model.revision,
                    label: model.label,
                    downloadBytes: model.downloadBytes,
                    fit: HardwareFit.estimatedFit.rawValue,
                    estimatedRuntimeBytes: estimatedRuntimeBytes(
                        downloadBytes: downloadBytes
                    )
                )
            )
        }
        included.sort { lhs, rhs in
            let left = lhs.downloadBytes ?? 0
            let right = rhs.downloadBytes ?? 0
            if left != right { return left > right }
            return lhs.label < rhs.label
        }
        return HubSearchResponse(
            models: included,
            recommendation: RecommendationInfo(
                mode: .automatic,
                estimated: true,
                basis: profile.metalRecommendedWorkingSetBytes == nil
                    ? "physical_memory_and_disk"
                    : "physical_memory_and_metal_working_set",
                physicalMemoryBytes: profile.physicalMemoryBytes,
                metalRecommendedWorkingSetBytes: profile.metalRecommendedWorkingSetBytes,
                availableDiskBytes: profile.availableDiskBytes,
                memoryBudgetBytes: budget,
                includedCandidates: included.count,
                excludedCandidates: excluded
            )
        )
    }
}
