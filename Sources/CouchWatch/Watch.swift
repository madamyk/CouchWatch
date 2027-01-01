import CoreGraphics
import Foundation

// All points use normalized, top-left image coordinates. The editable seat is a
// convex quadrilateral so the handles cannot fold the outline over itself.
public struct Seat: Codable, Equatable {
    public var corners: [CGPoint]
    public init(_ points: [CGPoint] = [
        .init(x: 0.24, y: 0.51), .init(x: 0.76, y: 0.51),
        .init(x: 0.84, y: 0.74), .init(x: 0.16, y: 0.74)
    ]) { corners = points }

    private func cross(_ i: Int, _ p: CGPoint) -> CGFloat {
        let a = corners[i], b = corners[(i+1)%4]
        return (b.x-a.x)*(p.y-a.y) - (b.y-a.y)*(p.x-a.x)
    }
    public var valid: Bool {
        corners.count == 4 && corners.allSatisfy {
            (0...1).contains($0.x) && (0...1).contains($0.y)
        } && corners.indices.allSatisfy { cross($0, corners[($0+2)%4]) > 0.002 }
    }
    public static let minimumCoverage: CGFloat = 0.5

    // Clip the dog box against each inward half-plane of the convex seat.
    // The denominator is the dog's full box, even for small or slanted zones.
    public func coverage(of box: CGRect?) -> CGFloat? {
        guard valid, let box, !box.isEmpty, !box.isInfinite,
              box.width > 0, box.height > 0 else { return nil }
        var polygon = [CGPoint(x: box.minX, y: box.minY), CGPoint(x: box.maxX, y: box.minY),
                       CGPoint(x: box.maxX, y: box.maxY), CGPoint(x: box.minX, y: box.maxY)]
        for edge in corners.indices {
            guard var previous = polygon.last else { return 0 }
            var previousSide = cross(edge, previous)
            var clipped: [CGPoint] = []
            for point in polygon {
                let side = cross(edge, point)
                if (previousSide >= 0) != (side >= 0) {
                    let t = previousSide / (previousSide - side)
                    clipped.append(CGPoint(x: previous.x + t * (point.x - previous.x),
                                           y: previous.y + t * (point.y - previous.y)))
                }
                if side >= 0 { clipped.append(point) }
                previous = point
                previousSide = side
            }
            polygon = clipped
        }
        guard polygon.count >= 3 else { return 0 }
        let origin = polygon[0]
        var twiceArea: CGFloat = 0
        for i in 2..<polygon.count {
            let a = polygon[i - 1], b = polygon[i]
            twiceArea += (a.x - origin.x) * (b.y - origin.y) - (a.y - origin.y) * (b.x - origin.x)
        }
        let fraction = abs(twiceArea) / (2 * box.width * box.height)
        // Avoid rejecting an exact half due to floating-point intersection math.
        if abs(fraction - Self.minimumCoverage) < 1e-12 { return Self.minimumCoverage }
        return min(1, fraction)
    }

    public func classify(_ box: CGRect?) -> Evidence {
        guard let fraction = coverage(of: box) else { return .unknown }
        return fraction >= Self.minimumCoverage ? .on : .off
    }
}

public enum DetectionInterval: Int, CaseIterable {
    case two = 2, five = 5, ten = 10, fifteen = 15, twenty = 20, thirty = 30
}

public enum Evidence { case on, off, unknown }
/// Visual evidence about a visit that has already been confirmed by dog recognition.
public enum VisitOccupancy { case occupied, empty }
public enum EndReason: String { case exit, lost, stopped, interrupted, trackingOff, paused }

public struct Visit: Identifiable {
    public let id: UUID
    public let session: UUID
    public let start: Date
    public var lastSeen: Date
    public var end: Date?
    public var reason: EndReason?
    // Live visits own their frames. History rows resolve them on demand on
    // the same serial executor as the store, without retaining its file lock.
    private let entryFrame: Data?
    private var exitFrame: Data?
    private weak var store: History?
    public private(set) var hasExitPhoto: Bool
    public var photo: Data { entryFrame ?? store?.visitPhoto(id, exit: false) ?? Data() }
    public var area: WatchArea = .couch
    public var exitPhoto: Data? {
        get { hasExitPhoto ? (exitFrame ?? store?.visitPhoto(id, exit: true)) : nil }
        set { exitFrame = newValue; hasExitPhoto = newValue != nil }
    }
    public internal(set) var retentionDeadline: Date?

    init(id: UUID, session: UUID, start: Date, lastSeen: Date, end: Date? = nil, reason: EndReason? = nil,
         photo: Data? = nil, area: WatchArea = .couch, exitPhoto: Data? = nil, retentionDeadline: Date? = nil,
         store: History? = nil, storedExit: Bool = false) {
        self.id = id
        self.session = session
        self.start = start
        self.lastSeen = lastSeen
        self.end = end
        self.reason = reason
        self.area = area
        self.retentionDeadline = retentionDeadline
        self.store = store
        entryFrame = photo
        exitFrame = exitPhoto
        hasExitPhoto = storedExit || exitPhoto != nil
    }

    public func visible(at now: Date) -> Bool {
        if let retentionDeadline { return now < retentionDeadline }
        return end.map { now.timeIntervalSince($0) < 86400 } ?? true
    }

    public func duration(at now: Date) -> TimeInterval {
        max(0, (end ?? now).timeIntervalSince(start))
    }
}

public struct Tracker {
    public static let entryChecksRequired = 2
    public static let exitChecksRequired = 3
    var entryChecks: Int { current == nil ? count : 0 }
    var exitChecks: Int { current == nil ? 0 : count }
    public private(set) var current: Visit?
    private var candidate: Date?
    private var count = 0
    private var previous: Date?
    private let session: UUID
    private let area: WatchArea
    public var interval: DetectionInterval
    private var lastInterval: DetectionInterval
    private var lastSupportedInterval: DetectionInterval

    public init(interval: DetectionInterval = .two, session: UUID = UUID(), area: WatchArea = .couch) {
        self.session = session
        self.area = area
        self.interval = interval
        lastInterval = interval
        lastSupportedInterval = interval
    }

    // Allow capture jitter and the previous cadence on the first sample
    // after motion wakes a resting watch. Allow a full three-check exit sequence.
    private var spacing: TimeInterval { Double(max(interval.rawValue, lastInterval.rawValue)) }
    // A missed check can wake a sleeping watch. Keep a retry window even
    // when the next few samples arrive much faster than the preceding one.
    private var lostAfter: TimeInterval {
        max(10, Double(lastSupportedInterval.rawValue) + 8, Double(Self.exitChecksRequired) * spacing + 2)
    }

    // Supply the image lazily. Encoding only happens once on confirmation.
    public mutating func sample(_ evidence: Evidence, at now: Date, occupancy: VisitOccupancy? = nil,
                                photo: () -> Data) -> Visit? {
        defer { previous = now; lastInterval = interval }
        if let previous, now.timeIntervalSince(previous) > spacing + 2 { resetCandidate() }
        var input = evidence
        if current != nil, evidence == .unknown, let occupancy {
            input = occupancy == .occupied ? .on : .off
        }
        // During a timely exit sequence, another sighting either advances
        // the exit or cancels it. A return must not split the visit.
        let resolvingExit = exitChecks > 0 && input != .unknown
        if let open = current, !resolvingExit, now.timeIntervalSince(open.lastSeen) > lostAfter {
            let closed = finish(.lost, at: open.lastSeen)
            if evidence == .on { candidate = now; count = 1 }
            return closed
        }
        guard input != .unknown else { resetCandidate(); return nil }

        if (current != nil) == (input == .on) {
            resetCandidate()
            current?.lastSeen = now
            lastSupportedInterval = interval
            return current
        }
        guard let first = candidate else {
            candidate = now
            count = 1
            return nil
        }
        // Confirm entry promptly while the dog is still recognizable. Keep
        // the four-second departure window even during fast motion checks.
        let step: TimeInterval = current == nil ? 0.5 : 2
        guard now.timeIntervalSince(first) >= Double(count) * step - 0.05 else { return nil }
        count += 1
        let required = current == nil ? Self.entryChecksRequired : Self.exitChecksRequired
        guard count >= required else { return nil }
        if current != nil { return finish(.exit, at: first) }
        resetCandidate()
        lastSupportedInterval = interval
        current = Visit(id: UUID(), session: session, start: first, lastSeen: now, photo: photo(), area: area)
        return current
    }

    mutating func resume(_ visit: Visit, at date: Date) -> Visit {
        resetCandidate()
        var resumed = visit
        resumed.end = nil
        resumed.reason = nil
        resumed.exitPhoto = nil
        resumed.lastSeen = date
        current = resumed
        lastSupportedInterval = interval
        previous = date
        lastInterval = interval
        return resumed
    }

    private mutating func resetCandidate() { candidate = nil; count = 0 }

    public mutating func finish(_ reason: EndReason, at now: Date) -> Visit? {
        resetCandidate()
        guard var visit = current else { return nil }
        current = nil
        let uncertain = (reason == .stopped || reason == .trackingOff || reason == .paused)
            && (now.timeIntervalSince(visit.lastSeen) > lostAfter || previous != visit.lastSeen)
        visit.reason = uncertain ? .lost : reason
        visit.end = uncertain ? visit.lastSeen : max(visit.lastSeen, now)
        return visit
    }

}

public struct WatchTimer {
    public static let maxSeconds = 6 * 3600
    public static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Warsaw")!
        return calendar
    }

    public static func nextStop(hour: Int, minute: Int, after now: Date) -> Date? {
        let clock = DateComponents(hour: hour, minute: minute, second: 0)
        guard let date = calendar.nextDate(after: now, matching: clock, matchingPolicy: .strict),
              date.timeIntervalSince(now) <= Double(maxSeconds) else { return nil }
        return date
    }

    public let started: ContinuousClock.Instant
    public private(set) var deadline: ContinuousClock.Instant
    public init(minutes: Int, now: ContinuousClock.Instant = .now) {
        self.init(seconds: Double(60 * min(360, max(1, minutes))), now: now)
    }
    public init(deadline: ContinuousClock.Instant, now: ContinuousClock.Instant = .now) {
        started = now
        self.deadline = min(deadline, now + .seconds(Self.maxSeconds))
    }
    public init(seconds: TimeInterval, now: ContinuousClock.Instant = .now) {
        started = now
        deadline = now + .seconds(min(Double(Self.maxSeconds), max(0, seconds)))
    }
    public mutating func extend(at now: ContinuousClock.Instant = .now) {
        guard now < deadline else { return }
        deadline = min(deadline + .seconds(1800), started + .seconds(Self.maxSeconds))
    }
    public func remaining(at now: ContinuousClock.Instant = .now) -> Int {
        let left = now.duration(to: deadline).components
        return max(0, Int(left.seconds) + (left.attoseconds > 0 ? 1 : 0))
    }
}
