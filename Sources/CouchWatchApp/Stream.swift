import AVFoundation
import UniformTypeIdentifiers

/// The writer calls its delegate on an internal queue. No files are created.
/// Retain a few extra fragments for clients finishing an earlier playlist.
final class Segments: NSObject, AVAssetWriterDelegate {
    private let lock = NSLock()
    private var header: Data?
    private var parts: [(number: Int, duration: Double, bytes: Data)] = []
    private var closed = false
    private var lastPart: ContinuousClock.Instant?
    let audio: Bool

    init(audio: Bool) { self.audio = audio }

    func assetWriter(_ writer: AVAssetWriter, didOutputSegmentData data: Data,
                     segmentType: AVAssetSegmentType, segmentReport: AVAssetSegmentReport?) {
        if segmentType == .initialization {
            initialize(data)
        } else if segmentType == .separable, let track = segmentReport?.trackReports.first {
            append(track.duration.seconds, data)
        }
    }

    func initialize(_ data: Data) {
        lock.withLock { if !closed { header = data } }
    }

    func append(_ duration: Double, _ data: Data) {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        guard duration.isFinite, duration > 0, duration < 2.5, data.count <= 4_000_000 else {
            closed = true
            return
        }
        parts.append(((parts.last?.number ?? -1) + 1, duration, data))
        lastPart = .now
        if parts.count > 10 { parts.removeFirst() }
    }

    var ready: Bool {
        lock.withLock { !closed && header != nil && parts.count >= 3 }
    }

    func stalled(since start: ContinuousClock.Instant) -> Bool {
        lock.withLock { closed || (lastPart ?? start).duration(to: .now) > .seconds(5) }
    }

    func close() {
        lock.withLock {
            closed = true
            header = nil
            parts.removeAll()
        }
    }

    func read(_ name: String) -> Data? {
        lock.withLock {
            guard !closed, let header, parts.count >= 3 else { return nil }
            switch name {
            case "init.mp4": return header
            case "index.m3u8":
                let window = parts.suffix(6)
                var text = """
                #EXTM3U
                #EXT-X-VERSION:7
                #EXT-X-TARGETDURATION:2
                #EXT-X-MEDIA-SEQUENCE:\(window.first!.number)
                #EXT-X-INDEPENDENT-SEGMENTS
                #EXT-X-MAP:URI="init.mp4"

                """
                for part in window {
                    let seconds = String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), part.duration)
                    text += "#EXTINF:\(seconds),\n\(part.number).m4s\n"
                }
                return Data(text.utf8)
            default: return parts.first { "\($0.number).m4s" == name }?.bytes
            }
        }
    }
}

/// AVAssetWriter in automatic segmentation mode accepts one track per writer.
/// Start both renditions on the same host clock, at the first video frame.
final class StreamWriter {
    let segments: Segments
    private let writer = AVAssetWriter(contentType: .mpeg4Movie)
    private let input: AVAssetWriterInput
    private var start: CMTime?
    private var next = CMTime.zero
    private let created = ContinuousClock.now

    init?(audio: Bool) {
        segments = Segments(audio: audio)
        if audio {
            input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48000,
                AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 64000
            ])
        } else {
            input = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: 1280, AVVideoHeightKey: 720,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: 1_600_000,
                    AVVideoExpectedSourceFrameRateKey: 15,
                    AVVideoMaxKeyFrameIntervalDurationKey: 1,
                    AVVideoAllowFrameReorderingKey: false
                ]
            ])
        }
        input.expectsMediaDataInRealTime = true
        guard writer.canAdd(input) else { return nil }
        writer.add(input)
        writer.delegate = segments
        writer.outputFileTypeProfile = .mpeg4AppleHLS
        writer.preferredOutputSegmentInterval = CMTime(value: 1, timescale: 1)
    }

    var error: NSError? { writer.error as NSError? }
    var failed: Bool { writer.status == .failed || segments.stalled(since: created) }

    func begin(at pts: CMTime) {
        guard start == nil, pts.isNumeric, writer.status == .unknown else { return }
        writer.initialSegmentStartTime = pts
        guard writer.startWriting() else { return }
        writer.startSession(atSourceTime: pts)
        start = pts
    }

    func append(_ sample: CMSampleBuffer) {
        let pts = sample.presentationTimeStamp
        guard let start, pts.isNumeric, pts >= start, pts >= next,
              writer.status == .writing, input.isReadyForMoreMediaData else { return }
        if input.append(sample), !segments.audio {
            next = pts + CMTime(value: 62, timescale: 1000)
        }
    }

    func cancel() {
        segments.close()
        if writer.status == .writing { writer.cancelWriting() }
    }
}
