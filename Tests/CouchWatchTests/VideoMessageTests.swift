import AVFoundation
import WebKit
import XCTest
@testable import CouchWatchApp

@MainActor final class VideoMessageTests: XCTestCase {
    func testDisplayRequiresActiveLoginAndAwakeScreen() {
        let session = [kCGSessionOnConsoleKey: true, kCGSessionLoginDoneKey: true]
        XCTAssertEqual(VideoDisplay.evaluate(session: nil, active: 1, asleep: 0), .unknown)
        XCTAssertEqual(VideoDisplay.evaluate(session: [:], active: 1, asleep: 0), .unknown)
        XCTAssertEqual(VideoDisplay.evaluate(session: session, active: 1, asleep: 0), .ready)
        XCTAssertEqual(VideoDisplay.evaluate(session: session, active: -1, asleep: -1), .unknown)
        XCTAssertEqual(VideoDisplay.evaluate(session: session, active: 0, asleep: 1), .asleep)
        for key in session.keys {
            var other = session
            other[key] = false
            XCTAssertEqual(VideoDisplay.evaluate(session: other, active: 1, asleep: 0), .inactive)
        }
        var locked: [String:Any] = session
        locked["CGSSessionScreenIsLocked"] = true
        XCTAssertEqual(VideoDisplay.evaluate(session: locked, active: 1, asleep: 0), .locked)
        locked["CGSSessionScreenIsLocked"] = "?"
        XCTAssertEqual(VideoDisplay.evaluate(session: locked, active: 1, asleep: 0), .unknown)
    }

    func testWakeDoesNotClearLockAndLockRevokesPreviousTicket() throws {
        var state = VideoDisplay.State.ready
        let display = VideoDisplay(read: { state })
        let ticket = try XCTUnwrap(display.snapshot().ticket)
        XCTAssertTrue(display.accepts(ticket))
        display.set(.locked, blocked: true)
        display.set(.asleep, blocked: true)
        display.set(.asleep, blocked: false)
        XCTAssertNil(display.snapshot().ticket)
        display.set(.locked, blocked: false)
        XCTAssertFalse(display.accepts(ticket))
        let newTicket = try XCTUnwrap(display.snapshot().ticket)
        state = .unknown
        XCTAssertFalse(display.accepts(newTicket))
        XCTAssertFalse(display.accepts(nil))
        state = .ready
        XCTAssertFalse(display.accepts(newTicket))
    }

    func testMissingReciprocalNotificationsRequireStableFreshEvidence() throws {
        for veto in [VideoDisplay.State.locked, .asleep, .inactive, .screensaver] {
            var desktop = false
            var state = VideoDisplay.State.ready
            let display = VideoDisplay(canRecover: { desktop }, read: { state })
            let now = ContinuousClock.now
            let old = try XCTUnwrap(display.snapshot(at: now).ticket)
            display.set(veto, blocked: true)
            XCTAssertFalse(display.accepts(old))
            XCTAssertNil(display.snapshot(at: now + .seconds(5)).ticket)
            desktop = true
            XCTAssertNil(display.snapshot(at: now + .seconds(10)).ticket)
            state = .unknown
            XCTAssertNil(display.snapshot(at: now + .seconds(12)).ticket)
            state = .ready
            XCTAssertNil(display.snapshot(at: now + .seconds(15)).ticket)
            let new = try XCTUnwrap(display.snapshot(at: now + .seconds(18)).ticket)
            XCTAssertNotEqual(old, new)
            XCTAssertTrue(display.accepts(new))
            XCTAssertFalse(display.accepts(old))
        }
    }

    // Exercise WebKit's actual MediaRecorder output without camera or mic access.
    func testWebKitMessageLoadsAndDecodesInMemory() async throws {
        let config = WKWebViewConfiguration()
        config.mediaTypesRequiringUserActionForPlayback = []
        config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 720), configuration: config)
        let window = NSWindow(contentRect: web.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = web
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        web.loadHTMLString("<html></html>", baseURL: nil)
        for _ in 0..<100 where web.isLoading { try await Task.sleep(for: .milliseconds(20)) }
        let result = try await web.callAsyncJavaScript("""
            let step = 'init';
            const timeout = new Promise((_,reject) => setTimeout(() => reject(new Error(step)), 6000));
            return Promise.race([timeout, (async () => {
            const canvas = document.createElement('canvas');
            canvas.width = 480;
            canvas.height = 640;
            const ctx = canvas.getContext('2d');
            const audio = new AudioContext();
            step = 'audio';
            await audio.resume();
            const sink = audio.createMediaStreamDestination();
            const source = audio.createConstantSource();
            source.offset.value = 0;
            source.connect(sink);
            source.start();
            const stream = canvas.captureStream(24);
            stream.addTrack(sink.stream.getAudioTracks()[0]);
            const mimeType = ['video/mp4;codecs=avc1.42E01F,mp4a.40.2', 'video/mp4']
                .find(type => MediaRecorder.isTypeSupported(type));
            const recorder = new MediaRecorder(stream, {mimeType, videoBitsPerSecond:1500000, audioBitsPerSecond:96000});
            const parts = [];
            recorder.ondataavailable = e => parts.push(e.data);
            const done = new Promise((resolve, reject) => {
                recorder.onstop = resolve;
                recorder.onerror = reject;
            });
            step = 'recording';
            recorder.start();
            for (let i=0; i<10; i++) {
                ctx.fillStyle = i % 2 ? 'gray' : 'black';
                ctx.fillRect(0,0,480,640);
                await new Promise(resolve => setTimeout(resolve, 50));
            }
            recorder.stop();
            step = 'finish';
            await done;
            stream.getTracks().forEach(track => track.stop());
            await audio.close();
            return Array.from(new Uint8Array(await new Blob(parts).arrayBuffer()));
            })()]);
            """, arguments: [:], in: nil, contentWorld: .page)
        let bytes = Data(try XCTUnwrap(result as? [UInt8]))
        let message = VideoMessage(bytes)
        let (asset, seconds) = try await message.validatedAsset()
        XCTAssertGreaterThan(seconds, 0.1)
        let frame = try await AVAssetImageGenerator(asset: asset).image(at: .zero)
        XCTAssertEqual(frame.image.height, 640)
        let player = try await VideoPlayer(bytes)
        XCTAssertTrue(player.prepareToPlay())
        let overlay = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        overlay.alphaValue = 0
        player.makeWindow = { frame in overlay.setFrame(frame, display: false); return overlay }
        if let speakers = BuiltInSpeakers.find() {
            player.currentDevice = speakers.uid
            XCTAssertEqual(player.currentDevice, speakers.uid)
        }
        XCTAssertTrue(player.play())
        XCTAssertEqual(overlay.frame, NSScreen.screens.first?.frame)
        XCTAssertTrue(overlay.contentView?.layer is AVPlayerLayer)
        defer { player.stop() }
        for _ in 0..<50 where !player.playbackConfirmed { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(player.playbackConfirmed, "The overlay itself must have a decoded frame and advancing playback")
        let paused = DispatchSemaphore(value: 0)
        let pause = player.emergencyPause
        let safety = PlaybackSafety(speakers: TalkTests.Speakers(), allowed: { false }, pause: {
            pause()
            paused.signal()
        })
        XCTAssertEqual(paused.wait(timeout: .now() + .milliseconds(400)), .success)
        XCTAssertFalse(safety.renew())
        XCTAssertFalse(player.isPlaying, "AVPlayer must pause without main-actor cleanup")
        XCTAssertFalse(overlay.ignoresMouseEvents)
        let surface = try XCTUnwrap(overlay.contentView as? VideoSurface)
        let click = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: overlay.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        XCTAssertTrue(surface.acceptsFirstMouse(for: click))
        surface.mouseDown(with: click)
        XCTAssertFalse(player.isPlaying)
        XCTAssertFalse(overlay.isVisible)
    }
}
