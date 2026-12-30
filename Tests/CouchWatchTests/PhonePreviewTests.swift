#if DEBUG
import XCTest
@testable import CouchWatchApp

@MainActor final class PhonePreviewTests: XCTestCase {
    func testInteractiveSampleDashboard() throws {
        let preview = PreviewDashboard(accent: 0xFD90BC)
        func load(_ path: String, tracking: String? = nil, minutes: String? = nil) throws -> Response {
            var request = URLRequest(url: try XCTUnwrap(URL(string: "dogcam-preview://phone" + path)))
            request.setValue(tracking, forHTTPHeaderField: "X-Tracking")
            request.setValue(minutes, forHTTPHeaderField: "X-Minutes")
            return try preview.response(for: request)
        }
        func status() throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: load("/status").data) as? [String: Any])
        }
        let paths = ["/", "/style.css", "/walking-dog.svg", "/apple-touch-icon.png", "/photo/1", "/media/sample/still.jpg"]
        for path in paths + DashboardAssets.scripts.map({ "/" + $0 }) {
            let response = try load(path)
            XCTAssertEqual(response.status, 200, path)
            XCTAssertFalse(response.data.isEmpty, path)
        }
        XCTAssertEqual(try load("/photo/1/exit").status, 404)
        XCTAssertEqual(try status()["accent"] as? String, "#FD90BC")
        XCTAssertEqual(try status()["visitIndicator"] as? String, "checking")
        XCTAssertEqual((try status()["sessions"] as? [Any])?.count, 2)
        XCTAssertEqual(try load("/tracking", tracking: "off").status, 204)
        XCTAssertEqual(try status()["tracking"] as? Bool, false)
        XCTAssertEqual(try status()["visitIndicator"] as? String, "")
        XCTAssertEqual(try load("/tracking", tracking: "15").status, 204)
        XCTAssertEqual(try status()["interval"] as? Int, 15)
        XCTAssertEqual(try load("/tracking", tracking: "off").status, 204)
        XCTAssertEqual(try status()["interval"] as? Int, 15)
        var change = URLRequest(url: try XCTUnwrap(URL(string: "dogcam-preview://phone/sound-detection")))
        change.setValue("off", forHTTPHeaderField: "X-Enabled")
        for detector in ["barks", "whimpers"] {
            change.setValue(detector, forHTTPHeaderField: "X-Detector")
            XCTAssertEqual(try preview.response(for: change).status, 204)
            XCTAssertEqual(try status()[detector] as? Bool, false)
        }
        XCTAssertEqual(try status()["soundListening"] as? Bool, false)
        XCTAssertEqual(try load("/live").status, 200)
        XCTAssertEqual(try status()["live"] as? String, "sample")
        let deadline = try XCTUnwrap(status()["until"] as? Double)
        XCTAssertEqual(try load("/pause").status, 204)
        XCTAssertEqual(try status()["live"] as? String, "")
        XCTAssertEqual(try status()["standbyUntil"] as? Double, deadline)
        XCTAssertEqual(try load("/standby/start").status, 204)
        XCTAssertEqual(try status()["remoteWatch"] as? Bool, false)
        XCTAssertEqual(try status()["until"] as? Double, deadline)
        XCTAssertEqual(try load("/return-to-standby").status, 204)
        XCTAssertEqual(try status()["watch"] as? String, "")
        XCTAssertEqual(try status()["live"] as? String, "")
        XCTAssertNotNil(try status()["standby"])
        XCTAssertNil(try status()["outlines"])
        XCTAssertEqual(try load("/standby/preview").status, 404)
        XCTAssertEqual(try load("/standby/start").status, 409)
        XCTAssertEqual(try load("/standby/start", minutes: "30").status, 204)
        XCTAssertEqual(try status()["remoteWatch"] as? Bool, true)
        XCTAssertNil(try status()["standby"])
        XCTAssertEqual(try load("/pause").status, 204)
        XCTAssertEqual(try status()["paused"] as? Bool, true)
        XCTAssertEqual(try status()["soundListening"] as? Bool, false)
        XCTAssertEqual(try load("/standby/start").status, 204)
        XCTAssertEqual(try status()["paused"] as? Bool, false)
        XCTAssertEqual(try load("/pause").status, 204)
        XCTAssertEqual(try load("/standby/end").status, 204)
        XCTAssertNil(try status()["standby"])
        XCTAssertEqual(try load("/standby/start").status, 409)
        XCTAssertEqual(try status()["remoteWatch"] as? Bool, false)
    }
}
#endif
