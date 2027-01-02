import AVFoundation
import Combine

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

@MainActor protocol TalkPlayer: AnyObject {
    var isPlaying: Bool { get }
    var playbackConfirmed: Bool { get }
    var emergencyPause: () -> Void { get }
    var duration: TimeInterval { get }
    var currentDevice: String? { get set }
    func prepareToPlay() -> Bool
    func play() -> Bool
    func stop()
}
extension AVAudioPlayer: TalkPlayer {
    var playbackConfirmed: Bool { isPlaying }
    var emergencyPause: () -> Void { { [self] in pause() } }
}

@MainActor final class TalkPlayback: ObservableObject {
    let gate = PlaybackGate()
    private let defaults: UserDefaults
    private let findSpeakers: () -> TalkSpeakers?
    private let makePlayer: (Data) throws -> TalkPlayer
    private var completion: Task<Void, Never>?
    private var current: TalkPlayer?
    private var safety: PlaybackSafety?
    private var restore: (() -> Bool)?
    @Published private(set) var volume: Int
    @Published private(set) var playing = false
    @Published private(set) var issue: String?

    init(defaults: UserDefaults = .standard, findSpeakers: @escaping () -> TalkSpeakers? = { BuiltInSpeakers.find() },
         makePlayer: @escaping (Data) throws -> TalkPlayer = { try AVAudioPlayer(data: $0) }) {
        self.defaults = defaults
        self.findSpeakers = findSpeakers
        self.makePlayer = makePlayer
        let saved = defaults.integer(forKey: "talkVolume")
        volume = (1...100).contains(saved) ? saved : 60
    }

    func setVolume(_ percent: Int) {
        guard (1...100).contains(percent), volume != percent else { return }
        volume = percent
        defaults.set(percent, forKey: "talkVolume")
    }

    func play(_ pcm: Data) -> Response {
        guard VoiceMessage.valid(bytes: pcm.count) else { return Response(400) }
        return start(try? makePlayer(SoundClipBuffer.monoWave(pcm, rate: VoiceMessage.rate)))
    }

    @discardableResult func preview() -> Response {
        let sound = URL(fileURLWithPath: "/System/Library/Sounds/Glass.aiff")
        return start(try? makePlayer(Data(contentsOf: sound)))
    }

    func startVideo(_ player: TalkPlayer, allowed: @escaping () -> Bool) async -> Response {
        let response = start(player, allowed: allowed)
        guard response.status == 204 else { return response }
        // A nonzero requested rate can still leave a blank window. Do not
        // acknowledge playback or create an Activity marker until a frame is ready.
        let deadline = ContinuousClock.now + .milliseconds(1500)
        while current === player {
            guard allowed() else { stop(); return Response(423) }
            guard !Task.isCancelled, ContinuousClock.now < deadline, safety?.renew() == true else { break }
            if player.playbackConfirmed { return response }
            do { try await Task.sleep(for: .milliseconds(15)) } catch { break }
        }
        if current === player { stop() }
        return Response(422)
    }

    private func start(_ player: @autoclosure () -> TalkPlayer?, allowed: @escaping () -> Bool = { true }) -> Response {
        guard current == nil else { return Response(409) }
        if restore != nil { stop() }
        guard restore == nil else { return Response(503) }
        guard let player = player(), let speakers = findSpeakers(),
              let original = speakers.volume, (0...1).contains(original), let muted = speakers.muted else {
            return failed()
        }
        // Pin this player only. Never change the default output or fall back to headphones.
        player.currentDevice = speakers.uid
        guard player.prepareToPlay(), player.currentDevice == speakers.uid, speakers.isInternal else { return failed() }
        guard allowed() else { return Response(423) }
        gate.begin()
        current = player
        restore = {
            guard speakers.isInternal else { return false }
            let restoredVolume = speakers.setVolume(original)
            let restoredMute = speakers.setMuted(muted)
            return restoredVolume && restoredMute
        }
        guard speakers.setVolume(Float(volume) / 100), speakers.setMuted(false) else { return failed() }
        let guardTimer = PlaybackSafety(speakers: speakers, allowed: allowed, pause: player.emergencyPause)
        safety = guardTimer
        guard allowed() else { stop(); return Response(423) }
        guard guardTimer.renew(), speakers.isInternal, player.play(), guardTimer.renew() else { return failed() }
        playing = true
        issue = nil
        let deadline = ContinuousClock.now + .seconds(player.duration + 1)
        completion = Task {
            repeat {
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
            } while guardTimer.renew() && player.isPlaying && player.currentDevice == speakers.uid &&
                ContinuousClock.now < deadline
            stop()
        }
        var response = Response(204)
        response.fields["X-Talk-Volume"] = String(volume)
        response.fields["X-Playback-Ms"] = String(Int(ceil(player.duration * 1000)))
        return response
    }

    private func failed() -> Response {
        issue = "Couldn’t play through the built-in speakers."
        stop()
        return Response(503)
    }

    func stop() {
        completion?.cancel()
        completion = nil
        safety = nil
        if let player = current {
            player.stop()
            current = nil
            gate.end()
            playing = false
        }
        guard let restore else { return }
        if restore() {
            self.restore = nil
            return
        }
        // Keep the original snapshot until both writes succeed. A device can
        // reject a write briefly while Core Audio is reconfiguring its route.
        completion = Task {
            for delay in [100, 300, 600] {
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                if restore() {
                    self.restore = nil
                    return
                }
            }
            issue = "Couldn’t restore the built-in speaker settings. Check Sound on your Mac."
            diagnostic(.connection, "Could not restore speaker volume or mute")
        }
    }
}
