import CoreGraphics
import ImageIO
import XCTest
@testable import CouchWatchApp
@testable import CouchWatch

final class TrackingPhotoTests: XCTestCase {
    func testPhotographedDogTurnsMovesAndLeavesDuringRecognitionMisses() throws {
        let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/Zara.png")
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(path as CFURL, nil))
        let dog = try XCTUnwrap(CGImageSourceCreateThumbnailAtIndex(source, 0,
            [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 400] as CFDictionary))
        func image(_ tick: Int) throws -> CGImage {
            let frame = try XCTUnwrap(CGContext(data: nil, width: 1280, height: 720, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            frame.setFillColor(red: 0.62, green: 0.58, blue: 0.6, alpha: 1)
            frame.fill(CGRect(x: 0, y: 0, width: 1280, height: 720))
            if tick <= 15 {
                if tick >= 8 {
                    frame.translateBy(x: CGFloat((370 + tick * 20) * 2 + 166), y: 0)
                    frame.scaleBy(x: -1, y: 1)
                }
                frame.draw(dog, in: CGRect(x: 370 + tick * 20, y: 195, width: 166, height: 286))
            }
            return try XCTUnwrap(frame.makeImage())
        }
        let now = ContinuousClock.now
        var schedule = DetectionSchedule(id: UUID())
        var follower = DogFollower()
        var presence = VisitPresence()
        let area = WatchArea(name: "Seat", color: 0, seat: Seat(rect: CGRect(x: 0.2, y: 0.3, width: 0.6, height: 0.5)))
        let visit = Visit(id: UUID(), session: UUID(), start: Date(), lastSeen: Date(), photo: Data(), area: area)
        let start = try image(0)
        // Freeze the first Vision box so this regression tests tracking
        // independently of the animal classifier bundled with each OS.
        let result = DogDetection(box: CGRect(x: 0.303, y: 0.336, width: 0.111, height: 0.287),
                                  summary: "Dog", dogScore: 0.737)
        let id = schedule.take(at: now)
        let frame = Frame(image: start, time: Date(), detection: result, detectionID: id, cameraID: "test",
                          appearance: VisitImage(start))
        follower.accept(frame, confirmed: true, schedule: &schedule)
        presence.observe(frame, areas: [area], matched: area, visit: visit)
        for t in 1...20 {
            let time = now + .milliseconds(t * 100)
            let current = try image(t)
            let appearance = follower.advance(current, at: time, schedule: &schedule)
            guard schedule.take(at: time) != nil else { continue }
            let check = Frame(image: current, time: Date(), detection: .evaluate([]), detectionID: id, cameraID: "test",
                              appearance: appearance, trackedBox: follower.position)
            let match = presence.match(check, visit: visit)
            if t <= 15 {
                guard case .occupied(let box) = match else { return XCTFail("Lost dog at frame \(t)") }
                XCTAssertEqual(box.midX, CGFloat(453 + t * 20) / 1280, accuracy: 0.025)
            } else {
                XCTAssertNil(match, "Empty background must not support the visit")
            }
        }
    }
}
