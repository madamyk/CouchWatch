import Foundation
import Network

// A deliberately small HTTP/1.1 endpoint behind Serve. One request per
// connection. Only the two message endpoints accept bounded, fixed-length bodies.
struct Request {
    let method: String
    let path: String
    let headers: [String: String]
    let body: Data

    struct Head {
        let method: String
        let path: String
        let headers: [String:String]
        let length: Int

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
            guard fields["transfer-encoding"] == nil, fields["content-encoding"] == nil else { return nil }
            let raw = fields["content-length"] ?? "0"
            if method == "POST", path == "/talk-video" {
                guard fields["content-type"] == "video/mp4",
                      let size = Int(raw), String(size) == raw, (12...VideoMessage.maxBytes).contains(size) else { return nil }
                length = size
            } else if method == "POST", path == "/talk" {
                guard fields["content-type"] == "application/octet-stream",
                      let size = Int(raw), String(size) == raw, VoiceMessage.valid(bytes: size) else { return nil }
                length = size
            } else {
                guard raw == "0" else { return nil }
                length = 0
            }
            headers = fields
        }
    }

    // Check an upload with the same authenticated, bodyless command used
    // before opening the camera. The complete POST is checked again on arrival.
    init?(checkingUpload head: Head) {
        guard head.method == "POST", head.path == "/talk-video" else { return nil }
        method = head.method
        path = "/talk-video-check"
        var fields = head.headers
        fields["content-length"] = "0"
        headers = fields
        body = Data()
    }

    init?(_ bytes: Data) {
        guard let boundary = bytes.range(of: Data("\r\n\r\n".utf8))?.upperBound,
              let head = Head(bytes.prefix(upTo: boundary)) else { return nil }
        self.init(head, body: Data(bytes[boundary...]))
    }

    init?(_ head: Head, body: Data) {
        guard body.count == head.length else { return nil }
        method = head.method
        path = head.path
        headers = head.headers
        self.body = body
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

/// A pairing has separate allowances for reports, media and controls.
/// Unknown URLs share a budget, so a client cannot create unbounded keys.
struct RequestBudget {
    private struct Bucket {
        var credit: Double
        var last: ContinuousClock.Instant
    }
    private var buckets: [String: Bucket] = [:]

    mutating func admit(_ request: Request, at now: ContinuousClock.Instant = .now) -> Bool {
        let path = request.path
        let key: String, rate: Double
        if request.method == "POST", ["/disarm", "/pause", "/end", "/return-to-standby",
                                      "/standby/end", "/standby/new"].contains(path) {
            key = "stop"; rate = 8
        } else if request.method == "POST" {
            key = "control"; rate = 12
        } else if path == "/status" || path == "/history" || path.hasPrefix("/session/") {
            key = "reports"; rate = 6
        } else {
            key = "media"; rate = 48
        }
        let capacity = rate * 2
        var bucket = buckets[key] ?? Bucket(credit: capacity, last: now)
        let elapsed = bucket.last.duration(to: now).components
        bucket.credit = min(capacity, bucket.credit + rate * (Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18))
        bucket.last = now
        let permitted = bucket.credit >= 1
        if permitted { bucket.credit -= 1 }
        buckets[key] = bucket
        return permitted
    }
}

@MainActor final class LoopbackServer: DashboardServer {
    typealias Handler = @MainActor (Request) async -> Response
    private let pool: SocketPool
    var port: NWEndpoint.Port? { pool.listener.port }
    init(port: NWEndpoint.Port = 8080, handle: @escaping Handler) throws {
        pool = try SocketPool(port: port, handle: handle)
    }
    func start(_ changed: @escaping (Bool) -> Void) { pool.start(changed) }
    func stop() { pool.stop() }
}

/// All socket state, framing, timeouts and response bytes live on this queue.
/// Only validated, bounded requests cross to the control actor.
private final class SocketPool: @unchecked Sendable {
    private let queue = DispatchQueue(label: "CouchWatch.http", qos: .userInitiated)
    let listener: NWListener
    private var connections: [ObjectIdentifier:NWConnection] = [:]
    private var videoUploads = Set<ObjectIdentifier>()
    private var jobs: [ObjectIdentifier:Task<Void, Never>] = [:]
    private let handle: LoopbackServer.Handler
    private var stopped = false
    private var budget = RequestBudget()

    init(port: NWEndpoint.Port, handle: @escaping LoopbackServer.Handler) throws {
        self.handle = handle
        let config = NWParameters.tcp
        config.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: port)
        listener = try NWListener(using: config)
    }

    func start(_ changed: @escaping (Bool) -> Void) {
        listener.stateUpdateHandler = { [weak self] state in
            guard let self, !self.stopped else { return }
            switch state {
            case .ready: DispatchQueue.main.async { changed(true) }
            case .failed, .waiting:
                self.shutdown()
                DispatchQueue.main.async { changed(false) }
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] client in
            guard let self, !self.stopped, self.connections.count < 24,
                  case .hostPort(.ipv4(let ip), _) = client.endpoint, ip.rawValue == IPv4Address.loopback.rawValue else {
                client.cancel()
                return
            }
            self.connections[ObjectIdentifier(client)] = client
            client.start(queue: self.queue)
            self.queue.asyncAfter(deadline: .now() + 8) { [weak self, weak client] in
                if let client, self?.videoUploads.contains(ObjectIdentifier(client)) == false { self?.close(client) }
            }
            self.receive(client, Incoming())
        }
        listener.start(queue: queue)
    }

    func stop() { queue.async { self.shutdown() } }

    private func shutdown() {
        stopped = true
        listener.cancel()
        for client in connections.values { close(client) }
    }

    private func close(_ client: NWConnection) {
        let id = ObjectIdentifier(client)
        connections[id] = nil
        videoUploads.remove(id)
        jobs.removeValue(forKey: id)?.cancel()
        client.cancel()
    }

    // One accumulator per connection, confined to queue. Avoid copying a
    // multi-megabyte upload each time Network delivers another fragment.
    private final class Incoming: @unchecked Sendable {
        var head: Request.Head?
        var data = Data()
    }

    private func receive(_ client: NWConnection, _ input: Incoming) {
        let remaining = (input.head?.length ?? 16384) - input.data.count
        let minimum = input.head == nil ? 1 : min(remaining, 32768)
        client.receive(minimumIncompleteLength: minimum, maximumLength: remaining) {
            [weak self] chunk, _, complete, error in
            guard let self, self.connections[ObjectIdentifier(client)] != nil else { return }
            guard error == nil, let chunk, !chunk.isEmpty else { self.close(client); return }
            input.data.append(chunk)
            if input.head == nil {
                guard let end = input.data.range(of: Data("\r\n\r\n".utf8))?.upperBound else {
                    if !complete && input.data.count < 16384 { self.receive(client, input) }
                    else { self.reply(client, nil) }
                    return
                }
                guard let header = Request.Head(input.data.prefix(upTo: end)) else {
                    self.reply(client, nil)
                    return
                }
                input.head = header
                input.data = Data(input.data[end...])
                if let check = Request(checkingUpload: header) {
                    self.authorizeVideo(client, check, input, complete)
                    return
                }
                input.data.reserveCapacity(header.length)
            }
            self.readBody(client, input, complete)
        }
    }

    private func authorizeVideo(_ client: NWConnection, _ check: Request, _ input: Incoming, _ complete: Bool) {
        guard budget.admit(check) else { send(client, Response(429)); return }
        let id = ObjectIdentifier(client)
        jobs[id] = Task { @MainActor [weak self, handle, queue] in
            guard !Task.isCancelled else { return }
            let response = await handle(check)
            queue.async { [weak self] in
                guard let self, self.connections[id] === client, let header = input.head else { return }
                self.jobs[id] = nil
                guard response.status == 204 else { self.send(client, response); return }
                guard self.videoUploads.count < 2 else { self.send(client, Response(429)); return }
                self.videoUploads.insert(id)
                self.queue.asyncAfter(deadline: .now() + 25) { [weak self, weak client] in
                    if let client { self?.close(client) }
                }
                input.data.reserveCapacity(header.length)
                self.readBody(client, input, complete)
            }
        }
    }

    private func readBody(_ client: NWConnection, _ input: Incoming, _ complete: Bool) {
        guard let head = input.head else { reply(client, nil); return }
        if input.data.count < head.length && !complete {
            receive(client, input)
        } else {
            reply(client, Request(head, body: input.data))
        }
    }

    private func reply(_ client: NWConnection, _ request: Request?) {
        guard let request else { send(client, Response(400)); return }
        guard budget.admit(request), request.method == "POST" || jobs.count < 20 else {
            send(client, Response(429))
            return
        }
        let id = ObjectIdentifier(client)
        jobs[id] = Task { @MainActor [weak self, handle, queue] in
            guard !Task.isCancelled else { return }
            let response = await handle(request)
            guard !Task.isCancelled else { return }
            queue.async { [weak self] in
                guard let self, self.connections[id] === client else { return }
                self.send(client, response, head: request.method == "HEAD")
            }
        }
    }

    private func send(_ client: NWConnection, _ response: Response, head: Bool = false) {
        client.send(content: response.bytes(head: head), completion: .contentProcessed {
            [weak self] _ in self?.close(client)
        })
    }
}
