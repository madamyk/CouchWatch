import CoreGraphics
import XCTest
@testable import CouchWatchApp
import CouchWatch

final class SimulatedCamera: CameraSource {
    var authorized = true
    var grantAccessOnRequest = false
    var schedule = DetectionSchedule(id: nil)
    var id: UUID? { schedule.id }
    var receive: ((Result<Frame, Error>) -> Void)?
    private(set) var accessRequests = 0
    func requestAccess() async -> Bool {
        accessRequests += 1
        if grantAccessOnRequest { authorized = true }
        return authorized
    }
    func start(tracking schedule: DetectionSchedule, _ receive: @escaping (Result<Frame, Error>) -> Void) {
        self.schedule = schedule
        self.receive = receive
    }
    func setTracking(_ schedule: DetectionSchedule) { self.schedule = schedule }
    func restartChecks() { schedule = DetectionSchedule(id: id, petFilter: schedule.petFilter) }
    func stream(to view: LiveCapture?) {}
    #if DEBUG
    private(set) var debugMovie: DebugMovie?
    func setDebugMovie(_ movie: DebugMovie?) {
        debugMovie?.finish()
        debugMovie = movie
    }
    #endif
    private(set) var followed: CGRect?
    func follow(_ frame: Frame, mode: DetectionSchedule.Mode) {
        followed = frame.detection?.box ?? frame.trackedBox
        if case .track = mode, followed == nil { schedule.retry() }
        else { schedule.update(mode) }
    }
    func stop() { receive = nil }

    @MainActor func preparePreview(_ monitor: Monitor) async throws {
        monitor.prepare()
        for _ in 0..<100 where receive == nil { try await Task.sleep(for: .milliseconds(5)) }
        let image = try XCTUnwrap(CGContext(data: nil, width: 48, height: 32, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage())
        await send(image, detection: id)
        XCTAssertTrue(monitor.fresh)
    }

    @MainActor func send(_ image: CGImage, at time: Date = Date(), detection: UUID?, result: DogDetection? = nil) async {
        let box = CGRect(x: 0.4, y: 0.35, width: 0.2, height: 0.32)
        let check = result ?? DogDetection(box: box, summary: "dog label 61.6% · 20% of frame width · 28 ms", dogScore: 0.616)
        receive?(.success(Frame(image: image, time: time, detection: check, detectionID: detection,
                                cameraID: "test", appearance: VisitImage(image),
                                checkRate: id.map { ($0, schedule.rate) })))
        // The monitor dispatches camera callbacks onto the main queue.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
}

final class TrackingTests: XCTestCase {
    @MainActor func testOneMinuteWatchChecksImmediatelyThenAcceleratesOnFirstDog() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(30, forKey: "detectionIntervalSeconds") // legacy preference is ignored
        let camera = SimulatedCamera()
        let monitor = Monitor(defaults: defaults, history: try History(path: ":memory:"), camera: camera)
        defer { monitor.stop() }
        monitor.minutes = 1
        try await camera.preparePreview(monitor)
        let image = try XCTUnwrap(monitor.image)
        monitor.areas[0].seat = Seat(rect: CGRect(x: 0.3, y: 0.3, width: 0.5, height: 0.5))
        let clock = ContinuousClock.now
        XCTAssertNotNil(camera.schedule.take(at: clock))
        await monitor.arm()
        XCTAssertNotNil(camera.schedule.take(at: clock), "Preview must not delay the first check")
        XCTAssertTrue(monitor.endAndReturnToStandby())
        await monitor.startOnMac(.minutes(1))
        for _ in 0..<100 where camera.receive == nil { try await Task.sleep(for: .milliseconds(5)) }
        let ready = clock + .seconds(3)
        let first = try XCTUnwrap(camera.schedule.take(at: ready))
        let time = Date()
        await camera.send(image, at: time, detection: first)
        XCTAssertEqual(monitor.sighting?.checks, 1)
        XCTAssertNotNil(camera.followed)
        XCTAssertEqual(monitor.liveCheckRate, .every(.two))
        // A preview should reflect acceleration before the next recognition.
        await camera.send(image, at: time.addingTimeInterval(0.1), detection: nil)
        XCTAssertEqual(monitor.liveCheckRate, .fast)
        XCTAssertEqual(monitor.lastDetection, time)
        let next = ready + .milliseconds(500)
        XCTAssertLessThan(next, clock + .seconds(60))
        XCTAssertNil(camera.schedule.take(at: next - .milliseconds(1)))
        let second = try XCTUnwrap(camera.schedule.take(at: next))
        await camera.send(image, at: time.addingTimeInterval(0.5), detection: second)
        let visit = try XCTUnwrap(monitor.visits.first)
        XCTAssertEqual(visit.start.timeIntervalSince(time), 0, accuracy: 0.000001)
        XCTAssertEqual(monitor.sessions.first { $0.id == visit.session }?.start, time)
    }

    @MainActor func testDebugLogKeepsOnlyLatestEventsAndClears() {
        let log = DebugLog()
        for index in 0...300 { log.append(.tracking, String(index)) }
        XCTAssertEqual(log.entries.count, 300)
        XCTAssertEqual(log.entries.first?.message, "1")
        XCTAssertEqual(log.entries.last?.message, "300")
        log.clear()
        XCTAssertTrue(log.entries.isEmpty)
    }

    @MainActor func testLogLimitsAcrossLongWatches() {
        let log = DebugLog()
        for index in 0..<10_000 { log.append(.tracking, String(index)) }
        XCTAssertEqual(log.entries.count, 300)
        XCTAssertEqual(log.entries.first?.message, "9700")
        XCTAssertEqual(log.entries.last?.message, "9999")
        let long = String(repeating: "🐕", count: 1000)
        for _ in 0..<300 { log.append(.camera, long) }
        XCTAssertEqual(log.entries.count, 300)
        XCTAssertTrue(log.entries.allSatisfy {
            $0.message.utf8.count <= 512 && $0.message.hasSuffix("…") && !$0.message.contains("�")
        })
    }

    @MainActor func testOutsideDogClearsOldAttemptThenHalfCoverageConfirms() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let camera = SimulatedCamera()
        let monitor = Monitor(defaults: defaults, history: try History(path: ":memory:"), camera: camera)
        monitor.visitBreakSeconds = 0 // Exercise immediate closure with short breaks disabled.
        let image = try XCTUnwrap(CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage())
        monitor.prepare()
        defer { monitor.stop() }
        for _ in 0..<100 where camera.receive == nil { try await Task.sleep(for: .milliseconds(10)) }
        let id = try XCTUnwrap(camera.id)
        await camera.send(image, detection: id)
        monitor.areas[0].seat = Seat(rect: CGRect(x: 0.2, y: 0.2, width: 0.6, height: 0.2))
        await monitor.arm()
        let start = Date()
        func dog(_ y: CGFloat) -> DogDetection {
            DogDetection(box: CGRect(x: 0.3, y: y, width: 0.4, height: 0.4), summary: "dog label 60%", dogScore: 0.60)
        }
        await camera.send(image, at: start, detection: id, result: dog(0.2))
        XCTAssertEqual(monitor.sighting?.checks, 1)
        XCTAssertEqual(monitor.phoneObservation.title, "Your dog is on the couch")
        XCTAssertEqual(monitor.phoneObservation.indicator, .checking)
        await camera.send(image, at: start.addingTimeInterval(2), detection: id, result: .evaluate([]))
        XCTAssertEqual(monitor.phoneObservation.indicator, .notDetected)
        XCTAssertEqual(monitor.phoneObservation.title, "Dog not detected")
        monitor.dogName = "  Zara "
        XCTAssertEqual(monitor.phoneObservation.title, "Zara not detected")
        monitor.dogName = "  "
        XCTAssertEqual(monitor.phoneObservation.title, "Dog not detected")
        XCTAssertEqual(monitor.sighting?.pending, false)
        for index in 2...16 {
            await camera.send(image, at: start.addingTimeInterval(Double(index * 2)), detection: id, result: dog(0.21))
            XCTAssertNil(monitor.sighting)
            XCTAssertTrue(monitor.visits.isEmpty)
        }
        XCTAssertTrue(DebugLog.shared.entries.last?.message.contains("Below 50%") == true)
        for index in 17...19 {
            await camera.send(image, at: start.addingTimeInterval(Double(index * 2)), detection: id, result: dog(0.2))
        }
        XCTAssertEqual(monitor.visits.count, 1)
        XCTAssertEqual(monitor.areaMatch.percent, 50)
        XCTAssertTrue(monitor.observation.contains("Visit in progress"))
        XCTAssertEqual(monitor.phoneObservation.indicator, .confirmed)
        XCTAssertEqual(monitor.phoneObservation.title, "Your dog is on the couch")
        let entryID = try XCTUnwrap(monitor.visits.first?.id)
        for i in 1...2 {
            await camera.send(image, at: start.addingTimeInterval(Double(38 + i * 2)), detection: id, result: dog(0.21))
            XCTAssertTrue(monitor.observation.contains("Confirming exit \(i)/3"))
            XCTAssertNil(monitor.visits.first?.end)
            XCTAssertEqual(monitor.phoneObservation.indicator, .checking)
            XCTAssertEqual(monitor.phoneObservation.title, "Your dog is off the couch")
            XCTAssertTrue(DebugLog.shared.entries.last?.message.contains("Confirming exit \(i)/3") == true)
        }
        await camera.send(image, at: start.addingTimeInterval(44), detection: id, result: dog(0.2))
        XCTAssertNil(monitor.exitProgress)
        XCTAssertEqual(monitor.visits.first?.id, entryID)
        XCTAssertTrue(monitor.observation.contains("Visit in progress"))
        for t in [46, 48, 50] {
            await camera.send(image, at: start.addingTimeInterval(Double(t)), detection: id, result: dog(0.21))
            if t < 50 { XCTAssertNil(monitor.visits.first?.end) }
        }
        XCTAssertNil(monitor.exitProgress)
        let closed = try XCTUnwrap(monitor.visits.first)
        XCTAssertEqual(closed.reason, .exit)
        XCTAssertEqual(monitor.phoneObservation.indicator, .outside)
        XCTAssertEqual(try XCTUnwrap(closed.end).timeIntervalSince(start), 46, accuracy: 1e-6)
        XCTAssertNotNil(closed.exitPhoto)
        let watch = try XCTUnwrap(monitor.sessions.first)
        let review = SessionReview(watch, visits: monitor.visits, now: start.addingTimeInterval(50))
        // Visit dates round-trip through SQLite as Unix seconds.
        XCTAssertEqual(review.outside.count, 2)
        for (span, expected) in zip(review.outside, [(4.0, 34.0), (46.0, 50.0)]) {
            XCTAssertEqual(span.start.timeIntervalSince(start), expected.0, accuracy: 1e-6)
            XCTAssertEqual(span.end.timeIntervalSince(start), expected.1, accuracy: 1e-6)
        }
    }

    @MainActor func testChangingAnimalFilterRefreshesCameraAndPersists() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let camera = SimulatedCamera()
        let monitor = Monitor(defaults: defaults, history: try History(path: ":memory:"), camera: camera)
        defer { monitor.stop() }
        try await camera.preparePreview(monitor)
        let original = try XCTUnwrap(camera.id)
        XCTAssertFalse(camera.schedule.petFilter.anyAnimal)
        monitor.anyAnimal = true
        XCTAssertTrue(defaults.bool(forKey: "anyAnimal"))
        XCTAssertTrue(camera.schedule.petFilter.anyAnimal)
        XCTAssertNotEqual(camera.id, original)
        await camera.send(try XCTUnwrap(monitor.image), detection: original)
        XCTAssertNil(monitor.dog)
        let beforeChange = try XCTUnwrap(camera.id)
        XCTAssertEqual(camera.schedule.petFilter.minimumPercent, 55)
        monitor.petFilter.minimumPercent = 42
        XCTAssertNotEqual(camera.id, beforeChange)
        camera.restartChecks()
        XCTAssertEqual(camera.schedule.petFilter, PetFilter(anyAnimal: true, minimumPercent: 42))
        let restored = Monitor(defaults: defaults, history: try History(path: ":memory:"), camera: SimulatedCamera())
        XCTAssertEqual(restored.petFilter, camera.schedule.petFilter)
        monitor.anyAnimal = false
        XCTAssertEqual(camera.schedule.petFilter.minimumPercent, 42)
        XCTAssertFalse(camera.schedule.petFilter.anyAnimal)
    }

    func testPetConfidenceUsesLabelAndIncludesExactThreshold() {
        let dog = DogDetection.Candidate(animal: .dog, label: 0.42, confidence: 0.2, bounds: .zero)
        let cat = DogDetection.Candidate(animal: .cat, label: 0.42, confidence: 1, bounds: .zero)
        let lower = PetFilter(minimumPercent: 42)
        XCTAssertNil(DogDetection.evaluate([dog]).box)
        XCTAssertNotNil(DogDetection.evaluate([dog], filter: lower).box)
        XCTAssertNil(DogDetection.evaluate([cat], filter: lower).box)
        XCTAssertNotNil(DogDetection.evaluate([cat], filter: PetFilter(anyAnimal: true, minimumPercent: 42)).box)
        let miss = DogDetection.evaluate([dog], filter: PetFilter(minimumPercent: 43))
        XCTAssertTrue(miss.needsCloseUp)
        XCTAssertTrue(miss.summary.contains("Below 43%"))
        XCTAssertNil(DogDetection.evaluate([], filter: PetFilter(minimumPercent: 0)).box)
    }

    func testDetectionExplainsMissesAndRanksAcceptedDogs() throws {
        let bounds = CGRect(x: 0.1, y: 0.3, width: 0.2, height: 0.5)
        let cat = DogDetection.Candidate(animal: .cat, label: 1, confidence: 1, bounds: bounds)
        let weak = DogDetection.Candidate(animal: .dog, label: 0.54, confidence: 1, bounds: bounds)
        let borderline = DogDetection.Candidate(animal: .dog, label: 0.55, confidence: 0.95, bounds: .zero)
        let strongest = DogDetection.Candidate(animal: .dog, label: 0.96, confidence: 0.8, bounds: bounds)
        XCTAssertEqual(DogDetection.evaluate([]).summary, "No animals returned")
        XCTAssertEqual(DogDetection.evaluate([cat]).summary, "Other animal only")
        let pets = DogDetection.evaluate([strongest, cat], filter: PetFilter(anyAnimal: true))
        XCTAssertEqual(pets.dogs.count, 2)
        XCTAssertTrue(pets.summary.contains("cat label 100.0%"))
        let weakCat = DogDetection.Candidate(animal: .cat, label: 0.54, confidence: 1, bounds: bounds)
        XCTAssertTrue(DogDetection.evaluate([weakCat], filter: PetFilter(anyAnimal: true)).needsCloseUp)
        let rejected = DogDetection.evaluate([weak, cat])
        XCTAssertNil(rejected.box)
        XCTAssertTrue(rejected.summary.contains("Below 55%"))
        XCTAssertFalse(rejected.failed)
        XCTAssertTrue(rejected.needsCloseUp)
        XCTAssertFalse(DogDetection.evaluate([cat]).needsCloseUp)
        let tiny = DogDetection.Candidate(animal: .dog, label: 0.616, confidence: 0.616,
            bounds: CGRect(x: 0.3, y: 0.35, width: 0.025, height: 0.04))
        let accepted = DogDetection.evaluate([tiny])
        XCTAssertEqual(accepted.box?.size, tiny.bounds.size)
        XCTAssertEqual(accepted.dogScore, 0.616)
        XCTAssertFalse(accepted.needsCloseUp)
        XCTAssertNotNil(DogDetection.evaluate([borderline]).box)
        let winner = try XCTUnwrap(DogDetection.evaluate([cat, weak, borderline, strongest]).box)
        XCTAssertEqual(winner.minY, 0.2, accuracy: 0.00001)
        XCTAssertEqual(winner.minX, bounds.minX)
        XCTAssertEqual(winner.size, bounds.size)
    }

    func testCloseUpsRestoreCameraCoordinatesAndSkipPartialBoxes() throws {
        func image(_ w: Int, _ h: Int) throws -> CGImage {
            try XCTUnwrap(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage())
        }
        let empty = DogDetection.evaluate([])
        var checks = 0
        let live = try image(1280, 720)
        let weak = DogDetection.evaluate([.init(animal: .dog, label: 0.52, confidence: 0.52, bounds: .zero)])
        let retry = DogDetector.searchCrops(live, after: weak) { _ in
            DogDetection.evaluate([.init(animal: .dog, label: 0.71, confidence: 0.71,
                bounds: CGRect(x: 0.35, y: 0.35, width: 0.26, height: 0.2))])
        }
        XCTAssertEqual(retry.dogScore, 0.71)
        XCTAssertEqual(try XCTUnwrap(retry.box).width, 0.13, accuracy: 0.0001)
        XCTAssertNil(DogDetector.searchCrops(live, after: weak) { _ in weak }.box)
        let result = DogDetector.searchCrops(live, after: empty) { crop in
            checks += 1
            XCTAssertEqual(crop.width, 640)
            XCTAssertEqual(crop.height, 720)
            if checks == 1 { return DogDetection(box: CGRect(x: 0.8, y: 0.3, width: 0.2, height: 0.3), summary: "clipped") }
            if checks == 2 { return empty }
            return DogDetection(box: CGRect(x: 0.42, y: 0.3, width: 0.28, height: 0.3), summary: "dog")
        }
        let box = try XCTUnwrap(result.box)
        XCTAssertEqual(checks, 3)
        XCTAssertEqual(box.minX, 0.71, accuracy: 0.0001)
        XCTAssertEqual(box.width, 0.14, accuracy: 0.0001)
        XCTAssertEqual(box.minY, 0.30, accuracy: 0.0001)
        XCTAssertTrue(result.summary.contains("Close-up"))
        let bed = WatchArea(name: "Bed", color: 0, seat: Seat(rect: CGRect(x: 0.7, y: 0.44, width: 0.25, height: 0.17)))
        XCTAssertEqual(WatchArea.location(box, in: [bed]).area?.id, bed.id)
        checks = 0
        let portrait = DogDetector.searchCrops(try image(720, 1280), after: empty) { _ in
            checks += 1
            return DogDetection(box: CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4), summary: "dog")
        }
        XCTAssertEqual(checks, 1)
        XCTAssertEqual(try XCTUnwrap(portrait.box).minY, 0.35, accuracy: 0.0001)
        let failed = DogDetector.searchCrops(live, after: empty) { _ in
            DogDetection(box: nil, summary: "Vision error 9", failed: true)
        }
        XCTAssertTrue(failed.failed)
        XCTAssertNil(failed.box)
    }

    func testCloseUpUsesMovingBoxEvenAfterOldRecognitionExpires() throws {
        let image = try XCTUnwrap(CGContext(data: nil, width: 1280, height: 720, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)?.makeImage())
        let detector = DogDetector()
        let start = ContinuousClock.now
        let box = CGRect(x: 0.1, y: 0.35, width: 0.1, height: 0.2)
        _ = detector.refine(image, full: DogDetection(box: box, summary: "Dog"), at: start) { _ in .evaluate([]) }
        let moved = CGRect(x: 0.53, y: 0.45, width: 0.26, height: 0.12)
        for t in [1, 21] {
            let result = detector.refine(image, full: .evaluate([]), at: start + .seconds(t), trackedBox: moved) { crop in
                XCTAssertEqual(crop.width, 612)
                return DogDetection(box: CGRect(x: 0.25, y: 0.35, width: 0.5, height: 0.3), summary: "Dog")
            }
            XCTAssertEqual(try XCTUnwrap(result.box).midX, moved.midX, accuracy: 0.001)
        }
    }

    func testRecheckUsesNewEvidenceAndExpiresWithoutRefreshingOnMisses() throws {
        let image = try XCTUnwrap(CGContext(data: nil, width: 1280, height: 720, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage())
        let detector = DogDetector()
        let start = ContinuousClock.now
        let box = CGRect(x: 0.30, y: 0.40, width: 0.10, height: 0.20)
        let hit = DogDetection(box: box, summary: "dog", dogScore: 0.65)
        let miss = DogDetection.evaluate([])
        let full = detector.refine(image, full: hit, at: start) { _ in
            XCTFail("No need to crop when the dog was already found")
            return miss
        }
        XCTAssertEqual(full.box, box)
        let recovered = detector.refine(image, full: miss, at: start + .seconds(2)) { crop in
            XCTAssertEqual(crop.width, 360)
            XCTAssertEqual(crop.height, 360)
            return DogDetection(box: CGRect(x: 0.3, y: 0.30, width: 0.4, height: 0.4),
                                summary: "dog", dogScore: 0.73)
        }
        XCTAssertTrue(recovered.summary.contains("Last position"))
        let mapped = try XCTUnwrap(recovered.box)
        XCTAssertEqual(mapped.midX, box.midX, accuracy: 1e-6)
        XCTAssertEqual(mapped.midY, box.midY, accuracy: 1e-6)
        XCTAssertEqual(mapped.height, box.height, accuracy: 1e-6)
        XCTAssertEqual(recovered.dogScore, 0.73)
        for seconds in stride(from: 4, through: 18, by: 2) {
            var attempts = 0
            let result = detector.refine(image, full: miss, at: start + .seconds(seconds)) { _ in
                attempts += 1
                return miss
            }
            XCTAssertNil(result.box, "Old boxes must never count as new sightings")
            XCTAssertEqual(attempts, seconds < 18 ? 4 : 3)
        }
        _ = detector.refine(image, full: hit, at: start + .seconds(20)) { _ in
            XCTFail("A full-frame hit should skip closer views")
            return miss
        }
        var attempts = 0
        _ = detector.refine(image, full: miss, at: start + .seconds(22)) { _ in
            attempts += 1
            return miss
        }
        XCTAssertEqual(attempts, 4, "A new sighting restores the last-position check")
    }

    @MainActor func testReacquisitionAfterFiveEmptyChecks() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let camera = SimulatedCamera()
        let monitor = Monitor(defaults: defaults, history: try History(path: ":memory:"), camera: camera)
        monitor.visitBreakSeconds = 0 // Exercise immediate closure with short breaks disabled.
        let image = try XCTUnwrap(CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage())
        monitor.prepare()
        defer { monitor.stop() }
        for _ in 0..<100 where camera.receive == nil { try await Task.sleep(for: .milliseconds(10)) }
        let id = try XCTUnwrap(camera.id)
        await camera.send(image, detection: id)
        await monitor.arm()
        let start = Date()
        for t in [0, 2, 4] { await camera.send(image, at: start.addingTimeInterval(Double(t)), detection: id) }
        XCTAssertEqual(monitor.visits.count, 1)
        for t in [6, 8, 10, 13, 15] {
            await camera.send(image, at: start.addingTimeInterval(Double(t)), detection: id, result: .evaluate([]))
            XCTAssertNil(monitor.dog)
            XCTAssertEqual(monitor.observation.contains("Checking again"), t < 15)
            XCTAssertEqual(monitor.phoneObservation.indicator, t < 15 ? .checking : .notDetected)
            XCTAssertEqual(camera.id, id)
        }
        XCTAssertEqual(monitor.visits.first?.reason, .lost)
        XCTAssertEqual(try XCTUnwrap(monitor.visits.first?.end).timeIntervalSince(start), 4, accuracy: 1e-6)
        for t in [17, 19, 21] { await camera.send(image, at: start.addingTimeInterval(Double(t)), detection: id) }
        XCTAssertEqual(monitor.visits.count, 2)
        XCTAssertTrue(monitor.observation.contains("Visit in progress"))
        XCTAssertEqual(monitor.phase, .armed)
    }

    @MainActor func testOneSightingThenMissStaysVisibleWithoutRecordingAVisit() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let camera = SimulatedCamera()
        let monitor = Monitor(defaults: defaults, history: try History(path: ":memory:"), camera: camera)
        let image = try XCTUnwrap(CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage())
        monitor.prepare()
        defer { monitor.stop() }
        for _ in 0..<100 where camera.receive == nil { try await Task.sleep(for: .milliseconds(10)) }
        let id = try XCTUnwrap(camera.id)
        await camera.send(image, detection: id)
        monitor.areas[0].name = "Bed"
        await monitor.arm()
        XCTAssertEqual(camera.id, id)
        let start = Date()
        await camera.send(image, at: start, detection: id)
        XCTAssertEqual(monitor.sighting?.checks, 1)
        XCTAssertEqual(monitor.sighting?.area.name, "Bed")
        XCTAssertTrue(monitor.observation.contains("Confirming visit 1/2"))
        await camera.send(image, at: start.addingTimeInterval(2), detection: id, result: .evaluate([]))
        XCTAssertTrue(monitor.visits.isEmpty)
        XCTAssertEqual(monitor.sighting?.pending, false)
        XCTAssertEqual(monitor.sighting?.date, start)
        XCTAssertEqual(monitor.sighting?.dogScore, 0.616)
        XCTAssertNil(monitor.dogScore)
        XCTAssertTrue(DebugLog.shared.entries.last?.message.contains("reset after 1/2") == true)
        for i in 2...3 { await camera.send(image, at: start.addingTimeInterval(Double(i * 2)), detection: id) }
        XCTAssertNil(monitor.sighting)
        XCTAssertEqual(monitor.visits.count, 1)
        XCTAssertEqual(try XCTUnwrap(monitor.visits.first).start.timeIntervalSince(start), 4, accuracy: 0.000001)
    }

    @MainActor func testVisionErrorKeepsCameraRunningAndResetsPendingEntry() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let camera = SimulatedCamera()
        let monitor = Monitor(defaults: defaults, history: try History(path: ":memory:"), camera: camera)
        let image = try XCTUnwrap(CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage())
        monitor.prepare()
        defer { monitor.stop() }
        for _ in 0..<100 where camera.receive == nil { try await Task.sleep(for: .milliseconds(10)) }
        let id = try XCTUnwrap(camera.id)
        await camera.send(image, detection: id)
        await monitor.arm()
        let start = Date()
        await camera.send(image, at: start, detection: id)
        let failure = DogDetection(box: nil, summary: "Vision error 9", failed: true)
        await camera.send(image, at: start.addingTimeInterval(2), detection: id, result: failure)
        XCTAssertEqual(monitor.phase, .armed)
        XCTAssertTrue(monitor.image === image)
        XCTAssertNil(monitor.dog)
        XCTAssertTrue(monitor.observation.contains("unavailable"))
        XCTAssertEqual(monitor.phoneObservation.title, "Detection unavailable")
        XCTAssertEqual(monitor.phoneObservation.indicator, .unavailable)
        XCTAssertEqual(DebugLog.shared.entries.last?.message, "Visit reset after 1/2 · Vision error 9")
        XCTAssertEqual(monitor.sighting?.pending, false)
        await camera.send(image, at: start.addingTimeInterval(6), detection: id)
        XCTAssertNotNil(monitor.dog)
        XCTAssertFalse(monitor.observation.contains("unavailable"))
        XCTAssertTrue(monitor.visits.isEmpty)
        await camera.send(image, at: start.addingTimeInterval(8), detection: id)
        XCTAssertEqual(monitor.visits.count, 1)
    }

    @MainActor func testLegacyAreaAlertStaysWithLastLayoutOnly() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let camera = SimulatedCamera()
        var old = WatchArea.couch
        old.name = "Bed"
        let layout = "seat.old.48x32", other = "seat.test.48x32"
        defaults.set(try JSONEncoder().encode([old]), forKey: "areas." + layout)
        defaults.set(try JSONEncoder().encode([WatchArea.couch]), forKey: "areas." + other)
        defaults.set(layout, forKey: "lastAreaLayout")
        var alerts = AlertPreferences()
        alerts.areaIDs.insert(old.id)
        defaults.set(try JSONEncoder().encode(alerts), forKey: "alertPreferences")
        func launch() throws -> Monitor {
            Monitor(defaults: defaults, history: try History(path: ":memory:"), camera: camera)
        }
        let first = try launch()
        let bed = first.areas[0]
        XCTAssertNotEqual(bed.id, old.id)
        XCTAssertEqual(first.alerts.areaIDs, [bed.id])
        try await camera.preparePreview(first)
        let otherID = first.areas[0].id
        XCTAssertNotEqual(otherID, bed.id)
        XCTAssertNotEqual(otherID, old.id)
        XCTAssertFalse(first.alerts.areaIDs.contains(otherID))
        await first.enableStandby()
        first.stop()
        let next = try launch()
        XCTAssertEqual(next.alerts.areaIDs, [bed.id])
        XCTAssertEqual(next.areas.first?.id, otherID)
        defaults.removeObject(forKey: "areas." + other)
        try await camera.preparePreview(next)
        XCTAssertFalse([old.id, bed.id, otherID].contains(next.areas[0].id))
        next.stop()
    }

    @MainActor func testSavedSetupRestoresPreferencesAndValidLayout() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let camera = SimulatedCamera()
        func newMonitor() throws -> Monitor {
            Monitor(defaults: defaults, history: try History(path: ":memory:"), camera: camera)
        }
        let first = try newMonitor()
        try await camera.preparePreview(first)
        first.areas[0].name = "  Sofa  "
        first.minutes = 30
        first.trackingEnabled = false
        let end = Date().addingTimeInterval(3600)
        defaults.set(end, forKey: "pendingStopAt")
        await first.enableStandby()
        first.stop()

        let second = try newMonitor()
        XCTAssertEqual(second.minutes, 30)
        XCTAssertFalse(second.trackingEnabled)
        XCTAssertNil(second.standby?.limit)
        XCTAssertNil(defaults.object(forKey: "pendingStopAt"))
        try await camera.preparePreview(second)
        second.trackingEnabled = true
        XCTAssertEqual(second.areas.first?.name, "Sofa")
        second.areas[0].name = ""
        second.stop()

        let third = try newMonitor()
        try await camera.preparePreview(third)
        XCTAssertEqual(third.areas.first?.name, "Sofa")
        await third.arm()
        XCTAssertEqual(third.phase, .armed)
        third.stop()
        XCTAssertNil(try newMonitor().standby?.limit)
        defaults.set(Date.distantPast, forKey: "pendingStopAt")
        XCTAssertNil(try newMonitor().standby?.limit)
    }

    @MainActor func testDisplayAwakeOnlyDuringLocalMonitoring() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let camera = SimulatedCamera()
        let monitor = Monitor(defaults: defaults, history: try History(path: ":memory:"), camera: camera)
        defer { monitor.stop() }
        XCTAssertFalse(monitor.keepDisplayAwake)
        try await camera.preparePreview(monitor)
        await monitor.arm()
        XCTAssertFalse(monitor.keepingDisplayAwake)
        monitor.keepDisplayAwake = true
        XCTAssertTrue(monitor.keepingDisplayAwake)
        monitor.keepDisplayAwake = false
        XCTAssertFalse(monitor.keepingDisplayAwake)
        XCTAssertFalse(monitor.keepDisplayAwake)
        monitor.stop()

        try await camera.preparePreview(monitor)
        monitor.keepDisplayAwake = true
        XCTAssertTrue(defaults.bool(forKey: "keepDisplayAwake"))
        XCTAssertFalse(monitor.keepingDisplayAwake)
        let image = try XCTUnwrap(monitor.image)
        await monitor.arm()
        XCTAssertTrue(monitor.keepingDisplayAwake)
        XCTAssertTrue(monitor.pause())
        XCTAssertFalse(monitor.keepingDisplayAwake)
        monitor.resumeOnMac()
        for _ in 0..<100 where camera.receive == nil { try await Task.sleep(for: .milliseconds(5)) }
        await camera.send(image, detection: camera.id)
        XCTAssertTrue(monitor.keepingDisplayAwake)
        monitor.stop()
        XCTAssertFalse(monitor.keepingDisplayAwake)
    }

    @MainActor func testAreaEditorPersistsAcrossWatches() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let camera = SimulatedCamera()
        let monitor = Monitor(defaults: defaults, history: try History(path: ":memory:"), camera: camera)
        let image = try XCTUnwrap(CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage())
        let oldSeat = Seat(rect: CGRect(x: 0.2, y: 0.45, width: 0.55, height: 0.36))
        defaults.set(try JSONEncoder().encode(oldSeat), forKey: "seat.test.16x16")
        monitor.dogName = "  Francis "
        XCTAssertEqual(monitor.header, "Francis CouchWatch")
        monitor.trackingEnabled = false
        XCTAssertEqual(monitor.header, "Francis CouchWatch")
        monitor.trackingEnabled = true
        var saved: [WatchArea] = []
        for pass in 0...1 {
            monitor.prepare()
            for _ in 0..<100 where camera.receive == nil { try await Task.sleep(for: .milliseconds(10)) }
            await camera.send(image, detection: camera.id)
            XCTAssertEqual(monitor.areas.first?.seat, oldSeat)
            if pass == 0 {
                monitor.drawing = true
                XCTAssertFalse(monitor.ready)
                monitor.addArea(Seat(rect: CGRect(x: 0.01, y: 0.10, width: 0.17, height: 0.31)))
                XCTAssertEqual(monitor.areas.last?.name, "Bed")
                monitor.areas[1].name = "Couch"
                XCTAssertFalse(monitor.ready)
                monitor.areas[1].name = "Window seat"
                monitor.areas[1].color = 0x123456
                saved = monitor.areas
            } else {
                XCTAssertEqual(monitor.areas, saved)
                monitor.addArea(Seat())
                let removed = monitor.selectedArea
                monitor.removeArea(removed)
                XCTAssertEqual(monitor.areas, saved)
                XCTAssertEqual(monitor.selectedArea, saved[0].id)
            }
            XCTAssertTrue(monitor.ready)
            await monitor.arm()
            XCTAssertEqual(monitor.sessions.first?.areas, saved)
            monitor.stop()
        }
        XCTAssertEqual(monitor.sessions.count, 2)
    }

    func testEmptyRoomChecksSixTimesPerMinuteAndWakesOnFirstSighting() {
        let start = ContinuousClock.now
        var schedule = DetectionSchedule(id: UUID())
        var checks: [Int] = []
        for tick in 0..<600 {
            guard schedule.take(at: start + .milliseconds(100 * tick)) != nil else { continue }
            checks.append(tick)
            schedule.update(.search)
        }
        XCTAssertEqual(checks, [0, 100, 200, 300, 400, 500])
        XCTAssertEqual(schedule.rate, .every(.ten))
        XCTAssertEqual(schedule.rate.energy, "Low energy")
        XCTAssertEqual(schedule.interval, .two, "Idle search must not expand the visit confirmation window")
        let arrival = start + .seconds(60)
        XCTAssertNotNil(schedule.take(at: arrival))
        schedule.update(.track(confirmed: false))
        XCTAssertEqual(schedule.rate, .fast)
        XCTAssertNil(schedule.take(at: arrival + .milliseconds(499)))
        XCTAssertNotNil(schedule.take(at: arrival + .milliseconds(500)))
        schedule.update(.track(confirmed: true))
        XCTAssertEqual(schedule.rate, .fast)
    }

    @MainActor func testSearchRechecksErrorsAndBreaksWithoutSlowingEntry() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let camera = SimulatedCamera()
        let monitor = Monitor(defaults: defaults, history: try History(path: ":memory:"), camera: camera)
        defer { monitor.stop() }
        try await camera.preparePreview(monitor)
        let image = try XCTUnwrap(monitor.image)
        monitor.areas[0].seat = Seat(rect: CGRect(x: 0.3, y: 0.3, width: 0.5, height: 0.5))
        await monitor.arm()
        let start = ContinuousClock.now
        let date = Date()
        func check(_ seconds: Double, _ result: DogDetection? = nil) async throws {
            let id = try XCTUnwrap(camera.schedule.take(at: start + .seconds(seconds)))
            await camera.send(image, at: date.addingTimeInterval(seconds), detection: id, result: result)
        }
        try await check(0, .evaluate([]))
        XCTAssertEqual(camera.schedule.rate, .every(.ten))
        await camera.send(image, detection: nil)
        XCTAssertEqual(monitor.liveCheckRate, .every(.ten))
        try await check(10, DogDetection(box: nil, summary: "Failed", failed: true))
        XCTAssertEqual(camera.schedule.rate, .every(.two))
        try await check(12, .evaluate([]))
        XCTAssertEqual(camera.schedule.rate, .every(.ten))
        try await check(22)
        XCTAssertEqual(camera.schedule.rate, .fast)
        try await check(22.5)
        let original = try XCTUnwrap(monitor.visits.first)
        XCTAssertEqual(original.start.timeIntervalSince(date), 22, accuracy: 1e-6)
        let outside = DogDetection(box: CGRect(x: 0, y: 0, width: 0.1, height: 0.1), summary: "Outside")
        for t in [23, 25, 27] { try await check(Double(t), outside) }
        XCTAssertTrue(monitor.awaitingReturn)
        try await check(29, .evaluate([]))
        XCTAssertEqual(camera.schedule.rate, .every(.two))
        try await check(43) // Return exactly 20 seconds after the first outside check.
        XCTAssertEqual(camera.schedule.rate, .fast)
        XCTAssertFalse(monitor.awaitingReturn)
        XCTAssertEqual(monitor.visits.map(\.id), [original.id])
    }

    func testDetectionSchedule() {
        let now = ContinuousClock.now
        var off = DetectionSchedule(id: nil)
        for seconds in 0...20 { XCTAssertNil(off.take(at: now + .seconds(seconds))) }
        let id = UUID()
        var on = DetectionSchedule(id: id)
        XCTAssertEqual(on.rate.label, "Checks every 2s")
        XCTAssertEqual(on.rate.energy, "Moderate energy")
        XCTAssertEqual(on.take(at: now), id)
        XCTAssertNil(on.take(at: now + .milliseconds(1999)))
        XCTAssertEqual(on.take(at: now + .seconds(2)), id)
        on.update(.track(confirmed: false))
        XCTAssertNil(on.take(at: now + .milliseconds(2499)))
        XCTAssertEqual(on.take(at: now + .milliseconds(2500)), id)
        XCTAssertEqual(on.take(at: now + .seconds(150)), id)
        XCTAssertEqual(on.interval, .two, "No confirmed visit")
        on.update(.track(confirmed: true))
        XCTAssertEqual(on.take(at: now + .seconds(152)), id)
        XCTAssertEqual(on.interval, .two, "Time outside the area cannot establish rest")
        XCTAssertEqual(on.take(at: now + .seconds(270)), id)
        XCTAssertEqual(on.interval, .ten)
        XCTAssertEqual(on.rate.label, "Checks every 10s")
        XCTAssertEqual(on.rate.energy, "Low energy")
        XCTAssertNil(on.take(at: now + .seconds(279)))
        XCTAssertEqual(on.take(at: now + .seconds(450)), id)
        XCTAssertEqual(on.interval, .twenty)
        XCTAssertEqual(on.rate.label, "Checks every 20s")
        XCTAssertNil(on.take(at: now + .seconds(469)))
        on.moved(at: now + .seconds(469))
        XCTAssertEqual(on.take(at: now + .seconds(469)), id)
        XCTAssertTrue(on.fast)
        XCTAssertEqual(on.rate.label, "2 checks per second")
        XCTAssertEqual(on.rate.energy, "Higher energy")
        XCTAssertEqual(on.interval, .two)
        on.update(.search)
        XCTAssertFalse(on.fast)
    }

    @MainActor func testPhoneTrackingIsLimitedToOneWatch() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let camera = SimulatedCamera()
        let monitor = Monitor(defaults: defaults, history: try History(path: ":memory:"), camera: camera)
        defer { monitor.stop() }
        monitor.setSessionTracking(false)
        XCTAssertTrue(monitor.trackingEnabled)
        monitor.prepare()
        for _ in 0..<100 where camera.receive == nil { try await Task.sleep(for: .milliseconds(10)) }
        let image = try XCTUnwrap(CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage())
        await camera.send(image, detection: camera.id)
        await monitor.arm()
        let watchID = monitor.watchID
        await camera.send(image, detection: camera.id)
        XCTAssertNotNil(monitor.liveCheckRate)
        monitor.setSessionTracking(false)
        XCTAssertNil(monitor.liveCheckRate)
        XCTAssertNil(camera.id)
        XCTAssertEqual(monitor.phase, .armed)
        monitor.setSessionTracking(true)
        XCTAssertNotNil(camera.id)
        XCTAssertEqual(monitor.watchID, watchID)
        monitor.setSessionTracking(false)
        monitor.stop()
        XCTAssertTrue(monitor.trackingEnabled)
    }

    @MainActor func testIgnoreShortBreaksPersists() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let history = try History(path: ":memory:")
        let monitor = Monitor(defaults: defaults, history: history, camera: SimulatedCamera())
        XCTAssertEqual(monitor.visitBreakSeconds, 20)
        monitor.visitBreakSeconds = 180
        let reopened = Monitor(defaults: defaults, history: history, camera: SimulatedCamera())
        XCTAssertEqual(reopened.visitBreakSeconds, 180)
        reopened.visitBreakSeconds = 0
        let disabled = Monitor(defaults: defaults, history: history, camera: SimulatedCamera())
        XCTAssertEqual(disabled.visitBreakSeconds, 0)
    }

    @MainActor func testSaveExitPhotosPersists() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let history = try History(path: ":memory:")
        let monitor = Monitor(defaults: defaults, history: history, camera: SimulatedCamera())
        XCTAssertTrue(monitor.saveExitPhotos)
        monitor.saveExitPhotos = false
        let reopened = Monitor(defaults: defaults, history: history, camera: SimulatedCamera())
        XCTAssertFalse(reopened.saveExitPhotos)
    }

    @MainActor func testToggleDuringWatchAndRelaunch() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let camera = SimulatedCamera()
        let history = try History(path: ":memory:")
        let monitor = Monitor(defaults: defaults, history: history, camera: camera)
        defer { monitor.stop() }
        XCTAssertTrue(monitor.trackingEnabled)
        monitor.dogName = "Francesco"
        monitor.trackingEnabled = false
        monitor.prepare()
        for _ in 0..<100 where camera.receive == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(camera.receive)
        XCTAssertNil(camera.id)
        let context = try XCTUnwrap(CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let image = try XCTUnwrap(context.makeImage())
        await camera.send(image, detection: nil)
        XCTAssertTrue(monitor.ready)
        await monitor.arm()
        let session = monitor.watchID
        XCTAssertTrue(monitor.fresh)
        XCTAssertEqual(monitor.observation, "Camera only · Tracking off")

        monitor.trackingEnabled = true
        let original = try XCTUnwrap(camera.id)
        let start = Date().addingTimeInterval(-2)
        await camera.send(image, at: start, detection: original)
        XCTAssertEqual(monitor.observation, "Francesco is on the couch · Confirming visit 1/2")
        XCTAssertEqual(monitor.phoneObservation.title, "Francesco is on the couch")
        XCTAssertEqual(monitor.phoneObservation.indicator, .checking)
        monitor.dogName = "  "
        XCTAssertEqual(monitor.observation, "Your dog is on the couch · Confirming visit 1/2")
        monitor.dogName = "Francesco"
        await camera.send(image, at: start.addingTimeInterval(2), detection: original)
        try await Task.sleep(for: .seconds(2))
        await camera.send(image, at: start.addingTimeInterval(4), detection: original)
        XCTAssertEqual(monitor.visits.count, 1)
        XCTAssertNil(monitor.visits.first?.end)

        XCTAssertEqual(camera.id, original)
        XCTAssertEqual(monitor.watchID, session)
        XCTAssertNil(monitor.visits.first?.end)
        monitor.trackingEnabled = false
        XCTAssertNil(camera.id)
        XCTAssertNil(monitor.dog)
        XCTAssertEqual(monitor.visits.first?.reason, .trackingOff)
        await camera.send(image, detection: original)
        XCTAssertTrue(monitor.fresh)
        XCTAssertEqual(monitor.phase, .armed)
        XCTAssertEqual(monitor.watchID, session)
        XCTAssertEqual(monitor.observation, "Camera only · Tracking off")
        monitor.trackingEnabled = true
        XCTAssertNotEqual(camera.id, original)
        await camera.send(image, detection: original)
        XCTAssertNil(monitor.dog)
        await camera.send(image, detection: camera.id)
        XCTAssertNotNil(monitor.dog)
        monitor.trackingEnabled = false
        monitor.stop()

        let reopened = Monitor(defaults: defaults, history: history, camera: SimulatedCamera())
        XCTAssertFalse(reopened.trackingEnabled)
        XCTAssertEqual(reopened.dogName, "Francesco")
        XCTAssertEqual(reopened.visits.count, 1)
        XCTAssertEqual(reopened.visits.first?.reason, .trackingOff)
    }
}
