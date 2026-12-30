import Foundation
import CryptoKit

struct Access {
    let host: String
    let httpsPort: UInt16
    let login: String
    private(set) var code: String?
    private var scanToken: String?
    private var attempts = 0
    private var expires = ContinuousClock.now
    private(set) var pairing: SavedPairing?
    private var refreshAfter = ContinuousClock.now
    private(set) var csrf: String?
    private static let name = "__Host-DogCam"

    init?(host: String, login: String, httpsPort: UInt16 = 443) {
        let host = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let login = login.trimmingCharacters(in: .whitespacesAndNewlines)
        guard httpsPort > 0, host.hasSuffix(".ts.net"), host.count <= 253,
              host.components(separatedBy: ".").count >= 4,
              host.components(separatedBy: ".").allSatisfy({ label in
                  (1...63).contains(label.count) && label.first != "-" && label.last != "-" &&
                  label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
              }), !login.isEmpty, login.utf8.allSatisfy({ (33...126).contains($0) }) else { return nil }
        self.host = host
        self.httpsPort = httpsPort
        self.login = login
    }

    private var authority: String { httpsPort == 443 ? host : "\(host):\(httpsPort)" }
    private var origin: String { "https://" + authority }
    var dashboardURL: String { origin + "/" }
    var pairingURL: String? { scanToken.map { dashboardURL + "#pair=" + $0 } }
    var remainingSeconds: Int {
        guard code != nil else { return 0 }
        let left = ContinuousClock.now.duration(to: expires).components
        return max(0, Int(left.seconds) + (left.attoseconds > 0 ? 1 : 0))
    }

    mutating func issue(now: ContinuousClock.Instant = .now) {
        code = String(Int.random(in: 10000000...99999999))
        scanToken = token().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        attempts = 5
        expires = now + .seconds(120)
    }

    mutating func expire(now: ContinuousClock.Instant = .now) {
        if now >= expires || attempts <= 0 { code = nil; scanToken = nil }
    }

    func accepts(_ r: Request) -> Bool {
        guard r.headers["host"]?.lowercased() == authority,
              r.headers["tailscale-user-login"] == login else { return false }
        if r.method == "POST" { return r.headers["origin"] == origin }
        return true
    }

    private func token() -> String {
        Data((0..<32).map { _ in UInt8.random(in: .min ... .max) }).base64EncodedString()
    }

    mutating func pair(_ r: Request, now: ContinuousClock.Instant = .now) -> Response {
        expire(now: now)
        guard accepts(r), r.method == "POST", r.path == "/pair",
              let code, let scanToken else { return Response(403) }
        attempts -= 1
        guard r.headers["x-pair-code"] == code || r.headers["x-pair-token"] == scanToken else {
            expire(now: now)
            return Response(403)
        }
        self.scanToken = nil
        self.code = nil
        let session = token()
        pairing = SavedPairing(id: UUID(), host: host, login: login,
                              verifier: Data(SHA256.hash(data: Data(session.utf8))), httpsPort: httpsPort)
        csrf = token()
        var response = Response(204)
        response.fields["Set-Cookie"] = persistentCookie(session)
        refreshAfter = now + .seconds(86400)
        return response
    }

    mutating func restore(_ saved: SavedPairing) -> Bool {
        guard saved.host == host, saved.login == login, (saved.httpsPort ?? 443) == httpsPort,
              saved.verifier.count == SHA256.byteCount else { return false }
        pairing = saved
        csrf = token()
        code = nil
        scanToken = nil
        refreshAfter = .now
        return true
    }

    private func persistentCookie(_ session: String) -> String {
        "\(Self.name)=\(session); Path=/; Secure; HttpOnly; SameSite=Strict; Max-Age=31536000"
    }

    private func verifiedCookie(_ request: Request) -> String? {
        guard let pairing, let header = request.headers["cookie"] else { return nil }
        let prefix = Self.name + "="
        for field in header.split(separator: ";") {
            let part = field.trimmingCharacters(in: .whitespaces)
            guard part.hasPrefix(prefix) else { continue }
            let value = String(part.dropFirst(prefix.count))
            guard value.utf8.count == 44,
                  Data(SHA256.hash(data: Data(value.utf8))) == pairing.verifier else { return nil }
            return value
        }
        return nil
    }

    mutating func renewCookie(_ request: Request, now: ContinuousClock.Instant = .now) -> String? {
        guard now >= refreshAfter, request.method == "GET", request.path == "/status",
              accepts(request), let value = verifiedCookie(request) else { return nil }
        refreshAfter = now + .seconds(86400)
        return persistentCookie(value)
    }

    func authorized(_ r: Request) -> Bool {
        guard accepts(r), let csrf, verifiedCookie(r) != nil else { return false }
        return r.method != "POST" || r.headers["x-csrf"] == csrf
    }
}
