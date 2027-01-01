#if DEBUG
import AVFoundation
import CouchWatch
import XCTest
@testable import CouchWatchApp

final class DebugMovieTests: XCTestCase {
    @MainActor func testPauseFinishesOneShotRecordingEvenWithoutFrames() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let camera = SimulatedCamera()
        let monitor = Monitor(defaults: defaults, history: try History(path: ":memory:"), camera: camera)
        defer { monitor.stop() }
        XCTAssertEqual(monitor.movieState, .off)
        monitor.toggleDebugMovie()
        try await camera.preparePreview(monitor)
        XCTAssertNil(camera.debugMovie)
        monitor.areas[0].seat = Seat(rect: CGRect(x: 0.3, y: 0.3, width: 0.5, height: 0.5))
        await monitor.arm()
        XCTAssertNotNil(camera.debugMovie)
        XCTAssertTrue(monitor.pause())
        XCTAssertNil(camera.debugMovie)
        await monitor.waitForWrites()
        XCTAssertEqual(monitor.movieState, .off)
        XCTAssertNotNil(monitor.movieError)
        XCTAssertNil(monitor.lastMovie)
    }

    @MainActor func testSilentMovieDecodesFromNonzeroCameraTime() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        var pixel: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 640, 480, kCVPixelFormatType_32BGRA, nil, &pixel), 0)
        let image = try XCTUnwrap(pixel)
        CVPixelBufferLockBaseAddress(image, [])
        memset(CVPixelBufferGetBaseAddress(image), 0, CVPixelBufferGetDataSize(image))
        CVPixelBufferUnlockBaseAddress(image, [])
        let format = try CMVideoFormatDescription(imageBuffer: image)
        let done = expectation(description: "Movie finalized")
        var result: Result<URL, Error>?
        let movie = DebugMovie(directory: folder) {
            result = $0
            done.fulfill()
        }
        let schedule = DetectionSchedule(id: UUID())
        let box = CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4)
        let hit = DogDetection(box: box, summary: "dog", dogScore: 0.87)
        for i in 0..<12 {
            let timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 10),
                presentationTimeStamp: CMTime(value: Int64(9000 + i), timescale: 10), decodeTimeStamp: .invalid)
            movie.append(try CMSampleBuffer(imageBuffer: image, formatDescription: format, sampleTiming: timing),
                         schedule: schedule, trackedBox: box, detection: i == 5 ? hit : nil)
            try await Task.sleep(for: .milliseconds(20))
        }
        movie.finish()
        await fulfillment(of: [done], timeout: 5)
        let url = try XCTUnwrap(result).get()
        XCTAssertEqual(url.pathExtension, "mov")
        let log = url.deletingPathExtension().appendingPathExtension("jsonl")
        let rows = try Data(contentsOf: log).split(separator: 10).map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: $0) as? [String: Any])
        }
        XCTAssertEqual(rows.count, 12)
        let check = try XCTUnwrap(rows.first { $0["checked"] as? Bool == true })
        XCTAssertEqual(check["seconds"] as? Double, 0.5)
        XCTAssertEqual(check["score"] as? Double, 0.87)
        XCTAssertEqual((check["hits"] as? [Any])?.count, 1)
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.load(.tracks)
        XCTAssertEqual(tracks.map(\.mediaType), [.video])
        let duration = try await asset.load(.duration)
        XCTAssertEqual(duration.seconds, 1.2, accuracy: 0.15)
        let decoded = try await AVAssetImageGenerator(asset: asset).image(at: .zero)
        XCTAssertEqual(decoded.image.width, 640)
    }
}
#endif
