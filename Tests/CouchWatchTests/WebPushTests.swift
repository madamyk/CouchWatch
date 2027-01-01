import CryptoKit
import XCTest
import CouchWatch
@testable import CouchWatchApp

@MainActor final class WebPushTests: XCTestCase {
    func testAppleRequestIsSignedAndEncrypted() throws {
        func decode(_ text: String) throws -> Data {
            var padded = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            while padded.count % 4 != 0 { padded += "=" }
            return try XCTUnwrap(Data(base64Encoded: padded))
        }
        let test = WebPush()
        let endpoint = "https://web.push.apple.com/sample"
        let receiver = P256.KeyAgreement.PrivateKey().publicKey.x963Representation
        let target = PushSubscription(id: UUID(), endpoint: endpoint, receiver: receiver,
                                      auth: Data(repeating: 1, count: 16), signingKey: Data())
        let now = Date()
        let request = try test.makeRequest(for: target, body: "Barking detected", now: now)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Encoding"), "aes128gcm")
        XCTAssertNil(try XCTUnwrap(request.httpBody).range(of: Data("Barking detected".utf8)))
        XCTAssertEqual(request.value(forHTTPHeaderField: "TTL"), "60")
        let authorization = try XCTUnwrap(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(try test.makeRequest(for: target, body: "Barking detected", now: now.addingTimeInterval(60))
            .value(forHTTPHeaderField: "Authorization"), authorization)
        XCTAssertTrue(authorization.hasSuffix(", k=" + test.publicKey))
        let jwt = authorization.dropFirst("vapid t=".count).prefix(while: { $0 != "," })
        let parts = jwt.split(separator: ".").map(String.init)
        guard parts.count == 3 else { return XCTFail("Invalid JWT") }
        let key = try P256.Signing.PublicKey(x963Representation: decode(test.publicKey))
        let signature = try P256.Signing.ECDSASignature(rawRepresentation: decode(parts[2]))
        XCTAssertTrue(key.isValidSignature(signature, for: Data((parts[0] + "." + parts[1]).utf8)))
        let claims = try XCTUnwrap(JSONSerialization.jsonObject(with: decode(parts[1])) as? [String:Any])
        XCTAssertEqual(claims["aud"] as? String, "https://web.push.apple.com")
        XCTAssertEqual(claims["exp"] as? Int, Int(now.timeIntervalSince1970) + 43200)
    }

    func testRFC8291Example() throws {
        func data(_ text: String) throws -> Data { try XCTUnwrap(WebPush.decode(text)) }
        let target = PushSubscription(id: UUID(), endpoint: "", receiver: try data(
            "BCVxsr7N_eNgVRqvHtD0zTZsEc6-VV-JvLexhqUzORcxaOzi6-AYWXvTBHm4bjyPjs7Vd8pZGH6SRpkNtoIAiw4"),
            auth: try data("BTBZMqHH6r4Tts7J_aSIgg"), signingKey: Data())
        let sender = try P256.KeyAgreement.PrivateKey(rawRepresentation: data("yfWPiYE-n46HLnH0KqZOF1fJJU3MYrct3AELtAQ-oRw"))
        let actual = try target.encrypt(Data("When I grow up, I want to be a watermelon".utf8),
                                        sender: sender, salt: data("DGv6ra1nlYgDCS1FRnbzlw"))
        let expected = try data("DGv6ra1nlYgDCS1FRnbzlwAAEABBBP4z9KsN6nGRTbVYI_c7VJSPQTBtkgcy27ml" +
            "mlMoZIIgDll6e3vCYLocInmYWAmS6TlzAC8wEqKK6PBru3jl7A_yl95bQpu6cVPT" +
            "pK4Mqgkf1CXztLVBSt2Ks3oZwbuwXPXLWyouBWLVWGNWQexSgSxsj_Qulcy4a-fN")
        XCTAssertEqual(actual, expected)
    }

    func testAlertSelectionAndCooldown() {
        var settings = AlertPreferences()
        XCTAssertNil(settings.message(for: .entry(.couch), dogName: "Francis"))
        settings.areaIDs.insert(WatchArea.couch.id)
        XCTAssertEqual(settings.message(for: .entry(.couch), dogName: "Francis")?.body, "Francis entered Couch.")
        XCTAssertNil(settings.message(for: .sound(.talk), dogName: ""))
        for kind in DogSound.Kind.detected { XCTAssertNotNil(settings.message(for: .sound(kind), dogName: "")) }
        settings.whimperingAndHowling = false
        XCTAssertNil(settings.message(for: .sound(.howl), dogName: ""))
        XCTAssertNil(settings.message(for: .sound(.whimper), dogName: ""))
        XCTAssertNotNil(settings.message(for: .sound(.bark), dogName: ""))
        settings.barking = false
        XCTAssertNil(settings.message(for: .sound(.bark), dogName: ""))
        let push = WebPush(), now = ContinuousClock.now, id = UUID()
        XCTAssertTrue(push.allow("bark", session: id, now: now))
        XCTAssertFalse(push.allow("bark", session: id, now: now + .seconds(59)))
        XCTAssertTrue(push.allow("howl", session: id, now: now + .seconds(59)))
        XCTAssertTrue(push.allow("bark", session: id, now: now + .seconds(60)))
        XCTAssertTrue(push.allow("bark", session: UUID(), now: now + .seconds(61)))
    }

    func testOptionalLimitAcrossDogAlerts() throws {
        let push = WebPush(), now = ContinuousClock.now, id = UUID()
        push.reset(restoring: PushSubscription(id: UUID(), endpoint: "https://web.push.apple.com/sample",
            receiver: Data(), auth: Data(), signingKey: P256.Signing.PrivateKey().rawRepresentation))
        func limit(_ mode: String) throws -> Int {
            let text = "POST /push/limit HTTP/1.1\r\nX-Push-Key: \(push.publicKey)\r\nX-Push-Limit: \(mode)\r\n\r\n"
            return push.configure(try XCTUnwrap(Request(Data(text.utf8)))).status
        }
        XCTAssertEqual(try limit("invalid"), 400)
        XCTAssertEqual(try limit("on"), 204)
        XCTAssertTrue(push.allow("couch", session: id, now: now))
        XCTAssertFalse(push.allow("bark", session: id, now: now + .seconds(299)))
        XCTAssertTrue(push.allow("howl", session: id, now: now + .seconds(300)))
        XCTAssertEqual(try limit("off"), 204)
        XCTAssertTrue(push.allow("bark", session: id, now: now + .seconds(301)))
    }

    func testMonitoringSendsForEpisodesAndConfirmedEntryOnly() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "detectBarks")
        defaults.set(true, forKey: "detectWhimpersAndHowls")
        let camera = SimulatedCamera(), source = SimulatedSounds()
        var requests: [URLRequest] = []
        let push = WebPush { request in
            requests.append(request)
            return requests.count == 3 ? 410 : 201
        }
        let remote = Remote(push: push)
        let monitor = Monitor(defaults: defaults, history: try History(path: ":memory:"), camera: camera,
                              remote: remote, requestMicrophone: { true }, makeDogSoundSource: { source })
        defer { monitor.stop() }
        push.reset(restoring: PushSubscription(id: UUID(), endpoint: "https://web.push.apple.com/sample",
            receiver: P256.KeyAgreement.PrivateKey().publicKey.x963Representation,
            auth: Data(repeating: 1, count: 16), signingKey: P256.Signing.PrivateKey().rawRepresentation))
        try await camera.preparePreview(monitor)
        monitor.alerts.areaIDs.insert(monitor.areas[0].id)
        let image = try XCTUnwrap(monitor.image)
        await monitor.arm()
        let start = Date()
        await camera.send(image, at: start, detection: camera.id)
        XCTAssertTrue(requests.isEmpty)
        await camera.send(image, at: start.addingTimeInterval(2), detection: camera.id)
        for _ in 0..<20 where requests.isEmpty { await Task.yield() }
        XCTAssertEqual(requests.count, 1)
        source.send?(.episode(.init(kind: .bark, time: Date()), 0.9))
        for _ in 0..<20 where requests.count < 2 { await Task.yield() }
        XCTAssertEqual(requests.count, 2)
        source.send?(.episode(.init(kind: .bark, time: Date()), 0.9))
        for _ in 0..<20 where monitor.sessions.first?.sounds.count != 2 { await Task.yield() }
        XCTAssertEqual(requests.count, 2)
        source.send?(.episode(.init(kind: .howl, time: Date()), 0.9))
        for _ in 0..<20 where push.subscription != nil { await Task.yield() }
        XCTAssertEqual(requests.count, 3)
        XCTAssertNil(push.subscription)
        XCTAssertTrue(requests.allSatisfy { $0.value(forHTTPHeaderField: "Content-Encoding") == "aes128gcm" })
    }

    func testDashboardOnlyShowsBatteryWhenUnplugged() throws {
        for power in [MacBattery.Power.charging, .external, .unknown] {
            let battery = try XCTUnwrap(MacBattery(current: 9, maximum: 100, power: power))
            XCTAssertNil(battery.dashboardStatus)
        }
        let battery = try XCTUnwrap(MacBattery(current: 9, maximum: 100, power: .battery))
        XCTAssertEqual(battery.dashboardStatus?["percent"] as? Int, 9)
        XCTAssertEqual(battery.dashboardStatus?["low"] as? Bool, true)
    }

    func testBatteryAlertOnlyOncePerDrop() async throws {
        XCTAssertNil(MacBattery(current: 0, maximum: 0, power: .battery))
        XCTAssertNil(MacBattery(current: 101, maximum: 100, power: .battery))
        let threshold = try XCTUnwrap(MacBattery(current: 20, maximum: 200, power: .battery))
        let low = try XCTUnwrap(MacBattery(current: 19, maximum: 200, power: .battery))
        XCTAssertFalse(threshold.low)
        XCTAssertEqual(low.percent, 9)
        XCTAssertTrue(low.low)

        var sent = 0
        let push = WebPush { _ in sent += 1; return 201 }
        push.reset(restoring: PushSubscription(id: UUID(), endpoint: "https://web.push.apple.com/sample",
            receiver: P256.KeyAgreement.PrivateKey().publicKey.x963Representation,
            auth: Data(repeating: 1, count: 16), signingKey: P256.Signing.PrivateKey().rawRepresentation))
        push.updateBattery(threshold, session: nil)
        for power in [MacBattery.Power.charging, .external, .unknown] {
            push.updateBattery(try XCTUnwrap(MacBattery(current: 9, maximum: 100, power: power)), session: nil)
        }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(sent, 0)
        push.updateBattery(low, session: nil)
        push.updateBattery(low, session: UUID())
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(sent, 1)
        push.updateBattery(threshold, session: nil)
        push.updateBattery(low, session: nil)
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(sent, 2)
    }

    func testMuteExpiryAndSessionScopeWithoutReplayingEvents() async throws {
        var sent = 0
        let push = WebPush { _ in sent += 1; return 201 }
        push.reset(restoring: PushSubscription(id: UUID(), endpoint: "https://web.push.apple.com/sample",
            receiver: P256.KeyAgreement.PrivateKey().publicKey.x963Representation,
            auth: Data(repeating: 1, count: 16), signingKey: P256.Signing.PrivateKey().rawRepresentation))
        let session = UUID(), start = Date()
        func mute(_ mode: String, current: UUID? = nil) throws -> Int {
            let text = "POST /push/mute HTTP/1.1\r\nX-Push-Key: \(push.publicKey)\r\n" +
                "X-Push-Mute: \(mode)\r\nX-Push-Session: \(session.uuidString)\r\n\r\n"
            return push.configure(try XCTUnwrap(Request(Data(text.utf8))), session: current, at: start).status
        }
        var preferences = AlertPreferences()
        preferences.areaIDs.insert(WatchArea.couch.id)
        func bark() { push.notify(.sound(.bark), session: session, preferences: preferences, dogName: "") }
        push.notify(.sound(.howl), session: session, preferences: preferences, dogName: "")
        XCTAssertEqual(try mute("15"), 204)
        XCTAssertTrue(push.muted(for: session, at: start.addingTimeInterval(899)))
        XCTAssertFalse(push.muted(for: session, at: start.addingTimeInterval(900)))
        XCTAssertEqual(try mute("60"), 204)
        push.reset(restoring: push.subscription)
        XCTAssertTrue(push.muted(for: nil, at: start.addingTimeInterval(3599)))
        XCTAssertFalse(push.muted(for: nil, at: start.addingTimeInterval(3600)))
        bark()
        push.notify(.entry(.couch), session: session, preferences: preferences, dogName: "")
        XCTAssertEqual(try mute("invalid"), 400)
        XCTAssertEqual(try mute("session", current: UUID()), 409)
        XCTAssertEqual(try mute("session", current: session), 204)
        XCTAssertTrue(push.muted(for: session))
        XCTAssertFalse(push.muted(for: UUID()))
        XCTAssertFalse(push.muted(for: nil))
        bark()
        let low = try XCTUnwrap(MacBattery(current: 0, maximum: 100, power: .battery))
        push.updateBattery(low, session: session)
        XCTAssertEqual(try mute("off"), 204)
        push.updateBattery(low, session: session)
        for _ in 0..<5 { await Task.yield() }
        XCTAssertEqual(sent, 0)
        bark()
        for _ in 0..<20 where sent == 0 { await Task.yield() }
        XCTAssertEqual(sent, 1)
    }

    func testPushIsPairedRateLimitedAndCancelledBeforeNetworkAccess() throws {
        let identity = try XCTUnwrap(Access(host: "mac.test.ts.net", login: "owner"))
        let remote = Remote(access: identity)
        let watch = SimulatedWatch()
        remote.monitor = watch
        defer { remote.stopAccess() }
        var headers = ["Host":identity.host, "Tailscale-User-Login":"owner", "Origin":"https://" + identity.host]
        func send(_ line: String) throws -> Response {
            let text = line + " HTTP/1.1\r\n" + headers.map { "\($0): \($1)\r\n" }.joined() + "\r\n"
            return remote.respond(try XCTUnwrap(Request(Data(text.utf8))))
        }
        XCTAssertEqual(try send("POST /push/test").status, 401)
        XCTAssertEqual(try send("POST /push/check").status, 401)
        remote.issueCode()
        headers["X-Pair-Code"] = try XCTUnwrap(remote.access?.code)
        let pair = try send("POST /pair")
        headers["Cookie"] = try XCTUnwrap(pair.fields["Set-Cookie"]).components(separatedBy: ";")[0]
        let status = try XCTUnwrap(JSONSerialization.jsonObject(with: send("GET /status").data) as? [String:Any])
        headers["X-Push-Key"] = try XCTUnwrap(status["pushKey"] as? String)
        headers["X-Push-Endpoint"] = "https://web.push.apple.com/sample"
        XCTAssertEqual(try send("POST /push/test").status, 401)
        XCTAssertEqual(try send("POST /push/mute").status, 401)
        headers["X-CSRF"] = try XCTUnwrap(remote.access?.csrf)
        XCTAssertEqual(try send("POST /push/test").status, 409)
        headers["X-Push-Receiver"] = P256.KeyAgreement.PrivateKey().publicKey.x963Representation.base64EncodedString()
        headers["X-Push-Auth"] = Data(repeating: 1, count: 16).base64EncodedString()
        XCTAssertEqual(try send("POST /push/check").status, 409)
        XCTAssertNil(remote.push.subscription)
        XCTAssertEqual(try send("POST /push/enable").status, 204)
        XCTAssertEqual(try send("POST /push/check").status, 204)
        XCTAssertEqual(try send("POST /push/test").status, 204)
        XCTAssertEqual(try send("POST /push/test").status, 429)
        headers["X-Push-Mute"] = "15"
        XCTAssertEqual(try send("POST /push/mute").status, 204)
        let muted = try XCTUnwrap(JSONSerialization.jsonObject(with: send("GET /status").data) as? [String:Any])
        XCTAssertEqual(muted["pushMuted"] as? Bool, true)
        XCTAssertNotNil(muted["pushMutedUntil"])
        XCTAssertNil(muted["pushResult"])
        XCTAssertEqual(try send("POST /push/test").status, 409)
        let original = try XCTUnwrap(muted["pushID"] as? String)
        headers["X-Push-Auth"] = Data(repeating: 2, count: 16).base64EncodedString()
        XCTAssertEqual(try send("POST /push/check").status, 409)
        XCTAssertEqual(try send("POST /push/enable").status, 409)
        XCTAssertEqual(remote.push.subscription?.id.uuidString, original)
        headers["X-Push-Replace"] = original
        XCTAssertEqual(try send("POST /push/enable").status, 204)
        XCTAssertNotEqual(remote.push.subscription?.id.uuidString, original)
        XCTAssertTrue(remote.push.muted(for: nil))
        XCTAssertEqual(try send("POST /push/check").status, 204)
        headers["X-Push-Endpoint"] = "https://web.push.apple.com/older"
        XCTAssertEqual(try send("POST /push/enable").status, 409)
        headers["X-Push-Endpoint"] = "https://example.com/sample"
        XCTAssertEqual(try send("POST /push/enable").status, 400)
        XCTAssertEqual(try send("POST /push/disable").status, 204)
        XCTAssertNil(remote.push.subscription)
        XCTAssertEqual(try send("POST /push/test").status, 409)
    }
}
