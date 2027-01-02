import CryptoKit
import Foundation
import CouchWatch

struct AlertPreferences: Codable, Equatable {
    var barking = true
    var whimperingAndHowling = true
    var areaIDs: Set<UUID> = []

    enum Event {
        case sound(DogSound.Kind)
        case entry(WatchArea)
    }

    func message(for event: Event, dogName: String) -> (category: String, body: String)? {
        let name = dogName.trimmingCharacters(in: .whitespacesAndNewlines)
        switch event {
        case .sound(let kind):
            guard !kind.isMessage, kind == .bark ? barking : whimperingAndHowling else { return nil }
            return (kind.rawValue, name.isEmpty ? "\(kind.title) detected" : "\(name) may be \(kind.title.lowercased()).")
        case .entry(let area):
            guard areaIDs.contains(area.id) else { return nil }
            let subject = name.isEmpty ? "Your dog" : name
            return (area.id.uuidString, "\(subject) entered \(area.name.prefix(60)).")
        }
    }
}

struct PushSubscription: Codable, Equatable, Sendable {
    let id: UUID
    let endpoint: String
    let receiver: Data
    let auth: Data
    let signingKey: Data
    var mutedUntil: Date? = nil
    var limitDogAlerts: Bool? = nil

    // RFC 8291, single aes128gcm record. The ephemeral agreement key is
    // independent of the VAPID signing key. Never send photos or audio.
    func encrypt(_ message: Data, sender: P256.KeyAgreement.PrivateKey = .init(),
                 salt: Data = SymmetricKey(size: .bits128).withUnsafeBytes({ Data($0) })) throws -> Data {
        guard message.count <= 3993, auth.count == 16, salt.count == 16 else { throw URLError(.badURL) }
        let receiverKey = try P256.KeyAgreement.PublicKey(x963Representation: receiver)
        let senderBytes = sender.publicKey.x963Representation
        let secret = try sender.sharedSecretFromKeyAgreement(with: receiverKey)
        let info = Data("WebPush: info\0".utf8) + receiver + senderBytes
        let input = secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: auth, sharedInfo: info, outputByteCount: 32)
        func derive(_ label: String, length: Int) -> SymmetricKey {
            HKDF<SHA256>.deriveKey(inputKeyMaterial: input, salt: salt,
                                   info: Data("Content-Encoding: \(label)\0".utf8), outputByteCount: length)
        }
        let nonce = try AES.GCM.Nonce(data: derive("nonce", length: 12).withUnsafeBytes { Data($0) })
        let box = try AES.GCM.seal(message + Data([2]), using: derive("aes128gcm", length: 16), nonce: nonce)
        let header = salt + Data([0, 0, 16, 0, 65]) + senderBytes
        return header + box.ciphertext + box.tag
    }
}

@MainActor final class WebPush: ObservableObject {
    typealias Transport = @MainActor (URLRequest) async throws -> Int
    private let deliver: Transport

    init(deliver: @escaping Transport = { request in
        let session = URLSession(configuration: .ephemeral, delegate: NoPushRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (_, response) = try await session.data(for: request)
        return (response as? HTTPURLResponse)?.statusCode ?? 0
    }) {
        self.deliver = deliver
    }

    private var key = P256.Signing.PrivateKey()
    private var authorization: (value: String, expires: Date)?
    private var pending: [UUID: Task<Void, Never>] = [:]
    private var lastTest: ContinuousClock.Instant?
    private var recent: [String: ContinuousClock.Instant] = [:]
    private var sessionID: UUID?
    @Published private(set) var subscription: PushSubscription?
    @Published private(set) var result: String?
    var onChange: ((PushSubscription?) -> Void)?
    var publicKey: String { Self.encode(key.publicKey.x963Representation) }

    @Published private var mutedSession: UUID?

    func muted(for session: UUID?, at now: Date = Date()) -> Bool {
        if let mutedSession, mutedSession == session { return true }
        return (subscription?.mutedUntil ?? .distantPast) > now
    }

    private func cancelPending() {
        for task in pending.values { task.cancel() }
        pending.removeAll()
        result = nil
    }

    func reset(restoring saved: PushSubscription? = nil) {
        cancelPending()
        mutedSession = nil
        lastTest = nil
        recent.removeAll()
        authorization = nil
        if let saved, let restored = try? P256.Signing.PrivateKey(rawRepresentation: saved.signingKey) {
            key = restored
            subscription = saved
        } else {
            key = P256.Signing.PrivateKey()
            subscription = nil
        }
    }

    func configure(_ request: Request, session: UUID? = nil, at date: Date = Date()) -> Response {
        guard request.headers["x-push-key"] == publicKey else { return Response(409) }
        switch request.path {
        case "/push/enable", "/push/check":
            guard let endpoint = request.headers["x-push-endpoint"], Self.appleURL(endpoint) != nil,
                  let receiver = request.headers["x-push-receiver"].flatMap(Self.decode), receiver.count == 65,
                  (try? P256.KeyAgreement.PublicKey(x963Representation: receiver)) != nil,
                  let auth = request.headers["x-push-auth"].flatMap(Self.decode), auth.count == 16 else {
                return Response(400)
            }
            if let subscription, subscription.endpoint == endpoint,
               subscription.receiver == receiver, subscription.auth == auth {
                return Response(204)
            }
            // Only an explicit repair of the current registration may replace it.
            // A stale dashboard must never overwrite a newer phone's subscription.
            guard request.path == "/push/enable",
                  request.headers["x-push-replace"] == subscription?.id.uuidString else { return Response(409) }
            let deadline = subscription?.mutedUntil
            cancelPending()
            subscription = PushSubscription(id: UUID(), endpoint: endpoint, receiver: receiver, auth: auth,
                                            signingKey: key.rawRepresentation, mutedUntil: deadline,
                                            limitDogAlerts: subscription?.limitDogAlerts)
            result = nil
            onChange?(subscription)
        case "/push/disable":
            reset()
            onChange?(nil)
        case "/push/limit":
            guard var target = subscription else { return Response(409) }
            guard let mode = request.headers["x-push-limit"], ["on", "off"].contains(mode) else { return Response(400) }
            target.limitDogAlerts = mode == "on"
            subscription = target
            onChange?(target)
        case "/push/mute":
            guard var target = subscription else { return Response(409) }
            let deadline: Date?
            let sessionToMute: UUID?
            switch request.headers["x-push-mute"] {
            case "15", "60":
                deadline = date.addingTimeInterval(request.headers["x-push-mute"] == "15" ? 900 : 3600)
                sessionToMute = nil
            case "session":
                // The watch token changes on resume. The session ID survives pauses.
                guard let session, request.headers["x-push-session"] == session.uuidString else { return Response(409) }
                deadline = nil
                sessionToMute = session
            case "off":
                deadline = nil
                sessionToMute = nil
            default: return Response(400)
            }
            cancelPending()
            mutedSession = sessionToMute
            if target.mutedUntil != deadline {
                target.mutedUntil = deadline
                subscription = target
                onChange?(target)
            }
        case "/push/test":
            guard subscription != nil, !muted(for: session, at: date) else { return Response(409) }
            let now = ContinuousClock.now
            guard lastTest.map({ $0.duration(to: now) >= .seconds(30) }) ?? true else { return Response(429) }
            lastTest = now
            result = "Test scheduled. Lock your iPhone now."
            send("Test notification received. Your iPhone can receive CouchWatch alerts.", test: true)
        default: return Response(404)
        }
        return Response(204)
    }

    static func decode(_ text: String) -> Data? {
        var padded = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while padded.count % 4 != 0 { padded += "=" }
        return Data(base64Encoded: padded)
    }

    private static func encode(_ bytes: Data) -> String {
        bytes.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private func credentials(now: Date) throws -> String {
        if let authorization, authorization.expires > now.addingTimeInterval(60) { return authorization.value }
        let expires = now.addingTimeInterval(12 * 3600)
        let header = Self.encode(Data(#"{"typ":"JWT","alg":"ES256"}"#.utf8))
        let claims: [String: Any] = [
            "aud": "https://web.push.apple.com",
            "exp": Int(expires.timeIntervalSince1970),
            "sub": "https://github.com/madamyk/CouchWatch"
        ]
        let token = header + "." + Self.encode(try JSONSerialization.data(withJSONObject: claims))
        let signature = try key.signature(for: Data(token.utf8))
        let value = "vapid t=" + token + "." + Self.encode(signature.rawRepresentation) + ", k=" + publicKey
        authorization = (value, expires)
        return value
    }

    private static func appleURL(_ endpoint: String) -> URL? {
        let prefix = "https://web.push.apple.com/"
        guard endpoint.hasPrefix(prefix), endpoint.utf8.count <= 2048,
              endpoint.count > prefix.count, let url = URL(string: endpoint),
              url.host == "web.push.apple.com", url.query == nil, url.fragment == nil else {
            return nil
        }
        return url
    }

    func makeRequest(for target: PushSubscription, body: String, now: Date = Date()) throws -> URLRequest {
        guard let url = Self.appleURL(target.endpoint) else { throw URLError(.badURL) }
        var request = URLRequest(url: url, timeoutInterval: 12)
        request.httpMethod = "POST"
        request.httpBody = try target.encrypt(Data(body.utf8))
        request.setValue("aes128gcm", forHTTPHeaderField: "Content-Encoding")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.setValue(try credentials(now: now), forHTTPHeaderField: "Authorization")
        request.setValue("60", forHTTPHeaderField: "TTL")
        request.setValue("high", forHTTPHeaderField: "Urgency")
        return request
    }

    func allow(_ category: String, session: UUID, now: ContinuousClock.Instant = .now) -> Bool {
        if sessionID != session {
            recent.removeAll()
            sessionID = session
        }
        recent = recent.filter { $0.value.duration(to: now) < .seconds(300) }
        if subscription?.limitDogAlerts == true && !recent.isEmpty { return false }
        if let last = recent[category], last.duration(to: now) < .seconds(60) { return false }
        recent[category] = now
        return true
    }

    func notify(_ event: AlertPreferences.Event, session: UUID, preferences: AlertPreferences, dogName: String) {
        guard subscription != nil, !muted(for: session),
              let alert = preferences.message(for: event, dogName: dogName),
              allow(alert.category, session: session) else { return }
        send(alert.body, test: false)
    }

    private var wasLowOnBattery = false

    func updateBattery(_ battery: MacBattery, session: UUID?) {
        guard battery.power != .unknown else { return }
        let lowOnBattery = battery.low && battery.power == .battery
        // Consume muted transitions too, so unmuting never replays an alert.
        defer { wasLowOnBattery = lowOnBattery }
        guard lowOnBattery, !wasLowOnBattery, subscription != nil, !muted(for: session) else { return }
        send("Mac battery low (\(battery.percent)%). Monitoring may stop if the Mac loses power.", test: false)
    }

    private func send(_ body: String, test: Bool) {
        guard let target = subscription else { return }
        let id = UUID()
        pending[id] = Task { [weak self] in
            defer { self?.pending[id] = nil }
            do {
                if test { try await Task.sleep(for: .seconds(10)) }
                try Task.checkCancellation()
                guard let request = try self?.makeRequest(for: target, body: body) else { return }
                guard let deliver = self?.deliver else { return }
                let code = try await deliver(request)
                guard !Task.isCancelled, let self, self.subscription?.id == target.id else { return }
                switch code {
                case 201:
                    if test { self.result = "Apple accepted the test. Check Notification Center on your iPhone." }
                case 404, 410:
                    self.reset()
                    self.onChange?(nil)
                    self.result = "Subscription expired. Enable notifications again."
                default:
                    self.result = "Apple rejected the notification (HTTP \(code))."
                    diagnostic(.connection, "Notification rejected · HTTP \(code)")
                }
            } catch {
                guard !Task.isCancelled else { return }
                self?.result = "Couldn’t send the notification. Check the Mac’s internet connection."
                diagnostic(.connection, "Couldn’t send notification")
            }
        }
    }

    deinit { for task in pending.values { task.cancel() } }
}

private final class NoPushRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
