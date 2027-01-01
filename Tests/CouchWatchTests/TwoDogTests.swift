import CoreGraphics
import XCTest
import CouchWatch
@testable import CouchWatchApp

final class TwoDogTests: XCTestCase {
    // Candidate bounds use Vision's bottom-left origin.
    private func dog(_ x: CGFloat, _ score: Float) -> DogDetection.Candidate {
        .init(animal: .dog, label: score, confidence: 1,
              bounds: CGRect(x: x, y: 0.3, width: 0.125, height: 0.15))
    }

    @MainActor func testTwoDogsCountOnceAndEitherCanKeepTheVisitOpen() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let camera = SimulatedCamera()
        let monitor = Monitor(defaults: defaults, history: try History(path: ":memory:"), camera: camera)
        defer { monitor.stop() }
        try await camera.preparePreview(monitor)
        let image = try XCTUnwrap(monitor.image)
        await monitor.arm()
        let start = Date()
        func send(_ second: Int, _ animals: [DogDetection.Candidate]) async {
            await camera.send(image, at: start.addingTimeInterval(Double(second)),
                              detection: camera.id, result: .evaluate(animals))
            XCTAssertEqual(monitor.phase, .armed)
            XCTAssertNil(monitor.error)
        }

        let left = dog(0.30, 0.75), right = dog(0.55, 0.65)
        let floor = dog(0, 0.99), otherFloor = dog(0.875, 0.95)
        await send(0, [left, right])
        XCTAssertEqual(monitor.sighting?.checks, 1)
        XCTAssertTrue(monitor.visits.isEmpty)
        await send(2, [floor, right])
        let visit = try XCTUnwrap(monitor.visits.first)
        XCTAssertEqual(monitor.dog?.minX, right.bounds.minX)
        XCTAssertEqual(monitor.dogScore, right.label)
        XCTAssertEqual(monitor.phoneObservation.indicator, .confirmed)
        await send(4, [dog(0.32, 0.85), left]) // overlapping boxes
        await send(6, [right]) // merged or only one recognized
        for second in [8, 10, 12] {
            await send(second, [left, floor])
            XCTAssertNil(monitor.pendingExit)
            XCTAssertEqual(monitor.visits.map(\.id), [visit.id])
            XCTAssertNil(monitor.visits.first?.end)
        }
        XCTAssertEqual(monitor.sessions.first?.outside, [])
        await send(14, [floor, otherFloor])
        XCTAssertEqual(monitor.pendingExit?.checks, 1)
        await send(16, [right, floor])
        XCTAssertNil(monitor.pendingExit)
        for second in [18, 20, 22] { await send(second, [floor, otherFloor, dog(0.4, 0.54)]) }
        XCTAssertEqual(monitor.visits.map(\.id), [visit.id])
        await send(38, [floor, otherFloor])
        XCTAssertTrue(monitor.awaitingReturn)
        await send(40, [floor, otherFloor])
        XCTAssertFalse(monitor.awaitingReturn)
        XCTAssertEqual(try XCTUnwrap(monitor.visits.first?.end).timeIntervalSince(start), 18, accuracy: 1e-6)
        XCTAssertEqual(monitor.visits.first?.reason, .exit)
        XCTAssertEqual(monitor.phoneObservation.indicator, .outside)
    }

    func testTrackedDogWinsWithinCurrentAreaEvenWhenOtherScoreIncreases() throws {
        let start = Date()
        var tracker = AreaTracker(session: WatchSession(start: start, areas: [.couch]), interval: .two)
        for t in [0.0, 0.5] {
            _ = tracker.sample(area: .couch, evidence: .on, at: start.addingTimeInterval(t)) { Data() }
        }
        let previous = CGRect(x: 0.30, y: 0.55, width: 0.125, height: 0.15)
        var pair = DogDetection.evaluate([dog(0.55, 0.99), dog(0.31, 0.72)])
        _ = pair.selectDog(in: [.couch], tracker: tracker, trackedBox: previous)
        XCTAssertEqual(pair.dogScore, 0.72)
        XCTAssertEqual(pair.box?.minX, 0.31)
    }

    func testDogsInDifferentAreasKeepPendingAndOpenVisitUntilTransfer() throws {
        let couch = WatchArea.couch
        let bed = WatchArea(name: "Bed", color: 0, seat: Seat(rect: CGRect(x: 0, y: 0.4, width: 0.15, height: 0.4)))
        let areas = [couch, bed], start = Date()
        var tracker = AreaTracker(session: WatchSession(start: start, areas: areas), interval: .two)
        func sample(_ second: Int, _ dogs: [DogDetection.Candidate]) -> [Visit] {
            var result = DogDetection.evaluate(dogs)
            let match = result.selectDog(in: areas, tracker: tracker)
            return tracker.sample(area: match.area, evidence: match.evidence,
                                  at: start.addingTimeInterval(Double(second))) { Data([1]) }
        }
        _ = sample(0, [dog(0, 0.7), dog(0.4, 0.8)])
        XCTAssertEqual(tracker.pendingEntry?.area.id, couch.id)
        for second in [2, 4, 6, 8] {
            _ = sample(second, [dog(0.4, 0.6), dog(0, 0.99)])
            XCTAssertEqual(tracker.current?.area.id, couch.id)
            XCTAssertNil(tracker.pendingExit)
        }
        let remaining = [dog(0, 0.9), dog(0.875, 0.98)]
        for second in [10, 12] { XCTAssertTrue(sample(second, remaining).isEmpty) }
        let changes = sample(14, remaining)
        XCTAssertEqual(changes.map(\.area.id), [couch.id, bed.id])
        XCTAssertEqual(changes.first?.end, changes.last?.start)
        XCTAssertEqual(tracker.current?.area.id, bed.id)
    }

    @MainActor func testAnimalNameFollowsSelectedBoxAndPreviousSighting() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let camera = SimulatedCamera()
        let monitor = Monitor(defaults: defaults, history: try History(path: ":memory:"), camera: camera)
        defer { monitor.stop() }
        monitor.anyAnimal = true
        try await camera.preparePreview(monitor)
        let image = try XCTUnwrap(monitor.image)
        await monitor.arm()
        let start = Date()
        let cat = DogDetection.Candidate(animal: .cat, label: 0.75, confidence: 1, bounds: dog(0.3, 0.75).bounds)
        await camera.send(image, at: start, detection: camera.id,
                          result: .evaluate([dog(0, 0.99), cat], filter: monitor.petFilter))
        XCTAssertEqual(monitor.animalName, "Cat")
        XCTAssertEqual(monitor.sighting?.animalName, "Cat")
        await camera.send(image, at: start.addingTimeInterval(2), detection: camera.id, result: .evaluate([]))
        XCTAssertNil(monitor.animalName)
        XCTAssertEqual(monitor.sighting?.animalName, "Cat")
        await camera.send(image, at: start.addingTimeInterval(4), detection: camera.id,
                          result: .evaluate([dog(0.3, 0.8)], filter: monitor.petFilter))
        XCTAssertEqual(monitor.animalName, "Dog")
        XCTAssertEqual(monitor.sighting?.animalName, "Dog")
    }

    func testCropRejectsOnlyClippedDogAndMapsOtherBoxesIndividually() throws {
        let image = try XCTUnwrap(CGContext(data: nil, width: 1280, height: 720, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)?.makeImage())
        let result = DogDetector.searchCrops(image, after: .evaluate([])) { _ in
            .evaluate([dog(0, 0.99), dog(0.25, 0.8), dog(0.625, 0.7)])
        }
        XCTAssertEqual(result.dogs.map(\.box.minX), [0.375, 0.5625])
        XCTAssertEqual(result.animalName, "Dog")
        XCTAssertEqual(result.dogScore, 0.8)
        XCTAssertTrue(result.summary.contains("2 dog detections"))
    }
}
