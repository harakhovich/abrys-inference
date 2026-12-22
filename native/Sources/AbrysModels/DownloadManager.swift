import Foundation
import HuggingFace

/// Owns exactly one active download job and the terminal job history.
public actor DownloadManager {
    private struct ActiveDownload {
        let jobID: String
        let modelID: String
        let task: Task<Void, Never>
    }

    private let store: ModelStore
    private var models: [PinnedModel]
    private let origin: URL
    private let hubClient: HubClient
    private var jobs: [String: DownloadJobStatus] = [:]
    private var active: ActiveDownload?

    public init(store: ModelStore, models: [PinnedModel], origin: URL) {
        self.store = store
        self.models = models
        self.origin = origin
        hubClient = makeHubClient(origin: origin)
    }

    public func modelCatalog(runtime: RuntimeSnapshot) -> ModelCatalog {
        refreshInstalledModels()
        let activeJob = active.flatMap { jobs[$0.jobID] }
        return ModelCatalog(models: models.map { model in
            let isActive = active?.modelID == model.id && activeJob?.isTerminal == false
            let download: ModelDownload
            if isActive, let activeJob {
                download = .active(ModelDownloadSummary(
                    jobId: activeJob.jobId,
                    state: activeJob.state,
                    downloadedBytes: activeJob.downloadedBytes,
                    totalBytes: activeJob.totalBytes
                ))
            } else {
                download = .none
            }
            return ModelStatus(
                id: model.id,
                label: model.label,
                repository: model.repository,
                revision: model.revision,
                downloadBytes: model.downloadBytes,
                fit: .unknown,
                contextWindow: model.contextWindow,
                maxOutputTokens: model.maxOutputTokens,
                diskState: isActive ? .downloading : store.diskState(for: model),
                runtimeState: runtime.modelID == model.id ? runtime.state : .unloaded,
                download: download
            )
        })
    }

    public func start(modelID: String) -> StartDownloadOutcome {
        refreshInstalledModels()
        guard let model = models.first(where: { $0.id == modelID }) else {
            return .unknownModel
        }
        return start(model: model)
    }

    /// Start an explicit Hub install. The plan is registered before the job is
    /// visible so the catalog and installed inventory can report it.
    public func start(model: PinnedModel) -> StartDownloadOutcome {
        if let active, let job = jobs[active.jobID], !job.isTerminal {
            return active.modelID == model.id ? .active(job) : .busy
        }
        if !models.contains(where: { $0.id == model.id }) {
            models.append(model)
        }
        // Reuse a completed install even if a worker holds a shared load lease.
        if store.diskState(for: model) == .installed {
            guard let lease = store.acquireLease(for: model, mode: .shared) else { return .busy }
            defer { lease.release() }
            guard store.diskState(for: model) == .installed else { return .busy }
            return completedInstall(for: model)
        }
        guard let lease = store.acquireLease(for: model, mode: .exclusive) else { return .busy }
        switch store.diskState(for: model) {
        case .installed:
            defer { lease.release() }
            return completedInstall(for: model)
        case .invalid:
            return .invalidInstall
        default:
            break
        }
        if let available = store.availableBytes(), available < model.downloadBytes {
            return .insufficientDisk(required: model.downloadBytes, available: available)
        }

        let jobID = UUID().uuidString.lowercased()
        let job = DownloadJobStatus(
            jobId: jobID,
            modelId: model.id,
            state: .queued,
            downloadedBytes: 0,
            totalBytes: model.downloadBytes,
            error: nil
        )
        jobs[jobID] = job
        let task = Task {
            defer { lease.release() }
            await self.run(jobID: jobID, model: model)
        }
        active = ActiveDownload(jobID: jobID, modelID: model.id, task: task)
        return .started(job)
    }

    private func completedInstall(for model: PinnedModel) -> StartDownloadOutcome {
        if model.usesSnapshot {
            do {
                try store.saveMetadata(for: model)
            } catch {
                return .storeFailed
            }
        }
        let jobID = installedJobID(for: model)
        if let job = jobs[jobID] {
            return .installed(job)
        }
        let job = DownloadJobStatus(
            jobId: jobID,
            modelId: model.id,
            state: .complete,
            downloadedBytes: model.downloadBytes,
            totalBytes: model.downloadBytes,
            error: nil
        )
        jobs[jobID] = job
        return .installed(job)
    }

    public func status(jobID: String) -> DownloadJobStatus? {
        jobs[jobID]
    }

    public func cancel(jobID: String) -> CancelDownloadOutcome {
        guard let job = jobs[jobID] else { return .unknownJob }
        guard !job.isTerminal else { return .terminal(job) }
        if let active, active.jobID == jobID {
            active.task.cancel()
            return .requested(job)
        }
        update(jobID) { $0.state = .cancelled }
        return .terminal(jobs[jobID]!)
    }

    public func removeFiles(modelID: String) -> RemoveFilesOutcome {
        refreshInstalledModels()
        guard let model = models.first(where: { $0.id == modelID }) else {
            return .unknownModel
        }
        if let active, active.modelID == model.id, jobs[active.jobID]?.isTerminal == false {
            return .busy
        }
        do {
            let removed = try store.removeInstalled(for: model)
            jobs.removeValue(forKey: installedJobID(for: model))
            if model.usesSnapshot {
                store.removeMetadata(for: model.id)
            }
            return .removed(removed: removed)
        } catch {
            return .failed
        }
    }

    private func refreshInstalledModels() {
        let known = Set(models.map(\.id))
        models += store.loadInstalledModels().filter { !known.contains($0.id) }
    }

    private func run(jobID: String, model: PinnedModel) async {
        let staging = store.stagingDirectory(for: model, jobID: jobID)
        defer {
            if active?.jobID == jobID {
                active = nil
            }
        }
        do {
            try Task.checkCancellation()
            store.removeAbandonedStaging(for: model)
            try store.prepareStaging(for: model, jobID: jobID)
            update(jobID) { $0.state = .downloading }

            if model.usesSnapshot {
                try await downloadSnapshot(
                    jobID: jobID,
                    model: model,
                    staging: staging
                )
            } else {
                var completedBytes = 0
                for file in model.files {
                    try Task.checkCancellation()
                    try store.prepareDestination(in: staging, file: file)
                    let destination = store.fileURL(in: staging, file: file)
                    let baseBytes = completedBytes
                    let downloader = FileDownload(destination: destination) { written in
                        Task {
                            await self.reportProgress(
                                jobID: jobID,
                                downloadedBytes: baseBytes + Int(written)
                            )
                        }
                    }
                    try await downloader.run(
                        url: downloadURL(for: model, path: file.path)
                    )
                    try Task.checkCancellation()
                    try store.verify(file: file, in: staging)
                    completedBytes += file.size
                    update(jobID) { $0.downloadedBytes = completedBytes }
                }
            }

            update(jobID) { $0.state = .verifying }
            try Task.checkCancellation()
            try store.verifyPresence(directory: staging, model: model)
            try Task.checkCancellation()
            if model.usesSnapshot {
                try store.saveMetadata(for: model)
            }
            _ = try store.publish(staging: staging, for: model)
            finish(jobID, state: .complete, error: nil)
        } catch is CancellationError {
            store.removeStaging(for: model, jobID: jobID)
            if store.diskState(for: model) == .installed {
                finish(jobID, state: .complete, error: nil)
            } else {
                finish(jobID, state: .cancelled, error: nil)
            }
        } catch {
            store.removeStaging(for: model, jobID: jobID)
            if store.diskState(for: model) == .installed {
                finish(jobID, state: .complete, error: nil)
            } else {
                finish(jobID, state: .failed, error: describe(error))
            }
        }
    }

    /// swift-huggingface 0.13.0 copies a snapshot into the explicit
    /// destination and then throws `snapshotRequiresCacheOrDestination`
    /// because this worker deliberately uses `cache: nil`. The files are
    /// already in staging at that point, so that terminal error is success.
    private func downloadSnapshot(
        jobID: String,
        model: PinnedModel,
        staging: URL
    ) async throws {
        guard let repository = Repo.ID(rawValue: model.repository) else {
            throw StoreError.fileSystem("The repository is invalid.")
        }
        do {
            _ = try await hubClient.downloadSnapshot(
                of: repository,
                to: staging,
                revision: model.revision,
                matching: model.files.map(\.path),
                maxConcurrentDownloads: 4,
                progressHandler: { progress in
                    let downloadedBytes = Int(progress.completedUnitCount)
                    Task {
                        await self.reportProgress(
                            jobID: jobID,
                            downloadedBytes: downloadedBytes
                        )
                    }
                }
            )
        } catch let error as HubCacheError {
            if case .snapshotRequiresCacheOrDestination = error {
                // Expected with cache: nil; the explicit destination is filled.
            } else {
                throw error
            }
        }
        try Task.checkCancellation()
        for file in model.files {
            if file.sha256 == nil {
                try store.verifySize(file: file, in: staging)
            } else {
                try store.verify(file: file, in: staging)
            }
        }
    }

    private func reportProgress(jobID: String, downloadedBytes: Int) {
        guard var job = jobs[jobID], job.state == .downloading else { return }
        job.downloadedBytes = max(
            job.downloadedBytes,
            min(downloadedBytes, job.totalBytes)
        )
        jobs[jobID] = job
    }

    private func finish(_ jobID: String, state: DownloadJobState, error: DownloadJobError?) {
        update(jobID) {
            $0.state = state
            $0.error = error
            if state == .complete { $0.downloadedBytes = $0.totalBytes }
        }
    }

    private func update(_ jobID: String, _ body: (inout DownloadJobStatus) -> Void) {
        guard var job = jobs[jobID] else { return }
        body(&job)
        jobs[jobID] = job
    }

    private func installedJobID(for model: PinnedModel) -> String {
        "installed-\(model.id)"
    }

    private func downloadURL(for model: PinnedModel, path: String) -> URL {
        origin
            .appendingPathComponent(model.repository)
            .appendingPathComponent("resolve")
            .appendingPathComponent(model.revision)
            .appendingPathComponent(path)
    }

    private func describe(_ error: Error) -> DownloadJobError {
        guard let storeError = error as? StoreError else {
            return DownloadJobError(
                code: "download_failed",
                message: error.localizedDescription
            )
        }
        switch storeError {
        case .sizeMismatch, .digestMismatch:
            return DownloadJobError(
                code: "verification_failed",
                message: storeError.description
            )
        case .publishedConflict:
            return DownloadJobError(
                code: "store_conflict",
                message: storeError.description
            )
        case .insufficientDisk:
            return DownloadJobError(
                code: "insufficient_disk",
                message: storeError.description
            )
        case .missingFile, .unexpectedType, .unsafeModelID, .fileSystem:
            return DownloadJobError(
                code: "download_failed",
                message: storeError.description
            )
        }
    }
}

/// Fixture tests can point the worker at a local HTTP origin. Production uses
/// the pinned Hugging Face origin.
public func downloadOrigin() -> URL {
    if let raw = ProcessInfo.processInfo.environment["ABRYS_WORKER_DOWNLOAD_ORIGIN"],
       let url = URL(string: raw),
       let scheme = url.scheme,
       scheme == "http" || scheme == "https",
       url.host != nil
    {
        return url
    }
    return URL(string: "https://huggingface.co")!
}
