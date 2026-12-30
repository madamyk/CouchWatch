import CoreGraphics
import XCTest
import CouchWatch
@testable import CouchWatchApp

@MainActor final class StandbyTests: XCTestCase {
    private func startCamera(_ camera: SimulatedCamera, image: CGImage) async throws {
        for _ in 0..<100 where camera.receive == nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNotNil(camera.receive)
        await camera.send(image, detection: camera.id)
    }

    func testSavedViewStartsLocallyAndEditingIsOptional() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let camera = SimulatedCamera()
        let monitor = Monitor(defaults: defaults, history: try History(path: ":memory:"), camera: camera)
        defer { monitor.stop() }
        XCTAssertFalse(monitor.hasSavedView)
        await monitor.startOnMac()
        XCTAssertNil(camera.receive)
        try await camera.preparePreview(monitor)
        let image = try XCTUnwrap(monitor.image)
        monitor.areas[0].name = "Sofa"
        monitor.keepDisplayAwake = true
        await monitor.enableStandby()
        XCTAssertTrue(monitor.hasSavedView)
        XCTAssertNil(camera.receive)
        XCTAssertFalse(monitor.startFromPhone())
        try await camera.preparePreview(monitor)
        monitor.areas[0].name = "Unsaved"
        monitor.cancelPreparation()
        XCTAssertEqual(monitor.standby?.areas.first?.name, "Sofa")
        XCTAssertNil(camera.receive)
        monitor.minutes = 30
        await monitor.startOnMac()
        monitor.cancelStart()
        XCTAssertNotNil(monitor.standby)
        XCTAssertNil(camera.receive)
        await monitor.startOnMac()
        XCTAssertTrue(monitor.sessions.isEmpty)
        try await startCamera(camera, image: image)
        XCTAssertEqual(monitor.phase, .armed)
        XCTAssertFalse(monitor.remoteWatch)
        XCTAssertTrue(monitor.keepingDisplayAwake)
        XCTAssertEqual(monitor.countdown, 1800)
        XCTAssertEqual(monitor.sessions.first?.areas.first?.name, "Sofa")
        XCTAssertTrue(monitor.endAndReturnToStandby())
        XCTAssertFalse(monitor.keepingDisplayAwake)
        XCTAssertNotNil(monitor.sessions.first?.end)
        XCTAssertNil(camera.receive)
        XCTAssertNotNil(monitor.standby)
        try await camera.preparePreview(monitor)
        monitor.areas[0].name = "Bed"
        await monitor.enableStandby()
        await monitor.startOnMac()
        try await startCamera(camera, image: image)
        XCTAssertEqual(monitor.sessions.count, 2)
        XCTAssertEqual(monitor.sessions.first?.areas.first?.name, "Bed")
        XCTAssertTrue(monitor.pause())
        monitor.resumeOnMac()
        monitor.cancelStart()
        XCTAssertTrue(monitor.paused)
        XCTAssertTrue(monitor.endAndReturnToStandby())
        XCTAssertFalse(monitor.paused)
        XCTAssertNil(camera.receive)
        XCTAssertEqual(monitor.standby?.areas.first?.name, "Bed")
    }

    func testRelaunchRestoresSamePairingAndExpiredSessionGetsNewToken() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let camera = SimulatedCamera()
        let history = try History(path: ":memory:")
        let host = "mac.example.ts.net", login = "owner@example.com"
        var access = try XCTUnwrap(Access(host: host, login: login))
        access.issue()
        let code = try XCTUnwrap(access.code)
        let request = "POST /pair HTTP/1.1\r\nHost: \(host)\r\nTailscale-User-Login: \(login)\r\nOrigin: https://\(host)\r\nX-Pair-Code: \(code)\r\n\r\n"
        XCTAssertEqual(access.pair(try XCTUnwrap(Request(Data(request.utf8)))).status, 204)
        func launch() -> Monitor {
            Monitor(defaults: defaults, history: history, camera: camera, remote: Remote(access: access, defaults: defaults))
        }
        let first = launch()
        try await camera.preparePreview(first)
        let image = try XCTUnwrap(first.image)
        first.minutes = 15
        first.areas[0].name = "Sofa"
        await first.enableStandby()
        let token = try XCTUnwrap(first.standby?.token)
        try await camera.preparePreview(first)
        first.areas[0].name = "Unsaved change before quit"
        first.stop()
        let restored = launch()
        defer { restored.stop() }
        XCTAssertNil(camera.receive)
        XCTAssertFalse(restored.soundListening)
        XCTAssertEqual(restored.standby?.pairing, access.pairing?.id)
        XCTAssertNotEqual(restored.standby?.token, token)
        let oldToken = restored.standby?.token
        restored.minutes = 30
        XCTAssertNotEqual(restored.standby?.token, oldToken)
        XCTAssertEqual(restored.standby?.timing.sessionTimer().remaining(), 1800)
        restored.stopAt = Date().addingTimeInterval(0.5)
        let activeToken = restored.standby?.token
        XCTAssertTrue(restored.startFromPhone())
        XCTAssertFalse(restored.startFromPhone())
        try await startCamera(camera, image: image)
        XCTAssertTrue(restored.remoteWatch)
        XCTAssertEqual(restored.sessions.first?.areas.first?.name, "Sofa")
        try await Task.sleep(for: .milliseconds(550))
        restored.tick()
        XCTAssertNil(camera.receive)
        XCTAssertNotNil(restored.sessions.first?.end)
        XCTAssertNotEqual(restored.standby?.token, activeToken)
        XCTAssertEqual(restored.standby?.timing.sessionTimer().remaining(), 1800)
        XCTAssertNil(restored.stopAt)
        XCTAssertTrue(restored.startFromPhone())
        try await startCamera(camera, image: image)
        XCTAssertEqual(restored.sessions.count, 2)
        XCTAssertTrue(restored.endAndReturnToStandby())
        restored.disableStandby()
        XCTAssertFalse(restored.startFromPhone())
        XCTAssertNil(launch().standby)
        restored.restoreStandby(requested: true)
        restored.stop()

        access.issue()
        let replacement = request.replacingOccurrences(of: code, with: try XCTUnwrap(access.code))
        XCTAssertEqual(access.pair(try XCTUnwrap(Request(Data(replacement.utf8)))).status, 204)
        let changed = launch()
        defer { changed.stop() }
        XCTAssertFalse(changed.startFromPhone())
        XCTAssertNil(changed.standby?.pairing)
        changed.restoreStandby(requested: true)
        XCTAssertEqual(changed.standby?.pairing, access.pairing?.id)
        XCTAssertTrue(changed.startFromPhone())
    }
}
