import CoreGraphics
import XCTest
@testable import CouchWatchApp
@testable import CouchWatch

final class VisitPresenceTests: XCTestCase {
    private let box = CGRect(x: 0.38, y: 0.51, width: 0.24, height: 0.22)
    private let curled = CGRect(x: 0.43, y: 0.55, width: 0.14, height: 0.17)
    private let away = CGRect(x: 0.08, y: 0.18, width: 0.14, height: 0.20)
    private let miss = DogDetection.evaluate([])

    private func dog(_ box: CGRect) -> DogDetection {
        DogDetection(box: box, summary: "Dog", dogScore: 0.8)
    }

    /// The dark oval is deliberately off-center vertically to catch flipped coordinates.
    private func scene(_ shape: CGRect?, light: CGFloat = 0, cushion: CGRect? = nil) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: 384, height: 216, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
        context.translateBy(x: 0, y: 216)
        context.scaleBy(x: 384, y: -216)
        context.setFillColor(gray: 0.7 + light, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
        context.setFillColor(gray: 0.08 + light, alpha: 1)
        if let shape { context.fillEllipse(in: shape) }
        if let cushion { context.fillEllipse(in: cushion) }
        return try XCTUnwrap(context.makeImage())
    }

    @MainActor func testSleepingAtStartupThenCurlingUpKeepsOneVisit() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let camera = SimulatedCamera()
        let monitor = Monitor(defaults: defaults, history: try History(path: ":memory:"), camera: camera)
        defer { monitor.stop() }
        try await camera.preparePreview(monitor)
        await monitor.arm()
        let start = Date()
        let sleeping = try scene(curled)
        let visible = try scene(box)
        let brighter = try scene(curled, light: 0.06)
        let empty = try scene(nil)
        func send(_ second: Int, _ image: CGImage, _ result: DogDetection) async {
            await camera.send(image, at: start.addingTimeInterval(Double(second)), detection: camera.id, result: result)
        }
        for t in stride(from: 0, through: 30, by: 2) { await send(t, sleeping, miss) }
        XCTAssertTrue(monitor.visits.isEmpty)
        XCTAssertNil(monitor.latest.trackedBox)
        await send(32, visible, dog(box))
        XCTAssertTrue(monitor.visits.isEmpty)
        await send(34, visible, dog(box))
        let first = try XCTUnwrap(monitor.visits.first)
        XCTAssertEqual(first.start.timeIntervalSince(start), 32, accuracy: 1e-6)
        for t in stride(from: 36, through: 90, by: 2) { await send(t, t < 60 ? sleeping : brighter, miss) }
        XCTAssertNil(monitor.dog)
        XCTAssertNil(monitor.dogScore)
        XCTAssertEqual(monitor.latest.trackedBox, box)
        XCTAssertEqual(monitor.latest.previewBox(at: start.addingTimeInterval(100), interval: .ten), box)
        XCTAssertNil(monitor.latest.previewBox(at: start.addingTimeInterval(102), interval: .ten))
        XCTAssertEqual(monitor.phoneObservation.indicator, .likelyPresent)
        XCTAssertTrue(monitor.observation.contains("likely still on the couch"))
        await send(92, visible, dog(box))
        XCTAssertNil(monitor.latest.trackedBox)
        XCTAssertEqual(monitor.latest.previewBox(at: start.addingTimeInterval(93), interval: .two), box)
        XCTAssertEqual(monitor.phoneObservation.indicator, .confirmed)
        XCTAssertEqual(monitor.visits.map(\.id), [first.id])
        for t in stride(from: 94, through: 106, by: 2) { await send(t, empty, miss) }
        let closed = try XCTUnwrap(monitor.visits.first)
        XCTAssertEqual(closed.reason, .lost, "No verified empty view was available")
        XCTAssertEqual(try XCTUnwrap(closed.end).timeIntervalSince(start), 92, accuracy: 1e-6)
    }

    @MainActor func testReturnToClearViewConfirmsExitWithoutInventingAnOutsideSighting() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let camera = SimulatedCamera()
        let monitor = Monitor(defaults: defaults, history: try History(path: ":memory:"), camera: camera)
        defer { monitor.stop() }
        try await camera.preparePreview(monitor)
        await monitor.arm()
        let start = Date()
        let outside = try scene(away)
        let visible = try scene(box)
        let asleep = try scene(curled)
        let empty = try scene(nil)
        func send(_ second: Int, _ image: CGImage, _ result: DogDetection) async {
            await camera.send(image, at: start.addingTimeInterval(Double(second)), detection: camera.id, result: result)
        }
        for t in [0,2,4] { await send(t, outside, dog(away)) }
        for t in [6,8,10] { await send(t, visible, dog(box)) }
        let previousOutside = monitor.sessions.first?.outside
        for t in stride(from: 12, through: 40, by: 2) { await send(t, asleep, miss) }
        XCTAssertEqual(monitor.phoneObservation.indicator, .likelyPresent)
        let moved = try scene(curled.offsetBy(dx: 0.18, dy: 0))
        await send(42, moved, miss)
        XCTAssertNil(monitor.latest.trackedBox)
        XCTAssertNil(monitor.pendingExit, "The original spot is empty but the couch is still occupied")
        await send(44, empty, miss)
        await send(46, empty, miss)
        XCTAssertEqual(monitor.pendingExit?.checks, 2)
        XCTAssertEqual(monitor.exitProgress, "Couch · Confirming exit 2/3")
        await send(48, asleep, miss)
        XCTAssertNil(monitor.pendingExit)
        for t in [50,52,54] { await send(t, empty, miss) }
        let closed = try XCTUnwrap(monitor.visits.first)
        XCTAssertEqual(closed.reason, .exit)
        XCTAssertEqual(try XCTUnwrap(closed.end).timeIntervalSince(start), 50, accuracy: 1e-6)
        XCTAssertNotNil(closed.exitPhoto)
        XCTAssertEqual(monitor.sessions.first?.outside, previousOutside)
        for t in [56,58,60] { await send(t, asleep, miss) }
        XCTAssertEqual(monitor.visits.count, 1)
        XCTAssertEqual(monitor.phoneObservation.indicator, .notDetected)
    }

    func testVisualEvidenceCannotStartVisitsOrOverrideRecognitions() throws {
        var tracker = Tracker()
        let now = Date()
        func sample(_ second: Int, _ evidence: Evidence, _ occupancy: VisitOccupancy?) -> Visit? {
            tracker.sample(evidence, at: now.addingTimeInterval(Double(second)), occupancy: occupancy) { Data([1]) }
        }
        for t in [0,2,4] { XCTAssertNil(sample(t, .unknown, .occupied)) }
        XCTAssertNil(tracker.current)
        for t in [6,8,10] { _ = sample(t, .on, .empty) }
        let first = try XCTUnwrap(tracker.current)
        for t in [12,14,16] { _ = sample(t, .off, .occupied) }
        XCTAssertNil(tracker.current)
        for t in [18,20,22] { _ = sample(t, .on, nil) }
        XCTAssertNotEqual(first.id, tracker.current?.id)
        XCTAssertEqual(sample(60, .unknown, .occupied)?.reason, .lost)
        XCTAssertNil(tracker.current)
        XCTAssertEqual(tracker.entryChecks, 0)
    }

    func testSecondDogPreventsLearningAnOccupiedCouchAsEmpty() throws {
        let otherEnd = box.offsetBy(dx: 0.23, dy: 0)
        let pair = DogDetection.evaluate([away, otherEnd].map { rect in
            .init(isDog: true, label: rect == away ? 0.99 : 0.8, confidence: 1,
                  bounds: CGRect(x: rect.minX, y: 1 - rect.maxY, width: rect.width, height: rect.height))
        })
        func frame(_ image: CGImage, _ result: DogDetection) -> Frame {
            Frame(image: image, time: Date(), detection: result, detectionID: UUID(), cameraID: "test",
                  appearance: VisitImage(image))
        }
        var presence = VisitPresence()
        let both = try scene(away, cushion: otherEnd)
        for _ in 0..<Tracker.exitChecksRequired {
            presence.observe(frame(both, pair), areas: [.couch], matched: nil, visit: nil)
        }
        let visit = Visit(id: UUID(), session: UUID(), start: Date(), lastSeen: Date(), photo: Data())
        presence.observe(frame(try scene(box), dog(box)), areas: [.couch], matched: .couch, visit: visit)
        XCTAssertNil(presence.match(frame(both, miss), visit: visit))
    }

    func testTrackerDriftOntoAPreexistingDarkCushionDoesNotExtendVisit() throws {
        let visit = Visit(id: UUID(), session: UUID(), start: Date(), lastSeen: Date(), photo: Data())
        // The cushion grazes the original box, but it was there all along.
        let cushion = CGRect(x: 0.24, y: 0.55, width: 0.15, height: 0.16)
        func frame(_ shape: CGRect?, _ result: DogDetection) throws -> Frame {
            let image = try scene(shape, cushion: cushion)
            return Frame(image: image, time: Date(), detection: result, detectionID: UUID(), cameraID: "test",
                         appearance: VisitImage(image), trackedBox: cushion)
        }
        var presence = VisitPresence()
        presence.observe(try frame(box, dog(box)), areas: [.couch], matched: .couch, visit: visit)
        XCTAssertNil(presence.match(try frame(nil, miss), visit: visit), "No clear view was available")
        presence = VisitPresence()
        for _ in 0..<Tracker.exitChecksRequired {
            presence.observe(try frame(away, dog(away)), areas: [.couch], matched: nil, visit: nil)
        }
        presence.observe(try frame(box, dog(box)), areas: [.couch], matched: .couch, visit: visit)
        XCTAssertEqual(presence.match(try frame(nil, miss), visit: visit), .empty)
    }

    func testVisionTracksTheSeedInCameraCoordinates() throws {
        let image = try scene(box)
        let initial = Frame(image: image, time: Date(), detection: dog(box), detectionID: UUID(), cameraID: "test")
        let motion = try XCTUnwrap(DogMotion(frame: initial))
        for offset in [0.01, 0.02] {
            let moved = box.offsetBy(dx: offset, dy: 0)
            let position = try XCTUnwrap(motion.position(in: scene(moved)))
            XCTAssertEqual(position.midX, moved.midX, accuracy: 0.025)
            XCTAssertEqual(position.midY, moved.midY, accuracy: 0.025)
        }
    }

    func testTrackingProposalNeedsMatchingPixelsInTheOriginalArea() throws {
        let moved = box.offsetBy(dx: 0.14, dy: 0)
        let visit = Visit(id: UUID(), session: UUID(), start: Date(), lastSeen: Date(), photo: Data())
        func frame(_ shape: CGRect?, _ result: DogDetection, _ proposal: CGRect? = nil, light: CGFloat = 0) throws -> Frame {
            let image = try scene(shape, light: light)
            return Frame(image: image, time: Date(), detection: result, detectionID: UUID(), cameraID: "test",
                         appearance: VisitImage(image), trackedBox: proposal)
        }
        var presence = VisitPresence()
        presence.observe(try frame(box, dog(box)), areas: [.couch], matched: .couch, visit: visit)
        XCTAssertEqual(presence.match(try frame(moved, miss, moved), visit: visit), .occupied(moved))
        XCTAssertNil(presence.match(try frame(nil, miss, moved), visit: visit))
        XCTAssertNil(presence.match(try frame(away, miss, away), visit: visit))
        XCTAssertNil(presence.match(try frame(box, miss, box, light: 0.28), visit: visit))
        XCTAssertNil(presence.match(try frame(box, DogDetection(box: nil, summary: "Unavailable", failed: true)), visit: visit))
        XCTAssertNil(presence.match(try frame(box, miss), visit: nil))
    }
}
