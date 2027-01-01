import Foundation
import CouchWatch

/// Owns the microphone, pending clips and candidate photos for one continuous
/// stretch of monitoring. A resume starts with a new source and sample clock.
@MainActor final class SessionAudio {
    enum Change {
        case listening
        case failed(String)
        case episode(DogSound)
        case photo(Date, DogSound.Photo)
        case clip(Date, UUID)
    }

    private let sessionID: UUID
    private let startedAt: Date
    private let history: History
    private let worker: HistoryWorker
    private let publish: (Change) -> Void
    private var source: DogSoundSource?
    private var listening = false
    private var barks = false
    private var whimpersAndHowls = false
    private var capture = BarkCapture()
    private var pendingBark: Date?
    private let clips = SoundClipBuffer()
    private var pendingClips: [Date:TimeInterval] = [:]
    var petFilter = PetFilter()
    var saveClips = false {
        didSet {
            if !saveClips { pendingClips.removeAll() }
            clips.setEnabled(saveClips)
        }
    }

    init(session: WatchSession, history: History, worker: HistoryWorker, publish: @escaping (Change) -> Void) {
        sessionID = session.id
        startedAt = session.start
        self.history = history
        self.worker = worker
        self.publish = publish
    }

    deinit { source?.stop() }

    func start(_ source: DogSoundSource, barks: Bool, whimpersAndHowls: Bool, saveClips: Bool) {
        self.source = source
        self.saveClips = saveClips
        setEnabled(barks: barks, whimpersAndHowls: whimpersAndHowls)
        source.start(clips: clips) { [weak self] signal in
            Task { @MainActor [weak self] in self?.receive(signal) }
        }
    }

    func setEnabled(barks: Bool, whimpersAndHowls: Bool) {
        self.barks = barks
        self.whimpersAndHowls = whimpersAndHowls
        if !barks { resetFrames() }
        source?.setEnabled(barks: barks, whimpersAndHowls: whimpersAndHowls)
    }

    func stream(to view: LiveCapture?) {
        source?.liveAudio.connect(view)
    }

    func stop() {
        guard let source else { return }
        source.liveAudio.connect(nil)
        self.source = nil
        listening = false
        finishClips(stopping: true)
        saveClips = false
        resetFrames()
        source.stop()
    }

    private func receive(_ signal: DogSoundSignal) {
        guard source != nil else { return }
        switch signal {
        case .listening:
            listening = true
            publish(.listening)
            diagnostic(.camera, "Dog sound detection listening · Local analysis")
        case .failed:
            publish(.failed("Dog sound detection unavailable. Check the microphone and toggle detection to retry."))
            diagnostic(.camera, "Dog sound detection unavailable")
        case let .continuedBark(start, time):
            capturePhoto(for: start, at: time)
        case let .episode(sound, score, midpoint):
            guard sound.kind == .bark ? barks : whimpersAndHowls, sound.time >= startedAt else { return }
            worker.submit({ [history, sessionID] in
                try history.recordSound(sound, session: sessionID)
            }) { [weak self] result in
                guard let self, self.source != nil else { return }
                switch result {
                case .success: self.publish(.episode(sound))
                case .failure: self.publish(.failed("Couldn’t save sound events. Check available storage."))
                }
            }
            guard source != nil else { return }
            if saveClips { pendingClips[sound.time] = midpoint }
            if sound.kind == .bark {
                pendingBark = sound.time
                capturePhoto(for: sound.time, at: sound.time)
            }
            diagnostic(.tracking, "\(sound.kind.title) detected · \(Int(score * 100))%")
        }
    }

    func remember(_ frame: Frame) {
        if listening && barks { capture.remember(frame) }
    }

    func resetFrames() { capture = BarkCapture() }

    private func capturePhoto(for start: Date, at midpoint: Date) {
        guard pendingBark == start, barks, let frame = capture.begin(at: midpoint) else { return }
        let captureID = capture.id
        let worker = Task.detached(priority: .utility) { [petFilter] in BarkCapture.jpeg(frame, petFilter: petFilter) }
        Task { [weak self] in
            let jpeg = await worker.value
            guard let self, self.capture.id == captureID else { return }
            self.capture.finish()
            guard let jpeg, self.listening, self.barks else { return }
            do {
                guard let photo = try await self.worker.read({ [history = self.history, id = self.sessionID] in
                    try history.saveBarkPhoto(session: id, episode: start, captured: frame.time, jpeg: jpeg)
                }), self.source != nil else { return }
                if self.pendingBark == start { self.pendingBark = nil }
                self.publish(.photo(start, photo))
                diagnostic(.tracking, "Barking · Saved dog photo")
            } catch {
                diagnostic(.tracking, "Barking · Couldn’t save dog photo")
            }
        }
    }

    func finishClips(stopping: Bool = false) {
        guard saveClips, !pendingClips.isEmpty else { return }
        let through = clips.through
        let stale = Date().addingTimeInterval(-7)
        for (time, midpoint) in pendingClips where stopping || through >= midpoint + 4 || time < stale {
            pendingClips[time] = nil
            guard let wav = clips.clip(midpoint: midpoint) else {
                diagnostic(.tracking, "Sound clip unavailable")
                continue
            }
            worker.submit({ [history, sessionID] in
                try history.saveSoundClip(session: sessionID, episode: time, wav: wav)
            }) { [weak self] result in
                if let id = try? result.get() { self?.publish(.clip(time, id)) }
                else { diagnostic(.tracking, "Couldn’t save sound clip") }
            }
        }
    }
}
