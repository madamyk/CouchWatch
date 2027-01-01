import AppKit
import Network
import Foundation
import XCTest
import CryptoKit
import CouchWatch
@testable import CouchWatchApp

// Always called on PairingStore's serial queue.
final class TestStorage: PairingStorage, @unchecked Sendable {
    private var item: SavedPairing?
    private let failDelete: Bool
    private let failSave: Bool

    init(failDelete: Bool = false, failSave: Bool = false) {
        self.failDelete = failDelete
        self.failSave = failSave
    }

    func read() throws -> SavedPairing? { item }
    func write(_ value: SavedPairing?) throws {
        if value == nil ? failDelete : failSave { throw CocoaError(.fileWriteNoPermission) }
        item = value
    }
}

@MainActor final class PairingTests: XCTestCase {
    let host = "mac.home.ts.net"
    let login = "me@example.org"

    private func request(_ endpoint: String, _ fields: [String: String] = [:]) throws -> Request {
        let headers = ["Host":host, "Tailscale-User-Login":login, "Origin":"https://" + host]
            .merging(fields) { _, rhs in rhs }
        let text = endpoint + " HTTP/1.1\r\n" + headers.map { "\($0): \($1)\r\n" }.joined() + "\r\n"
        return try XCTUnwrap(Request(Data(text.utf8)))
    }

    private func pair(_ remote: Remote) async throws -> String {
        let code = try XCTUnwrap(remote.access?.code)
        let result = remote.respond(try request("POST /pair", ["X-Pair-Code":code]))
        XCTAssertEqual(result.status, 204)
        let header = try XCTUnwrap(result.fields["Set-Cookie"])
        XCTAssertTrue(header.contains("Path=/; Secure; HttpOnly; SameSite=Strict; Max-Age=31536000"))
        for _ in 0..<100 where remote.savingPairing { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(remote.savingPairing)
        return header.components(separatedBy: ";")[0]
    }

    private func start(_ store: PairingStore, watch: SimulatedWatch? = nil) async throws -> Remote {
        let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources")
        let remote = Remote(pairings: store, resourceURL: resources, makeServer: { _, _ in TestListener() })
        remote.monitor = watch
        remote.enable(host: host, login: login)
        for _ in 0..<100 where remote.starting { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(remote.listening, remote.message ?? "No listener")
        return remote
    }

    func testStandbyOnAnAlreadyOpenDashboardAfterUpgrade() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let remote = try await start(PairingStore(defaults: defaults, storage: TestStorage()))
        let camera = SimulatedCamera()
        let monitor = Monitor(defaults: defaults, history: try History(path: ":memory:"),
                              camera: camera, remote: remote)
        defer { monitor.stop(); remote.disable() }
        let cookie = try await pair(remote)
        try await camera.preparePreview(monitor)
        await monitor.enableStandby()
        func status(version: String? = nil) throws -> [String:Any] {
            var fields = ["Cookie":cookie]
            fields["X-Dashboard-Version"] = version
            let response = remote.respond(try request("GET /status", fields))
            return try XCTUnwrap(JSONSerialization.jsonObject(with: response.data) as? [String:Any])
        }
        let old = try status()
        XCTAssertTrue(remote.dashboardNeedsReload)
        XCTAssertEqual(old["observation"] as? String, "Standby · Reload this page to start")
        let current = try XCTUnwrap(old["dashboardVersion"] as? String)
        let page = String(decoding: remote.respond(try request("GET /")).data, as: UTF8.self)
        XCTAssertTrue(page.contains("Start monitoring"))
        XCTAssertFalse(page.contains("Start camera preview"))
        XCTAssertFalse(page.contains("id=\"zones\""))
        for file in DashboardAssets.scripts + ["style.css"] {
            let url = "/" + file + "?v=" + current
            XCTAssertTrue(page.contains(url))
            let resource = remote.respond(try request("GET " + url))
            XCTAssertEqual(resource.status, 200)
            XCTAssertFalse(resource.data.isEmpty)
        }
        let updated = try status(version: current)
        XCTAssertFalse(remote.dashboardNeedsReload)
        XCTAssertEqual(updated["observation"] as? String, "Ready to start")
        XCTAssertNotNil(updated["standby"] as? String)
        XCTAssertEqual(updated["startingWatch"] as? Bool, false)
        XCTAssertEqual(monitor.phase, .idle)
        XCTAssertNil(monitor.image)
        XCTAssertNil(remote.live)
    }

    func testHomeScreenIconIsAvailableBeforePairing() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let watch = SimulatedWatch()
        let remote = try await start(PairingStore(defaults: defaults, storage: TestStorage()), watch: watch)
        let page = remote.respond(try request("GET /"))
        XCTAssertTrue(String(decoding: page.data, as: UTF8.self).contains("rel=\"apple-touch-icon\""))
        let icon = remote.respond(try request("GET /apple-touch-icon.png"))
        XCTAssertEqual(icon.status, 200)
        XCTAssertEqual(icon.type, "image/png")
        XCTAssertTrue(icon.data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]))
        let first = "/apple-touch-icon.png?v=FD90BC"
        XCTAssertTrue(String(decoding: page.data, as: UTF8.self).contains(first))
        XCTAssertEqual(remote.respond(try request("GET " + first)).data, icon.data)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: icon.data))
        XCTAssertEqual(bitmap.pixelsWide, 180)
        XCTAssertEqual(bitmap.pixelsHigh, 180)
        XCTAssertFalse(bitmap.hasAlpha)
        watch.accentRGB = 0x203664
        let updated = "/apple-touch-icon.png?v=203664"
        let newPage = remote.respond(try request("GET /"))
        XCTAssertTrue(String(decoding: newPage.data, as: UTF8.self).contains(updated))
        let blue = remote.respond(try request("GET " + updated))
        XCTAssertEqual(blue.type, "image/png")
        XCTAssertNotEqual(blue.data, icon.data)
        XCTAssertEqual(remote.respond(try request("GET " + first)).data, blue.data)
        XCTAssertEqual(remote.respond(try request("GET " + updated, ["Tailscale-User-Login":"other"])).status, 403)
        XCTAssertEqual(remote.respond(try request("GET /apple-touch-icon.png", ["Tailscale-User-Login":"other"])).status, 403)
    }

    func testAlertsRestoreWithPairingAndStopOnOptOutOrReplacement() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PairingStore(defaults: defaults, storage: TestStorage())
        let watch = SimulatedWatch()
        let first = try await start(store, watch: watch)
        let cookie = try await pair(first)
        let key = first.push.publicKey
        func change(_ remote: Remote, _ action: String) throws {
            let fields = ["Cookie":cookie, "X-CSRF":try XCTUnwrap(remote.access?.csrf),
                          "X-Push-Key":remote.push.publicKey, "X-Push-Endpoint":"https://web.push.apple.com/sample",
                          "X-Push-Receiver":P256.KeyAgreement.PrivateKey().publicKey.x963Representation.base64EncodedString(),
                          "X-Push-Auth":Data(repeating:1, count:16).base64EncodedString()]
            XCTAssertEqual(remote.respond(try request("POST /push/" + action, fields)).status, 204)
        }
        try change(first, "enable")
        let subscription = try XCTUnwrap(first.push.subscription)
        first.stopAccess()
        XCTAssertNil(first.push.subscription)
        let second = try await start(store, watch: watch)
        XCTAssertEqual(second.push.publicKey, key)
        XCTAssertEqual(second.push.subscription, subscription)
        try change(second, "disable")
        let saved = try await store.load()
        XCTAssertNotNil(saved)
        XCTAssertNil(saved?.push)
        try change(second, "enable")
        second.issueCode()
        _ = try await pair(second)
        XCTAssertNil(second.push.subscription)
        let replacement = try await store.load()
        XCTAssertNil(replacement?.push)
        second.disable()
    }

    func testLiveAudioFollowsDetectionAndPreservesSavedChoices() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func launch() -> Remote { Remote(defaults: defaults, checkAudioAuthorization: { true }) }
        let remote = launch()
        XCTAssertEqual(remote.liveSound, .detection)
        XCTAssertEqual(remote.audioSource, .none, "Mic permission alone must not start audio")
        defaults.set(true, forKey: "liveSoundEnabled")
        XCTAssertEqual(launch().audioSource, .microphone)
        defaults.set(false, forKey: "liveSoundEnabled")
        XCTAssertEqual(launch().liveSound, .off)
        remote.liveSound = .detection
        XCTAssertEqual(launch().liveSound, .detection)
        remote.liveSound = .always
        XCTAssertEqual(launch().audioSource, .microphone)
        XCTAssertEqual(Remote(defaults: defaults, checkAudioAuthorization: { false }).audioSource, .none)
        remote.liveSound = .off
        XCTAssertEqual(launch().liveSound, .off)
    }

    func testTimedMuteAndUnmuteOverrideStaleKeychainAfterRelaunch() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let storage = TestStorage()
        func launch() -> PairingStore { PairingStore(defaults: defaults, storage: storage) }
        var target = PushSubscription(id: UUID(), endpoint: "https://web.push.apple.com/test",
            receiver: Data(), auth: Data(), signingKey: Data())
        let pairing = SavedPairing(id: UUID(), host: host, login: login, verifier: Data(), push: target)
        let first = launch()
        await withCheckedContinuation { done in
            first.replace(with: pairing) { ok in XCTAssertTrue(ok); done.resume() }
        }
        target.limitDogAlerts = true
        target.mutedUntil = Date().addingTimeInterval(3600)
        first.updatePush(target, for: pairing) { XCTAssertTrue($0) }
        XCTAssertNil(try storage.read()?.push?.mutedUntil)
        let muted = try await launch().load()
        XCTAssertEqual(muted?.push?.limitDogAlerts, true)
        XCTAssertEqual(muted?.push?.mutedUntil, target.mutedUntil)
        // Simulate an older Keychain record that still has its own mute.
        var stale = pairing
        stale.push = target
        try storage.write(stale)
        first.updatePush(pairing.push, for: pairing) { XCTAssertTrue($0) }
        let restored = try await launch().load()
        XCTAssertEqual(restored?.push, pairing.push)
    }

    func testBookmarkSurvivesRelaunchAndRotatesOnReplacement() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let storage = TestStorage()
        let watch = SimulatedWatch()
        let first = try await start(PairingStore(defaults: defaults, storage: storage), watch: watch)
        let cookie = try await pair(first)
        XCTAssertFalse(first.resumeOnLaunch, "Manual Serve cannot restart automatically")
        let oldCSRF = try XCTUnwrap(first.access?.csrf)
        let saved = try XCTUnwrap(first.access?.pairing)
        let oldStatus = try request("GET /status", ["Cookie":cookie])
        XCTAssertNil(first.respond(oldStatus).fields["Set-Cookie"])
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(saved), as: UTF8.self)
            .contains(cookie.dropFirst("__Host-DogCam=".count)))
        first.stopAccess()

        let second = try await start(PairingStore(defaults: defaults, storage: storage), watch: watch)
        XCTAssertNil(second.access?.code)
        XCTAssertNil(second.access?.pairingURL)
        XCTAssertNotEqual(second.access?.csrf, oldCSRF)
        XCTAssertFalse(second.dashboardActive)
        XCTAssertEqual(second.respond(try request("GET /status")).status, 401)
        let restored = second.respond(oldStatus)
        XCTAssertEqual(restored.status, 200)
        XCTAssertTrue(restored.fields["Set-Cookie"]?.hasPrefix(cookie + ";") == true)
        XCTAssertNil(second.respond(oldStatus).fields["Set-Cookie"])
        XCTAssertTrue(second.dashboardActive)
        XCTAssertEqual(watch.phase, .idle)
        XCTAssertEqual(second.respond(try request("POST /live", ["Cookie":cookie, "X-CSRF":oldCSRF])).status, 401)
        second.issueCode()
        let next = try await pair(second)
        XCTAssertEqual(second.respond(oldStatus).status, 401)
        second.stopAccess()

        let third = try await start(PairingStore(defaults: defaults, storage: storage), watch: watch)
        XCTAssertEqual(third.respond(oldStatus).status, 401)
        XCTAssertEqual(third.respond(try request("GET /status", ["Cookie":next])).status, 200)
        third.disable()
        let fourth = try await start(PairingStore(defaults: defaults, storage: storage), watch: watch)
        XCTAssertNotNil(fourth.access?.code)
        XCTAssertEqual(fourth.respond(try request("GET /status", ["Cookie":next])).status, 401)
        fourth.stopAccess()
    }

    func testSavedPairingRequiresMatchingHostLoginAndValidVerifier() throws {
        let record = SavedPairing(id: UUID(), host: host, login: login, verifier: Data(repeating: 1, count: 32))
        var otherHost = try XCTUnwrap(Access(host: "other.home.ts.net", login: login))
        var otherLogin = try XCTUnwrap(Access(host: host, login: "different@example.org"))
        XCTAssertFalse(otherHost.restore(record))
        XCTAssertFalse(otherLogin.restore(record))
        var same = try XCTUnwrap(Access(host: host, login: login))
        XCTAssertFalse(same.restore(SavedPairing(id: UUID(), host: host, login: login, verifier: Data())))
        XCTAssertNil(same.csrf)
    }

    func testRevocationSurvivesFailedKeychainDeletion() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let storage = TestStorage(failDelete: true)
        let watch = SimulatedWatch()
        let first = try await start(PairingStore(defaults: defaults, storage: storage), watch: watch)
        let cookie = try await pair(first)
        first.disable()
        let second = try await start(PairingStore(defaults: defaults, storage: storage), watch: watch)
        XCTAssertEqual(second.respond(try request("GET /status", ["Cookie":cookie])).status, 401)
        XCTAssertNotNil(second.access?.code)
        second.stopAccess()
    }

    func testFailedKeychainSaveKeepsOnlyCurrentSession() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PairingStore(defaults: defaults, storage: TestStorage(failSave: true))
        let watch = SimulatedWatch()
        let first = try await start(store, watch: watch)
        let cookie = try await pair(first)
        XCTAssertNotNil(first.pairingNotice)
        XCTAssertFalse(first.hasSavedPairing)
        XCTAssertFalse(first.resumeOnLaunch)
        let status = try request("GET /status", ["Cookie":cookie])
        XCTAssertEqual(first.respond(status).status, 200)
        first.stopAccess()
        let second = try await start(store, watch: watch)
        XCTAssertEqual(second.respond(status).status, 401)
        second.stopAccess()
    }
}

@MainActor private final class TestListener: DashboardServer {
    let port: NWEndpoint.Port? = 8080
    func start(_ changed: @escaping (Bool) -> Void) { changed(true) }
    func stop() {}
}
