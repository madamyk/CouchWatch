import Foundation
import CouchWatch

/// Capture-queue clock. Recognition runs separately from following the
/// shape on preview frames. Only a supported visit can enter a long wait.
struct DetectionSchedule {
    typealias Instant = ContinuousClock.Instant
    let id: UUID?
    let petFilter: PetFilter
    private var last: Instant?
    private var quietSince: Instant?
    private var mayRest = false
    private(set) var fast = false
    // Also the minimum tolerance used for capture jitter by the visit tracker.
    private(set) var interval: DetectionInterval = .two

    init(id: UUID?, petFilter: PetFilter = PetFilter()) {
        self.id = id
        self.petFilter = petFilter
    }

    mutating func take(at now: Instant) -> UUID? {
        guard let id else { return nil }
        let delay: Duration = fast ? .milliseconds(500) : .seconds(interval.rawValue)
        if let last, now < last + delay { return nil }
        last = now
        // Choose the next delay at a check boundary so the preview and
        // lost-sighting deadline can both account for the full quiet wait.
        if let quietSince {
            let quiet = quietSince.duration(to: now)
            fast = quiet < .seconds(5)
            if mayRest && quiet >= .seconds(300) { interval = .twenty }
            else if mayRest && quiet >= .seconds(120) { interval = .ten }
        }
        return id
    }

    mutating func moved(at now: Instant) {
        quietSince = now
        fast = true
        interval = .two
    }

    mutating func retry() {
        if let last { moved(at: last) }
    }

    mutating func update(following: Bool, confirmed: Bool) {
        let justConfirmed = confirmed && !mayRest
        mayRest = following && confirmed
        guard let last, following else {
            quietSince = nil
            fast = false
            interval = .two
            return
        }
        if quietSince == nil || justConfirmed { moved(at: last) }
        if !confirmed { interval = .two }
    }
}
