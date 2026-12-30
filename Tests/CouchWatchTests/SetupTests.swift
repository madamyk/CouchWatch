import CoreGraphics
import Network
import XCTest
@testable import CouchWatchApp

final class SetupTests: XCTestCase {
    let identity = """
        {"BackendState":"Running","Self":{"DNSName":"Mac.home.ts.net.","UserID":42},
         "User":{"73":{"LoginName":"someone@example.org"},"42":{"LoginName":"me@example.org"}}}
        """
    let config = """
        {"TCP":{"8443":{"HTTPS":true}},"Foreground":{"session":{
          "TCP":{"443":{"HTTPS":true}},"Web":{"mac.home.ts.net:443":{
          "Handlers":{"/":{"Proxy":"http://127.0.0.1:49152"}}}}}}}
        """

    func testAccountAndDashboardQR() throws {
        var access = try TailscaleCLI.identity(from: Data(identity.utf8))
        XCTAssertEqual(access.login, "me@example.org")
        XCTAssertEqual(access.host, "mac.home.ts.net")
        access.issue()
        XCTAssertEqual(access.dashboardURL, "https://mac.home.ts.net/")
        let image = try XCTUnwrap(QRCode.image(access.dashboardURL))
        XCTAssertEqual(image.width, image.height)
        XCTAssertGreaterThan(image.width, 20)
        let bytes = try XCTUnwrap(image.dataProvider?.data) as Data
        XCTAssertTrue(bytes.contains(0))
        XCTAssertTrue(bytes.contains(255))
        access.issue()
        let next = try XCTUnwrap(QRCode.image(access.dashboardURL)?.dataProvider?.data) as Data
        XCTAssertEqual(bytes, next, "The bookmark address must stay stable")
        XCTAssertNotNil(QRCode.image(try XCTUnwrap(access.pairingURL)))
        let other = try XCTUnwrap(QRCode.image("https://dog.home.ts.net/")?.dataProvider?.data) as Data
        XCTAssertNotEqual(bytes, other)
    }

    func testRejectsMissingIdentity() {
        for (old, new) in [("Running","Stopped"), ("Mac.home.ts.net.", "unknown.example.org"),
                           ("UserID\":42","UserID\":74")] {
            let input = identity.replacingOccurrences(of: old, with: new)
            XCTAssertThrowsError(try TailscaleCLI.identity(from: Data(input.utf8)))
        }
        XCTAssertThrowsError(try TailscaleCLI.identity(from: Data()))
    }

    func testRoutes() throws {
        for empty in ["{}", "null", #"{"TCP":{"8000":{"HTTP":true}}}"#] {
            let routes = try ServeRoutes(Data(empty.utf8))
            XCTAssertNoThrow(try routes.requireAvailable(443))
            XCTAssertFalse(try routes.ready(host: "mac.home.ts.net", httpsPort: 443, localPort: 49152))
        }
        let routes = try ServeRoutes(Data(config.utf8))
        XCTAssertThrowsError(try routes.requireAvailable(443))
        XCTAssertTrue(try routes.ready(host: "mac.home.ts.net", httpsPort: 443, localPort: 49152))
        XCTAssertThrowsError(try routes.ready(host: "other.home.ts.net", httpsPort: 443, localPort: 49152))
        XCTAssertThrowsError(try routes.ready(host: "mac.home.ts.net", httpsPort: 443, localPort: 49153))
        let funnel = config.replacingOccurrences(of: #""Foreground":"#, with:
            #""AllowFunnel":{"mac.home.ts.net:443":true},"Foreground":"#)
        XCTAssertThrowsError(try ServeRoutes(Data(funnel.utf8)).ready(host: "mac.home.ts.net", httpsPort: 443, localPort: 49152))
        XCTAssertThrowsError(try ServeRoutes(Data("not JSON".utf8)))
    }

    func testPortSuggestionsRespectForegroundWebTCPAndFunnel() throws {
        let routes = try ServeRoutes(Data(config.utf8))
        XCTAssertEqual(routes.suggestedPort(preferred: 443), 9443)
        XCTAssertEqual(routes.suggestedPort(preferred: 12345), 12345)
        for setting in [#""Web":{"mac.home.ts.net:8443":{}}"#,
                        #""AllowFunnel":{"mac.home.ts.net:8443":true}"#,
                        #""Foreground":{"other":{"TCP":{"8443":{"TCPForward":"localhost:1234"}}}}"#] {
            let other = try ServeRoutes(Data("{\(setting)}".utf8))
            XCTAssertTrue(other.hasRoutes)
            XCTAssertThrowsError(try other.requireAvailable(8443))
            XCTAssertNoThrow(try other.requireAvailable(443))
        }
        let publicRoute = config.replacingOccurrences(of: "8443", with: "8000")
            .replacingOccurrences(of: "443", with: "8443")
            .replacingOccurrences(of: #""Web":"#, with: #""AllowFunnel":{"mac.home.ts.net:8443":true},"Web":"#)
        let funnel = try ServeRoutes(Data(publicRoute.utf8))
        XCTAssertThrowsError(try funnel.ready(host: "mac.home.ts.net", httpsPort: 8443, localPort: 49152))
    }

    func testLegacyPairingOnlyRestoresOnDefaultPort() throws {
        let host = "mac.home.ts.net"
        let login = "me@example.org"
        let legacy = SavedPairing(id: UUID(), host: host, login: login, verifier: Data(repeating: 1, count: 32))
        let saved = try JSONDecoder().decode(SavedPairing.self, from: JSONEncoder().encode(legacy))
        var original = try XCTUnwrap(Access(host: host, login: login))
        var alternate = try XCTUnwrap(Access(host: host, login: login, httpsPort: 8443))
        XCTAssertTrue(original.restore(saved))
        XCTAssertFalse(alternate.restore(saved))
        XCTAssertNil(Access(host: host, login: login, httpsPort: 0))
    }

    func testConsentLink() {
        XCTAssertEqual(TailscaleCLI.approvalURL(in: "  https://login.tailscale.com/f/serve?node=abc ")?.host,
                       "login.tailscale.com")
        for value in ["http://login.tailscale.com/a", "https://login.tailscale.com.invalid/a",
                      "https://login.tailscale.com@other.example/a", "https://mac.home.ts.net/"] {
            XCTAssertNil(TailscaleCLI.approvalURL(in: value))
        }
    }

    @MainActor private func withServe(restoring store: PairingStore? = nil, busy443: Bool = false,
                                      selectedPort: UInt16? = nil,
                                      _ body: (Remote, URL) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let command = folder.appendingPathComponent("mock-tailscale")
        let marker = folder.appendingPathComponent("stopped")
        let existing = busy443 ? #""TCP":{"443":{"HTTPS":true}},"AllowFunnel":{"mac.home.ts.net:443":true},"# : ""
        let script = """
        #!/bin/sh
        set -eu
        cd "$(dirname "$0")"
        test "$TAILSCALE_BE_CLI" = 1
        case "$*" in
          'status --json')
            if test -f offline; then exit 1; fi
            cat account
          ;;
          'serve status --json')
            if test -f destination; then
              port=$(cat port)
              echo '{\(existing)"Foreground":{"test":{"TCP":{"'$port'":{"HTTPS":true}},"Web":{"mac.home.ts.net:'$port'":{"Handlers":{"/":{"Proxy":"'$(cat destination)'"}}}}}}}'
            elif test -f busy; then
              echo '{\(existing)"Foreground":{"other":{"TCP":{"8443":{"HTTPS":true}}}}}'
            else
              echo '{\(existing)"Foreground":{}}'
            fi
          ;;
          'serve --https='*' http://127.0.0.1:'*)
            trap 'touch stopped; exit 0' INT TERM
            echo "${2#--https=}" > port
            echo "$3" > destination
            echo 'https://login.tailscale.com/f/serve' >&2
            n=0
            while test "$n" -lt 150; do
              if test -f offline; then rm -f destination; exit 1; fi
              sleep 0.05
              n=$((n+1))
            done
          ;;
          *) exit 1 ;;
        esac
        """
        try identity.write(to: folder.appendingPathComponent("account"), atomically: true, encoding: .utf8)
        try script.write(to: command, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: command.path)
        let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources")
        let listener = SimulatedListener()
        let remote = Remote(pairings: store, locateCLI: { TailscaleCLI(executable: command) }, resourceURL: resources,
            makeServer: { port, _ in
                XCTAssertEqual(port, .any)
                return listener
            }, makeView: { LiveCapture() })
        defer { remote.disable() }
        if store?.resumeOnLaunch == true {
            await remote.resumeIfRequested()
        } else {
            await remote.detect()
            XCTAssertEqual(remote.detected?.login, "me@example.org", remote.message ?? "")
            let detected = PhoneSetupProgress(remote)
            XCTAssertEqual(detected.headline, "iPhone not connected")
            XCTAssertEqual(detected.completed, 1)
            XCTAssertEqual(detected.mac, .done("Connected"))
            XCTAssertEqual(detected.access, .current("Next"))
            XCTAssertEqual(detected.phone, .waiting)
            if busy443 {
                XCTAssertEqual(remote.suggestedHTTPSPort, 8443)
                // Simulate another foreground process taking the suggested port after detection.
                let busy = folder.appendingPathComponent("busy")
                try Data().write(to: busy)
                remote.connect(httpsPort: 8443)
                for _ in 0..<70 where remote.starting { try await Task.sleep(for: .milliseconds(50)) }
                XCTAssertFalse(remote.listening)
                XCTAssertEqual(remote.message, SetupError.conflict(8443).localizedDescription)
                XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("port").path))
                try FileManager.default.removeItem(at: busy)
                await remote.detect()
            }
            remote.connect(httpsPort: selectedPort)
        }
        for _ in 0..<70 where remote.starting { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(remote.listening, remote.message ?? "No local listener")
        if store?.hasPairing == true { XCTAssertNil(remote.access?.code) }
        else { XCTAssertNotNil(remote.access?.code) }
        XCTAssertNil(remote.approval)
        try await body(remote, folder)
        let active = remote.listening
        remote.disable()
        XCTAssertNil(remote.access)
        XCTAssertFalse(remote.dashboardActive)
        XCTAssertFalse(remote.listening)
        XCTAssertTrue(listener.stopped)
        guard active else { return }
        for _ in 0..<30 where !FileManager.default.fileExists(atPath: marker.path) {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
    }

    @MainActor func testSharedMacKeepsOtherRouteAndChecksExactOrigin() async throws {
        try await withServe(busy443: true) { remote, folder in
            let url = "https://mac.home.ts.net:8443/"
            XCTAssertEqual(remote.access?.dashboardURL, url)
            XCTAssertTrue(try XCTUnwrap(remote.access?.pairingURL).hasPrefix(url + "#pair="))
            var fields = ["X-Pair-Code": try XCTUnwrap(remote.access?.code)]
            fields["Host"] = "mac.home.ts.net:8443"
            XCTAssertEqual(remote.respond(try request("POST /pair", fields)).status, 403)
            fields["Origin"] = "https://mac.home.ts.net:8443"
            XCTAssertEqual(remote.respond(try request("POST /pair", fields)).status, 204)
            XCTAssertEqual(remote.respond(try request("GET /")).status, 403)
            XCTAssertEqual(remote.respond(try request("GET /", fields)).status, 200)

            let offline = try await disconnect(remote, in: folder)
            let busy = folder.appendingPathComponent("busy")
            try Data().write(to: busy)
            try FileManager.default.removeItem(at: offline)
            for _ in 0..<50 where remote.message == nil { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertEqual(remote.message, SetupError.conflict(8443).localizedDescription)
            XCTAssertFalse(remote.listening)
            try FileManager.default.removeItem(at: busy)
            for _ in 0..<100 where remote.reconnecting { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertTrue(remote.listening)
            XCTAssertEqual(remote.access?.dashboardURL, url)
            XCTAssertNil(remote.access?.code)
        }
    }

    @MainActor func testCustomPortResumesWhenDefaultIsFree() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let storage = TestStorage()
        let store = PairingStore(defaults: defaults, storage: storage)
        var saved: SavedPairing?
        try await withServe(restoring: store, selectedPort: 12345) { remote, _ in
            let fields = ["Host": "mac.home.ts.net:12345", "Origin": "https://mac.home.ts.net:12345",
                          "X-Pair-Code": try XCTUnwrap(remote.access?.code)]
            XCTAssertEqual(remote.respond(try request("POST /pair", fields)).status, 204)
            for _ in 0..<100 where remote.savingPairing { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertEqual(store.httpsPort, 12345)
            saved = try await store.load()
        }
        // The helper disables access at teardown. Reinstall the saved record for launch.
        let record = try XCTUnwrap(saved)
        XCTAssertEqual(record.httpsPort, 12345)
        let success = await withCheckedContinuation { continuation in
            store.replace(with: record) { continuation.resume(returning: $0) }
        }
        XCTAssertTrue(success)
        store.resumeOnLaunch = true
        try await withServe(restoring: PairingStore(defaults: defaults, storage: storage)) { remote, _ in
            XCTAssertEqual(remote.access?.dashboardURL, "https://mac.home.ts.net:12345/")
            XCTAssertEqual(remote.access?.pairing?.id, record.id)
        }
    }

    @MainActor func testManagedPairingDefaultsToResumeAndPreservesOptOut() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PairingStore(defaults: defaults, storage: TestStorage())
        try await withServe(restoring: store) { remote, _ in
            XCTAssertFalse(remote.resumeOnLaunch)
            for expectedResume in [true, false] {
                XCTAssertFalse(PhoneSetupProgress(remote).showDone)
                let code = try XCTUnwrap(remote.access?.code)
                XCTAssertEqual(remote.respond(try request("POST /pair", ["X-Pair-Code": code])).status, 204)
                XCTAssertTrue(PhoneSetupProgress(remote).showDone)
                for _ in 0..<100 where remote.savingPairing { try await Task.sleep(for: .milliseconds(5)) }
                XCTAssertTrue(PhoneSetupProgress(remote).showDone)
                XCTAssertEqual(remote.resumeOnLaunch, expectedResume)
                XCTAssertEqual(store.resumeOnLaunch, expectedResume)
                if expectedResume {
                    remote.setResumeOnLaunch(false)
                    remote.issueCode()
                }
            }
        }
        XCTAssertFalse(store.resumeOnLaunch)
        XCTAssertFalse(store.hasPairing)

        // Disabling access revokes the old pairing. A fresh setup defaults on again.
        try await withServe(restoring: store) { remote, _ in
            let code = try XCTUnwrap(remote.access?.code)
            XCTAssertEqual(remote.respond(try request("POST /pair", ["X-Pair-Code": code])).status, 204)
            for _ in 0..<100 where remote.savingPairing { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertTrue(remote.resumeOnLaunch)
            XCTAssertTrue(store.resumeOnLaunch)
        }
    }

    @MainActor func testLegacyManagedRelaunchResumesOnlyWhenRequested() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let storage = TestStorage()
        let store = PairingStore(defaults: defaults, storage: storage)
        var account = try TailscaleCLI.identity(from: Data(identity.utf8))
        account.issue()
        let pair = account.pair(try request("POST /pair", ["X-Pair-Code":try XCTUnwrap(account.code)]))
        let cookie = try XCTUnwrap(pair.fields["Set-Cookie"]).components(separatedBy: ";")[0]
        // Recreate the previous release's Keychain record and defaults, with no port keys.
        let saved = try XCTUnwrap(account.pairing)
        let legacy = SavedPairing(id: saved.id, host: saved.host, login: saved.login, verifier: saved.verifier)
        let success = await withCheckedContinuation { continuation in
            store.replace(with: legacy) { continuation.resume(returning: $0) }
        }
        XCTAssertTrue(success)
        defaults.removeObject(forKey: "remote.httpsPort")
        let initial = Remote(pairings: store, locateCLI: { XCTFail("Unexpected automatic connection"); return nil })
        await initial.resumeIfRequested()
        XCTAssertFalse(initial.listening)
        XCTAssertTrue(initial.hasSavedPairing)
        store.resumeOnLaunch = true
        let reloaded = PairingStore(defaults: defaults, storage: storage)
        try await withServe(restoring: reloaded) { remote, _ in
            XCTAssertEqual(remote.access?.dashboardURL, "https://mac.home.ts.net/")
            XCTAssertEqual(remote.access?.pairing?.id, legacy.id)
            let unchanged = try await reloaded.load()
            XCTAssertEqual(unchanged, legacy)
            let watch = SimulatedWatch()
            remote.monitor = watch
            XCTAssertFalse(remote.dashboardActive)
            XCTAssertTrue(PhoneSetupProgress(remote).readyForCheckIns)
            XCTAssertEqual(remote.respond(try request("GET /status", ["Cookie":cookie])).status, 200)
            XCTAssertTrue(remote.dashboardActive)
            XCTAssertEqual(watch.phase, .idle)
            XCTAssertNil(remote.live)
        }
        XCTAssertFalse(store.hasPairing)
        XCTAssertFalse(store.resumeOnLaunch)
    }

    @MainActor func testManagedServeLifecycle() async throws {
        try await withServe { _, _ in }
    }

    @MainActor func testChecklistDistinguishesPairingFromDashboardActivity() async throws {
        try await withServe { remote, _ in
            let ready = PhoneSetupProgress(remote)
            XCTAssertEqual(ready.completed, 2)
            XCTAssertFalse(ready.readyForCheckIns)
            XCTAssertFalse(ready.showDone)
            XCTAssertEqual(ready.headline, "iPhone not connected")
            XCTAssertEqual(ready.phone, .current("Next"))

            let watch = SimulatedWatch()
            remote.monitor = watch
            watch.remote = remote
            defer { withExtendedLifetime(watch) {} }
            let code = try XCTUnwrap(remote.access?.code)
            let pair = remote.respond(try request("POST /pair", ["X-Pair-Code": code]))
            let cookie = try XCTUnwrap(pair.fields["Set-Cookie"]).components(separatedBy: ";")[0]
            XCTAssertEqual(PhoneSetupProgress(remote).completed, 3)
            XCTAssertEqual(remote.respond(try request("GET /status")).status, 401)
            XCTAssertFalse(remote.dashboardActive)

            let status = try request("GET /status", ["Cookie": cookie])
            XCTAssertEqual(remote.respond(status).status, 200)
            XCTAssertEqual(PhoneSetupProgress(remote).headline, "iPhone connected")
            XCTAssertTrue(PhoneSetupProgress(remote).showDone)
            remote.tick(now: .now + .seconds(9))
            let idle = PhoneSetupProgress(remote)
            XCTAssertEqual(idle.headline, "iPhone paired · Dashboard inactive")
            XCTAssertEqual(idle.completed, 3)
            XCTAssertTrue(idle.readyForCheckIns)
            XCTAssertTrue(idle.showDone)
            XCTAssertFalse(remote.dashboardActive)
            XCTAssertEqual(remote.respond(status).status, 200)
            XCTAssertTrue(remote.dashboardActive)
        }
    }

    private func request(_ endpoint: String, _ fields: [String: String] = [:]) throws -> Request {
        let headers = ["Host": "mac.home.ts.net", "Tailscale-User-Login": "me@example.org",
                       "Origin": "https://mac.home.ts.net"].merging(fields) { _, rhs in rhs }
        let text = endpoint + " HTTP/1.1\r\n" + headers.map { "\($0): \($1)\r\n" }.joined() + "\r\n"
        return try XCTUnwrap(Request(Data(text.utf8)))
    }

    @MainActor private func disconnect(_ remote: Remote, in folder: URL) async throws -> URL {
        let offline = folder.appendingPathComponent("offline")
        try Data().write(to: offline)
        for _ in 0..<40 where !remote.reconnecting { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(remote.reconnecting)
        XCTAssertFalse(remote.listening)
        return offline
    }

    @MainActor func testRestartKeepsPairingAndEndsLive() async throws {
        try await withServe { remote, folder in
            let watch = SimulatedWatch()
            watch.phase = .armed
            remote.monitor = watch
            watch.remote = remote
            let code = try XCTUnwrap(remote.access?.code)
            let pair = remote.respond(try request("POST /pair", ["X-Pair-Code": code]))
            let cookie = try XCTUnwrap(pair.fields["Set-Cookie"]).components(separatedBy: ";")[0]
            let csrf = try XCTUnwrap(remote.access?.csrf)
            let status = try request("GET /status", ["Cookie": cookie])
            XCTAssertEqual(remote.respond(status).status, 200)
            let headers = ["Cookie": cookie, "X-CSRF": csrf, "X-Watch": watch.watchID]
            XCTAssertEqual(remote.respond(try request("POST /live", headers)).status, 200)
            let lease = try XCTUnwrap(remote.live?.lease)
            let offline = try await disconnect(remote, in: folder)
            XCTAssertFalse(remote.dashboardActive)
            XCTAssertEqual(PhoneSetupProgress(remote).phone, .done("Paired"))
            XCTAssertFalse(PhoneSetupProgress(remote).readyForCheckIns)
            XCTAssertEqual(PhoneSetupProgress(remote).headline, "iPhone not connected")
            XCTAssertFalse(lease.valid())
            XCTAssertEqual(remote.respond(status).status, 503)
            // Keep Serve offline through the first retry.
            for _ in 0..<45 where remote.message == nil { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertNotNil(remote.message)
            try FileManager.default.removeItem(at: offline)
            for _ in 0..<100 where remote.reconnecting { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertTrue(remote.listening, remote.message ?? "")
            XCTAssertEqual(remote.respond(status).status, 200)
            XCTAssertEqual(remote.respond(try request("GET /status")).status, 401)
            XCTAssertEqual(remote.respond(try request("POST /extend", headers)).status, 204)
            XCTAssertNil(remote.access?.code)
            XCTAssertTrue(PhoneSetupProgress(remote).readyForCheckIns)
            XCTAssertEqual(watch.phase, .armed)
            XCTAssertNil(remote.live)
        }
    }

    @MainActor func testDisableDuringReconnectDoesNotRestartServe() async throws {
        try await withServe { remote, folder in
            let offline = try await disconnect(remote, in: folder)
            remote.disable()
            try FileManager.default.removeItem(at: offline)
            try await Task.sleep(for: .milliseconds(1600))
            XCTAssertNil(remote.access)
            XCTAssertFalse(remote.reconnecting)
            XCTAssertFalse(remote.listening)
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("destination").path))
        }
    }

    @MainActor func testChangedAccountCannotResume() async throws {
        try await withServe { remote, folder in
            let offline = try await disconnect(remote, in: folder)
            let changed = identity.replacingOccurrences(of: "me@example.org", with: "other@example.org")
            try changed.write(to: folder.appendingPathComponent("account"), atomically: true, encoding: .utf8)
            try FileManager.default.removeItem(at: offline)
            for _ in 0..<60 where remote.reconnecting { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertNil(remote.access)
            XCTAssertFalse(remote.listening)
            XCTAssertEqual(remote.message, SetupError.changed.localizedDescription)
        }
    }

}

@MainActor private final class SimulatedListener: DashboardServer {
    let port: NWEndpoint.Port? = 49152
    var stopped = false
    func start(_ changed: @escaping (Bool) -> Void) { changed(true) }
    func stop() { stopped = true }
}
