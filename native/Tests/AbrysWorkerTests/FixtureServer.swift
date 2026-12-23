import Foundation
import Network

/// A tiny loopback HTTP/1.1 server for offline download tests. It serves one
/// request per connection, then closes.
final class FixtureServer: @unchecked Sendable {
    struct Response: Sendable {
        let body: Data
        /// When set, the body is sent in 1 KiB chunks with this delay.
        let chunkDelayMilliseconds: Int?
    }

    enum ServerError: Error, CustomStringConvertible {
        case startup

        var description: String { "The fixture server did not start." }
    }

    private let listener: NWListener
    private var responses: [String: Response]
    private let queue = DispatchQueue(label: "abrys.fixture.server")
    private var connections: [NWConnection] = []
    private(set) var port: UInt16 = 0

    init(responses: [String: Response]) throws {
        self.responses = responses
        listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { [weak self] state in
            guard case .ready = state else { return }
            self?.port = self?.listener.port?.rawValue ?? 0
            ready.signal()
        }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success else {
            listener.cancel()
            throw ServerError.startup
        }
        guard port != 0 else {
            listener.cancel()
            throw ServerError.startup
        }
    }

    func stop() {
        listener.cancel()
        queue.sync {
            for connection in connections {
                connection.cancel()
            }
            connections.removeAll()
        }
    }

    func setResponse(_ response: Response, for path: String) {
        queue.sync {
            responses[path] = response
        }
    }

    private func accept(_ connection: NWConnection) {
        connections.append(connection)
        connection.start(queue: queue)
        receiveRequest(connection, buffer: Data())
    }

    private func receiveRequest(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) {
            [weak self] data, _, isComplete, error in
            guard let self else { return }
            if error != nil || isComplete {
                connection.cancel()
                return
            }
            var buffer = buffer
            if let data {
                buffer.append(data)
            }
            guard let headerEnd = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                self.receiveRequest(connection, buffer: buffer)
                return
            }
            let header = String(decoding: buffer[..<headerEnd.lowerBound], as: UTF8.self)
            let path = header
                .split(separator: "\r\n")
                .first?
                .split(separator: " ")
                .dropFirst()
                .first
                .map(String.init) ?? ""
            self.respond(connection, path: path)
        }
    }

    private func respond(_ connection: NWConnection, path: String) {
        // Hub API calls add query parameters; the fixture keys only the path.
        let lookup = path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? path
        let response = responses[lookup] ?? Response(
            body: Data("not found".utf8),
            chunkDelayMilliseconds: nil
        )
        let status = responses[lookup] == nil ? "404 Not Found" : "200 OK"
        let header = Data(
            "HTTP/1.1 \(status)\r\nContent-Type: application/octet-stream\r\nContent-Length: \(response.body.count)\r\nConnection: close\r\n\r\n".utf8
        )
        connection.send(content: header, completion: .contentProcessed { _ in
            guard let delay = response.chunkDelayMilliseconds else {
                connection.send(content: response.body, completion: .contentProcessed { _ in
                    connection.cancel()
                })
                return
            }
            self.sendSlowly(
                connection,
                body: response.body,
                offset: 0,
                delayMilliseconds: delay
            )
        })
    }

    private func sendSlowly(
        _ connection: NWConnection,
        body: Data,
        offset: Int,
        delayMilliseconds: Int
    ) {
        guard offset < body.count else {
            connection.cancel()
            return
        }
        let end = min(offset + 1024, body.count)
        let chunk = body[offset..<end]
        queue.asyncAfter(deadline: .now() + .milliseconds(delayMilliseconds)) {
            connection.send(content: chunk, completion: .contentProcessed { error in
                guard error == nil else {
                    connection.cancel()
                    return
                }
                self.sendSlowly(
                    connection,
                    body: body,
                    offset: end,
                    delayMilliseconds: delayMilliseconds
                )
            })
        }
    }
}
