import Foundation
import AbrysModels

/// The opaque value of one loaded model. The runtime only holds it so unload
/// can drop it. Tests substitute a fake value.
protocol LoadedModelHandle: Sendable {
    var modelID: String { get }
}

/// Loads one verified local snapshot. It never receives a downloader.
protocol ModelLoader: Sendable {
    func load(modelID: String, directory: URL) async throws -> any LoadedModelHandle
}

enum LoadOutcome: Sendable {
    case ready(ModelRuntimeResponse)
    case unknownModel
    case notInstalled
    case busy
    case cancelled
    case failed(String)
}

enum UnloadOutcome: Sendable {
    case unloaded(ModelRuntimeResponse)
    case unknownModel
    case busy
}

enum RemovalOutcome: Sendable {
    case allowed(StoreLease)
    case busy
    case unknownModel
}

/// One admitted generation. `endGeneration` only clears the runtime when the
/// session still matches, so a late cleanup cannot disturb the next request.
struct GenerationSession: Sendable, Equatable {
    let id: UUID
    let modelID: String
}

enum GenerationAdmission: Sendable {
    case started(GenerationSession, any LoadedModelHandle)
    case unknownModel
    /// The requested model is known, but it is not the ready model.
    case notLoaded
    /// This model already has an active generation.
    case busy
}

/// Owns the one model container and its runtime state.
///
/// The actor reserves `loading`, `generating`, or `unloading` before it awaits,
/// and it clears the reservation on every exit path. A load holds a shared store
/// lease and removal needs the exclusive lease, so removal cannot race a load in
/// this or another worker process.
actor ModelRuntime {
    private let store: ModelStore
    private var models: [PinnedModel]
    private let loader: any ModelLoader

    private var state: RuntimeState = .unloaded
    private var activeID: String?
    private var handle: (any LoadedModelHandle)?
    private var lease: StoreLease?
    private var loadedAt: Date?
    private var generation: GenerationSession?

    init(store: ModelStore, models: [PinnedModel], loader: any ModelLoader) {
        self.store = store
        self.models = models
        self.loader = loader
    }

    /// Add a newly planned Hub install before its files exist. The runtime only
    /// needs the immutable paths and sizes.
    func register(model: PinnedModel) {
        guard !models.contains(where: { $0.id == model.id }) else { return }
        models.append(model)
    }

    /// Chat admission asks the runtime after startup so an explicit install is
    /// usable without rebuilding the router.
    func modelSpec(modelID: String) -> PinnedModel? {
        if let known = models.first(where: { $0.id == modelID }) { return known }
        guard let installed = store.loadInstalledModel(id: modelID) else { return nil }
        register(model: installed)
        return installed
    }

    func snapshot() -> RuntimeSnapshot {
        RuntimeSnapshot(
            state: state,
            modelID: activeID,
            loadedAt: loadedAt.map { Int($0.timeIntervalSince1970) }
        )
    }

    func load(modelID: String) async -> LoadOutcome {
        guard let model = modelSpec(modelID: modelID) else {
            return .unknownModel
        }
        switch state {
        case .unloaded:
            break
        case .loading, .unloading, .generating:
            return .busy
        case .ready:
            return activeID == modelID
                ? .ready(response(state: .ready, modelID: modelID))
                : .busy
        }
        guard let lease = store.acquireLease(for: model, mode: .shared) else {
            return .busy
        }
        guard store.diskState(for: model) == .installed else {
            lease.release()
            return .notInstalled
        }
        state = .loading
        activeID = modelID

        do {
            let handle = try await loader.load(
                modelID: modelID,
                directory: store.installedDirectory(for: model)
            )
            // A cancelled request must not publish a model.
            try Task.checkCancellation()
            self.handle = handle
            self.lease = lease
            loadedAt = Date()
            state = .ready
            return .ready(response(state: .ready, modelID: modelID))
        } catch is CancellationError {
            lease.release()
            state = .unloaded
            activeID = nil
            return .cancelled
        } catch {
            lease.release()
            state = .unloaded
            activeID = nil
            return .failed(String(describing: error))
        }
    }

    /// Reserve `generating` before the caller formats or runs the prompt. The
    /// caller must pass the returned session to `endGeneration` on every exit
    /// path.
    func beginGeneration(modelID: String) -> GenerationAdmission {
        guard modelSpec(modelID: modelID) != nil else {
            return .unknownModel
        }
        switch state {
        case .ready:
            guard activeID == modelID else { return .notLoaded }
            guard let handle else { return .notLoaded }
            let session = GenerationSession(id: UUID(), modelID: modelID)
            generation = session
            state = .generating
            return .started(session, handle)
        case .generating:
            return activeID == modelID ? .busy : .notLoaded
        case .unloaded, .loading, .unloading:
            return .notLoaded
        }
    }

    func endGeneration(_ session: GenerationSession) {
        guard state == .generating, generation == session, activeID == session.modelID else {
            return
        }
        generation = nil
        state = .ready
    }

    func unload(modelID: String) async -> UnloadOutcome {
        guard modelSpec(modelID: modelID) != nil else {
            return .unknownModel
        }
        switch state {
        case .unloaded:
            return .unloaded(response(state: .unloaded, modelID: modelID))
        case .loading, .unloading, .generating:
            return .busy
        case .ready:
            guard activeID == modelID else { return .busy }
        }

        state = .unloading
        loadedAt = nil
        generation = nil
        // Let a concurrent catalog or health request observe `unloading`
        // before the state settles. File removal stays blocked by the lease
        // until this function completes.
        await Task.yield()
        // Drop the container while the state still reads `unloading`.
        handle = nil
        lease?.release()
        lease = nil
        state = .unloaded
        activeID = nil
        return .unloaded(response(state: .unloaded, modelID: modelID))
    }

    /// Return an exclusive lease that the caller must release after it removes
    /// the files. `busy` means the model is loading, loaded, unloading, or
    /// leased by another process.
    func beginRemoval(modelID: String) -> RemovalOutcome {
        guard let model = modelSpec(modelID: modelID) else {
            return .unknownModel
        }
        if activeID == modelID {
            switch state {
            case .loading, .ready, .generating, .unloading:
                return .busy
            case .unloaded:
                break
            }
        }
        guard let lease = store.acquireLease(for: model, mode: .exclusive) else {
            return .busy
        }
        return .allowed(lease)
    }

    private func response(state: RuntimeState, modelID: String) -> ModelRuntimeResponse {
        ModelRuntimeResponse(id: modelID, runtimeState: state)
    }
}
