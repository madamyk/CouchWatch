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

    func testRebuiltAppRequestsPermissionsLocallyWithoutStartingCapture() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "detectBarks")
        AreaLayoutStore(defaults: defaults).save([.couch], for: "seat.test.48x32")
        let camera = SimulatedCamera()
        camera.authorized = false
        camera.grantAccessOnRequest = true
        let source = SimulatedSounds()
        var microphoneChecks = 0
        let remote = Remote(access: Access(host: "mac.test.ts.net", login: "owner"), defaults: defaults,
                            checkAudioAuthorization: { microphoneChecks > 0 })
        let monitor = Monitor(defaults: defaults, history: try History(path: ":memory:"), camera: camera,
                              remote: remote, requestMicrophone: {
            XCTAssertTrue(camera.authorized)
            XCTAssertNil(camera.receive)
            microphoneChecks += 1
            return true
        }, makeDogSoundSource: { source })
        defer { monitor.stop() }
        remote.issueCode()
        let code = try XCTUnwrap(remote.access?.code)
        let request = "POST /pair HTTP/1.1\r\nHost: mac.test.ts.net\r\nOrigin: https://mac.test.ts.net\r\nTailscale-User-Login: owner\r\nX-Pair-Code: \(code)\r\n\r\n"
        XCTAssertEqual(remote.respond(try XCTUnwrap(Request(Data(request.utf8)))).status, 204)
        XCTAssertFalse(monitor.startFromPhone(.minutes(15)))
        XCTAssertNil(monitor.standby)
        XCTAssertEqual(camera.accessRequests, 0)
        XCTAssertEqual(microphoneChecks, 0)
        await monitor.restoreStandbyOnMac()
        XCTAssertNotNil(monitor.standby?.pairing)
        XCTAssertEqual(monitor.standby?.pairing, remote.access?.pairing?.id)
        XCTAssertFalse(monitor.standbyCameraDenied)
        XCTAssertTrue(monitor.canPrepare)
        await monitor.restoreStandbyOnMac()
        XCTAssertEqual(camera.accessRequests, 1)
        XCTAssertEqual(microphoneChecks, 1)
        XCTAssertNil(camera.receive)
        XCTAssertEqual(source.starts, 0)
        XCTAssertTrue(monitor.sessions.isEmpty)
        XCTAssertTrue(monitor.startFromPhone(.minutes(15)))
    }

    func testStandbyExplainsDeniedCameraAndRecoversAfterSettingsChange() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let camera = SimulatedCamera()
        camera.authorized = false
        func launch() throws -> Monitor {
            try Monitor(defaults: defaults, history: History(path: ":memory:"), camera: camera,
                        requestMicrophone: { XCTFail("Unexpected microphone request"); return false })
        }
        let fresh = try launch()
        await fresh.restoreStandbyOnMac()
        XCTAssertEqual(camera.accessRequests, 0)
        AreaLayoutStore(defaults: defaults).save([.couch], for: "seat.test.48x32")
        let monitor = try launch()
        defer { monitor.stop() }
        await monitor.restoreStandbyOnMac()
        XCTAssertNil(monitor.standby)
        XCTAssertTrue(monitor.standbyCameraDenied)
        XCTAssertFalse(monitor.checkingStandbyAccess)
        XCTAssertNil(camera.receive)
        await monitor.restoreStandbyOnMac()
        XCTAssertEqual(camera.accessRequests, 1)
        camera.authorized = true
        await monitor.restoreStandbyOnMac()
        XCTAssertFalse(monitor.standbyCameraDenied)
        XCTAssertNotNil(monitor.standby)
        XCTAssertNil(camera.receive)
        monitor.disableStandby()
        camera.authorized = false
        await monitor.restoreStandbyOnMac()
        XCTAssertEqual(camera.accessRequests, 1)
        XCTAssertNil(monitor.standby)
    }

    func testMacChoosesLengthOnlyAtStartAndForgetsTheDeadlineAfterEnding() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let camera = SimulatedCamera()
        let monitor = Monitor(defaults: defaults, history: try History(path: ":memory:"), camera: camera)
        defer { monitor.stop() }
        try await camera.preparePreview(monitor)
        let image = try XCTUnwrap(monitor.image)
        await monitor.enableStandby()
        let token = try XCTUnwrap(monitor.standby?.token)
        await monitor.startOnMac(.until(.distantPast))
        await monitor.startOnMac(.minutes(361))
        XCTAssertEqual(monitor.standby?.token, token)
        XCTAssertNil(camera.receive)
        await monitor.startOnMac(.minutes(60))
        try await startCamera(camera, image: image)
        XCTAssertEqual(monitor.countdown, 3600)
        XCTAssertTrue(monitor.endAndReturnToStandby())
        XCTAssertNil(monitor.standby?.limit)
        await monitor.startOnMac(.until(Date().addingTimeInterval(180)))
        try await startCamera(camera, image: image)
        XCTAssertEqual(monitor.countdown, 180)
        XCTAssertTrue(monitor.endAndReturnToStandby())
        XCTAssertEqual(monitor.minutes, 60)
        XCTAssertEqual(monitor.countdown, 0)
        XCTAssertNil(monitor.standby?.limit)
        XCTAssertNil(defaults.object(forKey: "pendingStopAt"))
    }

    func testSaveCameraViewPreservesStandbyAndValidatesWithTrackingOff() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let camera = SimulatedCamera()
        let monitor = Monitor(defaults: defaults, history: try History(path: ":memory:"), camera: camera)
        defer { monitor.stop() }
        monitor.trackingEnabled = false
        try await camera.preparePreview(monitor)
        monitor.areas[0].name = " "
        monitor.saveCameraView()
        XCTAssertTrue(monitor.savedAreas.isEmpty)
        monitor.areas[0].name = " Sofa "
        monitor.drawing = true
        XCTAssertFalse(monitor.canSaveCameraView)
        monitor.drawing = false
        monitor.saveCameraView()
        XCTAssertEqual(monitor.savedAreas.first?.name, "Sofa")
        XCTAssertEqual(monitor.phase, .idle)
        XCTAssertNil(monitor.image)
        monitor.restoreStandby()
        XCTAssertNil(monitor.standby)
        monitor.restoreStandby(requested: true)
        XCTAssertNotNil(monitor.standby)
        try await camera.preparePreview(monitor)
        monitor.areas[0].name = "Bed"
        monitor.saveCameraView()
        XCTAssertEqual(monitor.standby?.areas.first?.name, "Bed")
        XCTAssertEqual(monitor.phase, .idle)
        XCTAssertTrue(monitor.sessions.isEmpty)
    }

    func testSavedAreasExcludeCancelledSetupAndFollowEdits() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let camera = SimulatedCamera()
        let monitor = Monitor(defaults: defaults, history: try History(path: ":memory:"), camera: camera)
        defer { monitor.stop() }
        try await camera.preparePreview(monitor)
        monitor.addArea(.suggested(in: monitor.areas))
        monitor.cancelPreparation()
        XCTAssertTrue(monitor.savedAreas.isEmpty)

        try await camera.preparePreview(monitor)
        monitor.addArea(.suggested(in: monitor.areas))
        let added = monitor.areas[1]
        await monitor.enableStandby()
        XCTAssertEqual(monitor.savedAreas.last, added)
        XCTAssertFalse(monitor.alerts.areaIDs.contains(added.id))
        monitor.alerts.areaIDs.insert(added.id)

        try await camera.preparePreview(monitor)
        monitor.areas[1].name = "Window"
        monitor.removeArea(monitor.areas[0].id)
        await monitor.enableStandby()
        XCTAssertEqual(monitor.savedAreas.map(\.name), ["Window"])
        XCTAssertEqual(monitor.savedAreas.first?.id, added.id)
        XCTAssertTrue(monitor.alerts.areaIDs.contains(added.id))
    }

    func testHomeShowsOnlySavedAreasEvenWhenTrackingIsOff() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let camera = SimulatedCamera()
        let history = try History(path: ":memory:")
        let monitor = Monitor(defaults: defaults, history: history, camera: camera)
        defer { monitor.stop() }
        XCTAssertTrue(monitor.savedAreas.isEmpty)
        try await camera.preparePreview(monitor)
        monitor.addArea(.suggested(in: monitor.areas))
        let saved = monitor.areas
        XCTAssertEqual(saved.count, 2)
        await monitor.enableStandby()
        XCTAssertEqual(monitor.savedAreas, saved)
        try await camera.preparePreview(monitor)
        monitor.removeArea(saved[1].id)
        monitor.cancelPreparation()
        monitor.trackingEnabled = false
        XCTAssertEqual(monitor.savedAreas, saved)
        monitor.stop()
        let restored = Monitor(defaults: defaults, history: history, camera: camera)
        defer { restored.stop() }
        XCTAssertEqual(restored.savedAreas, saved)
        XCTAssertNil(camera.receive)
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
        XCTAssertFalse(monitor.startFromPhone(.minutes(15)))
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
        XCTAssertNil(restored.standby?.limit)
        let activeToken = restored.standby?.token
        XCTAssertTrue(restored.startFromPhone(.until(Date().addingTimeInterval(0.5))))
        XCTAssertFalse(restored.startFromPhone(.minutes(15)))
        try await startCamera(camera, image: image)
        XCTAssertTrue(restored.remoteWatch)
        XCTAssertEqual(restored.sessions.first?.areas.first?.name, "Sofa")
        try await Task.sleep(for: .milliseconds(550))
        restored.tick()
        XCTAssertNil(camera.receive)
        XCTAssertNotNil(restored.sessions.first?.end)
        XCTAssertNotEqual(restored.standby?.token, activeToken)
        XCTAssertNil(restored.standby?.limit)
        XCTAssertTrue(restored.startFromPhone(.minutes(30)))
        let confirmed = try XCTUnwrap(restored.standby?.limit)
        try await Task.sleep(for: .milliseconds(1100))
        try await startCamera(camera, image: image)
        XCTAssertLessThan(restored.countdown, 1800)
        XCTAssertEqual(restored.countdown, confirmed.remaining(), accuracy: 1)
        XCTAssertEqual(restored.sessions.count, 2)
        XCTAssertTrue(restored.endAndReturnToStandby())
        restored.disableStandby()
        XCTAssertFalse(restored.startFromPhone(.minutes(15)))
        XCTAssertNil(launch().standby)
        restored.restoreStandby(requested: true)
        restored.stop()

        access.issue()
        let replacement = request.replacingOccurrences(of: code, with: try XCTUnwrap(access.code))
        XCTAssertEqual(access.pair(try XCTUnwrap(Request(Data(replacement.utf8)))).status, 204)
        let changed = launch()
        defer { changed.stop() }
        XCTAssertFalse(changed.startFromPhone(.minutes(15)))
        XCTAssertNil(changed.standby?.pairing)
        changed.restoreStandby(requested: true)
        XCTAssertEqual(changed.standby?.pairing, access.pairing?.id)
        XCTAssertTrue(changed.startFromPhone(.minutes(15)))
    }
}
