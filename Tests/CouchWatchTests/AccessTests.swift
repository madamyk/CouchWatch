import AppKit
import CoreGraphics
import Network
import SQLite3
@testable import CouchWatch
import XCTest
@testable import CouchWatchApp

final class AccessTests: XCTestCase {
    let host = "mac.example.ts.net"
    let login = "owner@example.com"

    private func request(_ method: String, _ path: String, _ headers: [String:String] = [:]) -> Request {
        var fields = ["Host":host, "Tailscale-User-Login":login, "Origin":"https://" + host]
        fields.merge(headers) { _, value in value }
        let text = "\(method) \(path) HTTP/1.1\r\n" + fields.map { "\($0): \($1)\r\n" }.joined() + "\r\n"
        return Request(Data(text.utf8))!
    }

    @MainActor func testLocalPauseAndPhoneSettingsRespectMacPermissions() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let camera = SimulatedCamera()
        let sounds = SimulatedSounds()
        var authorized = false
        let remote = Remote(access: Access(host: host, login: login), checkAudioAuthorization: { authorized })
        let monitor = Monitor(defaults: defaults, history: try History(path: ":memory:"), camera: camera,
            remote: remote, requestMicrophone: { XCTFail("No remote permission prompts"); return false },
            makeDogSoundSource: { sounds })
        defer { monitor.stop() }
        remote.issueCode()
        let pair = remote.respond(request("POST", "/pair", ["X-Pair-Code":try XCTUnwrap(remote.access?.code)]))
        let cookie = try XCTUnwrap(pair.fields["Set-Cookie"]).components(separatedBy: ";")[0]
        var headers = ["Cookie":cookie, "X-CSRF":try XCTUnwrap(remote.access?.csrf)]
        func status() throws -> [String:Any] {
            let response = remote.respond(request("GET", "/status", headers))
            return try XCTUnwrap(JSONSerialization.jsonObject(with: response.data) as? [String:Any])
        }
        func sound(_ detector: String, _ enabled: String) -> Int {
            var fields = headers
            fields["X-Detector"] = detector
            fields["X-Enabled"] = enabled
            return remote.respond(request("POST", "/sound-detection", fields)).status
        }
        monitor.minutes = 360
        try await camera.preparePreview(monitor)
        await monitor.arm()
        let watch = try XCTUnwrap(monitor.sessions.first?.id)
        let deadline = try XCTUnwrap(status()["until"] as? Double)
        let image = try XCTUnwrap(monitor.image)
        headers["X-Watch"] = monitor.watchID
        XCTAssertEqual(try status()["microphoneAuthorized"] as? Bool, false)
        XCTAssertEqual(sound("barks", "on"), 409)
        XCTAssertFalse(monitor.soundEnabled)
        XCTAssertEqual(sounds.starts, 0)
        authorized = true
        XCTAssertEqual(sound("invalid", "on"), 400)
        XCTAssertEqual(sound("whimpers", "invalid"), 400)
        XCTAssertEqual(sound("barks", "on"), 204)
        XCTAssertEqual(sound("whimpers", "on"), 204)
        XCTAssertEqual(sounds.starts, 1)
        XCTAssertTrue(monitor.detectBarks && monitor.detectWhimpersAndHowls)
        XCTAssertEqual(try status()["barks"] as? Bool, true)
        XCTAssertFalse(defaults.bool(forKey:"detectBarks"))
        headers["X-Tracking"] = "on"
        XCTAssertEqual(remote.respond(request("POST", "/tracking", headers)).status, 204)
        XCTAssertNotNil(camera.id)
        XCTAssertEqual(remote.respond(request("POST", "/pause", headers)).status, 204)
        XCTAssertFalse(monitor.pause())
        XCTAssertEqual(sounds.stops, 1)
        XCTAssertNil(camera.receive)
        XCTAssertNotNil(try status()["standby"])
        XCTAssertTrue(monitor.paused)
        XCTAssertEqual(sound("barks", "off"), 409)
        monitor.resumeOnMac()
        monitor.resumeOnMac()
        for _ in 0..<100 where camera.receive == nil { try await Task.sleep(for: .milliseconds(5)) }
        await camera.send(image, detection: camera.id)
        XCTAssertEqual(monitor.phase, .armed)
        XCTAssertEqual(monitor.sessions.map { $0.id }, [watch])
        XCTAssertEqual(monitor.sessions.first?.pauses.count, 1)
        XCTAssertNotNil(camera.id)
        XCTAssertEqual(try XCTUnwrap(status()["until"] as? Double), deadline, accuracy: 1.1)
        XCTAssertFalse(monitor.remoteWatch)
        XCTAssertFalse(monitor.canExtend)
        XCTAssertEqual(remote.respond(request("POST", "/pause", headers)).status, 409, "Old watch token")
        XCTAssertEqual(sounds.starts, 2)
        XCTAssertEqual(sound("barks", "off"), 409)
        headers["X-Watch"] = monitor.watchID
        authorized = false
        XCTAssertEqual(sound("barks", "off"), 204)
        XCTAssertEqual(sound("whimpers", "off"), 204)
        XCTAssertEqual(sounds.stops, 2)
        XCTAssertEqual(sound("barks", "on"), 409)
        authorized = true
        XCTAssertEqual(sound("whimpers", "on"), 204)
        monitor.stop()
        XCTAssertFalse(monitor.soundEnabled)
        XCTAssertFalse(monitor.paused)
        XCTAssertNil(monitor.standby)
    }

    @MainActor func testLiveSoundFollowsDetectionAndMacCanRevokeIt() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "detectBarks")
        defaults.set(false, forKey: "saveSoundClips")
        let camera = SimulatedCamera()
        let sounds = SimulatedSounds()
        var authorized = true
        let remote = Remote(access: Access(host: host, login: login), defaults: defaults,
                            checkAudioAuthorization: { authorized })
        let monitor = Monitor(defaults: defaults, history: try History(path: ":memory:"), camera: camera,
            remote: remote, requestMicrophone: { true }, makeDogSoundSource: { sounds })
        defer { monitor.stop() }
        remote.issueCode()
        let pair = remote.respond(request("POST", "/pair", ["X-Pair-Code":try XCTUnwrap(remote.access?.code)]))
        let cookie = try XCTUnwrap(pair.fields["Set-Cookie"]).components(separatedBy: ";")[0]
        try await camera.preparePreview(monitor)
        await monitor.arm()
        for _ in 0..<50 where !monitor.soundListening { await Task.yield() }
        XCTAssertTrue(monitor.soundListening)
        var headers = ["Cookie":cookie, "X-CSRF":try XCTUnwrap(remote.access?.csrf), "X-Watch":monitor.watchID]
        func status() throws -> [String:Any] {
            let response = remote.respond(request("GET", "/status", headers))
            return try XCTUnwrap(JSONSerialization.jsonObject(with: response.data) as? [String:Any])
        }
        func start() -> Int { remote.respond(request("POST", "/live", headers)).status }
        XCTAssertEqual(start(), 200)
        let first = try XCTUnwrap(remote.live)
        XCTAssertEqual(first.source, .detector)
        XCTAssertEqual(try status()["audio"] as? Bool, true)
        XCTAssertTrue(monitor.setSessionSound(.detectWhimpersAndHowls, enabled: true))
        XCTAssertTrue(monitor.setSessionSound(.detectBarks, enabled: false))
        XCTAssertTrue(first.hasSound)
        XCTAssertEqual(sounds.starts, 1)
        XCTAssertTrue(monitor.setSessionSound(.detectWhimpersAndHowls, enabled: false))
        XCTAssertFalse(first.hasSound)
        XCTAssertTrue(first.lease.valid())
        XCTAssertFalse(remote.restartForAudio)
        XCTAssertTrue(monitor.setSessionSound(.detectBarks, enabled: true))
        for _ in 0..<50 where !monitor.soundListening { await Task.yield() }
        XCTAssertEqual(try status()["restartForAudio"] as? Bool, true)
        headers["X-Replace-View"] = first.lease.id
        XCTAssertEqual(start(), 200)
        XCTAssertFalse(first.lease.valid())
        XCTAssertEqual(start(), 410, "A stale player cannot replace a newer live check")
        let second = try XCTUnwrap(remote.live)
        XCTAssertTrue(second.hasSound)
        remote.liveSound = .off
        XCTAssertFalse(second.hasSound)
        XCTAssertEqual(try status()["liveSoundOff"] as? Bool, true)
        XCTAssertTrue(monitor.soundListening)
        XCTAssertEqual(sounds.stops, 1)
        headers["X-Replace-View"] = nil
        XCTAssertEqual(start(), 200)
        XCTAssertEqual(remote.live?.hasSound, false)
        authorized = false
        remote.liveSound = .detection
        XCTAssertEqual(start(), 200)
        XCTAssertEqual(remote.live?.hasSound, false)
        XCTAssertFalse(remote.restartForAudio)
        remote.endLive()
        XCTAssertTrue(monitor.soundListening)
    }

    @MainActor func testPairedPhoneCanPauseAndResumeMacWatch() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let camera = SimulatedCamera()
        let remote = Remote(access: Access(host: host, login: login), makeView: { LiveCapture() })
        let monitor = Monitor(defaults: defaults, history: try History(path: ":memory:"), camera: camera, remote: remote)
        defer { monitor.stop() }
        remote.issueCode()
        let pair = remote.respond(request("POST", "/pair", ["X-Pair-Code":try XCTUnwrap(remote.access?.code)]))
        let cookie = try XCTUnwrap(pair.fields["Set-Cookie"]).components(separatedBy: ";")[0]
        var headers = ["Cookie":cookie]
        func status() throws -> [String:Any] {
            let response = remote.respond(request("GET", "/status", headers))
            return try XCTUnwrap(JSONSerialization.jsonObject(with: response.data) as? [String:Any])
        }
        func post(_ path: String) -> Int { remote.respond(request("POST", path, headers)).status }

        monitor.keepDisplayAwake = true
        monitor.minutes = 15
        try await camera.preparePreview(monitor)
        let image = try XCTUnwrap(monitor.image)
        await monitor.arm()
        let session = try XCTUnwrap(monitor.sessions.first?.id)
        let initial = try status()
        headers["X-Watch"] = try XCTUnwrap(initial["watch"] as? String)
        XCTAssertEqual(post("/pause"), 401)
        headers["X-CSRF"] = try XCTUnwrap(initial["csrf"] as? String)
        XCTAssertEqual(post("/live"), 200)
        let lease = try XCTUnwrap(remote.live?.lease)
        XCTAssertEqual(post("/pause"), 204)
        XCTAssertFalse(lease.valid())
        XCTAssertNil(camera.receive)
        XCTAssertEqual(post("/pause"), 409)
        let paused = try status()
        XCTAssertEqual(paused["paused"] as? Bool, true)
        headers["X-Standby"] = try XCTUnwrap(paused["standby"] as? String)
        XCTAssertEqual(post("/standby/start"), 204)
        XCTAssertEqual(post("/standby/start"), 409)
        for _ in 0..<100 where camera.receive == nil { try await Task.sleep(for: .milliseconds(5)) }
        await camera.send(image, detection: camera.id)
        XCTAssertEqual(monitor.sessions.map(\.id), [session])
        XCTAssertFalse(monitor.keepingDisplayAwake)
        XCTAssertFalse(monitor.remoteWatch)
        XCTAssertTrue(monitor.canExtend)
        XCTAssertEqual(try XCTUnwrap(status()["until"] as? Double), try XCTUnwrap(initial["until"] as? Double), accuracy: 1.1)
        XCTAssertEqual(post("/pause"), 409, "A resumed watch needs a fresh token")
        XCTAssertTrue(monitor.pause())
        XCTAssertEqual(post("/standby/start"), 409)
        headers["X-Standby"] = try XCTUnwrap(status()["standby"] as? String)
        XCTAssertEqual(post("/standby/start"), 204)
        for _ in 0..<100 where camera.receive == nil { try await Task.sleep(for: .milliseconds(5)) }
        await camera.send(image, detection: camera.id)
        XCTAssertEqual(monitor.phase, .armed)
        XCTAssertEqual(camera.accessRequests, 1)
        XCTAssertEqual(monitor.sessions.first?.pauses.count, 2)
        remote.disable()
        XCTAssertEqual(monitor.phase, .armed)
        XCTAssertFalse(monitor.pauseFromPhone())
        XCTAssertTrue(monitor.pause())
        XCTAssertFalse(monitor.startFromPhone())
    }

    @MainActor func testReplacementDuringFirstLocalWatchRequiresExplicitApprovalAcrossLaunch() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let camera = SimulatedCamera()
        let remote = Remote(access: Access(host: host, login: login), defaults: defaults)
        let history = try History(path: ":memory:")
        let monitor = Monitor(defaults: defaults, history: history, camera: camera, remote: remote)
        defer { monitor.stop() }
        try await camera.preparePreview(monitor)
        let image = try XCTUnwrap(monitor.image)
        await monitor.arm()
        func pair() throws -> String {
            remote.issueCode()
            let code = try XCTUnwrap(remote.access?.code)
            let reply = remote.respond(request("POST", "/pair", ["X-Pair-Code": code]))
            return try XCTUnwrap(reply.fields["Set-Cookie"]).components(separatedBy: ";")[0]
        }
        let original = try pair()
        let replacement = try pair()
        XCTAssertEqual(remote.respond(request("GET", "/status", ["Cookie": original])).status, 401)
        XCTAssertEqual(monitor.phase, .armed)
        XCTAssertTrue(monitor.pause())
        XCTAssertNil(monitor.standby?.pairing)
        XCTAssertTrue(monitor.endAndReturnToStandby())
        let reply = remote.respond(request("GET", "/status", ["Cookie": replacement]))
        let status = try XCTUnwrap(JSONSerialization.jsonObject(with: reply.data) as? [String:Any])
        XCTAssertNil(status["standby"])
        XCTAssertFalse(monitor.startFromPhone(.minutes(1)))
        monitor.stop()

        let restored = Monitor(defaults: defaults, history: history, camera: camera,
                               remote: Remote(access: remote.access, defaults: defaults))
        defer { restored.stop() }
        XCTAssertFalse(restored.startFromPhone(.minutes(1)))
        await restored.startOnMac(.minutes(1))
        for _ in 0..<100 where camera.receive == nil { try await Task.sleep(for: .milliseconds(5)) }
        await camera.send(image, detection: camera.id)
        XCTAssertTrue(restored.endAndReturnToStandby())
        XCTAssertFalse(restored.startFromPhone(.minutes(1)))
        await restored.restoreStandbyOnMac(requested: true)
        XCTAssertTrue(restored.startFromPhone(.minutes(1)))
    }

    @MainActor func testCanceledResumeRejectsDelayedDuplicateAndKeepsDeadline() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let camera = SimulatedCamera()
        let remote = Remote(access: Access(host: host, login: login), defaults: defaults)
        let monitor = Monitor(defaults: defaults, history: try History(path: ":memory:"), camera: camera, remote: remote)
        defer { monitor.stop() }
        remote.issueCode()
        let reply = remote.respond(request("POST", "/pair", ["X-Pair-Code": try XCTUnwrap(remote.access?.code)]))
        let cookie = try XCTUnwrap(reply.fields["Set-Cookie"]).components(separatedBy: ";")[0]
        try await camera.preparePreview(monitor)
        await monitor.arm()
        XCTAssertTrue(monitor.pause())
        let grant = try XCTUnwrap(monitor.standby)
        let csrf = try XCTUnwrap(remote.access?.csrf)
        func resume(_ token: String) -> Int {
            remote.respond(request("POST", "/standby/start", [
                "Cookie": cookie, "X-CSRF": csrf, "X-Standby": token
            ])).status
        }
        XCTAssertEqual(remote.respond(request("GET", "/status", ["Cookie":cookie])).status, 200)
        XCTAssertEqual(resume(grant.token), 204)
        monitor.cancelStart()
        XCTAssertEqual(resume(grant.token), 409)
        XCTAssertTrue(monitor.paused)
        XCTAssertNil(camera.receive)
        let renewed = try XCTUnwrap(monitor.standby)
        XCTAssertEqual(renewed.limit?.deadline, grant.limit?.deadline)
        XCTAssertEqual(renewed.areas, grant.areas)
        XCTAssertEqual(resume(renewed.token), 204)
    }

    @MainActor func testReplacingPhoneCancelsPendingResumeButKeepsMacSession() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let camera = SimulatedCamera()
        let remote = Remote(access: Access(host: host, login: login))
        let monitor = Monitor(defaults: defaults, history: try History(path: ":memory:"), camera: camera, remote: remote)
        defer { monitor.stop() }
        func pair() throws {
            remote.issueCode()
            let code = try XCTUnwrap(remote.access?.code)
            XCTAssertEqual(remote.respond(request("POST", "/pair", ["X-Pair-Code":code])).status, 204)
        }
        try pair()
        try await camera.preparePreview(monitor)
        let image = try XCTUnwrap(monitor.image)
        await monitor.arm()
        let session = try XCTUnwrap(monitor.sessions.first?.id)
        XCTAssertTrue(monitor.pause())
        let deadline = try XCTUnwrap(monitor.standby?.limit?.deadline)
        XCTAssertTrue(monitor.startFromPhone())
        for _ in 0..<100 where camera.receive == nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNotNil(camera.receive)
        try pair()
        monitor.tick()
        XCTAssertNil(camera.receive)
        XCTAssertTrue(monitor.paused)
        XCTAssertNil(monitor.standby?.pairing)
        XCTAssertEqual(monitor.standby?.limit?.deadline, deadline)
        XCTAssertFalse(monitor.startFromPhone())
        monitor.resumeOnMac()
        for _ in 0..<100 where camera.receive == nil { try await Task.sleep(for: .milliseconds(5)) }
        await camera.send(image, detection: camera.id)
        XCTAssertEqual(monitor.phase, .armed)
        XCTAssertEqual(monitor.sessions.map(\.id), [session])
    }

    @MainActor func testSplitHistoryIsAuthenticatedScopedAndInvalidatedByArchive() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let db = try History(path: ":memory:")
        let start = Date().addingTimeInterval(-3600)
        var watches: [WatchSession] = []
        for index in 0..<120 {
            let watch = WatchSession(start: start.addingTimeInterval(Double(index * 20)), areas: [.couch])
            try db.begin(watch)
            let row = Visit(id: UUID(), session: watch.id, start: watch.start, lastSeen: watch.start,
                            end: watch.start.addingTimeInterval(5), reason: .exit, photo: Data([1]))
            try db.record([row], session: watch.id, at: watch.start.addingTimeInterval(10), ending: true)
            watches.append(watch)
        }
        let remote = Remote(access: Access(host: host, login: login), defaults: defaults)
        let monitor = Monitor(defaults: defaults, history: db, camera: SimulatedCamera(), remote: remote,
                              worker: HistoryWorker())
        await monitor.waitForWrites()
        let watch = watches[37]
        let path = "/session/" + watch.id.uuidString
        remote.issueCode()
        let pair = await remote.serve(request("POST", "/pair", ["X-Pair-Code": try XCTUnwrap(remote.access?.code)]))
        let cookie = try XCTUnwrap(pair.fields["Set-Cookie"]).components(separatedBy: ";")[0]
        let headers = ["Cookie": cookie, "X-History-Mode": "split"]
        func get(_ url: String) async throws -> [String:Any] {
            let reply = await remote.serve(request("GET", url, headers))
            XCTAssertEqual(reply.status, 200)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: reply.data) as? [String:Any])
        }
        for url in ["/history", path] {
            let forbidden = await remote.serve(request("GET", url))
            XCTAssertEqual(forbidden.status, 401)
        }
        let status = try await get("/status")
        XCTAssertNil(status["sessions"])
        XCTAssertNil(status["visits"])
        let revision = try XCTUnwrap(status["historyRevision"] as? String)
        let index = try await get("/history")
        XCTAssertEqual(index["revision"] as? String, revision)
        let summaries = try XCTUnwrap(index["sessions"] as? [[String:Any]])
        XCTAssertEqual(summaries.count, 120)
        XCTAssertNil(summaries.first?["sounds"])
        let detail = try await get(path)
        XCTAssertEqual(detail["revision"] as? String, revision)
        XCTAssertEqual((detail["sessions"] as? [[String:Any]])?.count, 1)
        XCTAssertEqual((detail["visits"] as? [[String:Any]])?.compactMap { $0["session"] as? String }, [watch.id.uuidString])
        let repeatPoll = try await get("/status")
        XCTAssertEqual(repeatPoll["historyRevision"] as? String, revision)
        try await monitor.updateSession(watch.id, action: .archive)
        let changed = try await get("/status")
        XCTAssertNotEqual(changed["historyRevision"] as? String, revision)
        let denied = await remote.serve(request("GET", path, headers))
        XCTAssertEqual(denied.status, 404)
        let updated = try await get("/history")
        XCTAssertEqual((updated["sessions"] as? [Any])?.count, 119)
    }

    @MainActor func testPendingMediaReadsAreBoundedAndRevocationDiscardsResponses() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let worker = HistoryWorker()
        let db = try History(path: ":memory:")
        let watch = WatchSession(start: Date(), areas: [.couch])
        try db.begin(watch)
        let row = Visit(id: UUID(), session: watch.id, start: watch.start, lastSeen: watch.start,
                        end: watch.start, reason: .stopped, photo: Data([1]))
        try db.record([row], session: watch.id, at: Date(), ending: true)
        let remote = Remote(access: Access(host: host, login: login), defaults: defaults)
        let camera = SimulatedCamera()
        let monitor = Monitor(defaults: defaults, history: db, camera: camera, remote: remote, worker: worker)
        await monitor.waitForWrites()
        remote.issueCode()
        let pair = await remote.serve(request("POST", "/pair", ["X-Pair-Code": try XCTUnwrap(remote.access?.code)]))
        let cookie = try XCTUnwrap(pair.fields["Set-Cookie"]).components(separatedBy: ";")[0]
        let photo = request("GET", "/photo/" + row.id.uuidString, ["Cookie":cookie])
        try await camera.preparePreview(monitor)
        await monitor.arm()
        let gate = DispatchSemaphore(value: 0)
        worker.submit({ gate.wait(timeout: .now() + 3) }) { result in
            XCTAssertEqual(try? result.get(), .success)
        }
        let pending = (0..<4).map { _ in Task { await remote.serve(photo) } }
        for _ in 0..<100 where remote.reads < 4 { await Task.yield() }
        XCTAssertEqual(remote.reads, 4)
        let busy = await remote.serve(photo)
        XCTAssertEqual(busy.status, 429)
        let stop = request("POST", "/disarm", ["Cookie": cookie, "X-Watch": monitor.watchID,
                                                 "X-CSRF": try XCTUnwrap(remote.access?.csrf)])
        let disarm = Task { await remote.serve(stop) }
        for _ in 0..<100 where camera.receive != nil { await Task.yield() }
        XCTAssertNil(camera.receive)
        XCTAssertTrue(monitor.saving)
        remote.disable()
        gate.signal()
        for task in pending {
            let response = await task.value
            XCTAssertEqual(response.status, 401)
            XCTAssertTrue(response.data.isEmpty)
        }
        let reply = await disarm.value
        XCTAssertEqual(reply.status, 401)
        XCTAssertEqual(remote.reads, 0)
        XCTAssertNil(monitor.saveIssue)
    }

    @MainActor func testSoundMediaRequiresPairingAndVisibleSession() async throws {
        let db = try History(path: ":memory:")
        let start = Date().addingTimeInterval(-90)
        let watch = WatchSession(start: start, areas: [.couch])
        try db.begin(watch)
        try db.recordSound(.init(kind: .bark, time: start), session: watch.id)
        let photo = try XCTUnwrap(db.saveBarkPhoto(session: watch.id, episode: start, captured: start, jpeg: Data([4])))
        let bytes = Data([1, 2, 3])
        let clip = try XCTUnwrap(db.saveSoundClip(session: watch.id, episode: start, wav: bytes))
        XCTAssertNil(try db.saveSoundClip(session: watch.id, episode: start, wav: bytes))
        try db.record([], session: watch.id, at: start.addingTimeInterval(40), ending: true)
        let remote = Remote(access: Access(host:host, login:login))
        let monitor = Monitor(history: db, camera: SimulatedCamera(), remote: remote)
        let media = ["/sound-clip/" + clip.uuidString, "/bark-photo/" + photo.id.uuidString]
        remote.issueCode()
        let pair = remote.respond(request("POST", "/pair", ["X-Pair-Code":try XCTUnwrap(remote.access?.code)]))
        let cookie = try XCTUnwrap(pair.fields["Set-Cookie"]).components(separatedBy: ";")[0]
        func check(_ expected: Int) {
            for path in media {
                XCTAssertEqual(remote.respond(request("GET", path)).status, 401)
                XCTAssertEqual(remote.respond(request("GET", path, ["Cookie":cookie])).status, expected)
            }
        }
        check(200)
        let range = remote.respond(request("GET", media[0], ["Cookie":cookie, "Range":"bytes=0-1"]))
        XCTAssertEqual(range.status, 206)
        XCTAssertEqual(range.data, Data([1,2]))
        XCTAssertEqual(range.type, "audio/wav")
        XCTAssertNil(try db.soundClip(clip, now: start.addingTimeInterval(40 + 86400)))
        try await monitor.updateSession(watch.id, action: .archive)
        check(404)
        XCTAssertEqual(monitor.soundClip(clip, includeArchived: true), bytes)
        XCTAssertNil(try db.soundClip(clip, includeArchived: true, now: Date().addingTimeInterval(7 * 86400 + 1)))
        try await monitor.updateSession(watch.id, action: .restore)
        check(200)
        try await monitor.updateSession(watch.id, action: .delete)
        check(404)
        XCTAssertNil(monitor.soundClip(clip, includeArchived: true))
    }

    @MainActor func testSavedSoundChoiceChecksPermissionAtSetupAndBeforeBothStarts() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "detectWhimpersAndHowls")
        let camera = SimulatedCamera()
        let remote = Remote(access: Access(host: host, login: login))
        remote.issueCode()
        let result = remote.respond(request("POST", "/pair", ["X-Pair-Code":try XCTUnwrap(remote.access?.code)]))
        XCTAssertEqual(result.status, 204)
        var requests = 0
        let monitor = Monitor(defaults: defaults, history: try History(path: ":memory:"), camera: camera,
                              remote: remote, requestMicrophone: {
                                  requests += 1
                                  return requests >= 4
                              })
        defer { monitor.stop() }
        try await camera.preparePreview(monitor)
        XCTAssertEqual(camera.accessRequests, 1)
        XCTAssertEqual(requests, 1)
        XCTAssertTrue(monitor.microphoneDenied)
        XCTAssertNotNil(monitor.soundIssue)
        XCTAssertFalse(monitor.soundListening)
        await monitor.arm()
        XCTAssertEqual(requests, 2)
        XCTAssertTrue(monitor.microphoneDenied)
        XCTAssertEqual(monitor.phase, .preparing)
        XCTAssertTrue(monitor.sessions.isEmpty)
        await monitor.enableStandby()
        XCTAssertEqual(requests, 3)
        XCTAssertNil(monitor.standby)
        XCTAssertNotNil(camera.receive)
        await monitor.enableStandby()
        XCTAssertEqual(requests, 4)
        XCTAssertNotNil(monitor.standby)
        XCTAssertNil(camera.receive)
        XCTAssertFalse(monitor.soundListening)
        XCTAssertFalse(monitor.microphoneDenied)
        monitor.stop()
        try await camera.preparePreview(monitor)
        await monitor.setSoundDetection(.detectWhimpersAndHowls, enabled: false)
        await monitor.arm()
        XCTAssertEqual(monitor.phase, .armed)
        XCTAssertTrue(monitor.pauseFromPhone())
        XCTAssertEqual(requests, 5)
    }

    @MainActor func testArchiveHidesCachedPhotoAndStatusWhenCatalogReloadFails() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { try? FileManager.default.removeItem(at: file) }
        let now = Date()
        let watch = WatchSession(start: now, areas: [.couch])
        let visit = Visit(id: UUID(), session: watch.id, start: now, lastSeen: now, end: now,
                          reason: .stopped, photo: Data([1]))
        do {
            let db = try History(path: file.path)
            try db.begin(watch)
            try db.record([visit], session: watch.id, at: now, ending: true)
        }
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(file.path, &db), SQLITE_OK)
        // The archive commits, then decoding the session layout fails.
        XCTAssertEqual(sqlite3_exec(db, """
            CREATE TRIGGER break_layout AFTER INSERT ON archived_sessions
            BEGIN UPDATE sessions SET areas=X'00' WHERE id=NEW.id; END;
            """, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        let history = try History(path: file.path)
        let remote = Remote(access: Access(host: host, login: login), defaults: defaults)
        let monitor = Monitor(defaults: defaults, history: history, camera: SimulatedCamera(), remote: remote)
        defer { monitor.stop() }
        remote.issueCode()
        let pair = remote.respond(request("POST", "/pair", ["X-Pair-Code": try XCTUnwrap(remote.access?.code)]))
        let cookie = try XCTUnwrap(pair.fields["Set-Cookie"]).components(separatedBy: ";")[0]
        let photo = request("GET", "/photo/" + visit.id.uuidString, ["Cookie": cookie])
        XCTAssertEqual(monitor.visits.first?.photo, visit.photo)
        XCTAssertEqual(remote.respond(photo).status, 200)
        XCTAssertNil(try history.dashboardPhoto(visit.id, now: now.addingTimeInterval(86401)))
        do { try await monitor.updateSession(watch.id, action: .archive); XCTFail("Expected reload failure") }
        catch { XCTAssertTrue(monitor.sessions.isEmpty) }
        XCTAssertNotNil(try history.visits(now: Date()).first?.retentionDeadline)
        XCTAssertNil(try history.dashboardPhoto(visit.id))
        XCTAssertEqual(remote.respond(photo).status, 404)
        let reply = remote.respond(request("GET", "/status", ["Cookie": cookie]))
        let status = try XCTUnwrap(JSONSerialization.jsonObject(with: reply.data) as? [String:Any])
        XCTAssertEqual((status["sessions"] as? [Any])?.count, 0)
        XCTAssertEqual((status["visits"] as? [Any])?.count, 0)
    }

    // Removing the marker lifts the write failure without reopening the database.
    private func failingHistory(at path: URL, rejectVisits: Bool = false) throws -> (History, WatchSession) {
        let marker = WatchSession(start: Date(), areas: [.couch])
        do {
            let db = try History(path: path.path)
            try db.begin(marker)
            try db.record([], session: marker.id, at: Date(), ending: true)
        }
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path.path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, """
            CREATE TRIGGER reject_finish BEFORE UPDATE ON \(rejectVisits ? "visits" : "sessions")
            WHEN NEW.end IS NOT NULL AND EXISTS (SELECT 1 FROM sessions WHERE id='\(marker.id.uuidString)')
            BEGIN SELECT RAISE(ABORT, 'simulated write failure'); END;
            """, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        return (try History(path: path.path), marker)
    }

    @MainActor func testFailedVisitClosuresSurviveRetryAndCanExpireOrBeDeleted() async throws {
        enum Action: CaseIterable { case pause, disable, exit, move }
        for action in Action.allCases {
            let suite = UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
            defer { try? FileManager.default.removeItem(at: file) }
            let (history, marker) = try failingHistory(at: file, rejectVisits: true)
            let camera = SimulatedCamera()
            let remote = Remote(access: Access(host: host, login: login), defaults: defaults)
            let monitor = Monitor(defaults: defaults, history: history, camera: camera, remote: remote, worker: HistoryWorker())
            await monitor.waitForWrites()
            remote.issueCode()
            let pair = remote.respond(request("POST", "/pair", ["X-Pair-Code": try XCTUnwrap(remote.access?.code)]))
            let cookie = try XCTUnwrap(pair.fields["Set-Cookie"]).components(separatedBy: ";")[0]
            defer { monitor.stop() }
            try await camera.preparePreview(monitor)
            let image = try XCTUnwrap(monitor.image)
            monitor.areas[0].seat = Seat(rect: CGRect(x: 0.3, y: 0.3, width: 0.5, height: 0.5))
            if action == .exit { monitor.visitBreakSeconds = 0 } // Trigger the failed write on confirmation.
            if action == .move {
                monitor.areas.append(WatchArea(name: "Chair", color: 1,
                    seat: Seat(rect: CGRect(x: 0, y: 0, width: 0.25, height: 0.25))))
            }
            await monitor.arm()
            let start = Date()
            await camera.send(image, at: start, detection: camera.id)
            await camera.send(image, at: start.addingTimeInterval(2), detection: camera.id)
            await monitor.waitForWrites()
            let open = try XCTUnwrap(monitor.visits.first)
            XCTAssertNil(open.end)
            var headers = ["Cookie": cookie, "X-CSRF": try XCTUnwrap(remote.access?.csrf), "X-Watch": monitor.watchID]
            let reason: EndReason
            switch action {
            case .pause:
                reason = .paused
                let response = await remote.serve(request("POST", "/pause", headers))
                XCTAssertEqual(response.status, 507)
            case .disable:
                reason = .trackingOff
                headers["X-Tracking"] = "off"
                let response = await remote.serve(request("POST", "/tracking", headers))
                XCTAssertEqual(response.status, 507)
            case .exit, .move:
                reason = .exit
                let away = DogDetection(box: CGRect(x: 0.1, y: 0.1, width: 0.1, height: 0.1), summary: "away")
                for offset in [4.0, 6, 8] {
                    await camera.send(image, at: start.addingTimeInterval(offset), detection: camera.id, result: away)
                }
            }
            await monitor.waitForWrites()
            XCTAssertNil(camera.receive, "\(action)")
            XCTAssertTrue(monitor.hasPendingSave, "\(action)")
            XCTAssertTrue(monitor.visits.isEmpty)
            try history.updateSession(marker.id, action: .delete)
            monitor.retrySessionSave()
            await monitor.waitForWrites()
            XCTAssertFalse(monitor.hasPendingSave)
            let saved = try history.visits(now: Date())
            XCTAssertEqual(saved.count, action == .move ? 2 : 1)
            XCTAssertTrue(saved.allSatisfy { $0.end != nil })
            XCTAssertEqual(saved.first { $0.id == open.id }?.reason, reason, "\(action)")
            if action == .pause {
                XCTAssertTrue(try history.visits(now: start.addingTimeInterval(2 * 86400)).isEmpty)
            } else {
                try history.updateSession(open.session, action: .delete)
            }
            XCTAssertNil(try history.dashboardPhoto(open.id))
        }
    }

    @MainActor func testQuitStopsCaptureAndRequiresDecisionUntilSaveSucceeds() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { try? FileManager.default.removeItem(at: file) }
        let (history, marker) = try failingHistory(at: file)
        let camera = SimulatedCamera()
        let monitor = Monitor(defaults: defaults, history: history, camera: camera)
        let delegate = CouchWatchDelegate()
        delegate.monitor = monitor
        try await camera.preparePreview(monitor)
        await monitor.arm()
        var attempts = 0
        XCTAssertEqual(delegate.prepareToQuit { issue in
            XCTAssertFalse(issue.isEmpty)
            XCTAssertNil(camera.receive)
            attempts += 1
            return attempts == 1 ? .retry : .cancel
        }, .terminateCancel)
        let stopped = Date()
        XCTAssertEqual(attempts, 2)
        XCTAssertTrue(monitor.hasPendingSave)
        XCTAssertEqual(delegate.prepareToQuit { _ in .discard }, .terminateNow)
        try history.updateSession(marker.id, action: .delete)
        XCTAssertEqual(delegate.prepareToQuit { _ in
            attempts += 1
            return attempts == 3 ? .retry : .cancel
        }, .terminateNow)
        XCTAssertEqual(attempts, 3)
        XCTAssertFalse(monitor.hasPendingSave)
        XCTAssertLessThanOrEqual(try XCTUnwrap(history.sessions().first?.end), stopped)
        XCTAssertNil(camera.receive)
    }

    @MainActor func testFailedFinalWriteStopsCameraAndOffersLocalRetry() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { try? FileManager.default.removeItem(at: path) }
        let (history, marker) = try failingHistory(at: path)
        let remote = Remote(access: Access(host: host, login: login))
        let camera = SimulatedCamera()
        let monitor = Monitor(defaults: defaults, history: history, camera: camera, remote: remote, worker: HistoryWorker())
        await monitor.waitForWrites()
        remote.issueCode()
        let pair = remote.respond(request("POST", "/pair", ["X-Pair-Code":try XCTUnwrap(remote.access?.code)]))
        let cookie = try XCTUnwrap(pair.fields["Set-Cookie"]).components(separatedBy: ";")[0]
        try await camera.preparePreview(monitor)
        await monitor.arm()
        let headers = ["Cookie":cookie, "X-CSRF":try XCTUnwrap(remote.access?.csrf), "X-Watch":monitor.watchID]
        let response = await remote.serve(request("POST", "/disarm", headers))
        XCTAssertEqual(response.status, 507)
        let stopped = Date()
        XCTAssertNil(camera.receive)
        XCTAssertTrue(monitor.hasPendingSave)
        XCTAssertFalse(monitor.beginUpdateRestart())
        XCTAssertFalse(monitor.canPrepare)
        XCTAssertNil(monitor.standby)
        XCTAssertNotNil(monitor.saveIssue)
        XCTAssertTrue(monitor.sessions.allSatisfy { $0.end != nil })
        try history.updateSession(marker.id, action: .delete)
        monitor.retrySessionSave()
        await monitor.waitForWrites()
        XCTAssertNil(monitor.saveIssue)
        XCTAssertTrue(monitor.canRestartForUpdate)
        XCTAssertTrue(monitor.canPrepare)
        XCTAssertLessThanOrEqual(try XCTUnwrap(history.sessions().first?.end), stopped)
        XCTAssertNil(monitor.standby)
        XCTAssertNil(camera.receive)
    }

    @MainActor func testReturnToStandbySavesSessionAndStartsNewHistory() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let camera = SimulatedCamera()
        let remote = Remote(access: Access(host: host, login: login), checkAudioAuthorization: { true })
        let monitor = Monitor(defaults: defaults, history: try History(path: ":memory:"), camera: camera,
            remote: remote, makeDogSoundSource: { SimulatedSounds() })
        defer { monitor.stop() }
        monitor.minutes = 15
        try await camera.preparePreview(monitor)
        let image = try XCTUnwrap(monitor.image)
        monitor.areas[0].name = "Sofa"
        await monitor.arm()
        XCTAssertNil(monitor.standby)
        XCTAssertEqual(monitor.phase, .armed)
        remote.issueCode()
        let pair = remote.respond(request("POST", "/pair", ["X-Pair-Code":try XCTUnwrap(remote.access?.code)]))
        let cookie = try XCTUnwrap(pair.fields["Set-Cookie"]).components(separatedBy: ";")[0]
        var headers = ["Cookie":cookie, "X-Watch":monitor.watchID]
        func status() throws -> [String:Any] {
            let response = remote.respond(request("GET", "/status", headers))
            return try XCTUnwrap(JSONSerialization.jsonObject(with: response.data) as? [String:Any])
        }
        func post(_ path: String) -> Int { remote.respond(request("POST", path, headers)).status }
        let original = try XCTUnwrap(monitor.sessions.first?.id)
        monitor.setSessionTracking(false)
        XCTAssertTrue(monitor.setSessionSound(.detectBarks, enabled: true))
        XCTAssertNil(try status()["nextSessionSeconds"])
        XCTAssertEqual(post("/return-to-standby"), 401)
        headers["X-CSRF"] = try XCTUnwrap(remote.access?.csrf)
        headers["X-Minutes"] = "360"
        XCTAssertEqual(post("/return-to-standby"), 409)
        headers["X-Minutes"] = nil
        XCTAssertEqual(post("/return-to-standby"), 204)
        XCTAssertEqual(post("/return-to-standby"), 409)
        XCTAssertNotNil(monitor.sessions.first?.end)
        XCTAssertNil(camera.receive)
        XCTAssertFalse(monitor.soundListening)
        XCTAssertTrue(monitor.detectBarks)
        XCTAssertFalse(monitor.trackingEnabled)
        XCTAssertFalse(defaults.bool(forKey:"detectBarks"))
        XCTAssertFalse(monitor.paused)
        let first = try XCTUnwrap(status()["standby"] as? String)
        headers["X-Standby"] = first
        headers["X-Minutes"] = "30"
        XCTAssertTrue(monitor.beginUpdateRestart())
        XCTAssertFalse(monitor.startFromPhone(.minutes(30)))
        monitor.cancelUpdateRestart()
        XCTAssertEqual(post("/standby/start"), 204)
        XCTAssertFalse(monitor.beginUpdateRestart())
        headers["X-Minutes"] = nil
        for _ in 0..<100 where camera.receive == nil { try await Task.sleep(for: .milliseconds(5)) }
        await camera.send(image, detection: camera.id)
        XCTAssertEqual(monitor.sessions.count, 2)
        XCTAssertNotEqual(monitor.sessions.first?.id, original)
        XCTAssertEqual(monitor.areas.first?.name, "Sofa")
        XCTAssertEqual(monitor.countdown, 1800)
        XCTAssertEqual(monitor.minutes, 15)
        XCTAssertFalse(monitor.trackingEnabled)
        XCTAssertTrue(monitor.detectBarks)
        XCTAssertEqual(post("/return-to-standby"), 409)
        XCTAssertTrue(monitor.pause())
        XCTAssertEqual(post("/standby/new"), 409)
        let paused = try XCTUnwrap(status()["standby"] as? String)
        headers["X-Standby"] = paused
        XCTAssertEqual(post("/standby/new"), 204)
        XCTAssertEqual(post("/standby/start"), 409)
        XCTAssertNotEqual(monitor.standby?.token, paused)
        XCTAssertEqual(try status()["defaultMinutes"] as? Int, 15)
        XCTAssertTrue(monitor.sessions.allSatisfy { $0.end != nil })
        monitor.stop()
        XCTAssertFalse(monitor.detectBarks)
        XCTAssertFalse(monitor.startFromPhone())

        try await camera.preparePreview(monitor)
        await monitor.arm(.until(Date().addingTimeInterval(300)))
        let deadline = try XCTUnwrap(status()["until"] as? Double)
        XCTAssertTrue(monitor.pause())
        XCTAssertEqual(try XCTUnwrap(status()["standbyUntil"] as? Double), deadline, accuracy: 1.1)
        XCTAssertTrue(monitor.endAndReturnToStandby())
        XCTAssertNil(try status()["standbyUntil"])
        XCTAssertNil(try status()["nextSessionUntil"])
        headers["X-Standby"] = try XCTUnwrap(status()["standby"] as? String)
        let until = (Int(Date().timeIntervalSince1970) / 60 + 10) * 60
        for invalid in [until - 900, until + 21600, until + 1] {
            headers["X-Until"] = String(invalid)
            XCTAssertEqual(post("/standby/start"), 409)
        }
        headers["X-Until"] = String(until)
        headers["X-Minutes"] = "30"
        XCTAssertEqual(post("/standby/start"), 409)
        headers["X-Minutes"] = nil
        XCTAssertEqual(post("/standby/start"), 204)
        for _ in 0..<100 where camera.receive == nil { try await Task.sleep(for: .milliseconds(5)) }
        await camera.send(image, detection: camera.id)
        XCTAssertEqual(try XCTUnwrap(status()["until"] as? Double), Double(until), accuracy: 1.1)
        XCTAssertTrue(monitor.endAndReturnToStandby())
        XCTAssertNil(try status()["standbyUntil"])
        remote.disable()
        XCTAssertNil(monitor.standby)
    }

    @MainActor func testDeadlineExpiresBeforeRemoteCameraDeliversFirstFrame() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let camera = SimulatedCamera()
        let remote = Remote(access: Access(host: host, login: login))
        remote.issueCode()
        let result = remote.respond(request("POST", "/pair", ["X-Pair-Code":try XCTUnwrap(remote.access?.code)]))
        XCTAssertEqual(result.status, 204)
        let monitor = Monitor(defaults: defaults, history: try History(path: ":memory:"), camera: camera, remote: remote)
        defer { monitor.stop() }
        try await camera.preparePreview(monitor)
        let image = try XCTUnwrap(monitor.image)
        await monitor.enableStandby()
        XCTAssertTrue(monitor.startFromPhone(.until(Date().addingTimeInterval(0.3))))
        try await Task.sleep(for: .milliseconds(350))
        await camera.send(image, detection: camera.id)
        monitor.tick()
        XCTAssertTrue(monitor.sessions.isEmpty)
        XCTAssertNotNil(monitor.standby)
        XCTAssertNil(monitor.standby?.limit)
        XCTAssertNil(camera.receive)
    }

    @MainActor func testStandbyRequiresMacGrantAndFreshFrame() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "detectBarks")
        let camera = SimulatedCamera()
        let remote = Remote(access: Access(host: host, login: login))
        let monitor = Monitor(defaults: defaults, history: try History(path: ":memory:"), camera: camera, remote: remote,
                              requestMicrophone: { true })
        monitor.keepDisplayAwake = true
        defer { monitor.stop() }
        monitor.minutes = 15
        try await camera.preparePreview(monitor)
        await monitor.setSoundDetection(.detectBarks, enabled: false)
        await monitor.enableStandby()
        XCTAssertNotNil(monitor.standby)
        XCTAssertNil(monitor.standby?.pairing)
        XCTAssertFalse(monitor.startFromPhone())
        XCTAssertNil(camera.receive)
        remote.issueCode()
        let pair = remote.respond(request("POST", "/pair", ["X-Pair-Code":try XCTUnwrap(remote.access?.code)]))
        let cookie = try XCTUnwrap(pair.fields["Set-Cookie"]).components(separatedBy: ";")[0]
        var headers = ["Cookie":cookie, "X-CSRF":try XCTUnwrap(remote.access?.csrf)]
        func status() throws -> [String:Any] {
            let response = remote.respond(request("GET", "/status", headers))
            return try XCTUnwrap(JSONSerialization.jsonObject(with: response.data) as? [String:Any])
        }
        func post(_ action: String) -> Int { remote.respond(request("POST", "/standby/" + action, headers)).status }
        func preview() -> Response { remote.respond(request("GET", "/standby/preview", headers)) }
        let firstToken = try XCTUnwrap(try status()["standby"] as? String)
        try await camera.preparePreview(monitor)
        headers["X-Standby"] = firstToken
        XCTAssertNil(try status()["standby"])
        XCTAssertEqual(post("start"), 409)
        monitor.areas[0].name = ""
        await monitor.enableStandby()
        XCTAssertNil(monitor.standby)
        monitor.areas[0].name = "  Sofa  "
        monitor.addArea(.suggested(in: monitor.areas))
        XCTAssertEqual(camera.schedule.interval, .two)
        let staleCallback = camera.receive
        await monitor.enableStandby()
        XCTAssertEqual(monitor.phase, .idle)
        XCTAssertNil(monitor.image)
        XCTAssertFalse(monitor.soundEnabled)
        XCTAssertFalse(monitor.soundListening)
        XCTAssertTrue(monitor.sessions.isEmpty)
        staleCallback?(.failure(CocoaError(.fileReadUnknown)))
        await Task.yield()
        XCTAssertNil(camera.receive)
        XCTAssertNil(remote.live)
        monitor.tick()
        XCTAssertEqual(monitor.countdown, 0)
        XCTAssertEqual(try status()["defaultMinutes"] as? Int, 15)
        XCTAssertNil(try status()["standbyUntil"])
        let token = try XCTUnwrap(status()["standby"] as? String)
        let entries = try XCTUnwrap(status()["entryAlerts"] as? [[String:Any]])
        XCTAssertEqual(entries.compactMap { $0["name"] as? String }, ["Sofa", "Bed"])
        let area = try XCTUnwrap(monitor.savedAreas.first)
        XCTAssertEqual(entries.first?["id"] as? String, area.id.uuidString)
        XCTAssertEqual(entries.first?["color"] as? String, String(format: "#%06X", area.color))
        XCTAssertEqual(entries.first?["enabled"] as? Bool, false)
        headers["X-Standby"] = "stale"
        headers["X-Area"] = area.id.uuidString
        headers["X-Enabled"] = "on"
        XCTAssertEqual(post("entry-alert"), 409)
        XCTAssertEqual(post("start"), 409)
        headers["X-Standby"] = token
        headers["X-Area"] = UUID().uuidString
        XCTAssertEqual(post("entry-alert"), 409)
        headers["X-Area"] = area.id.uuidString
        headers["X-Enabled"] = "invalid"
        XCTAssertEqual(post("entry-alert"), 400)
        XCTAssertTrue(monitor.alerts.areaIDs.isEmpty)
        headers["X-Enabled"] = "on"
        XCTAssertEqual(post("entry-alert"), 204)
        XCTAssertEqual(monitor.alerts.areaIDs, [area.id])
        let restored = Monitor(defaults: defaults, history: try History(path: ":memory:"),
                               camera: SimulatedCamera(), remote: Remote(defaults: defaults))
        XCTAssertEqual(restored.alerts, monitor.alerts)
        XCTAssertEqual(restored.savedAreas.first?.id, area.id)
        monitor.setEntryAlert(for: area.id, enabled: false)
        XCTAssertEqual((try status()["entryAlerts"] as? [[String:Any]])?.first?["enabled"] as? Bool, false)
        headers["X-Area"] = nil
        headers["X-Enabled"] = nil
        XCTAssertEqual(preview().status, 404)
        XCTAssertEqual(post("prepare"), 404)
        XCTAssertEqual(remote.respond(request("POST", "/standby/start", ["Cookie":cookie, "X-Standby":token])).status, 401)
        XCTAssertNil(try status()["outlines"])
        headers["X-Outlines"] = "[]"
        XCTAssertEqual(post("start"), 409)
        headers["X-Outlines"] = nil
        XCTAssertEqual(post("start"), 409)
        for invalid in ["0","-1","12","361","garbage"] {
            headers["X-Minutes"] = invalid
            XCTAssertEqual(post("start"), 409)
        }
        XCTAssertNil(camera.receive)
        headers["X-Minutes"] = "15"
        XCTAssertEqual(post("start"), 204)
        headers["X-Minutes"] = nil
        XCTAssertEqual(post("start"), 409)
        XCTAssertEqual(try status()["startingWatch"] as? Bool, true)
        for _ in 0..<100 where camera.receive == nil { try await Task.sleep(for: .milliseconds(5)) }
        let image = try XCTUnwrap(CGContext(data: nil, width: 48, height: 32, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage())
        await camera.send(image, at: Date().addingTimeInterval(-4), detection: camera.id)
        XCTAssertTrue(monitor.sessions.isEmpty)
        await camera.send(image, detection: camera.id)
        XCTAssertTrue(monitor.fresh)
        XCTAssertEqual(monitor.areas.first?.name, "Sofa")
        XCTAssertFalse(monitor.soundEnabled)
        XCTAssertEqual(try status()["soundEnabled"] as? Bool, false)
        XCTAssertEqual(monitor.sessions.count, 1)
        XCTAssertEqual(camera.schedule.interval, .two)
        XCTAssertEqual(monitor.sessions.first?.areas.map(\.name), ["Sofa", "Bed"])
        XCTAssertEqual(monitor.countdown, 900)
        XCTAssertFalse(monitor.canExtend)
        XCTAssertEqual(monitor.phase, .armed)
        XCTAssertFalse(monitor.keepingDisplayAwake)
        let savedData = try XCTUnwrap(defaults.data(forKey: "areas.seat.test.48x32"))
        let saved = try JSONDecoder().decode([WatchArea].self, from: savedData)
        XCTAssertEqual(saved.first?.name, "Sofa")
        XCTAssertEqual(saved, monitor.sessions.first?.areas)
        XCTAssertNil(monitor.standby)
        XCTAssertNil(remote.live)
        XCTAssertEqual(post("start"), 409)
        let originalSession = try XCTUnwrap(monitor.sessions.first?.id)
        let firstWatch = monitor.watchID
        let deadline = try XCTUnwrap(status()["until"] as? Double)
        func pause() -> Int { remote.respond(request("POST", "/pause", headers)).status }
        XCTAssertEqual(pause(), 409)
        headers["X-Watch"] = firstWatch
        XCTAssertEqual(pause(), 204)
        XCTAssertEqual(pause(), 409)
        XCTAssertNil(camera.receive)
        XCTAssertNil(monitor.image)
        XCTAssertFalse(monitor.soundListening)
        XCTAssertTrue(monitor.paused)
        XCTAssertTrue(try XCTUnwrap(status()["paused"] as? Bool))
        XCTAssertEqual(post("start"), 409)
        headers["X-Standby"] = try XCTUnwrap(status()["standby"] as? String)
        headers["X-Minutes"] = "60"
        XCTAssertEqual(post("start"), 409)
        headers["X-Minutes"] = nil
        XCTAssertEqual(post("start"), 204)
        for _ in 0..<100 where camera.receive == nil { try await Task.sleep(for: .milliseconds(5)) }
        await camera.send(image, detection: camera.id)
        XCTAssertEqual(monitor.phase, .armed)
        XCTAssertFalse(monitor.paused)
        XCTAssertEqual(monitor.sessions.map { $0.id }, [originalSession])
        XCTAssertEqual(monitor.sessions.first?.pauses.count, 1)
        XCTAssertNotNil(monitor.sessions.first?.pauses.first?.end)
        XCTAssertEqual(try XCTUnwrap(status()["until"] as? Double), deadline, accuracy: 1.1)
        XCTAssertNotEqual(monitor.watchID, firstWatch)
        XCTAssertEqual(pause(), 409)
        headers["X-Watch"] = monitor.watchID
        XCTAssertTrue(monitor.pause())
        XCTAssertNotNil(try status()["standby"])
        monitor.resumeOnMac()
        for _ in 0..<100 where camera.receive == nil { try await Task.sleep(for: .milliseconds(5)) }
        await camera.send(image, detection: camera.id)
        XCTAssertTrue(monitor.remoteWatch)
        XCTAssertEqual(monitor.sessions.first?.id, originalSession)
        headers["X-Watch"] = monitor.watchID
        XCTAssertEqual(pause(), 204)
        XCTAssertEqual(post("end"), 409)
        headers["X-Standby"] = try XCTUnwrap(status()["standby"] as? String)
        XCTAssertEqual(post("end"), 204)
        XCTAssertNil(monitor.standby)
        XCTAssertNotNil(monitor.sessions.first?.end)
        XCTAssertEqual(monitor.sessions.first?.pauses.count, 3)
        XCTAssertFalse(monitor.detectBarks)
        XCTAssertFalse(defaults.bool(forKey: "detectBarks"))
        XCTAssertEqual(post("start"), 409)
        await monitor.enableStandby()
        XCTAssertNil(monitor.standby)
        try await camera.preparePreview(monitor)
        await monitor.enableStandby()
        XCTAssertNotNil(monitor.standby)
        headers["X-Standby"] = try XCTUnwrap(status()["standby"] as? String)
        headers["X-Minutes"] = "15"
        headers["X-Tracking"] = "off"
        headers["X-Barks"] = "invalid"
        XCTAssertEqual(post("start"), 400)
        XCTAssertTrue(monitor.trackingEnabled)
        headers["X-Barks"] = "off"
        XCTAssertEqual(post("start"), 204)
        XCTAssertFalse(monitor.trackingEnabled)
        headers["X-Tracking"] = nil
        headers["X-Barks"] = nil
        for _ in 0..<100 where camera.receive == nil { try await Task.sleep(for: .milliseconds(5)) }
        let wrongSize = try XCTUnwrap(CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage())
        await camera.send(wrongSize, detection: camera.id)
        XCTAssertTrue(monitor.trackingEnabled)
        XCTAssertNil(monitor.standby)
        XCTAssertNil(camera.receive)
        XCTAssertEqual(monitor.sessions.count, 1)
        try await camera.preparePreview(monitor)
        await monitor.enableStandby()
        headers["X-Standby"] = try XCTUnwrap(status()["standby"] as? String)
        XCTAssertEqual(post("start"), 204)
        remote.disable()
        XCTAssertNil(monitor.standby)
        XCTAssertNil(camera.receive)
    }

    func testHostIdentityAndPairing() throws {
        XCTAssertNil(Access(host: "localhost", login: login))
        XCTAssertNil(Access(host: host + "/a", login: login))
        XCTAssertNil(Access(host: host, login: ""))
        var access = try XCTUnwrap(Access(host: host, login: login))
        access.issue()
        let code = try XCTUnwrap(access.code)
        for override in [["Host":"elsewhere.ts.net"], ["Tailscale-User-Login":"someone"],
                         ["Origin":"https://other.example"], ["Origin":"null"]] {
            var fields = override
            fields["X-Pair-Code"] = code
            XCTAssertEqual(access.pair(request("POST", "/pair", fields)).status, 403)
        }
        let pair = request("POST", "/pair", ["X-Pair-Code":code])
        let result = access.pair(pair)
        XCTAssertEqual(result.status, 204)
        XCTAssertEqual(access.pair(pair).status, 403)
        let header = try XCTUnwrap(result.fields["Set-Cookie"])
        XCTAssertTrue(header.contains("Path=/; Secure; HttpOnly; SameSite=Strict"))
        let cookie = header.components(separatedBy: ";")[0]
        for path in ["/status", "/media/id/master.m3u8", "/media/id/video/1.m4s", "/photo/id"] {
            XCTAssertFalse(access.authorized(request("GET", path)))
            XCTAssertTrue(access.authorized(request("GET", path, ["Cookie":cookie])))
            XCTAssertFalse(access.authorized(request("GET", path, ["Cookie":cookie, "Tailscale-User-Login":""])))
        }
        let csrf = try XCTUnwrap(access.csrf)
        XCTAssertFalse(access.authorized(request("POST", "/disarm", ["Cookie":cookie])))
        XCTAssertFalse(access.authorized(request("POST", "/live", ["Cookie":cookie, "X-CSRF":csrf,"Origin":""])))
        XCTAssertTrue(access.authorized(request("POST", "/renew", ["Cookie":cookie, "X-CSRF":csrf])))
        access.issue()
        XCTAssertEqual(access.pair(request("POST", "/pair", ["X-Pair-Code":try XCTUnwrap(access.code)])).status, 204)
        XCTAssertFalse(access.authorized(request("GET", "/status", ["Cookie":cookie])))
    }

    func testQRPairingIsSingleUseAndBoundToTheSameAccount() throws {
        var access = try XCTUnwrap(Access(host: host, login: login))
        let start = ContinuousClock.now
        access.issue(now: start)
        let url = try XCTUnwrap(URL(string: try XCTUnwrap(access.pairingURL)))
        XCTAssertNil(url.query)
        let fragment = try XCTUnwrap(url.fragment)
        XCTAssertTrue(fragment.hasPrefix("pair="))
        let token = String(fragment.dropFirst(5))
        XCTAssertEqual(token.count, 43)
        let scan = request("POST", "/pair", ["X-Pair-Token": token])
        XCTAssertEqual(access.pair(request("POST", "/pair")).status, 403)
        XCTAssertEqual(access.pair(request("POST", "/pair",
            ["X-Pair-Token":token, "Tailscale-User-Login":"other"])).status, 403)
        XCTAssertEqual(access.pair(scan).status, 204)
        XCTAssertNil(access.code)
        XCTAssertNil(access.pairingURL)
        XCTAssertEqual(access.pair(scan).status, 403)
        access.issue(now: start)
        XCTAssertEqual(access.pair(scan).status, 403)
        access.expire(now: start + .seconds(121))
        XCTAssertNil(access.pairingURL)
    }

    func testCodeExpiresAndLocksOut() throws {
        let start = ContinuousClock.now
        var access = try XCTUnwrap(Access(host: host, login: login))
        access.issue(now: start)
        let pair = request("POST", "/pair", ["X-Pair-Code":try XCTUnwrap(access.code)])
        XCTAssertEqual(access.pair(pair, now: start + .seconds(120)).status, 403)
        access.issue()
        let correct = request("POST", "/pair", ["X-Pair-Code":try XCTUnwrap(access.code)])
        for _ in 1...5 { XCTAssertEqual(access.pair(request("POST", "/pair", ["X-Pair-Code":"0"])).status, 403) }
        XCTAssertEqual(access.pair(correct).status, 403)
    }

    func testLeaseExpiryAndReplacement() {
        let start = ContinuousClock.now
        let first = Lease(now: start)
        XCTAssertTrue(first.renew(first.id, at: start + .seconds(5)))
        let next = Lease(now: start)
        XCTAssertFalse(first.renew(next.id, at: start + .seconds(10)))
        XCTAssertTrue(first.valid(at: start + .seconds(19)))
        XCTAssertFalse(first.valid(at: start + .seconds(20)))
        XCTAssertFalse(first.renew(first.id, at: start + .seconds(20)))
        next.revoke()
        XCTAssertFalse(next.valid())
        XCTAssertFalse(next.renew(next.id))
    }

    func testHTTPFramingAndRanges() throws {
        for field in ["Content-Length: 1", "Host: bad", "Transfer-Encoding: chunked", " Content-Length: 0"] {
            XCTAssertNil(Request(Data("GET / HTTP/1.1\r\nHost: local\r\n\(field)\r\n\r\n".utf8)))
        }
        let response = Response(200, Data([1,2,3,4]), "video/mp4")
        XCTAssertEqual(response.ranged("bytes=1-2").data, Data([2,3]))
        XCTAssertEqual(response.ranged("bytes=2-").status, 206)
        XCTAssertEqual(response.ranged("bytes=-1").data, Data([4]))
        XCTAssertEqual(response.ranged("bytes=8-9").status, 416)
        let head = String(decoding: response.bytes(head: true), as: UTF8.self)
        XCTAssertTrue(head.contains("Cache-Control: no-store"))
        XCTAssertTrue(head.hasSuffix("\r\n\r\n"))
    }

    @MainActor func testLoopback() async throws {
        let server = try LoopbackServer(port: .any) { request in
            Response(200, Data(request.path.utf8))
        }
        defer { server.stop() }
        let opened = expectation(description: "Listener started")
        server.start { _ in opened.fulfill() }
        await fulfillment(of: [opened], timeout: 4)
        let port = try XCTUnwrap(server.port)
        let url = URL(string: "http://127.0.0.1:\(port.rawValue)/probe")!
        do {
            let (data, response) = try await URLSession(configuration: .ephemeral).data(from: url)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            XCTAssertEqual(data, Data("/probe".utf8))
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == EPERM {
            throw XCTSkip("This process cannot initiate loopback connections (EPERM)")
        }
    }

    @MainActor func testDashboardFlow() async throws {
        let remote = Remote(access: Access(host: host, login: login), makeView: { LiveCapture() })
        let watch = SimulatedWatch()
        watch.remote = remote
        remote.monitor = watch
        remote.issueCode()
        let code = try XCTUnwrap(remote.access?.code)
        let pair = remote.respond(request("POST", "/pair", ["X-Pair-Code":code]))
        let cookie = try XCTUnwrap(pair.fields["Set-Cookie"]).components(separatedBy: ";")[0]
        var headers = ["Cookie":cookie]
        func get(_ path: String) -> Response { remote.respond(request("GET", path, headers)) }
        func post(_ path: String) -> Response { remote.respond(request("POST", path, headers)) }
        for path in ["/status", "/photo/id", "/media/id/still.jpg", "/media/id/video/1.m4s"] {
            XCTAssertEqual(remote.respond(request("GET", path)).status, 401)
        }
        let status = try XCTUnwrap(JSONSerialization.jsonObject(with: get("/status").data) as? [String:Any])
        XCTAssertNil(remote.live)
        XCTAssertEqual(status["tracking"] as? Bool, true)
        XCTAssertNil(status["visitIndicator"])
        XCTAssertEqual(status["dogName"] as? String, "Francis")
        let visits = try XCTUnwrap(status["visits"] as? [[String: Any]])
        XCTAssertEqual(visits.count, 1)
        XCTAssertEqual(visits.first?["entryTitle"] as? String, "Entered Couch")
        XCTAssertEqual(visits.first?["outcome"] as? String, "Left Couch")
        XCTAssertEqual(visits.first?["move"] as? Bool, false)
        let entry = "/photo/" + watch.visits[0].id.uuidString
        XCTAssertEqual(get(entry).data, Data([1]))
        let thumbnail = "/thumbnail/" + watch.visits[0].id.uuidString
        XCTAssertEqual(remote.respond(request("GET", thumbnail)).status, 401)
        XCTAssertEqual(get(thumbnail).status, 404) // Invalid image data.
        let context = try XCTUnwrap(CGContext(data: nil, width: 640, height: 360, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(context.makeImage()))
        watch.samplePhoto = try XCTUnwrap(bitmap.representation(using: .jpeg, properties: [:]))
        let preview = try XCTUnwrap(NSBitmapImageRep(data: get(thumbnail).data))
        XCTAssertEqual(preview.pixelsWide, 168)
        XCTAssertEqual(preview.pixelsHigh, 95, accuracy: 1)
        XCTAssertEqual(get(entry).data, watch.samplePhoto)
        watch.samplePhoto = nil
        watch.hiddenSession = watch.visits[0].session
        XCTAssertEqual(get(thumbnail).status, 404)
        XCTAssertEqual(get(entry).status, 404)
        let hidden = try XCTUnwrap(JSONSerialization.jsonObject(with: get("/status").data) as? [String:Any])
        XCTAssertEqual((hidden["visits"] as? [Any])?.count, 0)
        XCTAssertEqual((hidden["sessions"] as? [Any])?.count, 0)
        watch.hiddenSession = nil
        XCTAssertEqual(get(entry).data, Data([1]))
        XCTAssertEqual(get("/photo/" + watch.visits[1].id.uuidString).status, 404)
        let exit = "/photo/" + watch.visits[0].id.uuidString + "/exit"
        XCTAssertEqual(remote.respond(request("GET", exit)).status, 401)
        XCTAssertNil(visits.first?["exitPhoto"])
        XCTAssertEqual(get(exit).status, 404)
        XCTAssertEqual(get("/photo/" + watch.visits[1].id.uuidString + "/exit").status, 404)
        XCTAssertEqual((status["sessions"] as? [Any])?.count, 1)
        XCTAssertNil(status["interval"])
        XCTAssertEqual(status["accent"] as? String, "#FD90BC")
        XCTAssertEqual(post("/live").status, 401)
        headers["X-Tracking"] = "off"
        XCTAssertEqual(post("/tracking").status, 401)
        headers["X-CSRF"] = try XCTUnwrap(status["csrf"] as? String)
        headers["X-Watch"] = watch.watchID
        XCTAssertEqual(post("/arm").status, 404)
        XCTAssertEqual(post("/live").status, 409)
        XCTAssertEqual(post("/tracking").status, 409)
        watch.phase = .armed
        let active = try XCTUnwrap(JSONSerialization.jsonObject(with: get("/status").data) as? [String:Any])
        XCTAssertEqual(active["observation"] as? String, "On couch")
        XCTAssertEqual(active["visitIndicator"] as? String, "confirmed")
        XCTAssertEqual(post("/tracking").status, 204)
        XCTAssertFalse(watch.trackingEnabled)
        let cameraOnly = try XCTUnwrap(JSONSerialization.jsonObject(with: get("/status").data) as? [String:Any])
        XCTAssertEqual(cameraOnly["tracking"] as? Bool, false)
        XCTAssertEqual(cameraOnly["observation"] as? String, "Camera only")
        XCTAssertNil(cameraOnly["visitIndicator"])
        headers["X-Watch"] = "previous"
        XCTAssertEqual(post("/disarm").status, 409)
        headers["X-Tracking"] = "on"
        XCTAssertEqual(post("/tracking").status, 409)
        headers["X-Watch"] = watch.watchID
        watch.canTrack = false
        XCTAssertEqual(post("/tracking").status, 409)
        watch.canTrack = true
        for invalid in [nil, "0", "7", "30.0", "5"] {
            headers["X-Tracking"] = invalid
            XCTAssertEqual(post("/tracking").status, 400)
        }
        XCTAssertFalse(watch.trackingEnabled)
        headers["X-Tracking"] = "on"
        XCTAssertEqual(post("/tracking").status, 204)
        XCTAssertTrue(watch.trackingEnabled)
        XCTAssertNil(remote.live)
        XCTAssertEqual(post("/extend").status, 204)
        XCTAssertEqual(watch.countdown, 1860)
        XCTAssertEqual(post("/live").status, 200)
        let lease = try XCTUnwrap(remote.live?.lease)
        headers["X-View"] = lease.id
        XCTAssertEqual(post("/renew").status, 204)
        XCTAssertEqual(post("/end").status, 204)
        XCTAssertFalse(lease.valid())
        XCTAssertEqual(watch.phase, .armed)
        XCTAssertNil(remote.live)
        XCTAssertEqual(get("/media/" + lease.id + "/video/1.m4s").status, 410)
        headers["X-Resume-View"] = lease.id
        XCTAssertEqual(post("/live").status, 200, "Resume after the old stream was released")
        let current = try XCTUnwrap(remote.live?.lease)
        XCTAssertEqual(post("/live").status, 410, "A late resume cannot take over another viewer")
        XCTAssertTrue(remote.live?.lease === current)
        XCTAssertTrue(current.valid())
        headers["X-Resume-View"] = current.id
        XCTAssertEqual(post("/live").status, 200, "Resume while the old stream is still closing")
        XCTAssertFalse(current.valid())
        headers["X-Resume-View"] = nil
        XCTAssertEqual(post("/end").status, 410)
        XCTAssertNotNil(remote.live)
        XCTAssertEqual(post("/disarm").status, 204)
        XCTAssertNil(remote.live)
        XCTAssertEqual(watch.phase, .idle)
        remote.disable()
        XCTAssertEqual(get("/status").status, 403)
    }
}

@MainActor final class SimulatedWatch: RemoteWatch {
    weak var remote: Remote?
    var phase: Monitor.Phase = .idle
    let watchID = UUID().uuidString
    let header = "CouchWatch"
    var dogName = "  Francis  "
    var hiddenSession: UUID?
    var samplePhoto: Data?
    func dashboardPhoto(_ id: UUID) -> Data? { samplePhoto ?? visits.first { $0.id == id }?.photo }
    var sessions: [WatchSession] {
        WatchSession.catalog([], visits: visits.filter { $0.visible(at: Date()) && $0.session != hiddenSession })
    }
    var trackingEnabled = true
    var canTrack = true
    var accentRGB = 0xFD90BC
    func setSessionTracking(_ enabled: Bool) { trackingEnabled = enabled }
    var phoneObservation: PhoneObservation {
        trackingEnabled ? PhoneObservation(title: "On couch", indicator: .confirmed) : PhoneObservation(title: "Camera only")
    }
    var error: String?
    var countdown = 60
    let canExtend = true
    let fresh = true
    let lastFrame: Date? = Date()
    let lastDetection: Date? = Date()
    var image: CGImage?
    let visits = [0.0, -86400.0].map { offset in
        let date = Date().addingTimeInterval(offset)
        return Visit(id: UUID(), session: UUID(), start: date, lastSeen: date, end: date, reason: .exit, photo: Data([1]), exitPhoto: Data([2]))
    }
    func stream(to view: LiveCapture?) {}
    func extend() { countdown += 1800 }
    func stop(stalled: Bool) -> Bool { phase = .idle; remote?.endLive(); return true }
    func tick() { remote?.tick() }
}
