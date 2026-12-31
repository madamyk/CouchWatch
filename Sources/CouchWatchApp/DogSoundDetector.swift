import AVFoundation
import SoundAnalysis
import CouchWatch

/// Each burst contributes one marker. Adjacent classifier windows overlap.
struct DogSoundGate {
    private var last: [DogSound.Kind:Date] = [:]
    private var enabled = Set(DogSound.Kind.detected)
    private(set) var continuingBark: Date?
    private var barkStart: Date?
    static let minimumScore = 0.65
    static let labels: [String:DogSound.Kind] = [
        "dog_bark": .bark, "dog_bow_wow": .bark,
        "dog_whimper": .whimper, "dog_howl": .howl
    ]

    mutating func setEnabled(barks: Bool, whimpersAndHowls: Bool) {
        enabled = Set(DogSound.Kind.detected.filter { $0 == .bark ? barks : whimpersAndHowls })
        last = last.filter { enabled.contains($0.key) }
        if !barks { barkStart = nil; continuingBark = nil }
    }

    mutating func event(label: String, score: Double, at time: Date) -> DogSound? {
        continuingBark = nil
        guard let kind = Self.labels[label], enabled.contains(kind), score >= Self.minimumScore else { return nil }
        let previous = last[kind]
        last[kind] = time
        if let previous, time.timeIntervalSince(previous) < 5 {
            if kind == .bark { continuingBark = barkStart }
            return nil
        }
        if kind == .bark { barkStart = time }
        return DogSound(kind: kind, time: time)
    }
}

enum DogSoundSignal {
    case listening, episode(DogSound, Double, midpoint: TimeInterval = 0), continuedBark(start: Date, at: Date), failed
}

protocol DogSoundSource: AnyObject {
    var authorized: Bool { get }
    var liveAudio: LiveAudioTap { get }
    func setEnabled(barks: Bool, whimpersAndHowls: Bool)
    func start(clips: SoundClipBuffer, _ receive: @escaping (DogSoundSignal) -> Void)
    func stop()
}

/// Private to the watch. The optional clip buffer uses the same audio tap as classification.
final class DogSoundDetector: NSObject, DogSoundSource, SNResultsObserving {
    var authorized: Bool { AVCaptureDevice.authorizationStatus(for: .audio) == .authorized }
    let liveAudio = LiveAudioTap()
    private let queue = DispatchQueue(label: "CouchWatch.sounds")
    private var engine: AVAudioEngine?
    private var observer: NSObjectProtocol?
    private var gate = DogSoundGate()
    private var receive: ((DogSoundSignal) -> Void)?
    private var origin = Date()
    private let playback: PlaybackGate

    init(playback: PlaybackGate = PlaybackGate()) {
        self.playback = playback
        super.init()
    }

    func setEnabled(barks: Bool, whimpersAndHowls: Bool) {
        queue.async {
            self.gate.setEnabled(barks: barks, whimpersAndHowls: whimpersAndHowls)
        }
    }

    static func classifier() throws -> SNClassifySoundRequest {
        let request = try SNClassifySoundRequest(classifierIdentifier: .version1)
        request.windowDuration = CMTime(seconds: 1, preferredTimescale: 48000)
        request.overlapFactor = 0.5
        guard Set(request.knownClassifications.compactMap { DogSoundGate.labels[$0] }).count == DogSound.Kind.detected.count else {
            throw CocoaError(.featureUnsupported)
        }
        return request
    }

    func start(clips: SoundClipBuffer, _ receive: @escaping (DogSoundSignal) -> Void) {
        queue.async {
            guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
                receive(.failed)
                return
            }
            do {
                let engine = AVAudioEngine()
                let input = engine.inputNode
                let format = input.outputFormat(forBus: 0)
                guard format.sampleRate > 0, format.channelCount > 0 else { receive(.failed); return }
                let analyzer = SNAudioStreamAnalyzer(format: format)
                try analyzer.add(Self.classifier(), withObserver: self)
                self.receive = receive
                self.engine = engine
                clips.configure(rate: Int(format.sampleRate))
                let liveAudio = self.liveAudio
                let playback = self.playback
                var first: AVAudioFramePosition?
                input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, when in
                    guard let buffer = playback.filtered(buffer) else { return }
                    if first == nil {
                        let origin = Date().addingTimeInterval(-Double(buffer.frameLength) / format.sampleRate)
                        self?.queue.async { [weak self] in self?.origin = origin }
                    }
                    let base = first ?? when.sampleTime
                    first = base
                    let position = when.sampleTime - base
                    liveAudio.offer(buffer, at: when)
                    clips.append(buffer, at: Int(position))
                    analyzer.analyze(buffer, atAudioFramePosition: position)
                }
                try engine.start()
                self.observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
                    object: engine, queue: nil) { [weak self] _ in self?.stopAfterError() }
                receive(.listening)
            } catch {
                self.shutdown()
                receive(.failed)
            }
        }
    }

    func request(_ request: SNRequest, didProduce result: SNResult) {
        guard let result = result as? SNClassificationResult,
              let match = result.classifications.first(where: { DogSoundGate.labels[$0.identifier] != nil }) else { return }
        // Sound Analysis ranks labels by confidence. Log at most one sound per window.
        let midpoint = result.timeRange.start.seconds + result.timeRange.duration.seconds / 2
        queue.async {
            guard let receive = self.receive, midpoint.isFinite else { return }
            let date = min(Date(), self.origin.addingTimeInterval(midpoint))
            if let sound = self.gate.event(label: match.identifier, score: match.confidence, at: date) {
                receive(.episode(sound, match.confidence, midpoint: midpoint))
            } else if let start = self.gate.continuingBark {
                receive(.continuedBark(start: start, at: date))
            }
        }
    }

    func request(_ request: SNRequest, didFailWithError error: Error) { stopAfterError() }
    private func stopAfterError() {
        queue.async {
            self.receive?(.failed)
            self.shutdown()
        }
    }
    func stop() { queue.async { self.shutdown() } }
    private func shutdown() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        receive = nil
        engine?.stop()
        engine?.inputNode.removeTap(onBus: 0)
        engine = nil
    }
}
