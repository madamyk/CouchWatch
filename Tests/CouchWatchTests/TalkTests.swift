import AVFoundation
import XCTest
import Network
import CouchWatch
@testable import CouchWatchApp

final class TalkTests: XCTestCase {
    final class Player: TalkPlayer {
        var duration = 0.5
        var currentDevice: String?
        var canRoute = true
        func prepareToPlay() -> Bool {
            if !canRoute { currentDevice = "headphones" }
            return true
        }
        var isPlaying = false
        var playbackConfirmed = true
        var emergencyPause: () -> Void = {}
        var starts = 0
        var available = true
        func play() -> Bool { starts += 1; isPlaying = available; return available }
        func stop() { isPlaying = false }
    }

    final class Speakers: TalkSpeakers {
        let uid = "internal"
        private let lock = NSLock()
        private var internalSource = true
        var isInternal: Bool {
            get { lock.withLock { internalSource } }
            set { lock.withLock { internalSource = newValue } }
        }
        func observeSource(on queue: DispatchQueue, check: @escaping () -> Void) -> (() -> Void)? { nil }
        var volume: Float? = 0.125
        var muted: Bool? = true
        var rejectUnmute = false
        var rejectNextVolume = false
        var writes = 0
        func setVolume(_ value: Float) -> Bool {
            writes += 1
            if rejectNextVolume { rejectNextVolume = false; return false }
            volume = value
            return true
        }
        func setMuted(_ value: Bool) -> Bool {
            writes += 1
            guard value || !rejectUnmute else { return false }
            muted = value
            return true
        }
    }

    private func message(_ pcm: Data, path: String = "/talk", method: String = "POST",
                         fields: [String:String] = [:]) -> Request? {
        let headers = ["Host":"mac.example.ts.net", "Tailscale-User-Login":"owner@example.com",
                       "Origin":"https://mac.example.ts.net", "Content-Length":String(pcm.count),
                       "Content-Type":"application/octet-stream"].merging(fields) { _, rhs in rhs }
        let text = "\(method) \(path) HTTP/1.1\r\n" + headers.map { "\($0): \($1)\r\n" }.joined() + "\r\n"
        return Request(Data(text.utf8) + pcm)
    }

    func testTalkMarkersSurviveReopenAndExpireWithSession() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let start = Date()
        let watch = WatchSession(start: start, areas: [.couch])
        let marker = DogSound(kind: .talk, time: start.addingTimeInterval(2))
        do {
            let history = try History(path: file.path, now: start)
            try history.begin(watch)
            try history.recordSound(marker, session: watch.id)
            try history.recordSound(.init(kind: .bark, time: start.addingTimeInterval(1)), session: watch.id)
            try history.record([], session: watch.id, at: start.addingTimeInterval(5), ending: true)
            XCTAssertThrowsError(try history.recordSound(.init(kind: .talk, time: start.addingTimeInterval(6)), session: watch.id))
        }
        let history = try History(path: file.path, now: start.addingTimeInterval(10))
        XCTAssertEqual(try history.sessions().first?.sounds.map(\.kind), [.bark, .talk])
        try history.purge(now: start.addingTimeInterval(90000))
        XCTAssertTrue(try history.sessions().isEmpty)
    }

    func testFraming() {
        let pcm = Data(repeating: 0, count: 480000)
        XCTAssertEqual(message(pcm)?.body, pcm)
        XCTAssertNil(message(pcm + Data([0,0])))
        XCTAssertNil(message(pcm.dropLast()))
        XCTAssertNil(message(Data(count: 9598)))
        XCTAssertNil(message(pcm, path: "/live"))
        XCTAssertNil(message(pcm, method: "GET"))
        for fields in [["Content-Length":"9600"], ["Content-Type":"audio/mpeg"],
                       ["Content-Length":"+480000"], ["Transfer-Encoding":"chunked"],
                       ["Content-Encoding":"gzip"], ["content-length":"480000"]] {
            XCTAssertNil(message(pcm, fields: fields))
        }
        XCTAssertNil(message(Data(count: 9600), fields: ["Content-Length":"480000"]))
    }

    func testVideoFraming() {
        let video = Data(count: VideoMessage.maxBytes)
        let type = ["Content-Type":"video/mp4"]
        XCTAssertEqual(message(video, path: "/talk-video", fields: type)?.body, video)
        XCTAssertNil(message(video + Data([1]), path: "/talk-video", fields: type))
        XCTAssertNil(message(video, path: "/talk-video"))
        XCTAssertNil(message(video, path: "/talk-video", method: "GET", fields: type))
        XCTAssertNil(message(Data(count: 12), path: "/talk-video", fields: ["Content-Type":"video/mp4","Content-Length":"13"]))
    }

    @MainActor func testVideoLeaseAndDisplayAreCheckedBeforeAndDuringPlayback() async throws {
        let speakers = Speakers(), player = Player()
        let display = VideoDisplay(read: { .ready })
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let playback = TalkPlayback(defaults: defaults, findSpeakers: { speakers }) { _ in player }
        let remote = Remote(access: Access(host:"mac.example.ts.net", login:"owner@example.com"),
                            defaults: defaults, talk: playback, videoDisplay: display, makeView: { LiveCapture() })
        let history = try History(path: ":memory:")
        let camera = SimulatedCamera()
        let watch = Monitor(defaults: defaults, history: history, camera: camera, remote: remote)
        defer { watch.stop() }
        remote.issueCode()
        let pair = remote.respond(try XCTUnwrap(message(Data(), path: "/pair",
            fields: ["X-Pair-Code":try XCTUnwrap(remote.access?.code)])))
        let cookie = try XCTUnwrap(pair.fields["Set-Cookie"]).components(separatedBy: ";")[0]
        try await camera.preparePreview(watch)
        await watch.arm()
        var headers = ["Cookie":cookie, "X-CSRF":try XCTUnwrap(remote.access?.csrf), "X-Watch":watch.watchID]
        XCTAssertEqual(remote.respond(try XCTUnwrap(message(Data(), path: "/live", fields: headers))).status, 200)
        headers["X-View"] = try XCTUnwrap(remote.live?.lease.id)
        headers["Content-Type"] = "video/mp4"
        func upload(_ status: Int, _ overrides: [String:String] = [:]) async throws {
            let request = try XCTUnwrap(message(Data(count: 16), path: "/talk-video",
                fields: headers.merging(overrides) { _, rhs in rhs }))
            let response = await remote.serve(request)
            XCTAssertEqual(response.status, status)
        }
        try await upload(423)
        let data = remote.respond(try XCTUnwrap(message(Data(), path: "/status", method: "GET", fields: headers))).data
        let dashboard = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String:Any])
        headers["X-Video-Ticket"] = try XCTUnwrap(dashboard["videoTicket"] as? String)
        let preflight = try XCTUnwrap(message(Data(), path: "/talk-video-check", fields: headers))
        XCTAssertEqual(remote.respond(preflight).status, 204)
        try await upload(401, ["X-CSRF":""])
        try await upload(401, ["Cookie":""])
        try await upload(410, ["X-View":"stale"])
        try await upload(409, ["X-Watch":"stale"])
        try await upload(422)
        remote.makeVideoPlayer = { _ in
            display.set(.locked, blocked: true)
            display.set(.locked, blocked: false)
            return player
        }
        try await upload(423)
        XCTAssertEqual(speakers.writes, 0)
        XCTAssertEqual(remote.respond(preflight).status, 423)
        headers["X-Video-Ticket"] = display.snapshot().ticket
        remote.makeVideoPlayer = { _ in player }
        try await upload(204)
        XCTAssertTrue(playback.gate.muted())
        XCTAssertTrue(player.isPlaying)
        try await upload(409)
        display.set(.locked, blocked: true)
        for _ in 0..<50 where player.isPlaying { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(player.isPlaying)
        XCTAssertEqual(speakers.muted, true)
        XCTAssertEqual(speakers.volume, 0.125)
        try await upload(423)
        XCTAssertEqual(playback.play(Data(count: 9600)).status, 204, "Voice still works when locked")
        playback.stop()
        display.set(.locked, blocked: false)
        headers["X-Video-Ticket"] = display.snapshot().ticket
        remote.makeVideoPlayer = { [weak remote] _ in remote?.endLive(); return player }
        try await upload(410)
        await watch.waitForWrites()
        let sounds = try XCTUnwrap(history.sessions().first?.sounds)
        XCTAssertEqual(sounds.map(\.kind), [.video])
        XCTAssertNil(sounds.first?.clipID)
    }

    @MainActor func testPlaybackPausesDuringMainThreadStall() async throws {
        let speakers = Speakers(), player = Player()
        let display = VideoDisplay(read: { .ready })
        let playback = TalkPlayback(findSpeakers: { speakers })
        let paused = DispatchSemaphore(value: 0)
        player.emergencyPause = { paused.signal() }
        let ticket = try XCTUnwrap(display.snapshot().ticket)
        let response = await playback.startVideo(player) { display.accepts(ticket) }
        XCTAssertEqual(response.status, 204)
        defer { playback.stop() }
        // Block main actor cleanup. The player must pause independently.
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(20)) {
            display.set(.locked, blocked: true)
        }
        XCTAssertEqual(paused.wait(timeout: .now() + .milliseconds(400)), .success)
        for _ in 0..<50 where playback.playing { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(player.isPlaying)
        XCTAssertEqual(speakers.muted, true)
        XCTAssertEqual(speakers.volume, 0.125)
    }

    @MainActor func testSafetyStopsWithoutHeartbeatEvenIfNotificationsStall() {
        let paused = DispatchSemaphore(value: 0)
        let safety = PlaybackSafety(speakers: Speakers(), allowed: { true }, pause: { paused.signal() })
        XCTAssertEqual(paused.wait(timeout: .now() + .seconds(2)), .success)
        XCTAssertFalse(safety.renew())
    }

    @MainActor func testSourceSwitchWithSameUIDStopsAndNeverWritesToHeadphones() async throws {
        let speakers = Speakers(), player = Player()
        let playback = TalkPlayback(findSpeakers: { speakers }) { _ in player }
        let paused = DispatchSemaphore(value: 0)
        player.emergencyPause = { paused.signal() }
        XCTAssertEqual(playback.play(Data(count: 9600)).status, 204)
        let writes = speakers.writes
        speakers.isInternal = false
        XCTAssertEqual(paused.wait(timeout: .now() + .milliseconds(400)), .success)
        for _ in 0..<50 where playback.playing { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(player.isPlaying)
        XCTAssertEqual(player.currentDevice, speakers.uid)
        XCTAssertEqual(speakers.writes, writes)
        speakers.isInternal = true
        for _ in 0..<50 where speakers.muted == false { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(speakers.muted, true)
        XCTAssertEqual(speakers.volume, 0.125)
    }

    @MainActor func testUnrenderedVideoTimesOutAndRestoresSpeakers() async throws {
        let speakers = Speakers(), player = Player()
        player.duration = 10
        player.playbackConfirmed = false
        let playback = TalkPlayback(findSpeakers: { speakers })
        let response = await playback.startVideo(player) { true }
        XCTAssertEqual(response.status, 422)
        XCTAssertFalse(playback.playing)
        XCTAssertFalse(player.isPlaying)
        XCTAssertFalse(playback.gate.muted(at: .now + .seconds(1)))
        XCTAssertEqual(speakers.muted, true)
        XCTAssertEqual(speakers.volume, 0.125)
    }

    @MainActor func testOnlyCurrentPairedLiveViewPlaysAndEndStops() async throws {
        let player = Player()
        var wave = Data()
        let speakers = Speakers()
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let playback = TalkPlayback(defaults: defaults, findSpeakers: { speakers }) { wave = $0; return player }
        let remote = Remote(access: Access(host:"mac.example.ts.net", login:"owner@example.com"),
                            defaults: defaults, talk: playback, makeView: { LiveCapture() })
        let history = try History(path: ":memory:")
        let camera = SimulatedCamera()
        let watch = Monitor(defaults: defaults, history: history, camera: camera, remote: remote)
        defer { watch.stop() }
        remote.issueCode()
        let pair = remote.respond(try XCTUnwrap(message(Data(), path: "/pair",
            fields: ["X-Pair-Code":try XCTUnwrap(remote.access?.code)])))
        let cookie = try XCTUnwrap(pair.fields["Set-Cookie"]).components(separatedBy: ";")[0]
        try await camera.preparePreview(watch)
        await watch.arm()
        var headers = ["Cookie":cookie, "X-CSRF":try XCTUnwrap(remote.access?.csrf), "X-Watch":watch.watchID]
        let pcm = Data(repeating: 7, count: 480000)
        func play(_ overrides: [String:String] = [:]) throws -> Int {
            remote.respond(try XCTUnwrap(message(pcm, fields: headers.merging(overrides) { _, v in v }))).status
        }
        XCTAssertEqual(try play(), 410)
        XCTAssertEqual(remote.respond(try XCTUnwrap(message(Data(), path: "/live", fields: headers))).status, 200)
        headers["X-View"] = try XCTUnwrap(remote.live?.lease.id)
        XCTAssertEqual(try play(["Cookie":""]), 401)
        XCTAssertEqual(try play(["X-CSRF":""]), 401)
        XCTAssertEqual(try play(["X-Watch":"old"]), 409)
        XCTAssertEqual(try play(["X-View":"old"]), 410)
        func control(_ path: String, _ fields: [String:String] = [:]) throws -> Int {
            remote.respond(try XCTUnwrap(message(Data(), path: path,
                fields: headers.merging(fields) { _, v in v }))).status
        }
        XCTAssertEqual(try control("/talk-volume", ["X-CSRF":""]), 401)
        XCTAssertEqual(try control("/talk-volume", ["X-Watch":"old"]), 409)
        XCTAssertEqual(try control("/talk-volume", ["X-View":"old"]), 410)
        XCTAssertEqual(try control("/talk-preview"), 404)
        for invalid in ["", "-1", "0", "050", "70.1", "101"] {
            XCTAssertEqual(try control("/talk-volume", ["X-Talk-Volume":invalid]), 400)
        }
        XCTAssertEqual(playback.volume, 60)
        XCTAssertEqual(try control("/talk-volume", ["X-Talk-Volume":"72"]), 204)
        XCTAssertEqual(TalkPlayback(defaults: defaults).volume, 72)
        XCTAssertEqual(speakers.writes, 0)
        XCTAssertEqual(player.starts, 0)
        XCTAssertEqual(playback.preview().status, 204)
        XCTAssertGreaterThan(try AVAudioPlayer(data: wave).duration, 0)
        XCTAssertEqual(player.currentDevice, speakers.uid)
        XCTAssertEqual(speakers.volume, 0.72)
        XCTAssertEqual(speakers.muted, false)
        XCTAssertEqual(try play(), 409)
        playback.stop()
        XCTAssertEqual(speakers.volume, 0.125)
        XCTAssertEqual(speakers.muted, true)
        player.available = false
        XCTAssertEqual(try play(), 503)
        XCTAssertTrue(try XCTUnwrap(watch.sessions.first).sounds.isEmpty)
        player.available = true
        let before = Date()
        XCTAssertEqual(try play(), 204)
        XCTAssertTrue(playback.gate.muted())
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(try play(), 409)
        XCTAssertEqual(player.starts, 3)
        XCTAssertEqual(speakers.volume, 0.72)
        XCTAssertEqual(speakers.muted, false)
        let session = try XCTUnwrap(watch.sessions.first)
        XCTAssertEqual(session.sounds.map(\.kind), [.talk])
        let marker = try XCTUnwrap(session.sounds.first)
        XCTAssertTrue((before...Date()).contains(marker.time))
        XCTAssertNil(try history.saveSoundClip(session: session.id, episode: marker.time, wav: pcm.prefix(100)))
        let data = remote.respond(try XCTUnwrap(message(Data(), path: "/status", method: "GET", fields: headers))).data
        let dashboard = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String:Any])
        XCTAssertEqual(dashboard["talkVolume"] as? Int, 72)
        let sessions = try XCTUnwrap(dashboard["sessions"] as? [[String:Any]])
        let timeline = try XCTUnwrap(sessions.first?["sounds"] as? [[String:Any]])
        XCTAssertEqual(timeline.first?["talk"] as? Bool, true)
        XCTAssertEqual(timeline.first?["label"] as? String, "You spoke")
        XCTAssertNil(timeline.first?["clip"])
        XCTAssertEqual(wave.dropFirst(44), pcm)
        let decoded = try AVAudioPlayer(data: wave)
        XCTAssertEqual(decoded.duration, 10, accuracy: 0.001)
        XCTAssertEqual(decoded.numberOfChannels, 1)
        remote.endLive()
        XCTAssertEqual(speakers.volume, 0.125)
        XCTAssertEqual(speakers.muted, true)
        XCTAssertFalse(player.isPlaying)
        XCTAssertFalse(playback.gate.muted(at: .now + .seconds(1)))
        XCTAssertEqual(try play(), 410)
        watch.stop()
        let saved = try XCTUnwrap(history.sessions().first)
        XCTAssertEqual(saved.sounds.map(\.kind), [.talk])
        XCTAssertNil(saved.sounds.first?.clipID)
        XCTAssertEqual(try XCTUnwrap(saved.sounds.first).time.timeIntervalSince1970, marker.time.timeIntervalSince1970, accuracy: 0.001)
    }

    @MainActor func testFinishAndFailureReleaseGate() async throws {
        let player = Player()
        let speakers = Speakers()
        let playback = TalkPlayback(findSpeakers: { speakers }) { _ in player }
        let pcm = Data(count: 9600)
        player.available = false
        XCTAssertEqual(playback.play(pcm).status, 503)
        XCTAssertEqual(speakers.volume, 0.125)
        XCTAssertEqual(speakers.muted, true)
        speakers.volume = 0.9
        speakers.muted = false
        XCTAssertFalse(playback.gate.muted(at: .now + .seconds(1)))
        player.available = true
        XCTAssertEqual(playback.play(pcm).status, 204)
        player.isPlaying = false
        for _ in 0..<50 where playback.gate.muted(at: .now + .seconds(1)) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(speakers.volume, 0.9)
        XCTAssertEqual(speakers.muted, false)
        XCTAssertEqual(playback.play(pcm).status, 204)
        playback.stop()
    }

    @MainActor func testTransientRestoreFailureRetainsOriginalVolume() async throws {
        let speakers = Speakers()
        let player = Player()
        let playback = TalkPlayback(findSpeakers: { speakers }) { _ in player }
        XCTAssertEqual(playback.preview().status, 204)
        speakers.rejectNextVolume = true
        playback.stop()
        XCTAssertEqual(speakers.muted, true, "Even a failed volume restore must restore mute")
        for _ in 0..<50 where speakers.volume != 0.125 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(speakers.volume, 0.125)
        XCTAssertNil(playback.issue)
    }

    @MainActor func testRefusesWrongDeviceAndRollsBackPartialVolumeChange() {
        let player = Player()
        let speakers = Speakers()
        let playback = TalkPlayback(findSpeakers: { speakers }) { _ in player }
        player.canRoute = false
        XCTAssertEqual(playback.preview().status, 503)
        XCTAssertEqual(speakers.writes, 0)
        player.canRoute = true
        speakers.muted = nil
        XCTAssertEqual(playback.preview().status, 503)
        XCTAssertEqual(speakers.writes, 0)
        speakers.muted = true
        speakers.rejectUnmute = true
        XCTAssertEqual(playback.preview().status, 503)
        XCTAssertEqual(speakers.volume, 0.125)
        XCTAssertEqual(speakers.muted, true)
        XCTAssertEqual(player.starts, 0)
        XCTAssertFalse(playback.playing)
        XCTAssertFalse(playback.gate.muted(at: .now + .seconds(1)))
    }

    func testPlaybackSilencesDetectionClipsAndLiveAudio() throws {
        let gate = PlaybackGate()
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1))
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024))
        pcm.frameLength = 1024
        pcm.floatChannelData![0].update(repeating: 0.5, count: 1024)
        XCTAssertTrue(gate.filtered(pcm) === pcm)
        var sample: CMSampleBuffer?
        let pts = CMTime(value: 3, timescale: 1)
        XCTAssertEqual(CMAudioSampleBufferCreateWithPacketDescriptions(allocator: nil, dataBuffer: nil,
            dataReady: false, makeDataReadyCallback: nil, refcon: nil, formatDescription: format.formatDescription,
            sampleCount: 1024, presentationTimeStamp: pts, packetDescriptions: nil, sampleBufferOut: &sample), noErr)
        let input = try XCTUnwrap(sample)
        XCTAssertEqual(CMSampleBufferSetDataBufferFromAudioBufferList(input, blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil, flags: 0, bufferList: pcm.audioBufferList), noErr)
        XCTAssertEqual(CMSampleBufferSetDataReady(input), noErr)
        XCTAssertTrue(gate.filtered(input) === input)
        gate.begin()
        let quiet = try XCTUnwrap(gate.filtered(pcm))
        XCTAssertEqual(quiet.frameLength, 1024)
        XCTAssertEqual(quiet.floatChannelData![0][512], 0)
        XCTAssertEqual(pcm.floatChannelData![0][512], 0.5)
        let silent = try XCTUnwrap(gate.filtered(input))
        XCTAssertEqual(silent.presentationTimeStamp, pts)
        XCTAssertEqual(silent.numSamples, input.numSamples)
        let bytes = try XCTUnwrap(silent.dataBuffer)
        XCTAssertEqual(try bytes.dataBytes(), Data(count: 4096))
        let now = ContinuousClock.now
        gate.end(at: now)
        XCTAssertTrue(gate.muted(at: now))
        XCTAssertFalse(gate.muted(at: now + .milliseconds(501)))
    }

    @MainActor func testUnauthorizedVideoRejectedBeforeBody() async throws {
        let remote = Remote(access: Access(host:"mac.example.ts.net", login:"owner@example.com"))
        let server = try LoopbackServer(port: .any) { await remote.serve($0) }
        defer { server.stop() }
        let opened = expectation(description: "Listener started")
        server.start { _ in opened.fulfill() }
        await fulfillment(of: [opened], timeout: 4)
        let client = NWConnection(host: "127.0.0.1", port: try XCTUnwrap(server.port), using: .tcp)
        defer { client.cancel() }
        client.start(queue: .global())
        let header = ["POST /talk-video HTTP/1.1", "Host: mac.example.ts.net",
                      "Tailscale-User-Login: owner@example.com", "Origin: https://mac.example.ts.net",
                      "Content-Length: \(VideoMessage.maxBytes)", "Content-Type: video/mp4", "", ""]
            .joined(separator: "\r\n")
        // Deliberately keep the connection open and never send a body.
        let rejected = expectation(description: "Denied before upload")
        client.send(content: Data(header.utf8), completion: .contentProcessed { _ in })
        client.receive(minimumIncompleteLength: 12, maximumLength: 1024) { data, _, _, _ in
            XCTAssertTrue(String(decoding: data ?? Data(), as: UTF8.self).hasPrefix("HTTP/1.1 401"))
            rejected.fulfill()
        }
        await fulfillment(of: [rejected], timeout: 3)
    }

    @MainActor func testMaximumUploadOverLoopback() async throws {
        let server = try LoopbackServer(port: .any) {
            $0.path == "/talk-video-check" ? Response(204) : Response(200, $0.body)
        }
        defer { server.stop() }
        let opened = expectation(description: "Listener started")
        server.start { _ in opened.fulfill() }
        await fulfillment(of: [opened], timeout: 4)
        let port = try XCTUnwrap(server.port)
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port.rawValue)/talk")!)
        request.httpMethod = "POST"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let pcm = Data((0..<480000).map { UInt8(truncatingIfNeeded: $0) })
        let (data, response) = try await URLSession(configuration: .ephemeral).upload(for: request, from: pcm)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(data, pcm)
        request.url = URL(string: "http://127.0.0.1:\(port.rawValue)/talk-video")
        request.setValue("video/mp4", forHTTPHeaderField: "Content-Type")
        let bytes = Data(repeating: 47, count: VideoMessage.maxBytes)
        let (video, reply) = try await URLSession(configuration: .ephemeral).upload(for: request, from: bytes)
        XCTAssertEqual((reply as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(video, bytes)
    }
}
