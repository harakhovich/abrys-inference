import AbrysModels
import Darwin
import Foundation

private let maximumRequestBytes = 64 * 1024

private enum CommandName: String, Decodable {
    case search
    case install
    case list
    case catalog
    case download
    case remove
}

private struct CommandRequest: Decodable, Sendable {
    let command: CommandName
    let storeRoot: String
    let query: String?
    let quantization: String?
    let maxDownloadBytes: Int?
    let recommendation: String?
    let repository: String?
    let revision: String?
    let modelId: String?
}

private struct RequestError: Error {
    let code: String
    let message: String
}

private struct ResultFrame<Value: Encodable>: Encodable {
    let type = "result"
    let value: Value
}

private struct ProgressFrame<Value: Encodable>: Encodable {
    let type = "progress"
    let value: Value
}

private struct ErrorFrame: Encodable {
    let type = "error"
    let code: String
    let message: String
}

/// One lock guards all stdout writes so repeated progress frames cannot
/// interleave when the download manager reports from another task.
private final class FrameWriter: @unchecked Sendable {
    private let lock = NSLock()

    func result<Value: Encodable>(_ value: Value) throws {
        try write(ResultFrame(value: value))
    }

    func progress<Value: Encodable>(_ value: Value) throws {
        try write(ProgressFrame(value: value))
    }

    func error(code: String, message: String) {
        try? write(ErrorFrame(code: code, message: message))
    }

    private func write<Frame: Encodable>(_ frame: Frame) throws {
        let data = try encodeJSON(frame) + Data("\n".utf8)
        lock.lock()
        defer { lock.unlock() }
        do {
            try FileHandle.standardOutput.write(contentsOf: data)
        } catch {
            // The parent closed the pipe; there is nowhere to report.
            exit(1)
        }
    }
}

/// Coalesce SIGINT, SIGTERM, and SIGHUP into one async stream.
private final class SignalSource: @unchecked Sendable {
    let stream: AsyncStream<Int32>
    private let continuation: AsyncStream<Int32>.Continuation
    private var sources: [DispatchSourceSignal] = []

    init() {
        let pair = AsyncStream<Int32>.makeStream()
        stream = pair.stream
        continuation = pair.continuation
        for number in [SIGINT, SIGTERM, SIGHUP] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(
                signal: number,
                queue: .global(qos: .userInitiated)
            )
            source.setEventHandler { [continuation] in
                continuation.yield(number)
                continuation.finish()
            }
            source.resume()
            sources.append(source)
        }
    }

    deinit {
        continuation.finish()
        for source in sources {
            source.cancel()
        }
    }
}

private final class Runner: Sendable {
    let request: CommandRequest
    let service: ModelsService
    let writer: FrameWriter
    let progress: @Sendable (DownloadJobStatus) async -> Void

    init(
        request: CommandRequest,
        service: ModelsService,
        writer: FrameWriter
    ) {
        self.request = request
        self.service = service
        self.writer = writer
        let writer = writer
        progress = { job in
            try? writer.progress(job)
        }
    }

    func run() async -> Int32 {
        do {
            let interrupted: Bool
            switch request.command {
            case .search:
                try await runSearch()
                interrupted = Task.isCancelled
            case .catalog:
                try writer.result(await service.catalog())
                interrupted = Task.isCancelled
            case .list:
                try writer.result(await service.installed())
                interrupted = Task.isCancelled
            case .install:
                interrupted = try await runInstall()
            case .download:
                interrupted = try await runDownload()
            case .remove:
                interrupted = try await runRemove()
            }
            return interrupted ? 130 : 0
        } catch {
            return await finish(error)
        }
    }

    private func runSearch() async throws {
        let mode = try recommendationMode()
        if let maxDownloadBytes = request.maxDownloadBytes, maxDownloadBytes < 1 {
            throw RequestError(
                code: "invalid_request",
                message: "maxDownloadBytes must be a positive integer."
            )
        }
        let response = try await service.search(
            query: request.query ?? "",
            quantization: request.quantization,
            maxDownloadBytes: request.maxDownloadBytes,
            recommendation: mode
        )
        try writer.result(response)
    }

    private func runInstall() async throws -> Bool {
        guard let repository = request.repository, !repository.isEmpty else {
            throw RequestError(
                code: "invalid_request",
                message: "install requires repository."
            )
        }
        let revision = request.revision ?? "main"
        let terminal = try await service.install(
            repository: repository,
            revision: revision,
            progress: progress
        )
        return try await finish(job: terminal)
    }

    private func runDownload() async throws -> Bool {
        let terminal = try await service.download(
            modelId: request.modelId,
            progress: progress
        )
        return try await finish(job: terminal)
    }

    private func runRemove() async throws -> Bool {
        guard let modelId = request.modelId, !modelId.isEmpty else {
            throw RequestError(
                code: "invalid_request",
                message: "remove requires modelId."
            )
        }
        let response = try await service.remove(modelID: modelId)
        try writer.result(response)
        return Task.isCancelled
    }

    private func finish(job: DownloadJobStatus) async throws -> Bool {
        if Task.isCancelled, !job.isTerminal {
            if let jobID = await service.cancelActive() {
                let waiter = Task.detached { [service, progress] in
                    await service.waitForTerminal(jobID: jobID, progress: progress)
                }
                if let terminal = await waiter.value {
                    try writer.result(terminal)
                    return true
                }
            }
            throw CancellationError()
        }
        try writer.result(job)
        return Task.isCancelled
    }

    /// Turn an error into exactly one frame. An interrupted command asks the
    /// manager to cancel, waits for the terminal snapshot (and the staging
    /// cleanup it performs), then reports that snapshot.
    private func finish(_ error: Error) async -> Int32 {
        if error is CancellationError || Task.isCancelled {
            if let jobID = await service.cancelActive() {
                let waiter = Task.detached { [service, progress] in
                    await service.waitForTerminal(jobID: jobID, progress: progress)
                }
                if let terminal = await waiter.value {
                    try? writer.result(terminal)
                } else {
                    writer.error(code: "cancelled", message: "The command was interrupted.")
                }
            } else {
                writer.error(code: "cancelled", message: "The command was interrupted.")
            }
            return 130
        }
        if let error = error as? RequestError {
            writer.error(code: error.code, message: error.message)
            return 2
        }
        if let error = error as? ModelsServiceError {
            writer.error(code: error.code, message: error.message)
            return 1
        }
        writer.error(
            code: "internal_error",
            message: "The model command failed: \(error)"
        )
        return 1
    }

    private func recommendationMode() throws -> RecommendationMode {
        guard let raw = request.recommendation else { return .automatic }
        guard let mode = RecommendationMode(rawValue: raw) else {
            throw RequestError(
                code: "invalid_request",
                message: "recommendation must be automatic, custom, or off."
            )
        }
        return mode
    }
}

@main
struct ModelsCommand {
    static func main() async {
        let writer = FrameWriter()
        let request: CommandRequest
        do {
            request = try readRequest()
        } catch let error as RequestError {
            writer.error(code: error.code, message: error.message)
            exit(2)
        } catch {
            writer.error(code: "invalid_request", message: "The request line is not valid JSON.")
            exit(2)
        }
        guard isValidStoreRoot(request.storeRoot) else {
            writer.error(
                code: "invalid_store_root",
                message: "The store root must be an absolute path."
            )
            exit(2)
        }

        let service: ModelsService
        do {
            service = try ModelsService(
                storeRoot: URL(fileURLWithPath: request.storeRoot, isDirectory: true)
            )
        } catch let error as ModelsServiceError {
            writer.error(code: error.code, message: error.message)
            exit(2)
        } catch {
            writer.error(code: "invalid_store_root", message: "The store root is unusable.")
            exit(2)
        }

        let signals = SignalSource()
        let runner = Runner(request: request, service: service, writer: writer)
        let work = Task { await runner.run() }
        let watcher = Task {
            var iterator = signals.stream.makeAsyncIterator()
            guard await iterator.next() != nil else { return }
            work.cancel()
            _ = await service.cancelActive()
        }
        let code = await work.value
        watcher.cancel()
        exit(code)
    }

    private static func readRequest() throws -> CommandRequest {
        guard let line = readLine(strippingNewline: true), !line.isEmpty else {
            throw RequestError(
                code: "invalid_request",
                message: "The request line is empty."
            )
        }
        guard line.utf8.count <= maximumRequestBytes else {
            throw RequestError(
                code: "request_too_large",
                message: "The request line is larger than 64 KiB."
            )
        }
        do {
            return try JSONDecoder().decode(CommandRequest.self, from: Data(line.utf8))
        } catch {
            throw RequestError(
                code: "invalid_request",
                message: "The request line must be a JSON object with a command and storeRoot."
            )
        }
    }
}
