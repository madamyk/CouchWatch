import XCTest
import CoreGraphics
@testable import CouchWatch

final class WatchTests: XCTestCase {
    let base = Date(timeIntervalSince1970: 12345678)
    func time(_ seconds: Int) -> Date { base.addingTimeInterval(Double(seconds)) }
    func testOutline() throws {
        let seat = Seat()
        XCTAssertTrue(seat.valid)
        XCTAssertEqual(try JSONDecoder().decode(Seat.self, from: JSONEncoder().encode(seat)), seat)
        XCTAssertEqual(seat.classify(.init(x: 0.4, y: 0.35, width: 0.2, height: 0.32)), .on)
        XCTAssertEqual(seat.classify(.init(x: 0.4, y: 0.45, width: 0.2, height: 0.45)), .on)
        XCTAssertEqual(seat.classify(.init(x: 0.4, y: 0.45, width: 0.2, height: 0.32)), .on)
        XCTAssertEqual(seat.classify(.init(x: 0.4, y: 0.1, width: 0.2, height: 0.6)), .off)
        var crossed = seat
        crossed.corners.swapAt(1,2)
        XCTAssertFalse(crossed.valid)
        XCTAssertEqual(crossed.classify(.zero), .unknown)
    }

    func testVisitAndSinglePhoto() throws {
        var tracker = Tracker()
        var photos = 0
        let observations: [Evidence] = [.on,.unknown,.off, .on,.on,.on,.unknown,.on, .off,.off,.off]
        var last: Visit?
        for (i,sample) in observations.enumerated() {
            last = tracker.sample(sample, at:time(i*2)) { photos += 1; return Data([1]) }
        }
        let closed = try XCTUnwrap(last)
        XCTAssertEqual(photos, 1)
        XCTAssertEqual(closed.start,time(6))
        XCTAssertEqual(closed.end,time(16))
        XCTAssertEqual(closed.duration(at: time(20)),10)
        XCTAssertEqual(closed.reason,.exit)
        XCTAssertNil(tracker.current)
    }

    func testArrivalAndExitAtEachInterval() throws {
        for interval in DetectionInterval.allCases {
            let period = Double(interval.rawValue) + 0.1
            var tracker = Tracker(interval: interval)
            var photos = 0
            var changes: [Visit] = []
            for (i, event) in [Evidence.on, .on, .off, .off, .off].enumerated() {
                let timestamp = base.addingTimeInterval(Double(i) * period)
                if let visit = tracker.sample(event, at: timestamp, photo: { photos += 1; return Data([1]) }) {
                    changes.append(visit)
                }
                XCTAssertEqual(tracker.current != nil, (1...3).contains(i))
            }
            let closed = try XCTUnwrap(changes.last)
            XCTAssertEqual(photos, 1)
            XCTAssertEqual(closed.start, base)
            XCTAssertEqual(closed.reason, .exit)
            XCTAssertEqual(closed.end, base.addingTimeInterval(2 * period))
            XCTAssertNil(tracker.current)
        }
    }

    func testExitAfterMissedDetection() throws {
        for interval in DetectionInterval.allCases {
            let step = interval.rawValue
            var tracker = Tracker(interval: interval)
            for i in 0...2 { _ = tracker.sample(.on, at: time(i * step)) { Data([1]) } }
            XCTAssertNil(tracker.sample(.unknown, at: time(3 * step)) { Data() })
            for i in 4...5 { XCTAssertNil(tracker.sample(.off, at: time(i * step)) { Data() }) }
            let closed = try XCTUnwrap(tracker.sample(.off, at: time(6 * step)) { Data() })
            XCTAssertEqual(closed.reason, .exit)
            XCTAssertEqual(closed.end, time(4 * step))
        }
    }

    func testBriefOffSeatReadingsDoNotSplitVisit() throws {
        for interval in DetectionInterval.allCases {
            let step = interval.rawValue
            var tracker = Tracker(interval: interval)
            for i in 0...2 { _ = tracker.sample(.on, at: time(i * step)) { Data([1]) } }
            let id = try XCTUnwrap(tracker.current?.id)
            for i in 3...4 { XCTAssertNil(tracker.sample(.off, at: time(i * step)) { Data() }) }
            _ = tracker.sample(.on, at: time(5 * step)) { Data() }
            XCTAssertEqual(tracker.current?.id, id)
        }
    }

    func testReturnCancelsTwoOutsideChecksAfterAMiss() throws {
        for interval in DetectionInterval.allCases {
            let step = interval.rawValue
            var tracker = Tracker(interval: interval)
            for i in 0...2 { _ = tracker.sample(.on, at: time(i * step)) { Data([1]) } }
            let visit = try XCTUnwrap(tracker.current)
            _ = tracker.sample(.unknown, at: time(3 * step)) { Data() }
            for i in 4...5 {
                XCTAssertNil(tracker.sample(.off, at: time(i * step)) { Data() })
                XCTAssertEqual(tracker.exitChecks, i - 3)
                XCTAssertEqual(tracker.current?.id, visit.id)
            }
            _ = tracker.sample(.on, at: time(6 * step)) { Data() }
            XCTAssertEqual(tracker.exitChecks, 0)
            XCTAssertEqual(tracker.current?.id, visit.id)
            XCTAssertEqual(tracker.current?.lastSeen, time(6 * step))
        }
    }

    func testIntervalChangeDuringVisit() throws {
        var tracker = Tracker(interval: .thirty)
        for t in [0, 30, 60] { _ = tracker.sample(.on, at: time(t)) { Data([1]) } }
        let open = try XCTUnwrap(tracker.current)
        tracker.interval = .two
        for t in [86, 88] { XCTAssertNil(tracker.sample(.off, at: time(t)) { Data() }) }
        let closed = try XCTUnwrap(tracker.sample(.off, at: time(90)) { Data() })
        XCTAssertEqual(closed.id, open.id)
        XCTAssertEqual(closed.reason, .exit)
        XCTAssertEqual(closed.end, time(86))
    }

    func testLongIntervalStopAndLostSight() throws {
        var tracker = Tracker(interval: .thirty)
        for t in [0, 30, 60] { _ = tracker.sample(.on, at: time(t)) { Data([1]) } }
        var stopped = tracker
        XCTAssertEqual(stopped.finish(.stopped, at: time(85))?.reason, .stopped)
        XCTAssertNil(tracker.sample(.unknown, at: time(90)) { Data() })
        let lost = try XCTUnwrap(tracker.sample(.unknown, at: time(160)) { Data() })
        XCTAssertEqual(lost.reason, .lost)
        XCTAssertEqual(lost.end, time(60))
    }

    func testGapBeforeAndDuringVisit() {
        var tracker = Tracker()
        for i in [0,20] {
            XCTAssertNil(tracker.sample(.on, at:time(i)) { Data([1]) })
        }
        XCTAssertEqual(tracker.sample(.on, at:time(22)) { Data([1]) }?.start, time(20))
        XCTAssertNil(tracker.sample(.unknown, at:time(30)) { Data() })
        let missing = tracker.sample(.unknown, at:time(36)) { Data() }
        XCTAssertEqual(missing?.reason,.lost)
        XCTAssertEqual(missing?.end,time(22))
    }

    func testTimerAndLimit() {
        let start = ContinuousClock.now
        var timer = WatchTimer(minutes: 350, now: start)
        timer.extend(at:start)
        XCTAssertEqual(timer.remaining(at:start), 21600)
        var expired = WatchTimer(minutes:1, now:start)
        expired.extend(at:start + .seconds(60))
        XCTAssertEqual(expired.remaining(at:start + .seconds(61)), 0)
    }

    func testStorageAndExpiry() throws {
        var tracker = Tracker()
        let store = try History(path:":memory:", now:base)
        for i in stride(from:0,through:20,by:2) {
            if let visit = tracker.sample(.on, at:time(i), photo:{ Data([UInt8(i)]) }) {
                try store.save(visit)
            }
        }
        try store.save(XCTUnwrap(tracker.finish(.stopped, at:time(25))))
        let saved = try store.visits(now:time(86424))
        XCTAssertEqual(saved.count,1)
        XCTAssertEqual(saved.first?.reason,.stopped)
        XCTAssertEqual(saved.first?.photo,Data([2]))
        XCTAssertTrue(try store.visits(now:time(86425)).isEmpty)
    }

    func testRecoveryAndManualDeletion() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:path) }
        let visit = Visit(id:UUID(),session:UUID(),start:base,lastSeen:time(6),photo:Data([1]))
        do {
            let store = try History(path:path.path, now:base)
            try store.save(visit)
            try store.delete(visit.id)
            XCTAssertEqual(try store.visits(now:time(8)).count,1)
        }
        let store = try History(path:path.path, now:time(10))
        let recovered = try XCTUnwrap(store.visits(now:time(10)).first)
        XCTAssertEqual(recovered.end,time(6))
        XCTAssertEqual(recovered.reason,.interrupted)
        try store.delete(visit.id)
        XCTAssertTrue(try store.visits(now:time(11)).isEmpty)
    }
}
