import AVFoundation
import XCTest
@testable import CouchWatchApp

final class StreamTests: XCTestCase {
    func testVideoOnly() throws { try encode(sound: false) }
    func testAudio() throws { try encode(sound: true) }

    func testRollingPlaylistAndRevocation() throws {
        for audio in [false, true] {
            let buffer = Segments(audio: audio)
            buffer.initialize(Data([1, 2]))
            for i in 0..<12 {
                if i < 3 { XCTAssertNil(buffer.read("index.m3u8")) }
                buffer.append(1.0, Data([UInt8(i)]))
            }
            XCTAssertTrue(buffer.ready)
            let playlist = String(decoding: try XCTUnwrap(buffer.read("index.m3u8")), as: UTF8.self)
            XCTAssertTrue(playlist.contains("#EXT-X-MEDIA-SEQUENCE:6"))
            XCTAssertTrue(playlist.contains("#EXTINF:1.000000,\n11.m4s"))
            XCTAssertEqual(playlist.components(separatedBy: "#EXTINF").count, 7)
            XCTAssertNil(buffer.read("1.m4s"))
            XCTAssertEqual(buffer.read("2.m4s"), Data([2]))
            buffer.close()
            buffer.initialize(Data([3]))
            buffer.append(1.0, Data([4]))
            XCTAssertNil(buffer.read("init.mp4"))
            XCTAssertNil(buffer.read("11.m4s"))
            XCTAssertFalse(buffer.ready)
        }
    }

    private func encode(sound: Bool) throws {
        if sound {
            let property = kAudioFormatProperty_EncodeFormatIDs
            var size: UInt32 = 0
            let status = AudioFormatGetPropertyInfo(property, 0, nil, &size)
            XCTAssertEqual(status, noErr)
            var encoders = [AudioFormatID](repeating: 0, count: Int(size) / MemoryLayout<AudioFormatID>.size)
            let result = AudioFormatGetProperty(property, 0, nil, &size, &encoders)
            try XCTSkipIf(result != noErr || !encoders.contains(kAudioFormatMPEG4AAC),
                          "System AAC encoder unavailable (OSStatus \(result))")
        }
        let live = LiveCapture(source: sound ? .detector : .none)
        let tap = LiveAudioTap()
        tap.connect(live)
        live.start()
        defer { live.stop() }
        var pixel: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 1280, 720, kCVPixelFormatType_32BGRA, nil, &pixel), 0)
        let image = try XCTUnwrap(pixel)
        CVPixelBufferLockBaseAddress(image, [])
        memset(CVPixelBufferGetBaseAddress(image), 0, CVPixelBufferGetDataSize(image))
        CVPixelBufferUnlockBaseAddress(image, [])
        var format: CMVideoFormatDescription?
        XCTAssertEqual(CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: image,
                                                                  formatDescriptionOut: &format), 0)
        let pcm = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: 1470))
        buffer.frameLength = 1470
        for channel in 0..<2 {
            let samples = try XCTUnwrap(buffer.floatChannelData?[channel])
            for i in 0..<1470 { samples[i] = Float(i % 40) / 80 - 0.25 }
        }
        for i in 0..<180 {
            // Nonzero timestamps match an already running camera.
            let pts = CMTime(value: Int64(i + 360000), timescale: 30)
            var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30),
                                            presentationTimeStamp: pts, decodeTimeStamp: .invalid)
            var video: CMSampleBuffer?
            XCTAssertEqual(CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: image,
                formatDescription: format!, sampleTiming: &timing, sampleBufferOut: &video), 0)
            live.offer(try XCTUnwrap(video), clock: CMClockGetHostTimeClock())
            tap.offer(buffer, at: AVAudioTime(hostTime: CMClockConvertHostTimeToSystemUnits(pts)))
            Thread.sleep(forTimeInterval: 0.010)
            if live.ready || live.fallback { break }
        }
        XCTAssertTrue(live.ready)
        XCTAssertEqual(live.hasSound, sound)
        func media(_ path: String) -> Response { live.media(path, range: nil) }
        let master = String(decoding: media("master.m3u8").data, as: UTF8.self)
        XCTAssertTrue(master.contains("video/index.m3u8"))
        XCTAssertEqual(master.contains("audio/index.m3u8"), sound)
        XCTAssertEqual(master.contains("AUDIO=\"room\""), sound)
        for track in sound ? ["video", "audio"] : ["video"] {
            let playlist = String(decoding: media(track + "/index.m3u8").data, as: UTF8.self)
            XCTAssertTrue(playlist.contains("#EXT-X-MAP:URI=\"init.mp4\""))
            XCTAssertTrue(playlist.contains("2.m4s"))
            let header = media(track + "/init.mp4").data
            let codec = track == "audio" ? "mp4a" : "avc1"
            XCTAssertNotNil(header.range(of: Data(codec.utf8)))
            for n in 0..<3 {
                let bytes = media(track + "/\(n).m4s").data
                XCTAssertNotNil(bytes.range(of: Data("moof".utf8)))
                XCTAssertNotNil(bytes.range(of: Data("mdat".utf8)))
            }
        }
        live.disableAudio()
        XCTAssertEqual(media("audio/init.mp4").status, 404)
        XCTAssertEqual(media("audio/0.m4s").status, 404)
        XCTAssertEqual(media("video/init.mp4").status, 200)
        live.stop()
        XCTAssertEqual(media("master.m3u8").status, 410)
        XCTAssertEqual(media("video/0.m4s").status, 410)
    }
}
