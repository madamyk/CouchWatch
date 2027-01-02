import AppKit
import Combine

/// A ticket represents one continuous interval of display availability.
/// A lock followed by an unlock must also invalidate recordings still on the phone.
/// Only snapshot creation touches AppKit. Notifications and the safety
/// queue access the ticket and veto state under the same lock.
final class VideoDisplay: @unchecked Sendable {
    enum State: String { case ready, locked, asleep, inactive, screensaver, unknown }
    private let read: () -> State
    private let lock = NSLock()
    private let canRecover: @MainActor () -> Bool
    private var readySince: ContinuousClock.Instant?
    private var blocked = Set<State>()
    private var observers = Set<AnyCancellable>()
    private var ticket: String?

    @MainActor init(canRecover: (@MainActor () -> Bool)? = nil, read: (() -> State)? = nil) {
        self.canRecover = canRecover ?? {
            guard let app = NSWorkspace.shared.frontmostApplication, let id = app.bundleIdentifier else { return false }
            return !app.isTerminated && app.activationPolicy == .regular &&
                id != "com.apple.loginwindow" && !id.lowercased().contains("screensaver")
        }
        self.read = read ?? Self.current
        guard read == nil else { return }
        let workspace = NSWorkspace.shared.notificationCenter
        for (name, state, active) in [
            (NSWorkspace.screensDidSleepNotification, State.asleep, true),
            (NSWorkspace.screensDidWakeNotification, .asleep, false),
            (NSWorkspace.sessionDidResignActiveNotification, .inactive, true),
            (NSWorkspace.sessionDidBecomeActiveNotification, .inactive, false)
        ] {
            workspace.publisher(for: name)
                .sink { [weak self] _ in self?.set(state, blocked: active) }.store(in: &observers)
        }
        // macOS doesn't document these lock signals. Use them to veto a
        // snapshot immediately, never to grant playback on their own.
        let center = DistributedNotificationCenter.default()
        for (name, state, active) in [
            ("com.apple.screenIsLocked", State.locked, true),
            ("com.apple.screenIsUnlocked", .locked, false),
            ("com.apple.screensaver.didstart", .screensaver, true),
            ("com.apple.screensaver.didstop", .screensaver, false)
        ] {
            center.publisher(for: .init(name))
                .sink { [weak self] _ in self?.set(state, blocked: active) }.store(in: &observers)
        }
    }

    func set(_ state: State, blocked active: Bool) {
        lock.withLock {
            ticket = nil
            readySince = nil
            if active { blocked.insert(state) } else { blocked.remove(state) }
        }
    }

    @MainActor func snapshot(at now: ContinuousClock.Instant = .now) -> (state: State, ticket: String?) {
        let fresh = read()
        // Lost wake/unlock notifications must not permanently disable video.
        // Require independent console/display checks and an active desktop app
        // on two polls. Time alone never clears a veto or restores a ticket.
        let corroborated = fresh == .ready && lock.withLock { !blocked.isEmpty } && canRecover()
        return lock.withLock {
            if !blocked.isEmpty {
                if !corroborated { readySince = nil }
                else if let since = readySince, now >= since + .seconds(2) {
                    blocked.removeAll()
                    readySince = nil
                } else if readySince == nil { readySince = now }
            }
            let state = blocked.contains(.locked) ? .locked : blocked.first ?? fresh
            if state != .ready { ticket = nil }
            else if ticket == nil { ticket = UUID().uuidString }
            return (state, ticket)
        }
    }

    // Also called by the playback safety queue. Never enter AppKit or
    // manufacture a new ticket here, even if a lock has just cleared.
    func accepts(_ value: String?) -> Bool {
        guard let value else { return false }
        let fresh = read()
        return lock.withLock {
            if fresh != .ready { ticket = nil; readySince = nil }
            return ticket == value
        }
    }

    private static func current() -> State {
        let display = CGMainDisplayID()
        guard display != kCGNullDirectDisplay else { return .unknown }
        return evaluate(session: CGSessionCopyCurrentDictionary() as? [String:Any],
                        active: Int(CGDisplayIsActive(display)), asleep: Int(CGDisplayIsAsleep(display)))
    }

    static func evaluate(session: [String:Any]?, active: Int, asleep: Int) -> State {
        guard let session, let console = session[kCGSessionOnConsoleKey] as? Bool,
              let loggedIn = session[kCGSessionLoginDoneKey] as? Bool else { return .unknown }
        guard console && loggedIn else { return .inactive }
        // On an unlocked console the lock key is normally absent.
        if let value = session["CGSSessionScreenIsLocked"] {
            guard let locked = value as? Bool else { return .unknown }
            if locked { return .locked }
        }
        if asleep == 1 { return .asleep }
        guard active == 1 && asleep == 0 else { return .unknown }
        return .ready
    }
}
