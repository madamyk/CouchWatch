import Foundation

/// A time axis fitted to the retained visits, with real gaps between events.
/// The optional session filter lets short visits be inspected on a finer scale.
public struct VisitTimeline {
    public struct Interval: Identifiable {
        public let visit: Visit
        public var id: UUID { visit.id }
        public let seconds: TimeInterval
        public let offset: Double
        public let width: Double
    }

    /// The chart uses active seconds. Timestamps on events and axis labels stay in wall time.
    private struct Axis {
        let start: Date
        let end: Date
        let pauses: [DateInterval]
        let duration: TimeInterval

        init(start: Date, end: Date, pauses: [WatchSession.Pause]) {
            self.start = start
            self.end = end
            self.pauses = pauses.map { pause in
                DateInterval(start: pause.start, end: max(pause.start, min(pause.end ?? end, end)))
            }
            duration = max(0, end.timeIntervalSince(start) - self.pauses.reduce(0) { $0 + $1.duration })
        }

        func elapsed(at date: Date) -> TimeInterval {
            let time = min(date, end)
            var seconds = time.timeIntervalSince(start)
            for pause in pauses {
                if pause.start >= time { break }
                seconds -= min(pause.end, time).timeIntervalSince(pause.start)
            }
            return max(0, seconds)
        }
    }

    private let axis: Axis
    public var start: Date { axis.start }
    public var end: Date { axis.end }
    public var duration: TimeInterval { axis.duration }
    public func fraction(at time: Date) -> Double {
        axis.elapsed(at: time) / max(0.001, duration)
    }
    public let intervals: [Interval]
    public let sessions: [(id: UUID, first: Date)]
    public let total: TimeInterval
    public let longest: TimeInterval

    public init(visits: [Visit], now: Date, session: UUID? = nil, window: WatchSession? = nil) {
        let session = window?.id ?? session
        let retained = visits.filter {
            $0.start <= now && $0.visible(at: now)
        }.sorted { $0.start < $1.start }
        var seen = Set<UUID>()
        sessions = retained.compactMap { seen.insert($0.session).inserted ? ($0.session, $0.start) : nil }.reversed()
        let filtered = retained.filter { session == nil || $0.session == session }
        let first = filtered.first?.start ?? now
        let last: Date
        if let window {
            let pausedAt = window.paused ? window.pauses.last?.start : nil
            last = max(window.start, window.end ?? pausedAt ?? now)
        } else {
            last = filtered.map { min($0.end ?? now, now) }.max() ?? now
        }
        let origin = window?.start ?? last.addingTimeInterval(-max(60, last.timeIntervalSince(first)))
        let axis = Axis(start: origin, end: last, pauses: window?.pauses ?? [])
        self.axis = axis
        let span = max(0.001, axis.duration)
        intervals = filtered.map { visit in
            let offset = axis.elapsed(at: visit.start)
            let length = max(0, axis.elapsed(at: visit.end ?? now) - offset)
            return Interval(visit: visit, seconds: length, offset: offset / span, width: length / span)
        }
        total = intervals.reduce(0) { $0 + $1.seconds }
        longest = intervals.map(\.seconds).max() ?? 0
    }

    public func tick(_ fraction: Double) -> Date {
        var time = start.addingTimeInterval(duration * min(1, max(0, fraction)))
        for pause in axis.pauses {
            // At a break, jump to the next recorded instant if monitoring continued.
            if time < pause.start || pause.end >= end { break }
            time.addTimeInterval(pause.duration)
        }
        return min(time, end)
    }
}

public struct SessionReview {
    public struct Event: Identifiable {
        public let visit: Visit
        public let ending: Bool
        public fileprivate(set) var movedFrom: WatchArea? = nil
        public var id: String { visit.id.uuidString + (ending ? "-end" : "-start") }
        public var date: Date { ending ? visit.end ?? visit.lastSeen : visit.start }
        public var hasPhoto: Bool { !ending || visit.hasExitPhoto }
        public var photo: Data? { ending ? visit.exitPhoto : visit.photo }
    }

    /// One row per visit. A direct move is both the outcome of the old
    /// visit and the beginning of the next, with one shared event ID.
    public struct Activity: Identifiable {
        public let entry: Event
        public let outcome: Event?
        public let interval: VisitTimeline.Interval
        /// Time between recorded visits, not proof the dog stayed outside.
        public let gapBefore: TimeInterval?
        // The transfer event belongs to the next visit. Offer it as an exit
        // only if the previous visit actually saved that frame.
        public var exitPhotoEvent: Event? {
            guard entry.visit.hasExitPhoto else { return nil }
            return outcome
        }
        public var id: UUID { interval.id }
    }

    public struct Summary: Identifiable {
        public let area: WatchArea
        public let seconds: TimeInterval
        public let fraction: Double?
        public var id: UUID { area.id }
    }

    public struct Category: Identifiable {
        public let id: String
        public let name: String
        public let color: Int?
        public let icon: AreaIcon?
        public let seconds: TimeInterval
        public let fraction: Double?
    }

    public static let outsideColor = 0x88A8E8
    public let outside: [DateInterval]
    public let breakdown: [Category]
    /// Keep every category for accounting, but omit buckets that display as zero seconds.
    public var visibleCategories: [Category] { breakdown.filter { $0.seconds >= 1 } }
    public let pauses: [DateInterval]
    public var activeDuration: TimeInterval { chart.duration }

    public func locationLabel(at time: Date) -> String {
        if pauses.contains(where: { $0.start <= time && time < $0.end }) { return "Paused" }
        guard session.outside != nil else { return "No recorded visit" }
        return outside.contains { $0.start <= time && time < $0.end } ? "Other place" : "Not detected"
    }

    // Visit times are backdated after confirmation. Subtract their final
    // ranges so brief outside readings during a visit never count twice.
    private static func outsideSpans(_ recorded: [DateInterval], chart: VisitTimeline) -> [DateInterval] {
        var spans: [DateInterval] = []
        var index = 0
        for sample in recorded {
            var start = max(sample.start, chart.start)
            let end = min(sample.end, chart.end)
            while index < chart.intervals.count && start < end {
                let visit = chart.intervals[index].visit
                if visit.start >= end { break }
                if start < visit.start { spans.append(DateInterval(start: start, end: visit.start)) }
                let until = visit.end ?? chart.end
                start = max(start, until)
                if until > end { break }
                index += 1
            }
            if start < end { spans.append(DateInterval(start: start, end: end)) }
        }
        return spans
    }

    public let session: WatchSession
    public let chart: VisitTimeline
    public let events: [Event]
    public let activity: [Activity]
    public let summaries: [Summary]
    public var duration: TimeInterval { chart.end.timeIntervalSince(chart.start) }

    public init(_ session: WatchSession, visits: [Visit], now: Date) {
        self.session = session
        let chart = VisitTimeline(visits: visits, now: now, window: session)
        self.chart = chart
        let pauses = session.pauses.map { pause in
            DateInterval(start: pause.start, end: max(pause.start, min(pause.end ?? now, session.end ?? now)))
        }
        self.pauses = pauses
        let span = chart.duration
        let grouped = Dictionary(grouping: chart.intervals, by: { $0.visit.area.id })
        summaries = session.areas.map { area in
            let seconds = (grouped[area.id] ?? []).reduce(0) { $0 + $1.seconds }
            let fraction = session.estimated || span <= 0 ? nil : min(1, seconds / span)
            return Summary(area: area, seconds: seconds, fraction: fraction)
        }
        outside = Self.outsideSpans(session.outside ?? [], chart: chart)
        var categories = summaries.map {
            Category(id: $0.id.uuidString, name: $0.area.name, color: $0.area.color, icon: $0.area.icon, seconds: $0.seconds, fraction: $0.fraction)
        }
        if !session.estimated {
            let other = outside.reduce(0) { $0 + $1.duration }
            let missing = max(0, span - chart.total - other)
            if session.outside != nil {
                categories.append(Category(id: "outside", name: "Other place", color: Self.outsideColor, icon: nil,
                                           seconds: other, fraction: span > 0 ? other / span : 0))
            }
            categories.append(Category(id: "unknown", name: session.outside == nil ? "Other time" : "Not detected",
                                       color: nil, icon: nil, seconds: missing, fraction: span > 0 ? missing / span : 0))
        }
        breakdown = categories
        var rows: [Activity] = []
        var changes: [Event] = []
        var move: Event?
        for (index, item) in chart.intervals.enumerated() {
            let visit = item.visit
            let entry = move ?? Event(visit: visit, ending: false)
            changes.append(entry)
            move = nil
            var outcome: Event?
            if let end = visit.end {
                // Both trackers backdate to the same observation on a
                // confirmed transfer. Never infer a move across a gap.
                if visit.reason == .exit, let next = chart.intervals.dropFirst(index + 1).first?.visit,
                   next.start == end, next.area.id != visit.area.id {
                    move = Event(visit: next, ending: false, movedFrom: visit.area)
                    outcome = move
                } else {
                    let exit = Event(visit: visit, ending: true)
                    changes.append(exit)
                    outcome = exit
                }
            }
            let gap = rows.last?.entry.visit.end.map { end in
                // A camera pause gives us no evidence that the dog went away.
                pauses.contains { $0.start < visit.start && $0.end > end } ? 0 : visit.start.timeIntervalSince(end)
            } ?? 0
            rows.append(Activity(entry: entry, outcome: outcome, interval: item,
                                 gapBefore: gap > 0 ? gap : nil))
        }
        activity = rows
        events = changes
    }

    /// Keep the cursor independent from the discrete photos. A gap never
    /// borrows a photo from a neighboring visit.
    public func event(at time: Date) -> Event? {
        guard time >= chart.start, time <= chart.end,
              let row = activity.last(where: { $0.entry.date <= time }) else { return nil }
        guard let end = row.entry.visit.end else { return row.entry }
        guard time <= end else { return nil }
        if time == end { return row.outcome }
        if let exit = row.exitPhotoEvent, exit.ending,
           end.timeIntervalSince(time) < time.timeIntervalSince(row.entry.date) {
            return exit
        }
        return row.entry
    }
}
