import Foundation

/// Only the media pause runs off the UI thread. Window teardown, the audio
/// gate and speaker restoration stay with the owner on the main actor.
final class PlaybackSafety {
    private let lock = NSLock()
    private let timer: DispatchSourceTimer
    private var heartbeat = ContinuousClock.now
    private var tripped = false
    private var removeListener: (() -> Void)?

    init(speakers: TalkSpeakers, allowed: @escaping () -> Bool, pause: @escaping () -> Void) {
        let queue = DispatchQueue(label: "CouchWatch.playbackSafety", qos: .userInitiated)
        timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(40), repeating: .milliseconds(40), leeway: .milliseconds(5))
        let check = { [weak self] in
            guard let self else { return }
            // Even when a lock notification itself is waiting on the UI,
            // query the current session, lease and speaker source directly.
            let safe = allowed() && speakers.isInternal
            let stop = self.lock.withLock {
                guard !self.tripped, !safe || ContinuousClock.now >= self.heartbeat + .milliseconds(500) else {
                    return false
                }
                self.tripped = true
                return true
            }
            if stop {
                self.timer.cancel()
                pause()
            }
        }
        // Source changes trigger a check immediately on shared audio devices.
        // Polling also covers devices without a data-source property.
        removeListener = speakers.observeSource(on: queue, check: check)
        timer.setEventHandler(handler: check)
        timer.resume()
    }

    func renew() -> Bool {
        lock.withLock {
            heartbeat = .now
            return !tripped
        }
    }

    deinit {
        timer.cancel()
        removeListener?()
    }
}
