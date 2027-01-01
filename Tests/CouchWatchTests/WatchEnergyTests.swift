import XCTest
@testable import CouchWatchApp

final class WatchEnergyTests: XCTestCase {
    func testProcessCountersAndModeChanges() throws {
        XCTAssertNotNil(WatchEnergy.Sample.read())
        var meter = WatchEnergy()
        func sample(_ time: Double, _ mode: String, _ energy: UInt64?) -> String? {
            meter.update(mode: mode, uptime: time) {
                .init(uptime: time, cpuSeconds: time / 10, nanojoules: energy)
            }
        }
        XCTAssertNil(sample(0, "2s", 1))
        meter.recordCheck(failed: true)
        XCTAssertNil(sample(59, "5s", 2))
        XCTAssertNil(meter.update(mode: "5s", uptime: 60) { XCTFail("Unnecessary poll"); return nil })
        meter.recordCheck(failed: false)
        meter.recordCheck(failed: true)
        let line = try XCTUnwrap(sample(119, "5s", 300_000_002))
        XCTAssertTrue(line.contains("App CPU 10.0%"))
        XCTAssertTrue(line.contains("5.0 mW"))
        XCTAssertTrue(line.contains("2 checks (1 failed)"))
        let fallback = try XCTUnwrap(sample(179, "5s", nil))
        XCTAssertFalse(fallback.contains("mW"))
        XCTAssertTrue(fallback.contains("0 checks"))
        XCTAssertNil(sample(240, "off", 20))
        XCTAssertFalse(try XCTUnwrap(sample(300, "off", 10)).contains("mW"))
    }

    func testActivityBreakdownCombinesSegmentsAndExcludesRest() throws {
        var meter = WatchEnergy()
        func sample(_ time: Double, _ activity: WatchEnergy.Activity, _ millijoules: UInt64) -> String? {
            meter.update(mode: "watch", activity: activity, uptime: time) {
                .init(uptime: time, cpuSeconds: time / 10, nanojoules: millijoules * 1_000_000)
            }
        }
        XCTAssertNil(sample(0, .search, 1))
        meter.recordCheck(failed: false)
        XCTAssertNil(sample(10, .active, 101))
        XCTAssertNil(sample(20, .search, 1101))
        meter.recordCheck(failed: false)
        XCTAssertNil(sample(50, .other, 1201))
        let report = try XCTUnwrap(sample(60, .search, 1801))
        XCTAssertTrue(report.contains("Est. 30.0 mW · 2 checks"))
        XCTAssertTrue(report.contains("No pet detected · 40s · App CPU 10.0% · Est. 5.0 mW"))
        XCTAssertTrue(report.contains("Active tracking · 10s · App CPU 10.0% · Est. 100.0 mW"))
        let next = try XCTUnwrap(sample(120, .search, 2101))
        XCTAssertFalse(next.contains("Active tracking"))
        XCTAssertTrue(next.contains("No pet detected · 60s"))
    }

    func testSearchAndActiveExcludeRestAndUnconfirmedMisses() {
        let missing = VisitObservation(assessment: .notDetected)
        let dog = DogDetection(box: CGRect(x: 0.3, y: 0.3, width: 0.2, height: 0.2), summary: "Dog")
        let visible = VisitObservation(detection: dog, assessment: .visiting)
        XCTAssertEqual(WatchEnergy.Activity(rate: .every(.ten), observation: missing), .search)
        XCTAssertEqual(WatchEnergy.Activity(rate: .fast, observation: visible), .active)
        XCTAssertEqual(WatchEnergy.Activity(rate: .every(.ten), observation: visible), .other)
        XCTAssertEqual(WatchEnergy.Activity(rate: .fast, observation: missing), .other)
        XCTAssertEqual(WatchEnergy.Activity(rate: nil, observation: missing), .other)
    }
}
