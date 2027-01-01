import Foundation
import CouchWatch

/// Target spacing for full recognition. The preview can follow motion more often.
enum CheckRate: Equatable {
    case fast
    case every(DetectionInterval)

    var delay: Duration {
        switch self {
        case .fast: return .milliseconds(500)
        case .every(let interval): return .seconds(interval.rawValue)
        }
    }

    var label: String {
        switch self {
        case .fast: return "2 checks per second"
        case .every(let interval): return "Checks every \(interval.rawValue)s"
        }
    }

    var energy: String {
        switch self {
        case .fast: return "Higher energy"
        case .every(.two), .every(.five): return "Moderate energy"
        case .every: return "Low energy"
        }
    }

    static let detail = "This is the target recognition rate. Energy use is estimated from check frequency and applies only to pet recognition."
}

/// Capture-queue clock. Recognition runs separately from following the
/// shape on preview frames. Search and rest can both use a long delay.
struct DetectionSchedule {
    enum Mode {
        case search
        case recheck
        case track(confirmed: Bool)
    }

    typealias Instant = ContinuousClock.Instant
    let id: UUID?
    let petFilter: PetFilter
    private var last: Instant?
    private var quietSince: Instant?
    private var mayRest = false
    private(set) var rate: CheckRate = .every(.two)
    var fast: Bool { rate == .fast }

    // Only resting visits need a longer timing tolerance. An idle search
    // must not extend the confirmation window for a new arrival.
    var interval: DetectionInterval {
        guard mayRest, case .every(let spacing) = rate else { return .two }
        return spacing
    }

    init(id: UUID?, petFilter: PetFilter = PetFilter()) {
        self.id = id
        self.petFilter = petFilter
    }

    mutating func take(at now: Instant) -> UUID? {
        guard let id else { return nil }
        if let last, now < last + rate.delay { return nil }
        last = now
        // Choose the next delay at a check boundary so the preview and
        // lost-sighting deadline can both account for the full quiet wait.
        if let quietSince {
            let quiet = quietSince.duration(to: now)
            if mayRest && quiet >= .seconds(300) { rate = .every(.twenty) }
            else if mayRest && quiet >= .seconds(120) { rate = .every(.ten) }
            else { rate = quiet < .seconds(5) ? .fast : .every(.two) }
        }
        return id
    }

    mutating func moved(at now: Instant) {
        quietSince = now
        rate = .fast
    }

    mutating func retry() {
        if let last { moved(at: last) }
    }

    mutating func update(_ mode: Mode) {
        switch mode {
        case .search, .recheck:
            quietSince = nil
            mayRest = false
            if case .search = mode { rate = .every(.ten) }
            else { rate = .every(.two) }
        case .track(let confirmed):
            let justConfirmed = confirmed && !mayRest
            mayRest = confirmed
            if let last, quietSince == nil || justConfirmed { moved(at: last) }
            if !confirmed && !fast { rate = .every(.two) }
        }
    }
}
