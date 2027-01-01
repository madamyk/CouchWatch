import CoreGraphics
import Foundation
import SQLite3
import XCTest
@testable import CouchWatch

final class AreaTests: XCTestCase {
    let bed = WatchArea(name: "Bed", color: 0xFFA769, seat: Seat(rect: CGRect(x: 0.02, y: 0.40, width: 0.15, height: 0.48)))
    let base = Date(timeIntervalSince1970: 1_800_000_000)
    func t(_ seconds: Double) -> Date { base.addingTimeInterval(seconds) }

    func testSavedIconAndLegacyAreaDefaults() throws {
        var area = bed
        area.icon = .dogBed
        let data = try JSONEncoder().encode(area)
        XCTAssertEqual(try JSONDecoder().decode(WatchArea.self, from: data), area)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacy.removeValue(forKey: "icon")
        let oldData = try JSONSerialization.data(withJSONObject: legacy)
        XCTAssertEqual(try JSONDecoder().decode(WatchArea.self, from: oldData), bed)
        XCTAssertEqual(WatchArea.couch.icon, .dot)
        XCTAssertEqual(bed.icon, .dot)
        XCTAssertEqual(AreaIcon.allCases.first, .dot)
    }

    func testDrawingAndResizing() {
        let size = CGSize(width: 800, height: 400)
        let seat = Seat.drawing(from: CGPoint(x: 600, y: 300), to: CGPoint(x: 200, y: 100), in: size)
        XCTAssertEqual(seat, Seat(rect: CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)))
        let moved = seat.moved(x: 0.1, y: -0.15)
        let resized = moved.resizing(corner: 0, to: CGPoint(x: -10, y: 80), in: size)
        XCTAssertEqual(resized.corners.first, CGPoint(x: 0, y: 0.2))
        XCTAssertEqual(resized.corners.dropFirst(), moved.corners.dropFirst())
        XCTAssertEqual(seat.resizing(corner: 0, to: CGPoint(x: 800, y: 400), in: size), seat)
        XCTAssertFalse(Seat.drawing(from: .zero, to: CGPoint(x: 2, y: 1), in: size).valid)
    }

    func testSuggestedAreaPrefersSpaceAwayFromExistingAreas() {
        var areas: [WatchArea] = [.couch]
        for i in 1...3 {
            let seat = Seat.suggested(in: areas)
            XCTAssertTrue(seat.valid)
            XCTAssertLessThan(seat.corners[2].y, 0.51)
            for other in areas.dropFirst() {
                XCTAssertTrue(seat.corners[2].x < other.seat.corners[0].x ||
                              seat.corners[0].x > other.seat.corners[2].x)
            }
            areas.append(WatchArea(name: "Area \(i)", color: 0, seat: seat))
        }
        let full = WatchArea(name: "Room", color: 0, seat: Seat(rect: CGRect(x: 0, y: 0, width: 1, height: 1)))
        XCTAssertTrue(Seat.suggested(in: [full]).valid)
    }

    func testResizeEdgesMovesOnlyTheirEndpointsAndClampsToImage() throws {
        let size = CGSize(width: 800, height: 400)
        let seat = Seat(rect: CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5))
        let drag = CGSize(width: 100, height: 50)
        for i in 0..<4 {
            let resized = try XCTUnwrap(seat.resizing(edge: i, by: drag, in: size))
            for j in 0..<4 {
                let onEdge = j == i || j == (i + 1) % 4
                let dx = onEdge && i % 2 == 1 ? 0.125 : 0
                let dy = onEdge && i % 2 == 0 ? 0.125 : 0
                XCTAssertEqual(resized.corners[j].x, seat.corners[j].x + dx, accuracy: 1e-8)
                XCTAssertEqual(resized.corners[j].y, seat.corners[j].y + dy, accuracy: 1e-8)
            }
        }
        let clamped = try XCTUnwrap(seat.resizing(edge: 3, by: CGSize(width: -900, height: 0), in: size))
        XCTAssertEqual(clamped.corners[0].x, 0)
        XCTAssertEqual(clamped.corners[3].x, 0)
        XCTAssertNil(seat.resizing(edge: 3, by: CGSize(width: 900, height: 0), in: size))
        XCTAssertNil(seat.resizing(edge: 4, by: drag, in: size))
        XCTAssertNil(seat.resizing(edge: 1, by: drag, in: .zero))
    }

    func testSlopedEdgeRetainsSlopeAndIgnoresTangentialMovement() throws {
        let seat = Seat()
        let size = CGSize(width: 800, height: 400)
        let resized = try XCTUnwrap(seat.resizing(edge: 1, by: CGSize(width: 40, height: 0), in: size))
        let a = seat.corners[1], b = seat.corners[2]
        let c = resized.corners[1], d = resized.corners[2]
        XCTAssertGreaterThan(c.x, a.x)
        XCTAssertEqual(b.x - a.x, d.x - c.x, accuracy: 1e-8)
        XCTAssertEqual(b.y - a.y, d.y - c.y, accuracy: 1e-8)
        let dx = (b.x - a.x) * size.width, dy = (b.y - a.y) * size.height
        XCTAssertEqual(dx * (c.x - a.x) * size.width + dy * (c.y - a.y) * size.height, 0, accuracy: 1e-8)
        XCTAssertEqual(seat.resizing(edge: 1, by: CGSize(width: dx, height: dy), in: size), seat)
    }

    func testHalfTheDogBoxIncludingSlantedZones() throws {
        let dog = CGRect(x: 0.2, y: 0.2, width: 0.4, height: 0.4)
        // The entire top half is inside, with both old contact points outside.
        let top = Seat(rect: CGRect(x: 0, y: 0, width: 1, height: 0.4))
        XCTAssertEqual(top.coverage(of: dog), 0.5)
        XCTAssertEqual(top.classify(dog), .on)
        let bottom = Seat(rect: CGRect(x: 0, y: 0.5, width: 1, height: 0.3))
        XCTAssertEqual(try XCTUnwrap(bottom.coverage(of: dog)), 0.25, accuracy: 1e-10)
        XCTAssertEqual(bottom.classify(dog), .off)
        let diamond = Seat([CGPoint(x: 0.4, y: 0.2), CGPoint(x: 0.6, y: 0.4),
                            CGPoint(x: 0.4, y: 0.6), CGPoint(x: 0.2, y: 0.4)])
        XCTAssertEqual(diamond.coverage(of: dog), 0.5)
        XCTAssertEqual(diamond.classify(dog), .on)
        XCTAssertEqual(diamond.classify(dog.insetBy(dx: -0.001, dy: -0.001)), .off)
        XCTAssertEqual(diamond.classify(dog.insetBy(dx: 0.001, dy: 0.001)), .on)
        XCTAssertEqual(diamond.coverage(of: CGRect(x: 0.2, y: 0.2, width: 0.05, height: 0.05)), 0)
        XCTAssertEqual(diamond.classify(nil), .unknown)
        XCTAssertEqual(diamond.classify(.zero), .unknown)
    }

    func testBestCoverageWinsAndDifferentAreasCannotBeCombined() {
        let dog = CGRect(x: 0, y: 0, width: 1, height: 1)
        func zone(_ x: CGFloat, _ width: CGFloat) -> WatchArea {
            WatchArea(name: "Area", color: 0, seat: Seat(rect: CGRect(x: x, y: 0, width: width, height: 1)))
        }
        let left = zone(0, 0.5), right = zone(0.5, 0.5), larger = zone(0.25, 0.75)
        XCTAssertEqual(WatchArea.location(dog, in: [left, right]).area, left)
        XCTAssertEqual(WatchArea.location(dog, in: [left, larger]).area, larger)
        let miss = WatchArea.location(dog, in: [zone(0, 0.4999), zone(0.6, 0.4)])
        XCTAssertEqual(miss.evidence, .off)
        XCTAssertNil(miss.area)
        XCTAssertLessThan(miss.percent, 50)
    }

    func testAreaGeometryAndExclusiveOverlap() {
        let couch = WatchArea.couch
        let box = CGRect(x: 0.40, y: 0.35, width: 0.20, height: 0.32)
        XCTAssertTrue(WatchArea.valid([couch, bed]))
        XCTAssertFalse(WatchArea.valid([couch, couch]))
        XCTAssertEqual(WatchArea.location(box, in: [bed, couch]).area, couch)
        var overlap = bed
        overlap.seat = couch.seat
        XCTAssertEqual(WatchArea.location(box, in: [overlap, couch]).area, overlap)
        overlap.name = " COUCH "
        XCTAssertFalse(WatchArea.valid([couch, overlap]))
        XCTAssertEqual(WatchArea.location(nil, in: [bed, couch]).evidence, .unknown)
        let moved = bed.seat.moved(x: 2, y: -2)
        XCTAssertTrue(moved.valid)
        XCTAssertEqual(moved.corners[0].y, 0)
        XCTAssertEqual(moved.corners[1].x, 1)
    }

    func testTransitionSnapshotsAndPercentages() throws {
        let db = try History(path: ":memory:", now: base)
        let watch = WatchSession(start: base, areas: [.couch, bed])
        try db.begin(watch)
        var tracker = AreaTracker(session: watch, interval: .two)
        var photos = 0
        for i in stride(from: 2, through: 24, by: 2) {
            let area: WatchArea? = i < 10 ? .couch : i < 20 ? bed : nil
            let changes = tracker.sample(area: area, evidence: area == nil ? .off : .on, at: t(Double(i))) {
                photos += 1
                return Data([UInt8(i)])
            }
            if i == 10 || i == 12 {
                XCTAssertEqual(tracker.pendingExit?.area.id, WatchArea.couch.id)
                XCTAssertEqual(tracker.pendingExit?.checks, (i - 8) / 2)
                XCTAssertEqual(tracker.pendingEntry?.checks, tracker.pendingExit?.checks)
                XCTAssertEqual(tracker.current?.area.id, WatchArea.couch.id)
            }
            try db.record(changes, session: watch.id, at: t(Double(i)))
        }
        try db.record([], session: watch.id, at: t(40), ending: true)
        XCTAssertEqual(photos, 3, "The same frame confirms a direct departure and arrival")
        let visits = try db.visits(now: t(42))
        let report = SessionReview(try XCTUnwrap(db.sessions().first), visits: visits, now: t(42))
        XCTAssertEqual(visits.count, 2)
        XCTAssertEqual(report.summaries.map(\.seconds), [8, 10])
        XCTAssertEqual(report.summaries.map(\.fraction), [0.2, 0.25])
        XCTAssertEqual(report.events.map(\.date), [t(2), t(10), t(20)])
        XCTAssertEqual(report.events.map(\.photo), [Data([4]), Data([12]), Data([24])])
        XCTAssertEqual(report.activity.count, 2)
        XCTAssertEqual(report.activity.first?.exitPhotoEvent?.photo, Data([12]))
        XCTAssertEqual(report.activity.last?.exitPhotoEvent?.photo, Data([24]))
        XCTAssertEqual(report.activity.first?.outcome?.id, report.activity.last?.entry.id)
        XCTAssertEqual(report.activity.last?.entry.movedFrom, .couch)
        XCTAssertEqual(report.event(at: t(10))?.visit.area, bed)
        XCTAssertEqual(report.event(at: t(20))?.photo, Data([24]))
        XCTAssertEqual(report.chart.intervals.first?.offset, 0.05)
        try db.delete(visits[0].id)
        XCTAssertEqual(try db.visits(now: t(43)).count, 1)
        try db.purge(now: t(86440))
        XCTAssertTrue(try db.sessions().isEmpty)
        XCTAssertTrue(try db.visits(now: t(86440)).isEmpty)
    }

    func testTwoSightingsInAnotherAreaWaitForDepartureInEitherDirection() throws {
        let watch = WatchSession(start: base, areas: [.couch, bed])
        for (first, next) in [(WatchArea.couch, bed), (bed, WatchArea.couch)] {
            var tracker = AreaTracker(session: watch, interval: .two)
            func see(_ area: WatchArea, _ second: Double) -> [Visit] {
                tracker.sample(area: area, evidence: .on, at: t(second)) { Data([1]) }
            }
            XCTAssertTrue(see(first, 0).isEmpty)
            let original = try XCTUnwrap(see(first, 2).first)
            XCTAssertTrue(see(next, 4).isEmpty)
            XCTAssertTrue(see(next, 6).isEmpty)
            XCTAssertEqual(tracker.current?.id, original.id)
            XCTAssertEqual(tracker.pendingExit?.checks, 2)
            XCTAssertEqual(tracker.pendingEntry?.checks, 2)
            XCTAssertEqual(see(first, 8).map(\.id), [original.id])
            XCTAssertNil(tracker.pendingExit)
            XCTAssertNil(tracker.pendingEntry)
            XCTAssertTrue(see(next, 10).isEmpty)
            XCTAssertTrue(see(next, 12).isEmpty)
            let changes = see(next, 14)
            XCTAssertEqual(changes.map(\.area.id), [first.id, next.id])
            XCTAssertEqual(changes.first?.end, t(10))
            XCTAssertEqual(tracker.current?.start, t(10))
            XCTAssertEqual(tracker.current?.area.id, next.id)
        }
    }

    func testExactlyTwoSightingsInNextAreaThenOutsidePreservesShortVisit() throws {
        let watch = WatchSession(start: base, areas: [bed, .couch])
        var tracker = AreaTracker(session: watch, interval: .two)
        for i in [0, 2, 4, 6] {
            _ = tracker.sample(area: i < 4 ? .couch : bed, evidence: .on, at: t(Double(i))) { Data([UInt8(i)]) }
        }
        let move = tracker.sample(area: nil, evidence: .off, at: t(8)) { Data([8]) }
        XCTAssertEqual(move.map(\.area.id), [WatchArea.couch.id, bed.id])
        XCTAssertEqual(move.first?.end, t(4))
        XCTAssertEqual(move.last?.start, t(4))
        XCTAssertEqual(move.last?.photo, Data([6]))
        XCTAssertEqual(tracker.pendingExit?.checks, 1)
        XCTAssertTrue(tracker.sample(area: nil, evidence: .off, at: t(10)) { Data() }.isEmpty)
        let exit = tracker.sample(area: nil, evidence: .off, at: t(12)) { Data([12]) }
        XCTAssertEqual(exit.first?.end, t(8))
        XCTAssertNil(tracker.current)
    }

    func testDisablingExitPhotosKeepsEntriesIncludingDirectTransfers() {
        let watch = WatchSession(start: base, areas: [.couch, bed])
        var tracker = AreaTracker(session: watch, interval: .two)
        var encoded = [Int]()
        var closed = [Visit]()
        for i in stride(from: 2, through: 18, by: 2) {
            let area: WatchArea? = i <= 6 ? .couch : i <= 12 ? bed : nil
            let changes = tracker.sample(area: area, evidence: area == nil ? .off : .on,
                                         at: t(Double(i)), saveExitPhotos: false) {
                encoded.append(i)
                return Data([UInt8(i)])
            }
            closed += changes.filter { $0.end != nil }
        }
        XCTAssertEqual(encoded, [4, 10])
        XCTAssertEqual(closed.map(\.photo), [Data([4]), Data([10])])
        XCTAssertTrue(closed.allSatisfy { $0.exitPhoto == nil && $0.reason == .exit })
        let report = SessionReview(watch, visits: closed, now: t(20))
        XCTAssertTrue(report.activity.allSatisfy { $0.exitPhotoEvent == nil })
        XCTAssertEqual(report.activity.last?.entry.movedFrom, .couch)
    }

    func testNoFakeDepartureAndEmptyLatestSession() throws {
        let watch = WatchSession(start: base, areas: [.couch, bed])
        var tracker = AreaTracker(session: watch, interval: .two)
        for i in [2, 4, 6] {
            _ = tracker.sample(area: bed, evidence: .on, at: t(Double(i))) { Data([1]) }
        }
        let closed = tracker.sample(area: nil, evidence: .unknown, at: t(18)) { XCTFail(); return Data() }
        XCTAssertEqual(closed.first?.reason, .lost)
        XCTAssertNil(closed.first?.exitPhoto)
        let latest = WatchSession(start: t(30), areas: [.couch, bed])
        let first = try XCTUnwrap(WatchSession.catalog([watch, latest], visits: closed).first)
        let report = SessionReview(first, visits: closed, now: t(45))
        XCTAssertTrue(report.events.isEmpty)
        XCTAssertNil(report.event(at: t(30)))
        XCTAssertEqual(report.duration, 15)
        XCTAssertEqual(report.summaries.map(\.fraction), [0, 0])
    }

    func testExistingDatabaseMigrationAndInterruptedSession() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        var sqlite: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path.path, &sqlite), SQLITE_OK)
        let sql = """
            CREATE TABLE visits(id TEXT PRIMARY KEY, session TEXT NOT NULL, start REAL NOT NULL,
                seen REAL NOT NULL, end REAL, reason TEXT, photo BLOB NOT NULL);
            INSERT INTO visits VALUES('\(UUID().uuidString)','\(UUID().uuidString)',1799999900,1799999990,1799999995,'exit',X'1234');
            """
        XCTAssertEqual(sqlite3_exec(sqlite, sql, nil, nil, nil), SQLITE_OK)
        sqlite3_close(sqlite)
        let watch = WatchSession(start: base, areas: [bed])
        do {
            let db = try History(path: path.path, now: base)
            try db.begin(watch)
            try db.record([], session: watch.id, at: t(15))
        }
        let db = try History(path: path.path, now: t(150))
        let visits = try db.visits(now: t(150))
        XCTAssertEqual(visits.first?.area, .couch)
        XCTAssertEqual(visits.first?.photo, Data([0x12, 0x34]))
        let sessions = WatchSession.catalog(try db.sessions(), visits: visits)
        XCTAssertEqual(sessions.count, 2)
        XCTAssertEqual(sessions.first?.end, t(15))
        let earlier = SessionReview(sessions[1], visits: visits, now: t(150))
        XCTAssertTrue(earlier.session.estimated)
        XCTAssertNil(earlier.summaries.first?.fraction)
    }
}

extension AreaTests {
    private func duringBreak(seconds: Int = 10) -> AreaTracker {
        var tracker = AreaTracker(session: WatchSession(start: base, areas: [.couch, bed]), interval: .two)
        for i in [0, 2, 4, 6, 8] {
            _ = tracker.sample(area: i < 4 ? .couch : nil, evidence: i < 4 ? .on : .off,
                               at: t(Double(i)), breakSeconds: seconds) { Data([UInt8(i)]) }
        }
        XCTAssertTrue(tracker.awaitingReturn)
        return tracker
    }

    func testReturnAtBreakLimitKeepsOriginalVisit() throws {
        for seconds in [10, 180] {
            var tracker = duringBreak(seconds: seconds)
            let original = try XCTUnwrap(tracker.current)
            let changes = tracker.sample(area: .couch, evidence: .on, at: t(4 + Double(seconds)),
                                         breakSeconds: seconds) { XCTFail("Unexpected entry photo"); return Data() }
            XCTAssertEqual(changes.map(\.id), [original.id])
            XCTAssertEqual(tracker.current?.start, base)
            XCTAssertEqual(tracker.current?.photo, Data([2]))
            XCTAssertNil(tracker.current?.exitPhoto)
            XCTAssertFalse(tracker.awaitingReturn)
        }
    }

    func testExpiredBreakPreservesDepartureAndStartsNewVisit() throws {
        var tracker = duringBreak()
        let ended = tracker.sample(area: .couch, evidence: .on, at: t(15), breakSeconds: 10) { Data() }
        XCTAssertEqual(ended.first?.end, t(4))
        XCTAssertEqual(ended.first?.exitPhoto, Data([8]))
        let entered = tracker.sample(area: .couch, evidence: .on, at: t(17), breakSeconds: 10) { Data([17]) }
        XCTAssertEqual(entered.first?.start, t(15))
        XCTAssertNotEqual(entered.first?.id, ended.first?.id)
    }

    func testBreakEndsOnPauseOrConfirmedMove() {
        var tracker = duringBreak()
        var paused = tracker
        XCTAssertEqual(paused.finish(.paused, at: t(9)).first?.end, t(4))
        XCTAssertNil(paused.current)
        _ = tracker.sample(area: bed, evidence: .on, at: t(10), breakSeconds: 10) { Data() }
        let changes = tracker.sample(area: bed, evidence: .on, at: t(12), breakSeconds: 10) { Data([12]) }
        XCTAssertEqual(changes.map(\.area), [.couch, bed])
        XCTAssertEqual(changes.first?.end, t(4))
        XCTAssertEqual(tracker.current?.start, t(10))
    }
}
