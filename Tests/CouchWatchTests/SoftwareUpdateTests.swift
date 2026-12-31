import XCTest
import CouchWatch
import Sparkle
@testable import CouchWatchApp

@MainActor final class SoftwareUpdateTests: XCTestCase {
    func testRestartRequiresSavedSessionAndExcludesNewStarts() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let camera = SimulatedCamera()
        let monitor = Monitor(defaults: defaults, history: try History(path: ":memory:"), camera: camera)
        defer { monitor.stop() }

        XCTAssertTrue(monitor.canRestartForUpdate)
        try await camera.preparePreview(monitor)
        XCTAssertFalse(monitor.beginUpdateRestart())
        await monitor.arm()
        let session = try XCTUnwrap(monitor.currentSessionID)
        XCTAssertFalse(monitor.beginUpdateRestart())
        XCTAssertTrue(monitor.pause())
        XCTAssertEqual(monitor.phase, .idle)
        XCTAssertFalse(monitor.beginUpdateRestart())
        XCTAssertEqual(monitor.currentSessionID, session)
        monitor.resumeOnMac()
        XCTAssertFalse(monitor.beginUpdateRestart())
        monitor.cancelStart()
        XCTAssertTrue(monitor.endAndReturnToStandby())
        XCTAssertTrue(monitor.beginUpdateRestart())
        await monitor.startOnMac()
        monitor.prepare()
        XCTAssertEqual(monitor.phase, .idle)
        XCTAssertNil(camera.receive)
        monitor.cancelUpdateRestart()
        await monitor.startOnMac()
        XCTAssertEqual(monitor.phase, .preparing)
    }

    func testUpdateDotRequiresDownloadedUpdate() async {
        let updates = SoftwareUpdates()
        XCTAssertNil(updates.readyVersion)
        XCTAssertEqual(updates.actionTitle, "Check for Updates…")
        let version = "1.2.3"
        XCTAssertFalse(SoftwareUpdates.PendingUpdate(version: version, stage: .notDownloaded).readyToInstall)
        XCTAssertTrue(SoftwareUpdates.PendingUpdate(version: version, stage: .downloaded).readyToInstall)
        XCTAssertTrue(SoftwareUpdates.PendingUpdate(version: version, stage: .installing).readyToInstall)
    }

    func testSparkleRecognizesOptionalDelegateCallbacks() async {
        let updates = SoftwareUpdates()
        XCTAssertTrue(updates.responds(to: #selector(SPUUpdaterDelegate.updater(_:willInstallUpdateOnQuit:immediateInstallationBlock:))))
        XCTAssertTrue(updates.responds(to: #selector(SPUUpdaterDelegate.updaterShouldRelaunchApplication(_:))))
        XCTAssertTrue(updates.responds(to: #selector(SPUUpdaterDelegate.updater(_:didFinishUpdateCycleFor:error:))))
        XCTAssertTrue(updates.responds(to: #selector(SPUStandardUserDriverDelegate.standardUserDriverShouldHandleShowingScheduledUpdate(_:andInImmediateFocus:))))
        XCTAssertTrue(updates.responds(to: #selector(SPUStandardUserDriverDelegate.standardUserDriverWillHandleShowingUpdate(_:forUpdate:state:))))
    }
}
