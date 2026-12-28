import SwiftUI
import CouchWatch

struct DashboardSidebar: View {
    @Environment(\.dogPalette) private var palette
    @ObservedObject var monitor: Monitor
    let showSettings: Bool
    @Binding var selected: String?
    @Binding var pendingDelete: Visit?
    let reviewLatest: (String?) -> Void

    private var preparing: Bool { monitor.phase == .preparing && !monitor.startingApprovedWatch }
    var body: some View {
        VStack(spacing: 0) {
            tracking
            Divider().padding(.vertical, 14)
            if showSettings {
                ScrollView {
                    CouchWatchSettings(monitor: monitor).padding(.bottom, 16)
                }
                .scrollIndicators(.automatic)
            } else if preparing {
                SoundDetectionSettings(monitor: monitor)
                if monitor.trackingEnabled {
                    Divider().padding(.vertical, 14)
                    AreaEditor(monitor: monitor)
                } else {
                    Spacer()
                }
            } else {
                if monitor.phase == .armed || (monitor.paused && monitor.phase == .idle) {
                    SoundDetectionSettings(monitor: monitor)
                    Divider().padding(.vertical, 14)
                }
                visits
            }
        }
        .padding(.horizontal, 20).padding(.top, 16)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(palette.sidebar)
    }

    private var tracking: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle(isOn: $monitor.trackingEnabled) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Track visits").font(.system(size: 15, weight: .semibold))
                    if monitor.trackingEnabled && !showSettings && (preparing || monitor.phase == .armed || monitor.paused) {
                        Text(preparing ? "Check interval · Saved for future watches" : "Check interval")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text(monitor.trackingEnabled ? "Every \(monitor.detectionInterval.rawValue) seconds" :
                                "Camera only · No visit photos")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            .toggleStyle(.switch).tint(palette.accent)
            .disabled(monitor.startingApprovedWatch || (!monitor.canTrack && !monitor.trackingEnabled))
            if (preparing || monitor.phase == .armed || monitor.paused) && !showSettings && monitor.trackingEnabled && !monitor.startingApprovedWatch {
                DetectionIntervalPicker(monitor: monitor)
            }
            if monitor.trackingEnabled && (monitor.watchLength(at: Date()) ?? 0) <= Double(monitor.detectionInterval.rawValue * 2)
                && monitor.phase != .armed && monitor.standby == nil {
                Text("Choose a longer watch or shorter interval to allow three checks.")
                    .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder private var visits: some View {
        HStack {
            Text(monitor.phase == .armed || monitor.paused ? "Current session" : "Latest session").font(.system(size: 15, weight: .semibold))
            Spacer()
            if !monitor.sessions.isEmpty {
                Button { reviewLatest(nil) } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .foregroundStyle(palette.accent).frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Review latest session").help("Review latest session in History")
            }
        }
        if let latest = monitor.sessions.first {
            let report = SessionReview(latest, visits: monitor.visits, now: Date())
            HStack {
                Text(latest.start.visitTime)
                Spacer()
                if !latest.estimated { Text(elapsed(report.activeDuration)).monospacedDigit() }
            }.font(.callout).foregroundStyle(.secondary).padding(.vertical, 8)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(report.breakdown) { stat in
                        HStack(spacing: 7) {
                            if let color = stat.color {
                                Circle().fill(Accent(color).color).frame(width: 9, height: 9)
                                    .overlay(Circle().strokeBorder(.primary.opacity(0.18)))
                            } else {
                                Image(systemName: "circle.dashed").font(.caption2).foregroundStyle(.secondary)
                            }
                            Text(stat.name).lineLimit(1)
                            Spacer()
                            Text(elapsed(stat.seconds)).foregroundStyle(.secondary)
                            if stat.fraction != nil { Text(stat.percent).fontWeight(.semibold).frame(minWidth: 42, alignment: .trailing) }
                        }.monospacedDigit().padding(.vertical, 5)
                    }
                    ForEach(DogSound.Kind.allCases, id: \.self) { kind in
                        let events = latest.sounds.filter { $0.kind == kind }
                        if let last = events.last {
                            HStack {
                                Label("\(kind.title) · \(events.count) \(events.count == 1 ? "episode" : "episodes")", systemImage: kind.symbol)
                                    .foregroundStyle(kind.tint(palette))
                                Spacer()
                                Text(last.time.preciseTime).monospacedDigit().foregroundStyle(.secondary)
                            }.padding(.vertical, 5)
                        }
                    }
                    Divider().padding(.vertical, 12)
                    if let sighting = monitor.sighting {
                        sightingRow(sighting).padding(.bottom, 10)
                    } else if monitor.dog != nil, monitor.areaMatch.evidence == .off {
                        outsideRow(monitor.areaMatch).padding(.bottom, 10)
                    } else if report.events.isEmpty {
                        empty
                    }
                    VisitRows(activity: report.activity, dogName: monitor.dogName, focus: nil, compact: true) { event in
                        if !event.ending { selected = event.id }
                        else { reviewLatest(event.id) }
                    } remove: {
                        pendingDelete = $0
                    }
                }
            }
        } else {
            empty
        }
        Divider()
        Label("Photos kept 24h · Archives 7 days", systemImage: "lock")
            .font(.callout).foregroundStyle(.secondary).padding(.vertical, 16)
    }

    private func outsideRow(_ match: WatchArea.Location) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Label(monitor.exitProgress ?? "Outside marked areas", systemImage: "viewfinder")
                .fontWeight(.semibold).fixedSize(horizontal: false, vertical: true)
            Text(match.best.map { "\(match.percent)% in \($0.name) · Needs 50%" } ?? "0% overlap · Needs 50% in one area")
                .font(.callout).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(palette.subtle, in: RoundedRectangle(cornerRadius: 12))
    }

    private func sightingRow(_ sighting: Monitor.Sighting) -> some View {
        let color = Accent(sighting.area.color).color
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 7) {
                Circle().fill(color).frame(width: 9, height: 9)
                    .overlay(Circle().strokeBorder(.primary.opacity(0.18)))
                Text(sighting.area.name).fontWeight(.semibold).lineLimit(1)
                if let score = sighting.dogScore {
                    Text("Dog \(score.formatted(.percent.precision(.fractionLength(1))))")
                        .font(.caption.weight(.medium).monospacedDigit()).fixedSize()
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(color.opacity(0.15), in: Capsule())
                        .help("Vision’s dog label score for this sighting")
                }
                Spacer()
                Text(sighting.date.preciseTime).font(.callout).monospacedDigit().foregroundStyle(.secondary)
            }
            HStack {
                Text(sighting.pending ? "Confirming visit" : "Previous sighting · Reset")
                    .foregroundStyle(.secondary)
                Spacer()
                Text(sighting.progress).monospacedDigit().fontWeight(.medium)
            }.font(.callout)
            if sighting.pending {
                if let exit = monitor.exitProgress {
                    Text(exit).font(.callout).foregroundStyle(.secondary)
                }
                HStack(spacing: 4) {
                    ForEach(0..<Tracker.requiredChecks, id: \.self) { i in
                        Capsule().fill(i < sighting.checks ? color : Color.primary.opacity(0.12)).frame(height: 3)
                    }
                }
            }
        }
        .padding(12)
        .background(color.opacity(sighting.pending ? 0.12 : 0.06), in: RoundedRectangle(cornerRadius: 12))
    }

    private var empty: some View {
        VStack(spacing: 10) {
            Image(systemName: "clock.arrow.circlepath")
                .font(.system(size: 24, weight: .light)).foregroundStyle(palette.accent)
                .frame(width: 52, height: 52).background(palette.accent.opacity(0.075), in: Circle())
            Text("No visits yet").font(.headline)
            if !monitor.trackingEnabled {
                Text("Turn on tracking to log visits.").font(.callout).foregroundStyle(.secondary)
            }
        }.padding(.vertical, 20).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Each row owns the two halves of its connector so the line follows
/// variable row heights and stays continuous when the list scrolls.
struct VisitRows: View {
    @Environment(\.dogPalette) private var palette
    let activity: [SessionReview.Activity]
    let dogName: String
    private static let walkingDog = Bundle(for: CouchWatchDelegate.self)
        .url(forResource: "walking-dog", withExtension: "svg", subdirectory: "Web")
        .flatMap { NSImage(contentsOf: $0) }

    let focus: String?
    var compact = false
    let select: (SessionReview.Event) -> Void
    let remove: (Visit) -> Void

    var body: some View {
        let name = dogName.trimmingCharacters(in: .whitespacesAndNewlines)
        ForEach(activity.reversed()) { row in
            let line = Color.primary.opacity(0.18)
            let inset: CGFloat = compact ? 20 : 26
            VStack(alignment: .leading, spacing: 0) {
                VisitRow(row: row, focus: focus, compact: compact, select: select) {
                    remove(row.entry.visit)
                }
                .padding(.leading, inset)
                .padding(.vertical, 4)
                .overlay(alignment: .leading) {
                    VStack(spacing: 0) {
                        Rectangle().fill(row.id == activity.last?.id ? .clear : line).frame(width: 2)
                        dot(row.entry.visit.area, size: 11)
                        Rectangle().fill(row.id == activity.first?.id ? .clear : line).frame(width: 2)
                    }
                    .frame(width: 14)
                    .accessibilityHidden(true)
                    .allowsHitTesting(false)
                }
                if let from = row.entry.movedFrom {
                    Button { select(row.entry) } label: {
                        HStack(spacing: 6) {
                            dot(from)
                            Text(from.name)
                            Text("to").foregroundStyle(.secondary).fixedSize()
                            dot(row.entry.visit.area)
                            Text(row.entry.visit.area.name)
                        }
                        .lineLimit(1).font(.callout.weight(.semibold))
                        .padding(.vertical, 5).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(row.entry.title)
                    .help(row.entry.title + " · " + row.entry.date.preciseTime)
                    .padding(.leading, inset + 10)
                    .overlay(alignment: .leading) { marker(move: true, line: line) }
                } else if let duration = row.gapDuration {
                    HStack(spacing: 4) {
                        if !name.isEmpty {
                            Text(name).fontWeight(.medium).foregroundStyle(.primary.opacity(0.86))
                        }
                        Text(name.isEmpty ? "Away for" : "away for").foregroundStyle(.secondary).fixedSize()
                        Text(duration).fontWeight(.semibold).monospacedDigit().fixedSize()
                    }
                    .font(.callout).lineLimit(1)
                    .accessibilityElement(children: .combine)
                    .padding(.leading, inset + 10).padding(.vertical, 5)
                    .overlay(alignment: .leading) { marker(move: false, line: line) }
                }
            }
            .id(row.id)
        }
    }

    private func marker(move: Bool, line: Color) -> some View {
        VStack(spacing: 0) {
            Rectangle().fill(line).frame(width: 2)
            if move {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(palette.accent).fixedSize()
            } else {
                (Self.walkingDog.map { Image(nsImage: $0) } ?? Image(systemName: "dog.fill"))
                    .renderingMode(.template).resizable().scaledToFit()
                    .frame(width: 19, height: 15).padding(.vertical, 2)
                    .foregroundStyle(.secondary).fixedSize()
            }
            Rectangle().fill(line).frame(width: 2)
        }
        .frame(width: 14)
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }

    private func dot(_ area: WatchArea, size: CGFloat = 8) -> some View {
        Circle().fill(Accent(area.color).color)
            .overlay(Circle().strokeBorder(.primary.opacity(0.15)))
            .frame(width: size, height: size)
    }
}

private struct VisitRow: View {
    let row: SessionReview.Activity
    let focus: String?
    var compact = false
    let select: (SessionReview.Event) -> Void
    let remove: () -> Void
    @Environment(\.dogPalette) private var palette
    @State private var over = false

    private var visit: Visit { row.entry.visit }
    private var selected: Bool {
        focus == row.entry.id || (row.outcome?.ending == true && focus == row.outcome?.id)
    }

    var body: some View {
        let end = visit.end?.preciseTime ?? "Now"
        HStack(spacing: compact ? 9 : 12) {
            VStack(alignment: .leading, spacing: 4) {
                Button { select(row.entry) } label: {
                    HStack(spacing: 6) {
                        Text(visit.area.name).fontWeight(.semibold).lineLimit(1)
                        Text(elapsed(row.interval.seconds)).font(.callout.weight(.medium))
                            .monospacedDigit().foregroundStyle(.secondary).fixedSize()
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }
                .help(row.entry.title + " · " + visit.start.preciseTime)
                let timeEvent = visit.reason == .lost ? row.outcome ?? row.entry : row.entry
                Button { select(timeEvent) } label: {
                    Text(visit.start.preciseTime + " – " + end)
                        .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                        .lineLimit(1).minimumScaleFactor(0.85)
                        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }
                .help(timeEvent.title + " · " + timeEvent.date.preciseTime)
                if let outcome = row.outcome, outcome.ending && visit.reason != .lost {
                    Button { select(outcome) } label: {
                        HStack(spacing: 5) {
                            Image(systemName: outcome.symbol).font(.caption.weight(.medium))
                            Text(outcome.outcomeLabel).lineLimit(1)
                        }
                        .font(.callout.weight(.medium))
                        .foregroundStyle(focus == outcome.id ? palette.accent : Color.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }
                    .help(outcome.title + " · " + outcome.date.preciseTime)
                } else if row.outcome == nil {
                    Label("In progress", systemImage: "waveform").font(.callout.weight(.medium))
                        .foregroundStyle(palette.accent)
                }
            }
            if !compact, let exit = row.exitPhotoEvent {
                HStack(spacing: 7) {
                    thumbnail(row.entry, width: 61, label: "Entry")
                    thumbnail(exit, width: 61, label: "Exit")
                }
            } else {
                thumbnail(row.entry, width: compact ? 67 : 80)
            }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(selected ? palette.accent.opacity(0.12) : palette.subtle.opacity(over ? 1 : 0.58),
                    in: RoundedRectangle(cornerRadius: 12))
        .onHover { over = $0 }
        .contextMenu {
            if visit.end != nil { Button("Delete visit and photos…", role: .destructive, action: remove) }
        }
    }

    private func thumbnail(_ event: SessionReview.Event, width: CGFloat, label: String? = nil) -> some View {
        Button { select(event) } label: {
            VStack(spacing: 3) {
                EventImage(event: event).frame(width: width)
                    .overlay {
                        if focus == event.id {
                            RoundedRectangle(cornerRadius: 10).strokeBorder(palette.accent, lineWidth: 2)
                        }
                    }
                if let label {
                    Text(label).font(.caption.weight(.medium))
                        .foregroundStyle(focus == event.id ? palette.accent : Color.secondary)
                }
            }
        }
        .accessibilityLabel(event.title + " photo")
        .help(event.title + " · " + event.date.preciseTime)
    }
}
