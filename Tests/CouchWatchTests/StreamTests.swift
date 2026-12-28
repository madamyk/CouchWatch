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
            var encoders = [UInt32](repeating: 0, count: 1024)
            var size = UInt32(encoders.count * 4)
            let result = AudioFormatGetProperty(kAudioFormatProperty_EncodeFormatIDs, 0, nil, &size, &encoders)
            try XCTSkipIf(result != noErr || !encoders.contains(kAudioFormatMPEG4AAC),
                          "System AAC encoder unavailable (OSStatus \(result))")
        }
        let writer = try XCTUnwrap(StreamWriter(audio: sound))
        defer { writer.cancel() }
        var pixel: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 1280, 720, kCVPixelFormatType_32BGRA, nil, &pixel), 0)
        let image = try XCTUnwrap(pixel)
        CVPixelBufferLockBaseAddress(image, [])
        memset(CVPixelBufferGetBaseAddress(image), 0, CVPixelBufferGetDataSize(image))
        CVPixelBufferUnlockBaseAddress(image, [])
        var format: CMVideoFormatDescription?
        XCTAssertEqual(CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: image,
                                                                  formatDescriptionOut: &format), 0)
        let pcm = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1)!
        let silence = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: 1600)!
        silence.frameLength = 1600
        memset(silence.floatChannelData![0], 0, 1600 * 4)
        for i in 0..<180 {
            // Nonzero timestamps match an already running camera.
            let pts = CMTime(value: Int64(i + 360000), timescale: 30)
            var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30),
                                            presentationTimeStamp: pts, decodeTimeStamp: .invalid)
            var video: CMSampleBuffer?
            XCTAssertEqual(CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: image,
                formatDescription: format!, sampleTiming: &timing, sampleBufferOut: &video), 0)
            writer.begin(at: pts)
            if !sound { writer.append(video!) }
            if sound {
                var audio: CMSampleBuffer?
                XCTAssertEqual(CMAudioSampleBufferCreateWithPacketDescriptions(allocator: nil, dataBuffer: nil,
                    dataReady: false, makeDataReadyCallback: nil, refcon: nil, formatDescription: pcm.formatDescription,
                    sampleCount: 1600, presentationTimeStamp: pts, packetDescriptions: nil, sampleBufferOut: &audio), 0)
                XCTAssertEqual(CMSampleBufferSetDataBufferFromAudioBufferList(audio!, blockBufferAllocator: nil,
                    blockBufferMemoryAllocator: nil, flags: 0, bufferList: silence.audioBufferList), 0)
                CMSampleBufferSetDataReady(audio!)
                writer.append(audio!)
            }
            Thread.sleep(forTimeInterval: 0.010)
            if writer.failed || writer.segments.ready { break }
        }
        let parts = writer.segments
        if writer.error?.code == AVError.encoderNotFound.rawValue {
            throw XCTSkip("No system \(sound ? "AAC" : "H.264") encoder available to this process")
        }
        XCTAssertFalse(writer.failed, String(describing: writer.error))
        let playlist = String(decoding: try XCTUnwrap(parts.read("index.m3u8")), as: UTF8.self)
        XCTAssertTrue(playlist.contains("#EXT-X-MAP:URI=\"init.mp4\""))
        XCTAssertTrue(playlist.contains("2.m4s"))
        let header = try XCTUnwrap(parts.read("init.mp4"))
        XCTAssertEqual(header.range(of: Data("avc1".utf8)) != nil, !sound)
        XCTAssertEqual(header.range(of: Data("mp4a".utf8)) != nil, sound)
        for n in 0..<3 {
            let bytes = try XCTUnwrap(parts.read("\(n).m4s"))
            XCTAssertNotNil(bytes.range(of: Data("moof".utf8)))
            XCTAssertNotNil(bytes.range(of: Data("mdat".utf8)))
        }
        writer.cancel()
        XCTAssertNil(parts.read("init.mp4"))
        XCTAssertNil(parts.read("0.m4s"))
    }
}
