import Foundation
import HTTPTypes
import Hummingbird
import NIOCore
import AbrysModels

/// An install body is a repository and a revision. Keep the bound small.
let maximumInstallRequestBytes = 64 * 1024

struct InstallModelRequest: Decodable, Sendable {
    let repository: String
    let revision: String
}

func handleHubSearch(
    request: Request,
    hub: HubModelService
) async -> Response {
    let query = queryValue("q", from: request) ?? ""
    let quantization = queryValue("quantization", from: request)
    let maxDownloadBytes: Int?
    if let raw = queryValue("maxDownloadBytes", from: request), !raw.isEmpty {
        guard let value = Int(raw), value > 0 else {
            return jsonError(
                status: .badRequest,
                body: ErrorEnvelope.invalidRequest(
                    "maxDownloadBytes must be a positive integer."
                )
            )
        }
        maxDownloadBytes = value
    } else {
        maxDownloadBytes = nil
    }

    do {
        let response = try await hub.search(
            query: query,
            quantization: quantization,
            maxDownloadBytes: maxDownloadBytes
        )
        return try jsonResponse(status: .ok, body: response)
    } catch let error as HubModelError {
        return hubErrorResponse(error)
    } catch {
        return jsonError(
            status: HTTPResponse.Status(code: 502, reasonPhrase: "Bad Gateway"),
            body: ErrorEnvelope.hubUnavailable("The Hugging Face Hub request failed.")
        )
    }
}

func handleHubInstall(
    request: Request,
    hub: HubModelService,
    manager: DownloadManager,
    runtime: ModelRuntime
) async -> Response {
    let buffer: ByteBuffer
    do {
        buffer = try await request.body.collect(upTo: maximumInstallRequestBytes)
    } catch {
        return jsonError(
            status: .badRequest,
            body: ErrorEnvelope.invalidRequest(
                "The request body is too large or could not be read."
            )
        )
    }

    let body: InstallModelRequest
    do {
        body = try JSONDecoder().decode(
            InstallModelRequest.self,
            from: Data(buffer.readableBytesView)
        )
    } catch {
        return jsonError(
            status: .badRequest,
            body: ErrorEnvelope.invalidRequest(
                "The request body must contain repository and revision strings."
            )
        )
    }

    let plan: PinnedModel
    do {
        plan = try await hub.installPlan(
            repository: body.repository,
            revision: body.revision
        )
    } catch let error as HubModelError {
        return hubErrorResponse(error)
    } catch {
        return jsonError(
            status: HTTPResponse.Status(code: 502, reasonPhrase: "Bad Gateway"),
            body: ErrorEnvelope.hubUnavailable("The Hugging Face Hub request failed.")
        )
    }

    switch await manager.start(model: plan) {
    case .started(let job), .active(let job):
        await runtime.register(model: plan)
        return encodedResponse(status: .accepted, body: job)
    case .installed(let job):
        await runtime.register(model: plan)
        return encodedResponse(status: .ok, body: job)
    case .insufficientDisk(let required, let available):
        return jsonError(
            status: HTTPResponse.Status(code: 507, reasonPhrase: "Insufficient Storage"),
            body: ErrorEnvelope.insufficientDisk(required: required, available: available)
        )
    case .invalidInstall:
        return jsonError(
            status: .conflict,
            body: ErrorEnvelope.make(
                code: "invalid_install",
                message: "The installed revision is invalid. Remove its files first."
            )
        )
    case .busy:
        return jsonError(status: .conflict, body: ErrorEnvelope.busy)
    case .unknownModel:
        return jsonError(status: .notFound, body: ErrorEnvelope.unknownModel)
    case .storeFailed:
        return jsonError(
            status: .internalServerError,
            body: ErrorEnvelope.storeError("The install metadata could not be written.")
        )
    }
}

func handleInstalledModels(
    manager: DownloadManager,
    runtime: ModelRuntime
) async -> Response {
    let snapshot = await runtime.snapshot()
    let catalog = await manager.modelCatalog(runtime: snapshot)
    let installed = catalog.models.filter { $0.diskState == .installed }
    do {
        return try jsonResponse(
            status: .ok,
            body: InstalledModelsResponse(models: installed)
        )
    } catch {
        return Response(status: .internalServerError)
    }
}

private func queryValue(_ name: String, from request: Request) -> String? {
    guard let query = request.uri.query,
           let components = URLComponents(string: "?\(query.replacingOccurrences(of: "+", with: "%20"))")
    else {
        return nil
    }
    return components.queryItems?.first(where: { $0.name == name })?.value
}

private func encodedResponse<T: Encodable>(status: HTTPResponse.Status, body: T) -> Response {
    do {
        return try jsonResponse(status: status, body: body)
    } catch {
        return Response(status: .internalServerError)
    }
}

private func jsonError(status: HTTPResponse.Status, body: ErrorEnvelope) -> Response {
    do {
        return try jsonResponse(status: status, body: body)
    } catch {
        return Response(status: .internalServerError)
    }
}

private func hubErrorResponse(_ error: HubModelError) -> Response {
    switch error {
    case .invalidQuery, .invalidRepository, .invalidRevision:
        return jsonError(status: .badRequest, body: ErrorEnvelope.invalidRequest(error.description))
    case .modelNotFound:
        return jsonError(
            status: .notFound,
            body: ErrorEnvelope.make(code: "model_not_found", message: error.description)
        )
    case .unsupportedModel:
        return jsonError(status: .badRequest, body: ErrorEnvelope.unsupportedModel(error.description))
    case .hubUnavailable:
        return jsonError(
            status: HTTPResponse.Status(code: 502, reasonPhrase: "Bad Gateway"),
            body: ErrorEnvelope.hubUnavailable(error.description)
        )
    }
}
