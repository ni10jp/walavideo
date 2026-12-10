import Foundation
import Network

enum WalavideoChatGPTCallback {
    private static let host = "127.0.0.1"
    private static let path = "/auth/callback"

    static func authorize(state: String, openAuthorization: @escaping @Sendable (String) throws -> Void)
        async throws -> (code: String, clientID: String?, redirectURI: String) {
        let listener = try NetworkListener(using: .parameters { TCP() }
            .localEndpoint(.hostPort(host: .init(host), port: .any)))
        let (callbacks, continuation) = AsyncThrowingStream<URLComponents, any Error>.makeStream(bufferingPolicy: .bufferingOldest(1))
        listener.onStateUpdate { listener, status in
            switch status {
            case .ready:
                do {
                    guard let port = listener.port else { throw URLError(.cannotConnectToHost) }
                    try openAuthorization(redirectURI(port))
                } catch {
                    continuation.finish(throwing: error)
                }
            case .failed(let error):
                continuation.finish(throwing: error)
            default:
                break
            }
        }

        return try await withThrowingTaskGroup(of: URLComponents.self) { group in
            group.addTask {
                try await listener.run { connection in
                    guard let callback = try? await readCallback(connection),
                          let items = callback.queryItems,
                          items.filter({ $0.name == "state" }).map(\.value) == [state] else {
                        try? await sendStatus("400 Bad Request", to: connection)
                        return
                    }
                    try? await sendCompletion(to: connection)
                    continuation.yield(callback)
                    continuation.finish()
                }
                throw CancellationError()
            }
            group.addTask {
                var iterator = callbacks.makeAsyncIterator()
                guard let callback = try await iterator.next() else { throw CancellationError() }
                return callback
            }
            group.addTask {
                try await Task.sleep(for: .seconds(300))
                throw URLError(.timedOut)
            }
            defer { group.cancelAll() }
            guard let callback = try await group.next(), let port = listener.port else {
                throw CancellationError()
            }
            let items = callback.queryItems ?? []
            if items.contains(where: { $0.name == "error" && $0.value == "access_denied" }) {
                throw CancellationError()
            }
            let codes = items.filter { $0.name == "code" }
            let clientIDs = items.filter { $0.name == "client_id" }
            guard !items.contains(where: { $0.name == "error" }),
                  codes.count == 1, let code = codes.first?.value, !code.isEmpty, clientIDs.count <= 1 else {
                throw URLError(.userAuthenticationRequired)
            }
            return (code, clientIDs.first?.value, redirectURI(port))
        }
    }

    private static func redirectURI(_ port: NWEndpoint.Port) -> String {
        "http://\(host):\(port.rawValue)\(path)"
    }

    private static func readCallback(_ connection: NetworkConnection<TCP>) async throws -> URLComponents {
        // The callback is a single HTTP GET. Read its request line across TCP segments.
        let lineEnd = Data([13, 10])
        var data = Data()
        while data.range(of: lineEnd) == nil, data.count < 8_192 {
            let chunk = try await connection.receive(atMost: 8_192 - data.count).content
            guard !chunk.isEmpty else { throw URLError(.badServerResponse) }
            data.append(chunk)
        }
        guard let end = data.range(of: lineEnd)?.lowerBound,
              let line = String(data: data[..<end], encoding: .utf8) else {
            throw URLError(.badServerResponse)
        }
        let fields = line.split(separator: " ")
        guard fields.count == 3, fields[0] == "GET", fields[2] == "HTTP/1.1",
              let components = URLComponents(string: String(fields[1])),
              components.host == nil, components.scheme == nil, components.percentEncodedPath == path else {
            throw URLError(.badServerResponse)
        }
        return components
    }

    private static func sendCompletion(to connection: NetworkConnection<TCP>) async throws {
        let body = Data("<!doctype html><html><head><meta charset=\"utf-8\"></head><body><script>window.close();</script></body></html>".utf8)
        let header = "HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\n\r\n"
        try await connection.send(Data(header.utf8) + body, endOfStream: true)
    }

    private static func sendStatus(_ status: String, to connection: NetworkConnection<TCP>) async throws {
        let response = "HTTP/1.1 \(status)\r\nConnection: close\r\nContent-Length: 0\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\n\r\n"
        try await connection.send(Data(response.utf8), endOfStream: true)
    }
}
