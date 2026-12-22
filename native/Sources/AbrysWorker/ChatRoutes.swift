import Foundation
import HTTPTypes
import Hummingbird
import NIOCore
import AbrysModels

/// A chat body is small compared with model files. Reject oversized bodies
/// before JSON decoding.
let maximumChatRequestBytes = 1 * 1024 * 1024

func handleChatCompletion(
    request: Request,
    chat: ChatService
) async throws -> Response {
    let buffer: ByteBuffer
    do {
        buffer = try await request.body.collect(upTo: maximumChatRequestBytes)
    } catch {
        return try jsonResponse(
            status: .badRequest,
            body: ErrorEnvelope.invalidRequest(
                "The request body is too large or could not be read."
            )
        )
    }

    let body: ChatCompletionRequest
    do {
        body = try ChatCompletionRequest.parse(Data(buffer.readableBytesView))
    } catch let error as ChatRequestError {
        return try jsonResponse(
            status: .badRequest,
            body: ErrorEnvelope.invalidRequest(error.message)
        )
    } catch {
        return try jsonResponse(
            status: .badRequest,
            body: ErrorEnvelope.invalidRequest(
                "The request body is not valid for this endpoint."
            )
        )
    }

    switch await chat.start(body) {
    case .cancelled:
        throw CancellationError()
    case .rejected(let status, let error):
        return try jsonResponse(status: status, body: error)
    case .started(let start):
        if body.stream {
            return makeStreamingResponse(chat.streamSSE(start))
        }
        switch try await chat.complete(start) {
        case .completed(let completion):
            return try jsonResponse(status: .ok, body: completion)
        case .failed(let error):
            return try jsonResponse(status: .serviceUnavailable, body: error)
        }
    }
}

/// The body closure stops generation on success, failure, cancellation, and a
/// client write error. The producer never sends `[DONE]` on a failed stream.
func makeStreamingResponse(_ sse: SSEGeneration) -> Response {
    let headers: HTTPFields = [
        .contentType: "text/event-stream",
        .cacheControl: "no-cache",
    ]
    let body = ResponseBody { writer in
        var writeFailed = false
        do {
            for try await frame in sse.frames {
                try await writer.write(frame)
            }
        } catch {
            writeFailed = true
        }

        await sse.stop()

        if writeFailed {
            try? await writer.finish(nil)
        } else {
            try await writer.finish(nil)
        }
    }
    return Response(status: .ok, headers: headers, body: body)
}
