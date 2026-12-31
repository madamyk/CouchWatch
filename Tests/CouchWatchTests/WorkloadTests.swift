import XCTest
import CoreGraphics
@testable import CouchWatchApp
@testable import CouchWatch

@MainActor final class WorkloadTests: XCTestCase {
    private func image() throws -> CGImage {
        try XCTUnwrap(CGContext(data: nil, width: 48, height: 32, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage())
    }

    private func drainMainQueue() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    func testEightHoursOfPreviewTrafficKeepsOnePreviewAndAllScheduledChecks() async throws {
        let frame = try image()
        let start = Date(), id = UUID()
        var previews = 0, checks = 0
        var latest: Date?
        let inbox = FrameInbox { item in
            guard case .success(let sample) = item else { return XCTFail("Unexpected overload") }
            if sample.detectionID != nil {
                XCTAssertEqual(sample.time, start.addingTimeInterval(Double(checks * 2)))
                checks += 1
            } else {
                previews += 1
                latest = sample.time
            }
        }
        // Simulate 10 fps and a stalled consumer in repeated 10-second bursts.
        // Eight hours spans more than one maximum-length watch.
        for batch in 0..<(8 * 360) {
            for index in 0..<100 {
                let offset = Double(batch * 100 + index) / 10
                inbox.offer(.success(Frame(image: frame, time: start.addingTimeInterval(offset),
                    detectionID: index % 20 == 0 ? id : nil, cameraID: "test")))
            }
            await drainMainQueue()
            XCTAssertEqual(latest, start.addingTimeInterval(Double(batch * 100 + 99) / 10))
        }
        XCTAssertEqual(previews, 8 * 360)
        XCTAssertEqual(checks, 8 * 1800)
    }

    func testSustainedRecognitionOverloadFailsClosedOnce() async throws {
        let frame = try image()
        var errors = 0
        let inbox = FrameInbox { item in
            if case .failure = item { errors += 1 } else { XCTFail("Delivered stale detection") }
        }
        let item = Frame(image: frame, time: Date(), detectionID: UUID(), cameraID: "test")
        for _ in 0..<10_000 { inbox.offer(.success(item)) }
        await drainMainQueue()
        XCTAssertEqual(errors, 1)
    }

    func testDeadlineStopsCameraMicAndLiveWhileMainThreadIsBlocked() {
        let safety = CaptureSafety()
        let stopped = DispatchSemaphore(value: 0)
        let mic = SimulatedSounds()
        let view = LiveCapture()
        let deadline = ContinuousClock.now + .milliseconds(150)
        safety.arm(until: deadline, authorized: { true }) { stopped.signal() }
        safety.attach(microphone: mic)
        safety.attach(live: view)
        // Deliberately block MainActor. No main-queue timer can satisfy this.
        XCTAssertEqual(stopped.wait(timeout: .now() + 1), .success)
        XCTAssertGreaterThanOrEqual(ContinuousClock.now, deadline)
        XCTAssertFalse(view.lease.valid())
        XCTAssertFalse(safety.check(renew: .now + .seconds(60)))
        XCTAssertEqual(mic.stops, 1)
        safety.disarm()
        XCTAssertEqual(stopped.wait(timeout: .now()), .timedOut)
    }

    func testHeartbeatRevocationExtensionAndNewGeneration() {
        let safety = CaptureSafety()
        let now = ContinuousClock.now
        var stops = 0
        safety.arm(until: now + .seconds(6), authorized: { true }) { stops += 1 }
        XCTAssertTrue(safety.check(at: now + .seconds(5), renew: now + .seconds(60)))
        XCTAssertTrue(safety.check(at: now + .seconds(8)))
        XCTAssertFalse(safety.check(at: now + .seconds(16)))
        XCTAssertEqual(stops, 1)
        safety.arm(until: now + .seconds(60), authorized: { false }) { stops += 1 }
        XCTAssertFalse(safety.check())
        let microphone = SimulatedSounds()
        microphone.authorized = false
        safety.arm(until: now + .seconds(60), authorized: { true }) { stops += 1 }
        safety.attach(microphone: microphone)
        XCTAssertFalse(safety.check())
        XCTAssertEqual(stops, 3)
        XCTAssertEqual(microphone.stops, 1)
    }

    func testRequestBurstsAreBoundedAndLeaveStopCapacity() throws {
        var budget = RequestBudget()
        let now = ContinuousClock.now
        func request(_ line: String) throws -> Request {
            try XCTUnwrap(Request(Data((line + " HTTP/1.1\r\nHost: localhost\r\n\r\n").utf8)))
        }
        let report = try request("GET /status")
        let media = try request("GET /photo/one")
        let stop = try request("POST /disarm")
        var accepted = 0
        for _ in 0..<100_000 where budget.admit(report, at: now) { accepted += 1 }
        XCTAssertEqual(accepted, 12)
        XCTAssertFalse(budget.admit(try request("GET /session/another"), at: now))
        XCTAssertTrue(budget.admit(media, at: now))
        XCTAssertTrue(budget.admit(stop, at: now))
        XCTAssertTrue(budget.admit(report, at: now + .seconds(1)))
    }

    func testBlockedDatabaseCannotDelayStopOrAllowPrematureQuit() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let worker = HistoryWorker()
        let camera = SimulatedCamera()
        let monitor = Monitor(defaults: defaults, camera: camera, loadHistory: {
            XCTAssertFalse(Thread.isMainThread)
            return try History(path: ":memory:")
        }, worker: worker)
        await monitor.waitForWrites()
        try await camera.preparePreview(monitor)
        let frame = try XCTUnwrap(monitor.image)
        await monitor.arm()
        let gate = DispatchSemaphore(value: 0)
        worker.submit({ gate.wait(timeout: .now() + 3) }) { result in
            XCTAssertEqual(try? result.get(), .success)
        }
        let time = Date()
        await camera.send(frame, at: time, detection: camera.id)
        await camera.send(frame, at: time.addingTimeInterval(2), detection: camera.id)
        XCTAssertTrue(monitor.pause())
        XCTAssertNil(camera.receive)
        XCTAssertFalse(monitor.canPrepare)
        let delegate = CouchWatchDelegate()
        delegate.monitor = monitor
        XCTAssertEqual(delegate.prepareToQuit { _ in XCTFail(); return .cancel }, .terminateLater)
        XCTAssertTrue(monitor.saving)
        XCTAssertFalse(monitor.canRestartForUpdate)
        gate.signal()
        await monitor.waitForWrites()
        XCTAssertNil(monitor.saveIssue)
        XCTAssertNil(monitor.standby)
        XCTAssertEqual(monitor.visits.first?.reason, .paused)
        XCTAssertNotNil(monitor.sessions.first?.end)
        XCTAssertEqual(delegate.prepareToQuit { _ in XCTFail(); return .cancel }, .terminateNow)
    }

    func testCancelDuringBlockedBeginCannotRearmOrLeaveOpenSession() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let camera = SimulatedCamera()
        let worker = HistoryWorker()
        let monitor = Monitor(defaults: defaults, history: try History(path: ":memory:"), camera: camera, worker: worker)
        await monitor.waitForWrites()
        try await camera.preparePreview(monitor)
        let gate = DispatchSemaphore(value: 0)
        worker.submit({ gate.wait(timeout: .now() + 3) }) { _ in }
        let start = Task { await monitor.arm() }
        for _ in 0..<100 where !monitor.writing { await Task.yield() }
        XCTAssertTrue(monitor.writing)
        monitor.stop()
        XCTAssertNil(camera.receive)
        gate.signal()
        await start.value
        XCTAssertTrue(monitor.canPrepare)
        XCTAssertNil(monitor.standby)
        XCTAssertNotNil(monitor.sessions.first?.end)
        XCTAssertEqual(monitor.phase, .idle)
    }
}
