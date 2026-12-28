import Foundation
import Network

// A deliberately small HTTP/1.1 endpoint behind Serve. One request per
// connection, no uploads, pipelining, chunked bodies or filesystem routing.
struct Request {
    let method: String
    let path: String
    let headers: [String: String]

    init?(_ bytes: Data) {
        guard bytes.count <= 16384, bytes.suffix(4) == Data("\r\n\r\n".utf8),
              let text = String(data: bytes.dropLast(4), encoding: .utf8) else { return nil }
        let lines = text.components(separatedBy: "\r\n")
        let first = lines[0].components(separatedBy: " ")
        guard first.count == 3, first[2] == "HTTP/1.1", ["GET","HEAD","POST"].contains(first[0]),
              first[1].first == "/", first[1].utf8.allSatisfy({ (33...126).contains($0) }) else { return nil }
        method = first[0]
        path = first[1]
        var fields: [String:String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":"), colon != line.startIndex,
                  line.utf8.allSatisfy({ $0 >= 32 && $0 != 127 }) else { return nil }
            let key = line[..<colon].lowercased()
            guard key.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }),
                  fields[key] == nil else { return nil }
            fields[key] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        guard fields["transfer-encoding"] == nil, fields["content-length"] ?? "0" == "0" else { return nil }
        headers = fields
    }
}

struct Response {
    var status: Int
    var data: Data
    var type: String
    var fields: [String:String] = [:]

    init(_ status: Int = 200, _ data: Data = Data(), _ type: String = "text/plain") {
        self.status = status
        self.data = data
        self.type = type
    }

    static func json(_ value: [String:Any]) -> Response {
        guard let data = try? JSONSerialization.data(withJSONObject: value) else { return Response(500) }
        return Response(200, data, "application/json")
    }

    func bytes(head: Bool = false) -> Data {
        var lines = [
            "HTTP/1.1 \(status) \(status == 200 ? "OK" : "Response")",
            "Content-Length: \(data.count)", "Content-Type: \(type)", "Connection: close",
            "Cache-Control: no-store, private", "X-Content-Type-Options: nosniff",
            "Referrer-Policy: no-referrer", "Cross-Origin-Resource-Policy: same-origin",
            "Content-Security-Policy: default-src 'self'; img-src 'self' blob:; frame-ancestors 'none'; base-uri 'none'; object-src 'none'; form-action 'self'"
        ]
        for (key,value) in fields { lines.append("\(key): \(value)") }
        var result = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        if !head { result.append(data) }
        return result
    }

    // Safari can request the beginning of a fragmented MP4 to probe it.
    func ranged(_ range: String?) -> Response {
        guard let range else { return self }
        var invalid = Response(416)
        invalid.fields["Content-Range"] = "bytes */\(data.count)"
        let numbers = range.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        guard range.hasPrefix("bytes="), numbers.count == 2, !data.isEmpty else { return invalid }
        let start: Int, end: Int
        if numbers[0].isEmpty {
            guard let suffix = Int(numbers[1]), suffix > 0 else { return invalid }
            start = max(0, data.count - suffix)
            end = data.count - 1
        } else {
            guard let offset = Int(numbers[0]), offset >= 0, offset < data.count else { return invalid }
            start = offset
            end = numbers[1].isEmpty ? data.count - 1 : min(Int(numbers[1]) ?? -1, data.count - 1)
        }
        guard end >= start else { return invalid }
        var result = Response(206, data.subdata(in: start..<(end + 1)), type)
        result.fields["Content-Range"] = "bytes \(start)-\(end)/\(data.count)"
        result.fields["Accept-Ranges"] = "bytes"
        return result
    }
}

@MainActor protocol DashboardServer: AnyObject {
    var port: NWEndpoint.Port? { get }
    func start(_ changed: @escaping (Bool) -> Void)
    func stop()
}

@MainActor final class LoopbackServer: DashboardServer {
    private let listener: NWListener
    var port: NWEndpoint.Port? { listener.port }
    private var connections: [ObjectIdentifier:NWConnection] = [:]
    private let handle: (Request) -> Response
    private var stopped = false

    init(port: NWEndpoint.Port = 8080, handle: @escaping (Request) -> Response) throws {
        self.handle = handle
        let config = NWParameters.tcp
        config.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: port)
        listener = try NWListener(using: config)
    }

    func start(_ changed: @escaping (Bool) -> Void) {
        listener.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                guard let self, !self.stopped else { return }
                switch state {
                case .ready: changed(true)
                case .failed, .waiting: self.stop(); changed(false)
                default: break
                }
            }
        }
        listener.newConnectionHandler = { [weak self] client in
            MainActor.assumeIsolated {
                guard let self, !self.stopped, self.connections.count < 24,
                      case .hostPort(.ipv4(let ip), _) = client.endpoint, ip.rawValue == IPv4Address.loopback.rawValue else {
                    client.cancel()
                    return
                }
                let id = ObjectIdentifier(client)
                self.connections[id] = client
                client.start(queue: .main)
                DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self, weak client] in
                    guard let client else { return }
                    self?.close(client)
                }
                self.receive(client, Data())
            }
        }
        listener.start(queue: .main)
    }

    func stop() {
        stopped = true
        listener.cancel()
        for client in connections.values { client.cancel() }
        connections.removeAll()
    }

    private func close(_ client: NWConnection) {
        connections.removeValue(forKey: ObjectIdentifier(client))
        client.cancel()
    }

    private func receive(_ client: NWConnection, _ buffer: Data) {
        client.receive(minimumIncompleteLength: 1, maximumLength: 16384 - buffer.count) {
            [weak self] chunk, _, complete, error in
            MainActor.assumeIsolated {
                guard let self, self.connections[ObjectIdentifier(client)] != nil else { return }
                guard error == nil, let chunk, !chunk.isEmpty else { self.close(client); return }
                let data = buffer + chunk
                if !complete && data.count < 16384 && data.range(of: Data("\r\n\r\n".utf8)) == nil {
                    self.receive(client, data)
                    return
                }
                let request = Request(data)
                let response = request.map(self.handle) ?? Response(400)
                client.send(content: response.bytes(head: request?.method == "HEAD"), completion: .contentProcessed {
                    [weak self] _ in MainActor.assumeIsolated { self?.close(client) }
                })
            }
        }
    }
}
