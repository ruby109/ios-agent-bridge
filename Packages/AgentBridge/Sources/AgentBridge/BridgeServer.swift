#if DEBUG
import Foundation
import Network

/// Minimal HTTP/1.1 server on Network.framework. One request per connection, then close.
final class BridgeServer {
    typealias Handler = (_ method: String, _ path: String, _ body: Data) async -> (status: Int, json: Any)

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "AgentBridge.server")
    private let handler: Handler

    init(handler: @escaping Handler) { self.handler = handler }

    func start(port: UInt16) throws {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        let listener = try NWListener(using: params)
        listener.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: print("[AgentBridge] listening on http://127.0.0.1:\(port)")
            case .failed(let err): print("[AgentBridge] listener failed: \(err)")
            default: break
            }
        }
        listener.start(queue: queue)
        self.listener = listener
    }

    func stop() { listener?.cancel(); listener = nil }

    private func accept(_ conn: NWConnection) {
        conn.start(queue: queue)
        receive(conn, buffer: Data())
    }

    private func receive(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let req = Self.parse(buffer) {
                Task {
                    let (status, json) = await self.handler(req.method, req.path, req.body)
                    self.send(conn, status: status, json: json)
                }
            } else if isComplete || error != nil || buffer.count > 4 << 20 {
                conn.cancel()
            } else {
                self.receive(conn, buffer: buffer)
            }
        }
    }

    /// Returns nil until headers + Content-Length bytes of body have arrived.
    private static func parse(_ data: Data) -> (method: String, path: String, body: Data)? {
        guard let sep = data.range(of: Data("\r\n\r\n".utf8)),
              let head = String(data: data[..<sep.lowerBound], encoding: .utf8) else { return nil }
        let lines = head.components(separatedBy: "\r\n")
        let parts = lines.first?.split(separator: " ") ?? []
        guard parts.count >= 2 else { return nil }
        var length = 0
        for line in lines.dropFirst() {
            let kv = line.split(separator: ":", maxSplits: 1)
            if kv.count == 2, kv[0].trimmingCharacters(in: .whitespaces).lowercased() == "content-length" {
                length = Int(kv[1].trimmingCharacters(in: .whitespaces)) ?? 0
            }
        }
        let body = data[sep.upperBound...]
        guard body.count >= length else { return nil }
        return (String(parts[0]).uppercased(), String(parts[1]), Data(body.prefix(length)))
    }

    private func send(_ conn: NWConnection, status: Int, json: Any) {
        let body = (try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys, .withoutEscapingSlashes]))
            ?? Data("{\"ok\":false,\"error\":\"encode failed\"}".utf8)
        let reason = [200: "OK", 400: "Bad Request", 404: "Not Found"][status] ?? "Error"
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        head += "Content-Type: application/json; charset=utf-8\r\n"
        head += "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        conn.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in conn.cancel() })
    }
}
#endif
