import AVFoundation
import XCTest
import CouchWatch
@testable import CouchWatchApp

final class TalkTests: XCTestCase {
    final class Player: VoicePlayer {
        var isPlaying = false
        var starts = 0
        var available = true
        func play() -> Bool { starts += 1; isPlaying = available; return available }
        func stop() { isPlaying = false }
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

    @MainActor func testOnlyCurrentPairedLiveViewPlaysAndEndStops() async throws {
        let player = Player()
        var wave = Data()
        let playback = TalkPlayback { wave = $0; return player }
        let remote = Remote(access: Access(host:"mac.example.ts.net", login:"owner@example.com"),
                            talk: playback, makeView: { LiveCapture() })
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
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
        XCTAssertEqual(player.starts, 0)
        player.available = false
        XCTAssertEqual(try play(), 503)
        XCTAssertTrue(try XCTUnwrap(watch.sessions.first).sounds.isEmpty)
        player.available = true
        let before = Date()
        XCTAssertEqual(try play(), 204)
        XCTAssertTrue(playback.gate.muted())
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(try play(), 409)
        XCTAssertEqual(player.starts, 2)
        let session = try XCTUnwrap(watch.sessions.first)
        XCTAssertEqual(session.sounds.map(\.kind), [.talk])
        let marker = try XCTUnwrap(session.sounds.first)
        XCTAssertTrue((before...Date()).contains(marker.time))
        XCTAssertNil(try history.saveSoundClip(session: session.id, episode: marker.time, wav: pcm.prefix(100)))
        let data = remote.respond(try XCTUnwrap(message(Data(), path: "/status", method: "GET", fields: headers))).data
        let dashboard = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String:Any])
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
        let playback = TalkPlayback { _ in player }
        let pcm = Data(count: 9600)
        player.available = false
        XCTAssertEqual(playback.play(pcm).status, 503)
        XCTAssertFalse(playback.gate.muted(at: .now + .seconds(1)))
        player.available = true
        XCTAssertEqual(playback.play(pcm).status, 204)
        player.isPlaying = false
        for _ in 0..<50 where playback.gate.muted(at: .now + .seconds(1)) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(playback.play(pcm).status, 204)
        playback.stop()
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

    @MainActor func testMaximumUploadOverLoopback() async throws {
        let server = try LoopbackServer(port: .any) { Response(200, $0.body) }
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
    }
}
