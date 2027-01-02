import Foundation
import CoreGraphics

public enum AreaIcon: String, CaseIterable, Codable {
    case dot, couch, bed, armchair, dogBed, paw
}

public struct WatchArea: Codable, Equatable, Identifiable {
    public let id: UUID
    public var name: String
    public var color: Int
    public var seat: Seat
    public var icon: AreaIcon

    public init(id: UUID = UUID(), name: String, color: Int, seat: Seat, icon: AreaIcon = .dot) {
        self.id = id
        self.name = name
        self.color = color
        self.seat = seat
        self.icon = icon
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let icon = try values.decodeIfPresent(String.self, forKey: .icon)
        try self.init(id: values.decode(UUID.self, forKey: .id),
                      name: values.decode(String.self, forKey: .name),
                      color: values.decode(Int.self, forKey: .color),
                      seat: values.decode(Seat.self, forKey: .seat),
                      icon: icon.flatMap(AreaIcon.init(rawValue:)) ?? .dot)
    }

    public static let couch = WatchArea(id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
        name: "Couch", color: 0x82EBC4, seat: Seat())

    public static func valid(_ areas: [WatchArea]) -> Bool {
        let names = areas.map { $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        return !areas.isEmpty && !names.contains("") && Set(names).count == areas.count
            && Set(areas.map(\.id)).count == areas.count && areas.allSatisfy { $0.seat.valid }
    }

    public struct Location {
        public let best: WatchArea?
        public let coverage: CGFloat?
        public var area: WatchArea? {
            guard let coverage, coverage >= Seat.minimumCoverage else { return nil }
            return best
        }
        public var evidence: Evidence {
            guard coverage != nil else { return .unknown }
            return area == nil ? .off : .on
        }
        // Never show a rejected 49.9% as 50%.
        public var percent: Int {
            let value = Int(((coverage ?? 0) * 100).rounded())
            return area == nil ? min(49, value) : value
        }
    }

    // Only the largest overlap can count. Preserve list order for equal coverage.
    public static func location(_ box: CGRect?, in areas: [WatchArea]) -> Location {
        var best: WatchArea?
        var highest: CGFloat?
        for area in areas {
            guard let fraction = area.seat.coverage(of: box) else { continue }
            if highest == nil || fraction > (highest ?? 0) + 1e-12 {
                highest = fraction
                best = fraction > 0 ? area : nil
            }
        }
        return Location(best: best, coverage: highest)
    }
}

public extension Seat {
    init(rect: CGRect) {
        self.init([CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
                   CGPoint(x: rect.maxX, y: rect.maxY), CGPoint(x: rect.minX, y: rect.maxY)])
    }

    // Try central positions first. Avoid covering another area if a free spot exists.
    static func suggested(in areas: [WatchArea]) -> Seat {
        let occupied = areas.map { area in
            area.seat.corners.reduce(CGRect.null) { $0.union(CGRect(origin: $1, size: .zero)) }
        }
        var best = CGRect.zero
        var leastOverlap = CGFloat.infinity
        for y in [0.37, 0.06, 0.68] as [CGFloat] {
            for x in [0.38, 0.07, 0.69] as [CGFloat] {
                let rect = CGRect(x: x, y: y, width: 0.24, height: 0.26)
                let overlap = occupied.reduce(CGFloat.zero) { total, other in
                    let common = rect.intersection(other)
                    return total + common.width * common.height
                }
                if overlap == 0 { return Seat(rect: rect) }
                if overlap < leastOverlap { best = rect; leastOverlap = overlap }
            }
        }
        return Seat(rect: best)
    }

    static func drawing(from start: CGPoint, to end: CGPoint, in size: CGSize) -> Seat {
        guard size.width > 0, size.height > 0 else { return Seat([]) }
        func normalized(_ p: CGPoint) -> CGPoint {
            CGPoint(x: min(1, max(0, p.x / size.width)), y: min(1, max(0, p.y / size.height)))
        }
        let a = normalized(start), b = normalized(end)
        return Seat(rect: CGRect(x: min(a.x,b.x), y: min(a.y,b.y), width: abs(a.x-b.x), height: abs(a.y-b.y)))
    }

    func resizing(corner: Int, to point: CGPoint, in size: CGSize) -> Seat {
        guard size.width > 0, size.height > 0, corners.indices.contains(corner) else { return self }
        var copy = self
        copy.corners[corner] = CGPoint(x: min(1, max(0, point.x / size.width)),
                                       y: min(1, max(0, point.y / size.height)))
        return copy.valid ? copy : self
    }

    // Project the pointer movement onto the edge normal in screen coordinates.
    // Move both endpoints together, including when one reaches the image border.
    func resizing(edge: Int, by translation: CGSize, in size: CGSize) -> Seat? {
        guard valid, corners.indices.contains(edge), size.width > 0, size.height > 0 else { return nil }
        let next = (edge + 1) % corners.count
        let a = corners[edge], b = corners[next]
        let nx = (a.y - b.y) * size.height
        let ny = (b.x - a.x) * size.width
        let amount = (nx * translation.width + ny * translation.height) / (nx * nx + ny * ny)
        let dx = nx * amount / size.width, dy = ny * amount / size.height
        func limit(_ delta: CGFloat, _ first: CGFloat, _ second: CGFloat) -> CGFloat {
            if delta > 0 { return (1 - max(first, second)) / delta }
            if delta < 0 { return -min(first, second) / delta }
            return 1
        }
        let fraction = min(1, limit(dx, a.x, b.x), limit(dy, a.y, b.y))
        var copy = self
        for i in [edge, next] {
            copy.corners[i] = CGPoint(x: min(1, max(0, corners[i].x + fraction * dx)),
                                      y: min(1, max(0, corners[i].y + fraction * dy)))
        }
        return copy.valid ? copy : nil
    }

    func moved(x: CGFloat, y: CGFloat) -> Seat {
        guard valid else { return self }
        let xs = corners.map(\.x), ys = corners.map(\.y)
        let dx = min(1 - xs.max()!, max(-xs.min()!, x))
        let dy = min(1 - ys.max()!, max(-ys.min()!, y))
        return Seat(corners.map { CGPoint(x: $0.x + dx, y: $0.y + dy) })
    }
}

public struct DogSound: Equatable, Identifiable {
    public enum Kind: String, CaseIterable {
        case bark, whimper, howl, talk, video

        public var isMessage: Bool { self == .talk || self == .video }

        // Owner speech is a timeline marker only, never a classifier result.
        public static let detected: [Kind] = [.bark, .whimper, .howl]

        public var title: String {
            switch self {
            case .bark: return "Barking"
            case .whimper: return "Whimpering"
            case .howl: return "Howling"
            case .talk: return "You spoke"
            case .video: return "You sent a video"
            }
        }
    }

    // Only metadata travels with the session. Load photos and clips on demand.
    public struct Photo: Equatable, Identifiable {
        public let id: UUID
        public let time: Date
    }

    public let kind: Kind
    public let time: Date
    public var photo: Photo?
    public var clipID: UUID?
    public var id: Date { time }

    public init(kind: Kind, time: Date) {
        self.kind = kind
        self.time = time
    }
}

public struct WatchSession: Identifiable, Equatable {
    public let id: UUID
    public let start: Date
    public var end: Date?
    public let areas: [WatchArea]
    public let estimated: Bool
    public internal(set) var archived = false
    public var sounds: [DogSound] = []
    public struct Pause: Codable, Equatable {
        public let start: Date
        public fileprivate(set) var end: Date?
    }
    public internal(set) var pauses: [Pause] = []
    public var paused: Bool { end == nil && pauses.last.map { $0.end == nil } == true }

    public mutating func pause(at time: Date) {
        guard end == nil, !paused, time >= (pauses.last?.end ?? start) else { return }
        recordLocation(.unknown, at: time, interval: .two)
        pauses.append(Pause(start: time))
    }

    public mutating func resume(at time: Date) {
        guard paused, let last = pauses.last else { return }
        pauses[pauses.count - 1].end = max(time, last.start)
    }

    // nil means the app version that recorded this watch did not track outside sightings.
    public internal(set) var outside: [DateInterval]?

    public init(id: UUID = UUID(), start: Date, end: Date? = nil, areas: [WatchArea], estimated: Bool = false) {
        self.id = id
        self.start = start
        self.end = end
        self.areas = areas
        self.estimated = estimated
        outside = estimated ? nil : []
    }

    /// Hold a sighting only until the next check, tolerating two seconds of
    /// capture jitter. Consecutive outside checks share a single span.
    public mutating func recordLocation(_ evidence: Evidence, at date: Date, interval: DetectionInterval) {
        guard outside != nil, date >= start else { return }
        let limit = date.addingTimeInterval(Double(interval.rawValue) + 2)
        if let last = outside?.last, last.end >= date {
            guard date >= last.start else { return }
            outside?.removeLast()
            let end = evidence == .off ? limit : date
            if end > last.start { outside?.append(DateInterval(start: last.start, end: end)) }
        } else if evidence == .off {
            outside?.append(DateInterval(start: date, end: limit))
        }
    }

    // Earlier app versions saved only visits. Keep them reviewable without
    // presenting the span between sightings as a full session duration.
    public static func catalog(_ recorded: [WatchSession], visits: [Visit]) -> [WatchSession] {
        let known = Set(recorded.map(\.id))
        let legacy = Dictionary(grouping: visits.filter { !known.contains($0.session) }, by: \.session)
        let extra = legacy.compactMap { id, group -> WatchSession? in
            guard let start = group.map(\.start).min() else { return nil }
            let end = group.compactMap(\.end).max()
            return WatchSession(id: id, start: start, end: end, areas: [.couch], estimated: true)
        }
        return (recorded + extra).sorted { $0.start > $1.start }
    }
}

public struct AreaTracker {
    private let session: WatchSession
    private var trackers: [Tracker]
    // Two sightings can qualify a new area one check before the old one
    // confirms departure. Keep this arrival private until the move is settled.
    private var pendingMove: (index: Int, tracker: Tracker)?
    public var interval: DetectionInterval {
        didSet {
            for i in trackers.indices { trackers[i].interval = interval }
            pendingMove?.tracker.interval = interval
        }
    }

    public init(session: WatchSession, interval: DetectionInterval) {
        self.session = session
        self.interval = interval
        trackers = session.areas.map { Tracker(interval: interval, session: session.id, area: $0) }
    }

    // Keep the original end and photo private until a return, timeout or transfer.
    private var deferredExit: Visit?
    public var awaitingReturn: Bool { deferredExit != nil }
    public var current: Visit? {
        guard var open = deferredExit else { return trackers.compactMap(\.current).first }
        open.end = nil
        open.reason = nil
        open.exitPhoto = nil
        return open
    }

    public var pendingEntry: (area: WatchArea, checks: Int)? {
        if let pendingMove { return (session.areas[pendingMove.index], Tracker.entryChecksRequired) }
        guard let i = trackers.firstIndex(where: { $0.entryChecks > 0 }) else { return nil }
        return (session.areas[i], trackers[i].entryChecks)
    }

    public var pendingExit: (area: WatchArea, checks: Int)? {
        guard let i = trackers.firstIndex(where: { $0.exitChecks > 0 }) else { return nil }
        return (session.areas[i], trackers[i].exitChecks)
    }

    public mutating func sample(area: WatchArea?, evidence: Evidence, at date: Date,
                                occupancy: VisitOccupancy? = nil, saveExitPhotos: Bool = true,
                                breakSeconds: Int = 0, photo: () -> Data) -> [Visit] {
        let move = pendingMove
        pendingMove = nil
        // A direct move shares the arrival photo with the preceding exit.
        var captured = move?.tracker.current.flatMap { $0.area.id == area?.id ? $0.photo : nil }
        func snapshot() -> Data {
            if let captured { return captured }
            let data = photo()
            captured = data
            return data
        }
        var changes: [Visit] = []
        // Resolve the old area first, regardless of layout order.
        let active = trackers.firstIndex(where: { $0.current != nil })
        var order = Array(trackers.indices)
        if let active { order.swapAt(0, active) }
        for i in order {
            let input: Evidence = area.map { $0.id == session.areas[i].id ? .on : .off } ?? evidence
            var arrival: Visit?
            if let move, move.index == i, changes.first?.reason == .exit {
                trackers[i] = move.tracker
                arrival = move.tracker.current
            }
            var next = trackers[i]
            let update = next.sample(input, at: date, occupancy: i == active ? occupancy : nil, photo: snapshot)
            if let active, active != i, trackers[active].current != nil, next.current != nil {
                pendingMove = (i, next)
                continue
            }
            trackers[i] = next
            // The departure check can already be the first check outside
            // the new area. Its two verified sightings still count.
            guard var visit = update ?? arrival else { continue }
            if saveExitPhotos, visit.reason == .exit {
                let image = snapshot()
                if !image.isEmpty { visit.exitPhoto = image }
            }
            changes.append(visit)
        }
        // A confirmed move always takes precedence over joining a break.
        if deferredExit == nil, changes.count == 1, let closed = changes.first,
           closed.end != nil, breakSeconds > 0 {
            deferredExit = changes.removeFirst()
        }
        if let closed = deferredExit, let end = closed.end {
            let withinLimit = date.timeIntervalSince(end) <= Double(min(180, breakSeconds))
            if !withinLimit || !changes.isEmpty {
                changes.insert(closed, at: 0)
                deferredExit = nil
            } else if area?.id == closed.area.id,
                      let i = session.areas.firstIndex(where: { $0.id == closed.area.id }) {
                deferredExit = nil
                return [trackers[i].resume(closed, at: date)]
            }
        }
        return changes
    }

    public mutating func finish(_ reason: EndReason, at date: Date) -> [Visit] {
        pendingMove = nil
        var closed = deferredExit.map { [$0] } ?? []
        deferredExit = nil
        for i in trackers.indices {
            if let visit = trackers[i].finish(reason, at: date) { closed.append(visit) }
        }
        return closed
    }
}
