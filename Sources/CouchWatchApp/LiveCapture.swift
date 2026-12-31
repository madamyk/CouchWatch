import AVFoundation

/// The deadline is shared with the capture queue so even a busy UI cannot
/// keep the microphone open. Reading media never renews it.
final class Lease {
    let id = UUID().uuidString
    private let lock = NSLock()
    private var deadline: ContinuousClock.Instant

    init(now: ContinuousClock.Instant = .now) { deadline = now + .seconds(15) }

    func valid(at now: ContinuousClock.Instant = .now) -> Bool {
        lock.withLock { now < deadline }
    }

    func renew(_ id: String, at now: ContinuousClock.Instant = .now) -> Bool {
        lock.withLock {
            guard self.id == id, now < deadline else { return false }
            deadline = now + .seconds(15)
            return true
        }
    }

    func revoke() { lock.withLock { deadline = min(deadline, .now) } }
}

/// The detector owns the microphone. Only forward new samples to the current
/// live check, without holding the audio tap waiting for the UI or encoder.
final class LiveAudioTap {
    private let lock = NSLock()
    private weak var target: LiveCapture?

    func connect(_ view: LiveCapture?) {
        lock.withLock { target = view?.source == .detector ? view : nil }
    }

    func offer(_ buffer: AVAudioPCMBuffer, at time: AVAudioTime) {
        guard lock.try() else { return }
        let view = target
        lock.unlock()
        guard let view, time.isHostTimeValid else { return }
        view.offerAudio(buffer, at: CMClockMakeHostTimeFromSystemUnits(time.hostTime))
    }
}

final class LiveCapture: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    enum AudioSource { case none, detector, microphone }
    let source: AudioSource
    let lease = Lease()
    private let queue = DispatchQueue(label: "CouchWatch.live", qos: .userInitiated)
    private let pending = DispatchSemaphore(value: 1)
    private let pendingAudio = DispatchSemaphore(value: 4)
    private let video = StreamWriter(audio: false)
    private let audio: StreamWriter?
    private var microphone: AVCaptureSession?
    private var watchdog: DispatchSourceTimer?
    private var lastSound = ContinuousClock.now
    private var started = false
    private let state = NSLock()
    private var micActive = false
    private var disabled = false
    private var videoFailed = false

    private let playback: PlaybackGate

    init(source: AudioSource = .none, playback: PlaybackGate = PlaybackGate()) {
        self.playback = playback
        self.source = source
        audio = source == .none ? nil : StreamWriter(audio: true)
        micActive = source == .detector && audio != nil
        super.init()
    }

    var audioDisabled: Bool { state.withLock { disabled } }
    var hasSound: Bool { state.withLock { micActive && !disabled } }
    var microphoneAuthorized: Bool {
        source != .microphone || !hasSound || AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }
    var fallback: Bool { state.withLock { videoFailed } }

    func start() {
        queue.async {
            guard self.lease.valid() else { return }
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(500))
            timer.setEventHandler { [weak self] in self?.check() }
            self.watchdog = timer
            timer.resume()
            if self.source == .microphone, self.video != nil, self.audio != nil { self.openMicrophone() }
        }
    }

    private func openMicrophone() {
        guard !audioDisabled, AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
              let device = AVCaptureDevice.default(for: .audio),
              let input = try? AVCaptureDeviceInput(device: device) else { return }
        let session = AVCaptureSession()
        let output = AVCaptureAudioDataOutput()
        guard session.canAddInput(input) else { return }
        session.addInput(input)
        guard session.canAddOutput(output), lease.valid() else { return }
        session.addOutput(output)
        output.setSampleBufferDelegate(self, queue: queue)
        session.startRunning()
        guard session.isRunning, lease.valid() else { session.stopRunning(); return }
        microphone = session
        lastSound = .now
        state.withLock { micActive = true }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard lease.valid(), hasSound, let mic = microphone, started, let clock = mic.synchronizationClock else { return }
        lastSound = .now
        if let room = playback.filtered(sample) { audio?.append(Self.hostSample(room, clock: clock)) }
    }

    // Copy PCM before the tap returns. Both tracks use the camera's host
    // timeline, including when detection started long before the live check.
    fileprivate func offerAudio(_ buffer: AVAudioPCMBuffer, at pts: CMTime) {
        guard hasSound, lease.valid(), buffer.frameLength > 0,
              pendingAudio.wait(timeout: .now()) == .success else { return }
        var copy: CMSampleBuffer?
        guard CMAudioSampleBufferCreateWithPacketDescriptions(allocator: nil, dataBuffer: nil,
                dataReady: false, makeDataReadyCallback: nil, refcon: nil,
                formatDescription: buffer.format.formatDescription, sampleCount: Int(buffer.frameLength),
                presentationTimeStamp: pts, packetDescriptions: nil, sampleBufferOut: &copy) == noErr,
              let sample = copy,
              CMSampleBufferSetDataBufferFromAudioBufferList(sample, blockBufferAllocator: nil,
                blockBufferMemoryAllocator: nil, flags: 0, bufferList: buffer.audioBufferList) == noErr,
              CMSampleBufferSetDataReady(sample) == noErr else {
            pendingAudio.signal()
            return
        }
        queue.async {
            defer { self.pendingAudio.signal() }
            guard self.lease.valid(), self.hasSound, self.started else { return }
            self.lastSound = .now
            self.audio?.append(sample)
        }
    }

    // Video and microphone sessions may use different synchronization clocks.
    static func hostSample(_ sample: CMSampleBuffer, clock: CMClock) -> CMSampleBuffer {
        let host = CMClockGetHostTimeClock()
        if clock === host { return sample }
        var timing = CMSampleTimingInfo()
        guard CMSampleBufferGetSampleTimingInfo(sample, at: 0, timingInfoOut: &timing) == noErr else { return sample }
        timing.presentationTimeStamp = CMSyncConvertTime(sample.presentationTimeStamp, from: clock, to: host)
        timing.decodeTimeStamp = .invalid
        var copy: CMSampleBuffer?
        CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: sample, sampleTimingEntryCount: 1,
                                             sampleTimingArray: &timing, sampleBufferOut: &copy)
        return copy ?? sample
    }

    func offer(_ sample: CMSampleBuffer, clock: CMClock) {
        guard lease.valid(), !fallback, pending.wait(timeout: .now()) == .success else { return }
        let frame = Self.hostSample(sample, clock: clock)
        queue.async {
            defer { self.pending.signal() }
            guard self.lease.valid(), let video = self.video else { return }
            if !self.started {
                video.begin(at: frame.presentationTimeStamp)
                if self.hasSound { self.audio?.begin(at: frame.presentationTimeStamp) }
                self.started = true
            }
            video.append(frame)
        }
    }

    private func check() {
        guard lease.valid() else { shutdown(); return }
        if !fallback && (video?.failed ?? true) {
            state.withLock { videoFailed = true }
            video?.cancel()
            stopMic()
        } else if hasSound && (lastSound.duration(to: .now) > .seconds(2) || audio?.failed == true) {
            stopMic()
        }
    }

    func disableAudio() {
        guard source != .none, !audioDisabled else { return }
        state.withLock { disabled = true }
        queue.async { self.stopMic() }
    }

    private func stopMic() {
        microphone?.stopRunning()
        microphone = nil
        state.withLock { micActive = false }
        audio?.cancel()
    }

    private func shutdown() {
        watchdog?.cancel()
        watchdog = nil
        stopMic()
        video?.cancel()
    }

    func stop() {
        lease.revoke()
        queue.async { self.shutdown() }
    }

    var ready: Bool {
        video?.segments.ready == true && (!hasSound || audio?.segments.ready == true)
    }

    func media(_ path: String, range: String?) -> Response {
        guard lease.valid(), ready else { return Response(410) }
        let mime = "application/vnd.apple.mpegurl"
        if path == "master.m3u8" {
            var master = "#EXTM3U\n#EXT-X-VERSION:7\n"
            if hasSound {
                master += "#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"room\",NAME=\"Room\",DEFAULT=YES,AUTOSELECT=YES,URI=\"audio/index.m3u8\"\n"
            }
            master += "#EXT-X-STREAM-INF:BANDWIDTH=2800000,RESOLUTION=1280x720"
            if hasSound { master += ",AUDIO=\"room\"" }
            master += "\nvideo/index.m3u8\n"
            return Response(200, Data(master.utf8), mime)
        }
        let pieces = path.components(separatedBy: "/")
        guard pieces.count == 2 else { return Response(404) }
        let track = pieces[0] == "video" ? video : pieces[0] == "audio" && hasSound ? audio : nil
        guard let bytes = track?.segments.read(pieces[1]) else { return Response(404) }
        if pieces[1] == "index.m3u8" { return Response(200, bytes, mime) }
        return Response(200, bytes, "\(pieces[0])/mp4").ranged(range)
    }
}
