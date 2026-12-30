import AVFoundation

// The wire format is always mono signed 16-bit little-endian PCM. The Mac
// constructs the WAV header itself, so length alone bounds playback duration.
enum VoiceMessage {
    static let rate = 24000
    static let bytesPerSecond = rate * 2

    static func valid(bytes: Int) -> Bool {
        bytes.isMultiple(of: 2) && (bytesPerSecond / 5 ... bytesPerSecond * 10).contains(bytes)
    }
}

/// Both microphone paths use this gate, even if detection changes mid-message.
/// Preserve sample timestamps and feed silence through the existing pipeline.
final class PlaybackGate {
    private let lock = NSLock()
    private var resume: ContinuousClock.Instant? = .now

    func begin() { lock.withLock { resume = nil } }
    func end(at now: ContinuousClock.Instant = .now) {
        // Allow for speaker latency, room reflections and the last input buffer.
        lock.withLock { resume = now + .milliseconds(500) }
    }
    func muted(at now: ContinuousClock.Instant = .now) -> Bool {
        guard lock.try() else { return true }
        defer { lock.unlock() }
        guard let resume else { return true }
        return now < resume
    }

    func filtered(_ input: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard muted() else { return input }
        guard let quiet = AVAudioPCMBuffer(pcmFormat: input.format, frameCapacity: input.frameLength) else { return nil }
        quiet.frameLength = input.frameLength
        for channel in UnsafeMutableAudioBufferListPointer(quiet.mutableAudioBufferList) {
            if let data = channel.mData { memset(data, 0, Int(channel.mDataByteSize)) }
        }
        return quiet
    }

    func filtered(_ input: CMSampleBuffer) -> CMSampleBuffer? {
        guard muted() else { return input }
        guard let format = input.formatDescription, let size = input.dataBuffer?.dataLength,
              size > 0 else { return nil }
        var block: CMBlockBuffer?
        var quiet: CMSampleBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: size,
                blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: size,
                flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr, let block,
              CMBlockBufferFillDataBytes(with: 0, blockBuffer: block, offsetIntoDestination: 0,
                                         dataLength: size) == noErr,
              CMAudioSampleBufferCreateWithPacketDescriptions(allocator: nil, dataBuffer: block,
                dataReady: true, makeDataReadyCallback: nil, refcon: nil, formatDescription: format,
                sampleCount: input.numSamples, presentationTimeStamp: input.presentationTimeStamp,
                packetDescriptions: nil, sampleBufferOut: &quiet) == noErr else { return nil }
        return quiet
    }
}

protocol VoicePlayer: AnyObject {
    var isPlaying: Bool { get }
    func play() -> Bool
    func stop()
}
extension AVAudioPlayer: VoicePlayer {}

@MainActor final class TalkPlayback {
    let gate = PlaybackGate()
    private let makePlayer: (Data) throws -> VoicePlayer
    private var current: VoicePlayer?
    private var completion: Task<Void, Never>?

    init(makePlayer: @escaping (Data) throws -> VoicePlayer = { try AVAudioPlayer(data: $0) }) {
        self.makePlayer = makePlayer
    }

    func play(_ pcm: Data) -> Response {
        guard VoiceMessage.valid(bytes: pcm.count) else { return Response(400) }
        guard current == nil else { return Response(409) }
        let wave = SoundClipBuffer.monoWave(pcm, rate: VoiceMessage.rate)
        guard let player = try? makePlayer(wave) else { return Response(503) }
        gate.begin()
        guard player.play() else { gate.end(); return Response(503) }
        current = player
        let duration = Double(pcm.count) / Double(VoiceMessage.bytesPerSecond)
        completion = Task { [weak self] in
            let deadline = ContinuousClock.now + .seconds(duration + 1)
            repeat {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            } while player.isPlaying && ContinuousClock.now < deadline
            self?.stop()
        }
        return Response(204)
    }

    func stop() {
        guard let player = current else { return }
        completion?.cancel()
        completion = nil
        player.stop()
        current = nil
        gate.end()
    }
}
