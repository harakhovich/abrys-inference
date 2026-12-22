import Foundation
import HTTPTypes
import Hummingbird
import Logging
import NIOCore
import ServiceLifecycle
import AbrysModels

@main
struct AbrysWorker {
    static func main() async {
        LoggingSystem.bootstrap { label in
            StreamLogHandler.standardError(label: label)
        }
        do {
            let line = try readStartupLine()
            let session = try decodeWorkerSession(from: line)
            for model in PinnedModel.pinned {
                try validateManifest(model)
            }
            let store = ModelStore(
                root: URL(fileURLWithPath: session.storeRoot, isDirectory: true)
            )
            let pinnedIDs = Set(PinnedModel.pinned.map(\.id))
            let models = PinnedModel.pinned + store.loadInstalledModels().filter {
                !pinnedIDs.contains($0.id)
            }
            let origin = downloadOrigin()
            let manager = DownloadManager(
                store: store,
                models: models,
                origin: origin
            )
            let runtime = ModelRuntime(
                store: store,
                models: models,
                loader: MLXModelLoader()
            )
            let chat = ChatService(
                runtime: runtime,
                models: models,
                engine: MLXChatEngine()
            )
            let hub = HubModelService(origin: origin)

            var logger = Logger(label: "abrys-worker")
            logger.logLevel = .warning

            let application = Application(
                router: makeRouter(
                    token: session.token,
                    manager: manager,
                    runtime: runtime,
                    chat: chat,
                    hub: hub
                ),
                configuration: .init(
                    address: .hostname("127.0.0.1", port: 0),
                    serverName: "abrys-worker"
                ),
                onServerRunning: writeReadyFrame,
                logger: logger
            )

            var configuration = ServiceGroupConfiguration(
                services: [
                    .init(service: application),
                    .init(
                        service: StdinDrainService(),
                        successTerminationBehavior: .gracefullyShutdownGroup
                    ),
                ],
                logger: logger
            )
            configuration.maximumGracefulShutdownDuration = Duration.seconds(2)
            configuration.maximumCancellationDuration = Duration.seconds(2)

            try await ServiceGroup(configuration: configuration).run()
        } catch {
            writeStderr("abrys-worker: \(error)\n")
            Foundation.exit(1)
        }
    }
}

/// Reads the one host-to-worker JSON line. A second read loop below waits for EOF.
func readStartupLine() throws -> String {
    guard let line = readLine(strippingNewline: true), !line.isEmpty else {
        throw HandshakeError.malformed
    }
    return line
}

/// Returning from this service shuts the group down when the parent closes stdin.
struct StdinDrainService: Service {
    func run() async throws {
        while readLine(strippingNewline: true) != nil {}
    }
}

func makeRouter(
    token: String,
    manager: DownloadManager,
    runtime: ModelRuntime,
    chat: ChatService,
    hub: HubModelService
) -> Router<BasicRequestContext> {
    let router = Router()
    router.add(middleware: BearerAuthMiddleware(token: token))
    router.post("/v1/chat/completions") { request, _ in
        try await handleChatCompletion(request: request, chat: chat)
    }
    router.get("/management/v1/health") { _, _ in
        try jsonResponse(status: .ok, body: HealthResponse.make(await runtime.snapshot()))
    }
    router.get("/management/v1/models") { _, _ in
        let snapshot = await runtime.snapshot()
        let catalog = await manager.modelCatalog(runtime: snapshot)
        return try jsonResponse(status: .ok, body: catalog)
    }
    router.get("/management/v1/search") { request, _ in
        await handleHubSearch(request: request, hub: hub)
    }
    router.post("/management/v1/install") { request, _ in
        await handleHubInstall(
            request: request,
            hub: hub,
            manager: manager,
            runtime: runtime
        )
    }
    router.get("/management/v1/installed") { _, _ in
        await handleInstalledModels(manager: manager, runtime: runtime)
    }
    router.get("/v1/models") { _, _ in
        try jsonResponse(status: .ok, body: OpenAIModelList.make(await runtime.snapshot()))
    }
    router.post("/management/v1/models/:modelId/load") { _, context in
        guard let modelID = context.parameters.get("modelId") else {
            return try jsonResponse(status: .notFound, body: ErrorEnvelope.unknownModel)
        }
        switch await runtime.load(modelID: modelID) {
        case .ready(let body):
            return try jsonResponse(status: .ok, body: body)
        case .unknownModel:
            return try jsonResponse(status: .notFound, body: ErrorEnvelope.unknownModel)
        case .notInstalled:
            return try jsonResponse(status: .conflict, body: ErrorEnvelope.modelNotInstalled)
        case .busy:
            return try jsonResponse(status: .conflict, body: ErrorEnvelope.busyModel)
        case .cancelled:
            return try jsonResponse(
                status: .serviceUnavailable,
                body: ErrorEnvelope.engineUnavailable("The model load was cancelled.")
            )
        case .failed(let reason):
            return try jsonResponse(
                status: .serviceUnavailable,
                body: ErrorEnvelope.engineUnavailable("The model could not be loaded: \(reason)")
            )
        }
    }
    router.post("/management/v1/models/:modelId/unload") { _, context in
        guard let modelID = context.parameters.get("modelId") else {
            return try jsonResponse(status: .notFound, body: ErrorEnvelope.unknownModel)
        }
        switch await runtime.unload(modelID: modelID) {
        case .unloaded(let body):
            return try jsonResponse(status: .ok, body: body)
        case .unknownModel:
            return try jsonResponse(status: .notFound, body: ErrorEnvelope.unknownModel)
        case .busy:
            return try jsonResponse(status: .conflict, body: ErrorEnvelope.busyModel)
        }
    }
    router.post("/management/v1/models/:modelId/download") { _, context in
        guard let modelID = context.parameters.get("modelId") else {
            return try jsonResponse(status: .notFound, body: ErrorEnvelope.unknownModel)
        }
        switch await manager.start(modelID: modelID) {
        case .unknownModel:
            return try jsonResponse(status: .notFound, body: ErrorEnvelope.unknownModel)
        case .insufficientDisk(let required, let available):
            return try jsonResponse(
                status: HTTPResponse.Status(code: 507, reasonPhrase: "Insufficient Storage"),
                body: ErrorEnvelope.insufficientDisk(required: required, available: available)
            )
        case .started(let job), .active(let job):
            return try jsonResponse(status: .accepted, body: job)
        case .installed(let job):
            return try jsonResponse(status: .ok, body: job)
        case .invalidInstall:
            return try jsonResponse(
                status: .conflict,
                body: ErrorEnvelope.make(
                    code: "invalid_install",
                    message: "The installed revision is invalid. Remove its files first."
                )
            )
        case .busy:
            return try jsonResponse(status: .conflict, body: ErrorEnvelope.busy)
        case .storeFailed:
            return try jsonResponse(
                status: .internalServerError,
                body: ErrorEnvelope.storeError("The install metadata could not be written.")
            )
        }
    }
    router.get("/management/v1/downloads/:jobId") { _, context in
        guard let jobID = context.parameters.get("jobId"),
              let job = await manager.status(jobID: jobID)
        else {
            return try jsonResponse(status: .notFound, body: ErrorEnvelope.unknownJob)
        }
        return try jsonResponse(status: .ok, body: job)
    }
    router.delete("/management/v1/downloads/:jobId") { _, context in
        guard let jobID = context.parameters.get("jobId") else {
            return try jsonResponse(status: .notFound, body: ErrorEnvelope.unknownJob)
        }
        switch await manager.cancel(jobID: jobID) {
        case .unknownJob:
            return try jsonResponse(status: .notFound, body: ErrorEnvelope.unknownJob)
        case .requested(let job):
            return try jsonResponse(status: .accepted, body: job)
        case .terminal(let job):
            return try jsonResponse(status: .ok, body: job)
        }
    }
    router.delete("/management/v1/models/:modelId/files") { _, context in
        guard let modelID = context.parameters.get("modelId") else {
            return try jsonResponse(status: .notFound, body: ErrorEnvelope.unknownModel)
        }
        switch await runtime.beginRemoval(modelID: modelID) {
        case .unknownModel:
            return try jsonResponse(status: .notFound, body: ErrorEnvelope.unknownModel)
        case .busy:
            return try jsonResponse(status: .conflict, body: ErrorEnvelope.busyModel)
        case .allowed(let lease):
            defer { lease.release() }
            switch await manager.removeFiles(modelID: modelID) {
            case .unknownModel:
                return try jsonResponse(status: .notFound, body: ErrorEnvelope.unknownModel)
            case .busy:
                return try jsonResponse(status: .conflict, body: ErrorEnvelope.busy)
            case .failed:
                return try jsonResponse(
                    status: .internalServerError,
                    body: ErrorEnvelope.make(
                        code: "store_error",
                        message: "The store could not remove the files.",
                        type: "server_error"
                    )
                )
            case .removed(let removed):
                return try jsonResponse(status: .ok, body: RemoveFilesResponse(removed: removed))
            }
        }
    }
    return router
}

struct BearerAuthMiddleware: RouterMiddleware<BasicRequestContext> {
    let token: String

    func handle(
        _ request: Request,
        context: BasicRequestContext,
        next: (Request, BasicRequestContext) async throws -> Response
    ) async throws -> Response {
        guard isAuthorized(authorization: request.headers[.authorization], token: token) else {
            return try jsonResponse(status: .unauthorized, body: ErrorEnvelope.unauthorized)
        }
        return try await next(request, context)
    }
}

func jsonResponse<T: Encodable>(status: HTTPResponse.Status, body: T) throws -> Response {
    let data = try encodeJSON(body)
    var buffer = ByteBufferAllocator().buffer(capacity: data.count)
    buffer.writeBytes(data)
    return Response(
        status: status,
        headers: [.contentType: "application/json"],
        body: .init(byteBuffer: buffer)
    )
}

func writeReadyFrame(_ channel: any Channel) async {
    guard let port = channel.localAddress?.port, port > 0 else {
        writeStderr("abrys-worker: the server did not bind a loopback port\n")
        Foundation.exit(1)
    }
    do {
        let data = try encodeJSON(ReadyFrame.make(port: port))
        writeStdout(data + Data("\n".utf8))
    } catch {
        writeStderr("abrys-worker: could not encode the ready frame\n")
        Foundation.exit(1)
    }
}

func writeStdout(_ data: Data) {
    do {
        try FileHandle.standardOutput.write(contentsOf: data)
    } catch {
        Foundation.exit(1)
    }
}

func writeStderr(_ message: String) {
    try? FileHandle.standardError.write(contentsOf: Data(message.utf8))
}
