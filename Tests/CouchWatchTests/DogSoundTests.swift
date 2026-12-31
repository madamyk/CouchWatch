import XCTest
import CoreGraphics
import SoundAnalysis
import AVFoundation
@testable import CouchWatch
@testable import CouchWatchApp

final class SimulatedSounds: DogSoundSource {
    var authorized = true
    let liveAudio = LiveAudioTap()
    var gate = DogSoundGate()
    func setEnabled(barks: Bool, whimpersAndHowls: Bool) {
        gate.setEnabled(barks: barks, whimpersAndHowls: whimpersAndHowls)
    }
    var send: ((DogSoundSignal) -> Void)?
    var clips: SoundClipBuffer?
    var starts = 0
    var stops = 0
    func start(clips: SoundClipBuffer, _ receive: @escaping (DogSoundSignal) -> Void) {
        self.clips = clips
        starts += 1
        send = receive
        receive(.listening)
    }
    func stop() { stops += 1 }
}

final class DogSoundTests: XCTestCase {
    private func fill(_ clips: SoundClipBuffer, rate: Int, seconds: Range<Int>) throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1))
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(rate)))
        pcm.frameLength = pcm.frameCapacity
        for second in seconds {
            let channel = try XCTUnwrap(pcm.floatChannelData?[0])
            channel.update(repeating: Float(second) / 16, count: rate)
            clips.append(pcm, at: rate * second)
        }
    }

    func testBoundedClipUsesSampleClockAndProducesPlayableWAV() throws {
        for rate in [8000, 16000, 44100, 48000] {
            let clips = SoundClipBuffer()
            clips.configure(rate: rate)
            try fill(clips, rate: rate, seconds: 0..<1)
            XCTAssertNil(clips.clip(midpoint: 0.5))
            clips.setEnabled(true)
            try fill(clips, rate: rate, seconds: 1..<11)
            XCTAssertNil(clips.clip(midpoint: 2))
            let wav = try XCTUnwrap(clips.clip(midpoint: 6))
            let hz = min(rate, 16000)
            XCTAssertEqual(wav.count, 44 + 10 * hz)
            XCTAssertEqual(String(decoding: wav.prefix(4), as: UTF8.self), "RIFF")
            for second in 0..<5 {
                let i = 44 + hz * (2 * second + 1)
                let sample = Int(wav[i]) + 256 * Int(wav[i+1])
                XCTAssertEqual(sample, (second + 5) * 2048, accuracy: 10)
            }
            clips.setEnabled(false)
            XCTAssertNil(clips.clip(midpoint: 6))
        }
    }

    @MainActor func testClipsDefaultOnAndFinishWhenWatchEnds() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "detectWhimpersAndHowls")
        defaults.set(false, forKey: "trackCouchVisits")
        let camera = SimulatedCamera()
        let source = SimulatedSounds()
        let history = try History(path: ":memory:")
        let monitor = Monitor(defaults: defaults, history: history, camera: camera,
            requestMicrophone: { true }, makeDogSoundSource: { source })
        defer { monitor.stop() }
        XCTAssertTrue(monitor.saveSoundClips)
        try await camera.preparePreview(monitor)
        await monitor.arm()
        let clips = try XCTUnwrap(source.clips)
        clips.configure(rate: 48000)
        try fill(clips, rate: 48000, seconds: 0..<2)
        let start = Date()
        source.send?(.episode(.init(kind: .howl, time: start), 0.9, midpoint: 1))
        for _ in 0..<100 where monitor.sessions.first?.sounds.count != 1 { await Task.yield() }
        monitor.tick()
        XCTAssertNil(monitor.sessions.first?.sounds.first?.clipID)
        try fill(clips, rate: 48000, seconds: 2..<5)
        monitor.tick()
        let id = try XCTUnwrap(monitor.sessions.first?.sounds.first?.clipID)
        XCTAssertEqual(monitor.soundClip(id)?.count, 160044)
        source.send?(.episode(.init(kind: .whimper, time: Date()), 0.9, midpoint: 4))
        for _ in 0..<100 where monitor.sessions.first?.sounds.count != 2 { await Task.yield() }
        monitor.stop()
        XCTAssertTrue(monitor.saveSoundClips)
        let saved = try XCTUnwrap(history.sessions().first)
        XCTAssertEqual(saved.sounds.first?.clipID, id)
        let partial = try XCTUnwrap(saved.sounds.last?.clipID)
        XCTAssertEqual(monitor.soundClip(partial)?.count, 64044)
        XCTAssertNil(clips.clip(midpoint: 4))
    }

    @MainActor func testClipPreferencePersistsAndDoesNotRequestMicrophone() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let camera = SimulatedCamera()
        let source = SimulatedSounds()
        var checks = 0
        let history = try History(path: ":memory:")
        func makeMonitor() -> Monitor {
            Monitor(defaults: defaults, history: history, camera: camera,
                    requestMicrophone: { checks += 1; return true }, makeDogSoundSource: { source })
        }
        let first = makeMonitor()
        first.saveSoundClips = false
        await first.setSoundDetection(.detectBarks, enabled: true)
        XCTAssertEqual(checks, 0)
        let monitor = makeMonitor()
        defer { monitor.stop() }
        XCTAssertFalse(monitor.saveSoundClips)
        XCTAssertTrue(monitor.detectBarks)
        try await camera.preparePreview(monitor)
        XCTAssertEqual(checks, 1)
        await monitor.arm()
        XCTAssertEqual(checks, 2)
        let clips = try XCTUnwrap(source.clips)
        clips.configure(rate: 16000)
        try fill(clips, rate: 16000, seconds: 0..<1)
        XCTAssertNil(clips.clip(midpoint: 0.5))
        monitor.saveSoundClips = true
        try fill(clips, rate: 16000, seconds: 1..<2)
        XCTAssertNotNil(clips.clip(midpoint: 1.5))
        source.send?(.episode(.init(kind: .bark, time: Date()), 0.9, midpoint: 1.5))
        for _ in 0..<100 where monitor.sessions.first?.sounds.count != 1 { await Task.yield() }
        monitor.saveSoundClips = false
        XCTAssertNil(clips.clip(midpoint: 1.5))
        XCTAssertEqual(checks, 2)
        monitor.stop()
        XCTAssertNil(try XCTUnwrap(history.sessions().first?.sounds.first).clipID)
        XCTAssertFalse(monitor.saveSoundClips)
    }

    func testSoundMarkersGroupOverlapsWithoutLosingTimes() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let sounds = [0, 4, 12, 49, 99, 100].map { second in
            DogSound(kind: second == 4 ? .howl : .bark, time: start.addingTimeInterval(Double(second)))
        }
        let chart = VisitTimeline(visits: [], now: start.addingTimeInterval(100),
                                  window: WatchSession(start: start, areas: []))
        let markers = SoundMarker.layout(sounds, chart: chart, width: 200)
        XCTAssertEqual(markers.map(\.x), [18, 98, 182])
        XCTAssertEqual(markers.map { $0.sounds.count }, [3, 1, 2])
        XCTAssertEqual(markers.flatMap(\.sounds), sounds)
        XCTAssertEqual(markers[0].next(after: nil), sounds[0].time)
        XCTAssertEqual(markers[0].next(after: .time(sounds[0].time)), sounds[1].time)
        XCTAssertEqual(markers[0].next(after: .time(sounds[2].time)), sounds[0].time)
        XCTAssertEqual(markers[2].next(after: .time(sounds[4].time)), sounds[5].time)
        XCTAssertTrue(SoundMarker.layout([], chart: chart, width: 1).isEmpty)
        let expanded = SoundMarker.layout(sounds, chart: chart, width: 2000)
        XCTAssertEqual(expanded.count, 5)
    }

    @MainActor func testBarkPhotoRequiresVisibleDogAndOnlyOnePhotoIsStored() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "detectBarks")
        let camera = SimulatedCamera()
        let source = SimulatedSounds()
        let db = try History(path: ":memory:")
        let monitor = Monitor(defaults: defaults, history: db, camera: camera,
            requestMicrophone: { true }, makeDogSoundSource: { source })
        defer { monitor.stop() }
        try await camera.preparePreview(monitor)
        let image = try XCTUnwrap(monitor.image)
        await monitor.arm()
        for _ in 0..<50 where !monitor.soundListening { await Task.yield() }
        let start = Date()
        await camera.send(image, at: start, detection: camera.id, result: .evaluate([]))
        source.send?(.episode(.init(kind: .bark, time: start), 0.9))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(monitor.sessions.first?.sounds.count, 1)
        XCTAssertNil(monitor.sessions.first?.sounds.first?.photo)
        let later = start.addingTimeInterval(1.5)
        let outside = DogDetection(box: CGRect(x: 0, y: 0, width: 0.05, height: 0.05), summary: "Outside")
        await camera.send(image, at: later, detection: camera.id, result: outside)
        source.send?(.continuedBark(start: start, at: later))
        for _ in 0..<100 where monitor.sessions.first?.sounds.first?.photo == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        let photo = try XCTUnwrap(monitor.sessions.first?.sounds.first?.photo)
        XCTAssertEqual(photo.time, later)
        let jpeg = try XCTUnwrap(monitor.barkPhoto(photo.id))
        XCTAssertTrue(jpeg.starts(with: [0xff, 0xd8]))
        XCTAssertTrue(monitor.visits.isEmpty)
        await camera.send(image, at: start.addingTimeInterval(3), detection: camera.id)
        source.send?(.continuedBark(start: start, at: start.addingTimeInterval(3)))
        monitor.trackingEnabled = false
        source.send?(.episode(.init(kind: .bark, time: start.addingTimeInterval(10)), 0.88))
        try await Task.sleep(for: .milliseconds(20))
        let saved = try XCTUnwrap(db.sessions().first)
        XCTAssertEqual(saved.sounds.count, 2)
        XCTAssertEqual(saved.sounds.first?.photo?.id, photo.id)
        XCTAssertNil(saved.sounds.last?.photo)
    }

    @MainActor func testSetupSoundChoicesPersistAcrossCancelWatchAndRelaunch() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let camera = SimulatedCamera()
        let source = SimulatedSounds()
        var checks = 0
        func newMonitor() throws -> Monitor {
            Monitor(defaults: defaults, history: try History(path: ":memory:"), camera: camera,
                    requestMicrophone: { checks += 1; return true }, makeDogSoundSource: { source })
        }
        let first = try newMonitor()
        try await camera.preparePreview(first)
        XCTAssertFalse(first.detectBarks)
        XCTAssertFalse(first.detectWhimpersAndHowls)
        XCTAssertEqual(checks, 0)
        await first.setSoundDetection(.detectBarks, enabled: true)
        await first.setSoundDetection(.detectWhimpersAndHowls, enabled: true)
        XCTAssertTrue(defaults.bool(forKey: "detectBarks"))
        XCTAssertTrue(defaults.bool(forKey: "detectWhimpersAndHowls"))
        first.stop()
        let monitor = try newMonitor()
        XCTAssertTrue(monitor.detectBarks)
        XCTAssertTrue(monitor.detectWhimpersAndHowls)
        try await camera.preparePreview(monitor)
        await monitor.setSoundDetection(.detectBarks, enabled: false)
        XCTAssertTrue(monitor.detectWhimpersAndHowls)
        await monitor.arm()
        XCTAssertEqual(source.starts, 1)
        monitor.stop()
        let next = try newMonitor()
        XCTAssertFalse(next.detectBarks)
        XCTAssertTrue(next.detectWhimpersAndHowls)
        try await camera.preparePreview(next)
        await next.setSoundDetection(.detectWhimpersAndHowls, enabled: false)
        await next.arm()
        XCTAssertEqual(next.phase, .armed)
        XCTAssertEqual(source.starts, 1)
        next.stop()
        XCTAssertFalse(try newMonitor().soundEnabled)
    }

    @MainActor func testDeniedSetupMicrophoneCannotEnableSavedDetection() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let camera = SimulatedCamera()
        let monitor = Monitor(defaults: defaults, history: try History(path: ":memory:"),
                              camera: camera, requestMicrophone: { false })
        defer { monitor.stop() }
        try await camera.preparePreview(monitor)
        await monitor.setSoundDetection(.detectBarks, enabled: true)
        XCTAssertTrue(monitor.microphoneDenied)
        XCTAssertNotNil(monitor.soundIssue)
        XCTAssertFalse(monitor.soundEnabled)
        XCTAssertFalse(defaults.bool(forKey: "detectBarks"))
    }

    @MainActor func testEnablingBarkingMidBurstRecordsOnceWithoutSplittingHowl() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "detectWhimpersAndHowls")
        let camera = SimulatedCamera(), source = SimulatedSounds()
        let monitor = Monitor(defaults: defaults, history: try History(path: ":memory:"), camera: camera,
            requestMicrophone: { true }, makeDogSoundSource: { source })
        defer { monitor.stop() }
        try await camera.preparePreview(monitor)
        await monitor.arm()
        let start = Date()
        XCTAssertNil(source.gate.event(label: "dog_bark", score: 0.9, at: start))
        XCTAssertNotNil(source.gate.event(label: "dog_howl", score: 0.9, at: start))
        await monitor.setSoundDetection(.detectBarks, enabled: true)
        XCTAssertEqual(source.starts, 1)
        XCTAssertNil(source.gate.event(label: "dog_howl", score: 0.9, at: start.addingTimeInterval(1)))
        for i in 1...30 {
            let time = start.addingTimeInterval(Double(i))
            if let sound = source.gate.event(label: "dog_bark", score: 0.9, at: time) {
                source.send?(.episode(sound, 0.9))
            }
        }
        for _ in 0..<20 where monitor.sessions.first?.sounds.isEmpty == true { await Task.yield() }
        XCTAssertEqual(monitor.sessions.first?.sounds.map(\.time), [start.addingTimeInterval(1)])
        await monitor.setSoundDetection(.detectBarks, enabled: false)
        XCTAssertNil(source.gate.event(label: "dog_bark", score: 0.9, at: start.addingTimeInterval(31)))
        XCTAssertNil(source.gate.continuingBark)
        await monitor.setSoundDetection(.detectBarks, enabled: true)
        XCTAssertNotNil(source.gate.event(label: "dog_bark", score: 0.9, at: start.addingTimeInterval(32)))
    }

    func testClassifierLabelsAndBurstGrouping() throws {
        let request = try DogSoundDetector.classifier()
        XCTAssertTrue(request.knownClassifications.contains("dog_bark"))
        XCTAssertEqual(request.windowDuration.seconds, 1, accuracy: 0.001)
        XCTAssertEqual(request.overlapFactor, 0.5)
        var gate = DogSoundGate()
        let start = Date()
        XCTAssertNil(gate.event(label: "dog", score: 0.99, at: start))
        XCTAssertNil(gate.event(label: "dog_bark", score: 0.64, at: start))
        XCTAssertEqual(gate.event(label: "dog_bark", score: 0.65, at: start)?.kind, .bark)
        XCTAssertEqual(gate.event(label: "dog_whimper", score: 0.8, at: start.addingTimeInterval(1))?.kind, .whimper)
        XCTAssertEqual(gate.event(label: "dog_howl", score: 0.8, at: start.addingTimeInterval(2))?.kind, .howl)
        XCTAssertNil(gate.event(label: "dog_whimper", score: 0.9, at: start.addingTimeInterval(3)))
        XCTAssertNil(gate.event(label: "dog_bark", score: 0.8, at: start.addingTimeInterval(4)))
        XCTAssertNil(gate.event(label: "dog_bow_wow", score: 0.87, at: start.addingTimeInterval(8)))
        XCTAssertEqual(gate.continuingBark, start)
        XCTAssertEqual(gate.event(label: "dog_bark", score: 0.88, at: start.addingTimeInterval(13))?.kind, .bark)
    }

    @MainActor func testPreparationChecksVideoBeforeAudioAndOnlyForEnabledDetectors() async throws {
        for (barks, howls, cameraAllowed) in [(true, false, true), (false, true, true),
                                              (true, true, true), (false, false, true), (true, true, false)] {
            let suite = UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(barks, forKey: "detectBarks")
            defaults.set(howls, forKey: "detectWhimpersAndHowls")
            let camera = SimulatedCamera()
            camera.authorized = cameraAllowed
            let source = SimulatedSounds()
            var checks = 0
            let monitor = Monitor(defaults: defaults, history: try History(path: ":memory:"), camera: camera,
                                  requestMicrophone: {
                checks += 1
                XCTAssertEqual(camera.accessRequests, 1)
                XCTAssertNil(camera.receive)
                return true
            }, makeDogSoundSource: { source })
            defer { monitor.stop() }
            if cameraAllowed {
                try await camera.preparePreview(monitor)
                XCTAssertTrue(monitor.ready)
            } else {
                monitor.prepare()
                for _ in 0..<100 where monitor.phase == .preparing { try await Task.sleep(for: .milliseconds(5)) }
                XCTAssertEqual(monitor.phase, .idle)
                XCTAssertNil(camera.receive)
            }
            XCTAssertEqual(camera.accessRequests, 1)
            XCTAssertEqual(checks, cameraAllowed && (barks || howls) ? 1 : 0)
            XCTAssertEqual(source.starts, 0)
        }
    }

    @MainActor func testPhoneStartUsesLocallyCheckedPermissionsWithoutPrompting() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "detectBarks")
        let camera = SimulatedCamera()
        let source = SimulatedSounds()
        let remote = Remote(access: Access(host: "mac.test.ts.net", login: "owner"))
        remote.issueCode()
        let code = try XCTUnwrap(remote.access?.code)
        let request = "POST /pair HTTP/1.1\r\nHost: mac.test.ts.net\r\nOrigin: https://mac.test.ts.net\r\nTailscale-User-Login: owner\r\nX-Pair-Code: \(code)\r\n\r\n"
        XCTAssertEqual(remote.respond(try XCTUnwrap(Request(Data(request.utf8)))).status, 204)
        var checks = 0
        let monitor = Monitor(defaults: defaults, history: try History(path: ":memory:"), camera: camera,
            remote: remote, requestMicrophone: { checks += 1; return true }, makeDogSoundSource: { source })
        defer { monitor.stop() }
        try await camera.preparePreview(monitor)
        let image = try XCTUnwrap(monitor.image)
        XCTAssertEqual(checks, 1)
        await monitor.enableStandby()
        XCTAssertEqual(checks, 2)
        XCTAssertEqual(source.starts, 0)
        XCTAssertTrue(monitor.startFromPhone(.minutes(15)))
        for _ in 0..<100 where camera.receive == nil { try await Task.sleep(for: .milliseconds(5)) }
        await camera.send(image, detection: camera.id)
        XCTAssertEqual(monitor.phase, .armed)
        XCTAssertEqual(camera.accessRequests, 1)
        XCTAssertEqual(checks, 2)
        XCTAssertEqual(source.starts, 1)
        XCTAssertTrue(monitor.pauseFromPhone())
        XCTAssertEqual(source.stops, 1)
        XCTAssertFalse(monitor.soundListening)
        XCTAssertTrue(monitor.startFromPhone())
        for _ in 0..<100 where camera.receive == nil { try await Task.sleep(for: .milliseconds(5)) }
        await camera.send(image, detection: camera.id)
        XCTAssertEqual(source.starts, 2)
        XCTAssertEqual(checks, 2)
    }

    @MainActor func testCancelledPermissionPromptCannotStartAnotherSetup() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "detectBarks")
        let camera = SimulatedCamera()
        var permission: CheckedContinuation<Bool, Never>?
        var checks = 0
        let monitor = Monitor(defaults: defaults, history: try History(path: ":memory:"), camera: camera,
                              requestMicrophone: {
                                  checks += 1
                                  if checks == 1 { return true }
                                  return await withCheckedContinuation { permission = $0 }
                              })
        defer { monitor.stop() }
        try await camera.preparePreview(monitor)
        let start = Task { await monitor.arm() }
        for _ in 0..<100 where permission == nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(monitor.ready)
        monitor.stop()
        let oldPrompt = try XCTUnwrap(permission)
        permission = nil
        monitor.prepare()
        for _ in 0..<100 where permission == nil { try await Task.sleep(for: .milliseconds(5)) }
        oldPrompt.resume(returning: false)
        await start.value
        XCTAssertTrue(monitor.requestingSound)
        XCTAssertFalse(monitor.microphoneDenied)
        XCTAssertNil(camera.receive)
        try XCTUnwrap(permission).resume(returning: true)
        for _ in 0..<100 where camera.receive == nil { try await Task.sleep(for: .milliseconds(5)) }
        let image = try XCTUnwrap(CGContext(data: nil, width: 48, height: 32, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage())
        await camera.send(image, detection: camera.id)
        XCTAssertEqual(monitor.phase, .preparing)
        XCTAssertTrue(monitor.sessions.isEmpty)
        XCTAssertTrue(monitor.ready)
    }

    @MainActor func testOnlyActiveWatchesListenAndStoreEnabledSounds() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "detectBarks")
        defaults.set(true, forKey: "detectWhimpersAndHowls")
        defaults.set(false, forKey: "trackCouchVisits")
        let camera = SimulatedCamera()
        let source = SimulatedSounds()
        let history = try History(path: ":memory:")
        let monitor = Monitor(defaults: defaults, history: history, camera: camera, requestMicrophone: { true }, makeDogSoundSource: { source })
        monitor.prepare()
        for _ in 0..<100 where camera.receive == nil { try await Task.sleep(for: .milliseconds(5)) }
        let image = try XCTUnwrap(CGContext(data: nil, width: 48, height: 32, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage())
        await camera.send(image, detection: nil)
        XCTAssertEqual(source.starts, 0)
        await monitor.arm()
        XCTAssertEqual(source.starts, 1)
        let bark = Date()
        source.send?(.episode(.init(kind: .bark, time: bark), 0.83))
        for _ in 0..<20 where monitor.sessions.first?.sounds.isEmpty == true { await Task.yield() }
        XCTAssertTrue(monitor.soundListening)
        XCTAssertEqual(monitor.sessions.first?.sounds.map(\.time), [bark])
        XCTAssertTrue(monitor.visits.isEmpty)
        await monitor.setSoundDetection(.detectBarks, enabled: false)
        XCTAssertTrue(monitor.soundListening)
        XCTAssertEqual(source.stops, 0)
        source.send?(.episode(.init(kind: .bark, time: Date()), 1))
        source.send?(.episode(.init(kind: .whimper, time: Date()), 0.92))
        try await Task.sleep(for: .milliseconds(5))
        source.send?(.episode(.init(kind: .howl, time: Date()), 0.93))
        for _ in 0..<20 where monitor.sessions.first?.sounds.count != 3 { await Task.yield() }
        XCTAssertEqual(monitor.sessions.first?.sounds.map(\.kind), [.bark, .whimper, .howl])
        let previousListener = try XCTUnwrap(source.send)
        await monitor.setSoundDetection(.detectWhimpersAndHowls, enabled: false)
        XCTAssertFalse(monitor.soundListening)
        XCTAssertEqual(source.stops, 1)
        await monitor.setSoundDetection(.detectWhimpersAndHowls, enabled: true)
        XCTAssertEqual(source.starts, 2)
        // A callback queued before restart belongs to the old sample clock.
        previousListener(.episode(.init(kind: .howl, time: Date()), 1))
        await Task.yield()
        monitor.stop()
        let saved = try XCTUnwrap(history.sessions().first)
        XCTAssertEqual(saved.sounds.map(\.kind), [.bark, .whimper, .howl])
        XCTAssertEqual(try XCTUnwrap(saved.sounds.first).time.timeIntervalSince(bark), 0, accuracy: 1e-6)
        try history.updateSession(saved.id, action: .archive)
        try history.purge(now: Date().addingTimeInterval(2 * 86400))
        XCTAssertEqual(try history.sessions().first?.sounds.count, 3)
        try history.updateSession(saved.id, action: .delete)
        XCTAssertTrue(try history.sessions().isEmpty)
    }
}
