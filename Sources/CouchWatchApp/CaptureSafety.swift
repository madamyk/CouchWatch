import Foundation

/// One delivery block at a time. A newer frame supersedes a pending preview,
/// but never a scheduled recognition result. Stop on sustained overload.
final class FrameInbox {
    typealias Item = Result<Frame, Error>
    private let lock = NSLock()
    private var checks: [Item] = []
    private var preview: Frame?
    private var scheduled = false
    private var closed = false
    private let deliver: @MainActor (Item) -> Void

    init(deliver: @escaping @MainActor (Item) -> Void) { self.deliver = deliver }

    func offer(_ item: Item) {
        let wake = lock.withLock {
            guard !closed else { return false }
            preview = nil
            switch item {
            case .success(let frame) where frame.detectionID == nil:
                preview = frame
            case .success where checks.count < 8:
                checks.append(item)
            case .failure:
                closed = true
                checks = [item]
            case .success:
                closed = true
                checks = [.failure(Overloaded())]
            }
            guard !scheduled else { return false }
            scheduled = true
            return true
        }
        if wake { DispatchQueue.main.async { self.drain() } }
    }

    private struct Overloaded: LocalizedError {
        var errorDescription: String? { "Monitoring stopped because camera checks fell behind." }
    }

    @MainActor private func drain() {
        let batch = lock.withLock {
            defer { checks.removeAll(); preview = nil; scheduled = false }
            return checks + (preview.map { [.success($0)] } ?? [])
        }
        for item in batch { deliver(item) }
    }
}

/// Independent of the UI, recognition and SQLite queues. Stop methods enqueue
/// teardown on the device queues. The lock orders shutdown before a new start.
final class CaptureSafety {
    typealias Instant = ContinuousClock.Instant
    private let lock = NSLock()
    private let timer: DispatchSourceTimer
    private let tolerance: Duration
    private var deadline: Instant?
    private var heartbeat = Instant.now
    private var stopCamera: (() -> Void)?
    private var microphone: DogSoundSource?
    private var live: LiveCapture?
    private var authorized: (() -> Bool)?
    private var tripped = false

    init(tolerance: Duration = .seconds(10)) {
        self.tolerance = tolerance
        timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "CouchWatch.captureSafety", qos: .userInitiated))
        timer.schedule(deadline: .now(), repeating: .milliseconds(100), leeway: .milliseconds(10))
        timer.setEventHandler { [weak self] in self?.check() }
        timer.resume()
    }

    deinit { timer.cancel(); disarm() }

    func arm(until limit: Instant, authorized: @escaping () -> Bool, stop: @escaping () -> Void) {
        lock.withLock {
            deadline = limit
            self.authorized = authorized
            stopCamera = stop
            heartbeat = .now
            tripped = false
        }
    }

    @discardableResult func check(at now: Instant = .now, renew: Instant? = nil) -> Bool {
        lock.withLock {
            guard let deadline else { return !tripped }
            guard now < deadline, now < heartbeat + tolerance, authorized?() == true,
                  microphone?.authorized != false, live?.microphoneAuthorized != false else {
                tripped = true
                shutdown()
                return false
            }
            if let renew {
                self.deadline = renew
                heartbeat = now
            }
            return true
        }
    }

    func attach(microphone: DogSoundSource?) {
        lock.withLock {
            if tripped { microphone?.stop() } else { self.microphone = microphone }
        }
    }

    func attach(live: LiveCapture?) {
        lock.withLock {
            if tripped { live?.stop() } else { self.live = live }
        }
    }

    func disarm() {
        lock.withLock {
            shutdown()
            tripped = false
        }
    }

    private func shutdown() {
        deadline = nil
        authorized = nil
        live?.stop()
        microphone?.stop()
        stopCamera?()
        live = nil
        microphone = nil
        stopCamera = nil
    }
}
