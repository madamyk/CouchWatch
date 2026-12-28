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
}
