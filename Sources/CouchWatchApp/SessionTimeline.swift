import SwiftUI
import CouchWatch

extension Date {
    func inWarsaw(_ style: Date.FormatStyle) -> String {
        var format = style
        format.timeZone = TimeZone(identifier: "Europe/Warsaw")!
        return formatted(format)
    }
    var visitDay: String { inWarsaw(.dateTime.day().month(.abbreviated)) }
    var preciseTime: String { inWarsaw(.dateTime.hour().minute().second()) }
    var visitTime: String { visitDay + " · " + preciseTime }

    func rangeTime(duration: TimeInterval) -> String {
        duration < 300 ? preciseTime : warsaw
    }

    func sessionStamp(duration: TimeInterval) -> String {
        visitDay + " · " + rangeTime(duration: duration)
    }
}

extension WatchSession {
    var menuStamp: String { start.sessionStamp(duration: (end ?? .now).timeIntervalSince(start)) }
}

extension SessionReview.Event {
    var title: String {
        let area = visit.area.name
        if let movedFrom { return "Moved from \(movedFrom.name) to \(area)" }
        if !ending { return "Entered " + area }
        switch visit.reason {
        case .exit: return "Left " + area
        case .lost: return area + " · Last sighting"
        case nil: return area + " · Visit ended"
        case .interrupted: return area + " · Interrupted"
        case .paused: return area + " · Paused"
        case .stopped: return area + " · Watch ended"
        case .trackingOff: return area + " · Tracking turned off"
        }
    }
    var symbol: String {
        if movedFrom != nil { return "arrow.right" }
        if !ending { return "arrow.down.right" }
        switch visit.reason {
        case .lost: return "clock"
        case .exit: return "arrow.up.right"
        case .paused: return "pause.fill"
        case .stopped: return "stop.circle"
        case .trackingOff: return "pause.circle"
        case .interrupted, nil: return "clock.badge.exclamationmark"
        }
    }

    var outcomeLabel: String {
        if movedFrom != nil { return "Moved to " + visit.area.name }
        switch visit.reason {
        case .interrupted: return "Interrupted"
        case .paused: return "Paused"
        case .stopped: return "Watch ended"
        case .trackingOff: return "Tracking turned off"
        default: return title
        }
    }
}

extension SessionReview.Activity {
    var gapDuration: String? {
        gapBefore.map { $0 < 1 ? "<1s" : elapsed($0.rounded()) }
    }
}

extension SessionReview.Category {
    var percent: String {
        guard let fraction else { return "—" }
        if fraction > 0 && fraction < 0.01 { return "<1%" }
        return fraction.formatted(.percent.precision(.fractionLength(0)))
    }
}

struct EventImage: View {
    let event: SessionReview.Event
    @State private var cached: (String, NSImage)?

    var body: some View {
        ZStack {
            Color.black.opacity(0.15)
            if let cached, cached.0 == event.id {
                Image(nsImage: cached.1).resizable().scaledToFit()
            } else {
                Image(systemName: "photo.badge.exclamationmark").foregroundStyle(.secondary)
            }
        }
        .aspectRatio(16/9, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .task(id: event.id) {
            let data = try? await HistoryWorker().read { [event] in event.photo }
            guard !Task.isCancelled else { return }
            cached = data.flatMap { NSImage(data: $0) }.map { (event.id, $0) }
        }
    }
}

struct SessionTimeline: View {
    let monitor: Monitor
    @Environment(\.dogPalette) private var palette
    @State private var visits: [Visit] = []
    @State private var sessions: [WatchSession] = []
    @Binding var selection: UUID?
    @State private var showingSounds = false
    @State private var hovered: Date?
    @Binding var pinned: TimelineSelection?
    @State private var expanded: String?
    @State private var expandedBark: DogSound.Photo?
    @State private var deleting: Visit?

    @State private var deletingSession: WatchSession?
    @State private var sessionError: String?

    private var emptyHistory: some View {
        let hasArchive = !archived.isEmpty
        return VStack(spacing: 12) {
            Image(systemName: hasArchive ? "archivebox" : "clock.arrow.circlepath")
                .font(.system(size: 28, weight: .medium))
                .foregroundStyle(palette.accent)
                .frame(width: 68, height: 68)
                .background(palette.accent.opacity(0.10), in: Circle())
                .accessibilityHidden(true)
            Text(hasArchive ? "All sessions archived" : "No sessions yet")
                .font(.system(size: 20, weight: .bold, design: .rounded))
            Text(hasArchive ? "Archived sessions, photos and clips are deleted after 7 days." :
                    "Start monitoring in Camera to see visits, time by area and sound activity here.")
                .foregroundStyle(.secondary).multilineTextAlignment(.center)
                .lineSpacing(3).frame(maxWidth: 320)
            if hasArchive {
                Menu("Archived sessions") { archiveItems }
                    .fixedSize().controlSize(.large).padding(.top, 4)
            }
        }
    }

    private var recent: [WatchSession] { sessions.filter { !$0.archived } }
    private var archived: [WatchSession] { sessions.filter(\.archived) }
    private var watch: WatchSession? { sessions.first { $0.id == selection } ?? recent.first }

    var body: some View {
        TimelineView(.periodic(from: .now, by: watch?.end == nil && watch?.paused != true ? 1 : 60)) { context in
            VStack(alignment: .leading, spacing: 15) {
                if let watch {
                    review(SessionReview(watch, visits: visits, now: context.date))
                } else {
                    emptyHistory
                }
            }
            .padding(.horizontal, 22).padding(.top, 24).padding(.bottom, 16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: watch == nil ? .center : .topLeading)
            .background(palette.surface)
        }
        .onReceive(monitor.$visits) { updated in
            visits = updated
            if let expanded, !updated.contains(where: { expanded.hasPrefix($0.id.uuidString) }) { self.expanded = nil }
        }
        .onReceive(monitor.$allSessions) { updated in
            sessions = updated
            if let selection, !updated.contains(where: { $0.id == selection }) { self.selection = nil }
        }
        .onChange(of: watch?.id) { previous, _ in
            if previous != nil { pinned = nil }
            showingSounds = watch?.sounds.contains { pinned == .time($0.time) } == true
            hovered = nil
            expanded = nil
            expandedBark = nil
        }
        .alert("Delete this \(deleting?.area.name ?? "") visit and its photos?", isPresented: Binding(get: { deleting != nil },
            set: { if !$0 { deleting = nil } }), presenting: deleting) { visit in
            Button("Delete", role: .destructive) { monitor.remove(visit) }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Delete entire session?", isPresented: Binding(get: { deletingSession != nil },
            set: { if !$0 { deletingSession = nil } }), presenting: deletingSession) { session in
            Button("Delete session", role: .destructive) { update(session, action: .delete) }
            Button("Cancel", role: .cancel) {}
        } message: { session in
            Text("This permanently removes the session started on \(session.menuStamp) and all its visits, photos, sound events and clips.")
        }
        .alert("Couldn’t update session", isPresented: Binding(get: { sessionError != nil },
            set: { if !$0 { sessionError = nil } })) {
            Button("OK") {}
        } message: { Text(sessionError ?? "") }
    }

    private func update(_ session: WatchSession, action: History.SessionAction) {
        Task {
            do {
                try await monitor.updateSession(session.id, action: action)
                if action == .restore {
                    selection = monitor.sessions.first?.id == session.id ? nil : session.id
                } else {
                    selection = nil
                    pinned = nil
                }
            } catch { sessionError = error.localizedDescription }
        }
    }

    private var archiveItems: some View {
        ForEach(archived) { session in
            Button(session.menuStamp) { selection = session.id }
        }
    }

    private func sessionPicker(_ current: WatchSession) -> some View {
        Menu {
            if !recent.isEmpty {
                Button(recent.first?.end == nil ? "Current session" : "Latest session") { selection = nil }
                ForEach(recent.dropFirst()) { session in
                    Button(session.menuStamp) { selection = session.id }
                }
            }
            if !archived.isEmpty {
                Section("Archived") { archiveItems }
            }
        } label: {
            Label(current.archived ? "Archived session" : current.end == nil ? "Current session" : selection == nil ? "Latest session" : "Past session",
                  systemImage: current.archived ? "archivebox" : "clock.arrow.circlepath")
                .fontWeight(.semibold)
        }
        .menuStyle(.borderlessButton).fixedSize()
        .foregroundStyle(palette.accent)
        .padding(.horizontal, 12).frame(height: 32)
        .background(palette.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
    }

    private func sessionActions(_ session: WatchSession) -> some View {
        Menu {
            if session.archived {
                Button { update(session, action: .restore) } label: {
                    Label("Restore session", systemImage: "arrow.uturn.backward")
                }
                Text("Restored sessions stay visible for 24 hours.")
            } else {
                Button { update(session, action: .archive) } label: {
                    Label("Archive session", systemImage: "archivebox")
                }
                Text("Keep the session and photos for 7 days.")
            }
            Divider()
            Button(role: .destructive) { deletingSession = session } label: {
                Label("Delete session…", systemImage: "trash")
            }
        } label: {
            Image(systemName: "ellipsis.circle").font(.title3).frame(width: 28, height: 28)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .foregroundStyle(palette.accent)
        .accessibilityLabel("Session actions")
        .help("Session actions")
    }

    private func previewHeader(_ cursor: SessionReview.Cursor, time: Date, sounds: [DogSound]) -> some View {
        let inSounds = showingSounds && !sounds.isEmpty
        let sound = sounds.first { $0.time == time && (inSounds || $0.photo != nil) }
        let title = sound?.photo != nil && cursor.event == nil ? "Barking · Dog in view" :
            (sound.map { $0.kind.title + " · " } ?? "") + cursor.title
        let previous = inSounds ? sounds.last { $0.time < time }.map { TimelineSelection.time($0.time) }
                                : cursor.previous.map { .event($0.id) }
        let next = inSounds ? sounds.first { $0.time > time }.map { TimelineSelection.time($0.time) }
                            : cursor.next.map { .event($0.id) }
        return HStack {
            Text(title).font(.headline).lineLimit(1).minimumScaleFactor(0.8).help(title)
            Spacer()
            Text(time.preciseTime).monospacedDigit().foregroundStyle(.secondary)
            Button { pinned = previous } label: {
                Image(systemName: "chevron.left").frame(width: 22, height: 22)
            }
            .disabled(previous == nil).keyboardShortcut(.leftArrow, modifiers: [])
            .help(inSounds ? "Previous sound" : "Previous change")
            Button { pinned = next } label: {
                Image(systemName: "chevron.right").frame(width: 22, height: 22)
            }
            .disabled(next == nil).keyboardShortcut(.rightArrow, modifiers: [])
            .help(inSounds ? "Next sound" : "Next change")
            if !inSounds, sound == nil, let focus = cursor.event, focus.visit.end != nil {
                Button { deleting = focus.visit } label: {
                    Image(systemName: "trash").frame(width: 22, height: 22)
                }
                .tint(.secondary)
                .accessibilityLabel("Delete selected visit")
                .help("Delete " + focus.visit.area.name + " visit and photos…")
            }
        }
        .buttonStyle(.borderless)
        .tint(palette.accent)
    }

    @ViewBuilder private func review(_ report: SessionReview) -> some View {
        let chart = report.chart
        let events = report.events
        let position = hovered.map(TimelineSelection.time) ?? pinned
        let cursor = report.cursor(for: position)
        let focus = cursor.event
        HStack(spacing: 10) {
            sessionPicker(report.session)
            let end = report.session.paused ? "Paused" : report.session.end == nil ? "Now" : chart.end.rangeTime(duration: report.duration)
            Text(chart.start.sessionStamp(duration: report.duration) + " – " + end)
            Text("·  " + elapsed(report.activeDuration) + (report.pauses.isEmpty ? "" : " active")).fontWeight(.semibold)
            Spacer()
            Text(chart.intervals.count == 1 ? "1 visit  ·  Warsaw time" : "\(chart.intervals.count) visits  ·  Warsaw time")
                .foregroundStyle(.secondary)
            if report.session.end != nil { sessionActions(report.session) }
        }.monospacedDigit()
        let categories = report.visibleCategories
        let columns = max(1, min(4, categories.count))
        ScrollView(.horizontal, showsIndicators: true) {
            HStack(spacing: 12) {
                ForEach(categories) { stat in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 7) {
                            if let icon = stat.icon, let color = stat.color {
                                AreaMarker(icon: icon, color: color)
                            } else if let color = stat.color {
                                Circle().fill(Accent(color).color).frame(width: 10, height: 10)
                                    .overlay(Circle().strokeBorder(.primary.opacity(0.15)))
                            } else {
                                Image(systemName: "circle.dashed").foregroundStyle(.secondary)
                            }
                            Text(stat.name).fontWeight(.medium).lineLimit(1)
                        }
                        HStack(alignment: .firstTextBaseline) {
                            Text(elapsed(stat.seconds)).font(.title2.bold())
                            Spacer()
                            if !report.session.estimated { Text(stat.percent).font(.headline).foregroundStyle(.secondary) }
                        }.monospacedDigit()
                    }
                    .padding(14)
                    .containerRelativeFrame(.horizontal, count: columns, span: 1, spacing: 12)
                    .background(stat.color.map { Accent($0).color.opacity(0.13) } ?? palette.subtle,
                                in: RoundedRectangle(cornerRadius: 14))
                }
            }
        }.fixedSize(horizontal: false, vertical: true)
        SessionScrubber(monitor: monitor, report: report, cursor: cursor, hovered: $hovered, pinned: $pinned, showingSounds: $showingSounds)
            .zIndex(2)
        HStack(alignment: .top, spacing: 24) {
            VStack(alignment: .leading, spacing: 10) {
                if report.session.sounds.isEmpty {
                    Text("Activity").font(.headline)
                } else {
                    ActivityTabs(showingSounds: $showingSounds, visits: report.activity.count,
                                 sounds: report.session.sounds.count)
                    .onChange(of: showingSounds) { _, selected in
                        if selected, pinned == nil, let last = report.session.sounds.last { pinned = .time(last.time) }
                    }
                }
                if showingSounds && !report.session.sounds.isEmpty {
                    SoundList(sounds: report.session.sounds, monitor: monitor, pinned: $pinned).id(report.session.id)
                } else if events.isEmpty {
                    EmptyVisits()
                } else {
                    ScrollViewReader { reader in
                        ScrollView {
                            LazyVStack(spacing: 0) {
                                VisitRows(activity: report.activity, dogName: monitor.dogName, focus: focus?.id) { event in
                                    pinned = .event(event.id)
                                } remove: {
                                    deleting = $0
                                }
                            }
                        }
                        .onChange(of: focus?.visit.id, initial: true) { _, id in
                            if let id { reader.scrollTo(id, anchor: .center) }
                        }
                    }
                }
            }.frame(minWidth: 335, maxWidth: .infinity, alignment: .leading)
            if let time = cursor.time {
                VStack(alignment: .leading, spacing: 8) {
                    previewHeader(cursor, time: time, sounds: report.session.sounds)
                    if let photo = report.session.sounds.first(where: { $0.time == time })?.photo {
                        Button { expandedBark = photo } label: {
                            BarkImage(photo: photo, monitor: monitor).overlay(alignment: .bottomTrailing) {
                                Label("Barking · " + photo.time.preciseTime, systemImage: "waveform")
                                    .font(.caption.weight(.medium).monospacedDigit())
                                    .foregroundStyle(.white).padding(7).background(.black.opacity(0.65), in: Capsule()).padding(8)
                            }
                        }.buttonStyle(.plain).accessibilityLabel("Enlarge barking photo")
                        Text("Dog detected during this episode").font(.caption).foregroundStyle(.secondary)
                    } else if let focus {
                        let preview = focus.hasPhoto ? focus : (report.activity.first { $0.id == focus.visit.id }?.entry ?? focus)
                        Button { expanded = preview.id } label: {
                            EventImage(event: preview).overlay(alignment: .bottomTrailing) {
                                HStack(spacing: 6) {
                                    Text(preview.photoLabel).font(.caption.weight(.medium).monospacedDigit())
                                    Image(systemName: "arrow.up.left.and.arrow.down.right").font(.caption)
                                }
                                .foregroundStyle(.white).padding(7).background(.black.opacity(0.65), in: Capsule()).padding(8)
                            }
                        }.buttonStyle(.plain).accessibilityLabel("Enlarge " + preview.title + " photo")
                        Text(!focus.hasPhoto ? "No exit photo · Showing the entry photo for " + focus.visit.area.name :
                            showingSounds ? "Visit photo · Taken at a different check" :
                            "Photo from the confirming check · Time of first observation")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    } else {
                        VStack(spacing: 8) {
                            Image(systemName: "clock").font(.title2)
                            Text("No photo at this time").font(.callout)
                        }
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(palette.subtle, in: RoundedRectangle(cornerRadius: 10))
                    }
                }
                .frame(minWidth: 370, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }.frame(maxHeight: .infinity, alignment: .top)
        .sheet(item: $expandedBark) { photo in
            VStack {
                BarkImage(photo: photo, monitor: monitor).frame(width: 720)
                HStack {
                    Label("Barking · " + photo.time.visitTime, systemImage: "waveform")
                    Spacer()
                    Button("Done") { expandedBark = nil }.keyboardShortcut(.defaultAction)
                }
            }.padding()
        }
        .sheet(isPresented: Binding(get: { expanded != nil }, set: { if !$0 { expanded = nil } })) {
            if let event = events.first(where: { $0.id == expanded }) {
                VStack {
                    EventImage(event: event).frame(width: 720)
                    HStack {
                        Text(event.title + " · " + event.date.visitTime)
                        Spacer()
                        Button("Done") { expanded = nil }.keyboardShortcut(.defaultAction)
                    }
                }.padding()
            }
        }

    }
}

extension SessionReview.Event {
    var photoLabel: String {
        let kind = movedFrom != nil ? "Move" : ending ? "Exit" : "Entry"
        return kind + " · " + date.preciseTime
    }
}

extension SessionReview {
    struct Cursor {
        let time: Date?
        let event: Event?
        let title: String
        let previous: Event?
        let next: Event?
    }

    func cursor(for selection: TimelineSelection?) -> Cursor {
        if case .time(let date) = selection {
            let time = min(chart.end, max(chart.start, date))
            let photo = event(at: time)
            return Cursor(time: time, event: photo,
                          title: photo.map { $0.date == time ? $0.title : $0.visit.area.name } ?? locationLabel(at: time),
                          previous: events.last { $0.date < time }, next: events.first { $0.date > time })
        }
        let selected = events.firstIndex { selection == .event($0.id) } ?? events.indices.last
        guard let i = selected else {
            return Cursor(time: nil, event: nil, title: "", previous: nil, next: nil)
        }
        let item = events[i]
        return Cursor(time: item.date, event: item, title: item.title,
                      previous: i > 0 ? events[i - 1] : nil, next: i + 1 < events.count ? events[i + 1] : nil)
    }
}

private struct SessionScrubber: View {
    let monitor: Monitor
    let report: SessionReview
    let cursor: SessionReview.Cursor
    @Binding var hovered: Date?
    @Binding var pinned: TimelineSelection?
    @Environment(\.dogPalette) private var palette

    @Binding var showingSounds: Bool
    @State private var hoveredMarker: Date?
    @State private var dragging = false
    private var hasSounds: Bool { !report.session.sounds.isEmpty }
    private var trackHeight: CGFloat { hasSounds ? 70 : 38 }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            if hasSounds {
                VStack(alignment: .leading, spacing: 0) {
                    Label("Places", systemImage: "square.dashed").frame(height: 38)
                    Label("Sounds", systemImage: "waveform").frame(height: 32)
                }
                .font(.callout.weight(.medium)).foregroundStyle(.secondary)
                .fixedSize()
            }
            GeometryReader { proxy in
                let width = max(1, proxy.size.width)
                let markers = SoundMarker.layout(report.session.sounds, chart: report.chart, width: width)
                tracks(width: width, markers: markers)
            }
        }
        .frame(height: trackHeight + 20)
        .accessibilityLabel("Session timeline. Use the activity list to review changes.")
    }

    private func tracks(width: CGFloat, markers: [SoundMarker]) -> some View {
        let chart = report.chart
        let height = trackHeight
        func barShape(x: CGFloat, length: CGFloat, radius: CGFloat) -> UnevenRoundedRectangle {
            let left: CGFloat = x <= 0 ? 0 : radius
            let right: CGFloat = x + length >= width - 0.001 ? 0 : radius
            return UnevenRoundedRectangle(topLeadingRadius: left, bottomLeadingRadius: left,
                                          bottomTrailingRadius: right, topTrailingRadius: right)
        }
        return ZStack(alignment: .topLeading) {
            Rectangle().fill(palette.accent.opacity(0.09)).frame(height: 38)
            if hasSounds {
                Rectangle().fill(Color.primary.opacity(0.14)).frame(height: 2).offset(y: 53)
            }
            ForEach(0...4, id: \.self) { i in
                let fraction = Double(i) / 4
                let time = chart.tick(fraction)
                Rectangle().fill(Color.primary.opacity(0.12)).frame(width: 1, height: 38)
                    .offset(x: (width - 1) * fraction)
                if hasSounds {
                    Rectangle().fill(Color.primary.opacity(0.2)).frame(width: 1, height: 8)
                        .offset(x: (width - 1) * fraction, y: 50)
                }
                Text(time.rangeTime(duration: chart.duration))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    .frame(width: 84, alignment: i == 0 ? .leading : i == 4 ? .trailing : .center)
                    .offset(x: i == 0 ? 0 : i == 4 ? width - 84 : width * fraction - 42, y: height + 5)
            }
            ForEach(report.outside, id: \.start) { span in
                let x = width * chart.fraction(at: span.start)
                let w = width * chart.fraction(at: span.end) - x
                barShape(x: x, length: w, radius: 4)
                    .fill(Accent(SessionReview.outsideColor).color)
                    .frame(width: w, height: 26)
                    .offset(x: x, y: 6)
            }
            ForEach(chart.intervals) { item in
                let w = min(width, max(3, width * item.width))
                let x = min(width - w, width * item.offset)
                let shape = barShape(x: x, length: w, radius: 5)
                shape.fill(Accent(item.visit.area.color).color)
                    .overlay {
                        let selected = cursor.event?.visit.id == item.id
                        shape.strokeBorder(selected ? palette.accent : Color.primary.opacity(0.18),
                                          lineWidth: selected ? 2 : 1)
                    }
                    .frame(width: w, height: 26).offset(x: x, y: 6)
            }
            ForEach(report.pauses, id: \.start) { pause in
                let x = width * chart.fraction(at: pause.start)
                let inset = min(width, TimelineBadge.diameter) / 2
                TimelineBadge(symbol: "pause.fill", tint: palette.accent)
                    .position(x: min(width - inset, max(inset, x)), y: 19)
                    .help("Paused at " + pause.start.preciseTime + " · " + elapsed(pause.duration))
            }
            if let time = cursor.time {
                let x = width * chart.fraction(at: time)
                Rectangle().fill(palette.accent).frame(width: 2, height: height + 6).offset(x: x - 1, y: -4)
                Circle().fill(palette.accent).frame(width: 8, height: 8).offset(x: x - 4, y: -6)
            }
            ForEach(markers) { marker in
                let active = hoveredMarker == marker.id || marker.sounds.contains { pinned == .time($0.time) }
                SoundBadge(marker: marker, active: active)
                    .position(x: marker.x, y: 54)
            }
        }
        .frame(width: width, height: height + 20, alignment: .topLeading)
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            switch phase {
            case .active(let point):
                guard !dragging else { return }
                let marker = hit(point, markers)
                hoveredMarker = marker?.id
                hovered = marker?.next(after: pinned) ?? chart.tick(point.x / width)
            case .ended:
                hoveredMarker = nil
                hovered = nil
            }
        }
        .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
            dragging = true
            if abs(drag.translation.width) < 4, abs(drag.translation.height) < 4,
               let marker = hit(drag.location, markers) {
                hoveredMarker = marker.id
                hovered = marker.next(after: pinned)
            } else {
                hoveredMarker = nil
                hovered = chart.tick(drag.location.x / width)
            }
        }.onEnded { drag in
            dragging = false
            if abs(drag.translation.width) < 4, abs(drag.translation.height) < 4,
               let marker = hit(drag.location, markers) {
                pinned = .time(marker.next(after: pinned))
                showingSounds = true
            } else {
                pinned = .time(chart.tick(drag.location.x / width))
            }
            hoveredMarker = nil
            hovered = nil
        })
        .overlay(alignment: .bottomLeading) {
            if let hovered {
                let x = width * chart.fraction(at: hovered)
                VStack(alignment: .leading, spacing: 5) {
                    let group = markers.first(where: { $0.id == hoveredMarker })
                    if let marker = group {
                        ForEach(DogSound.Kind.allCases, id: \.self) { kind in
                            let count = marker.sounds.filter { $0.kind == kind }.count
                            if count > 0 {
                                HStack {
                                    Image(systemName: kind.symbol).frame(width: 16)
                                    Text(kind.title)
                                    Spacer()
                                    if count > 1 { Text("×\(count)") }
                                }
                                .font(.callout.bold()).foregroundStyle(kind.tint(palette))
                            }
                        }
                        if marker.sounds.count > 1 {
                            Text("Click to cycle through sounds").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    let photo = group?.firstPhoto(at: hovered)
                    HStack {
                        Text(photo != nil && cursor.event == nil ? "Dog in view" : cursor.title).lineLimit(1)
                        Spacer(minLength: 4)
                        Text(hovered.preciseTime).monospacedDigit().fixedSize()
                    }
                    .font(.callout.bold())
                    if let photo {
                        BarkImage(photo: photo, monitor: monitor).frame(width: 172)
                    } else if group == nil, let event = cursor.event, event.hasPhoto {
                        EventImage(event: event).frame(width: 172)
                    }
                }
                .padding(8).frame(width: 188)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 13))
                .shadow(color: .black.opacity(0.2), radius: 12, y: 5)
                .offset(x: min(max(0, x - 94), width - 188), y: -height - 32)
                .allowsHitTesting(false)
            }
        }
    }

    private func hit(_ point: CGPoint, _ markers: [SoundMarker]) -> SoundMarker? {
        guard abs(point.y - 54) <= 15 else { return nil }
        return markers.first { abs($0.x - point.x) <= 15 }
    }
}

private struct ActivityTabs: View {
    @Environment(\.dogPalette) private var palette
    @Binding var showingSounds: Bool
    let visits: Int
    let sounds: Int

    var body: some View {
        DashboardSwitch(options: [false, true], selection: $showingSounds,
                        foreground: palette.onFill, highlight: palette.fill,
                        inactive: .primary, background: Color.primary.opacity(0.08)) { sound in
            let count = sound ? sounds : visits
            HStack(spacing: 6) {
                Image(systemName: sound ? "waveform" : "pawprint.fill")
                Text(sound ? "Sounds" : "Visits")
                Text(count, format: .number)
                    .font(.caption.bold().monospacedDigit())
                    .padding(.horizontal, 5)
                    .frame(minWidth: 18, minHeight: 18)
                    .background((sound == showingSounds ? palette.onFill : Color.primary).opacity(0.12), in: Capsule())
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(sound ? "Sounds" : "Visits")
            .accessibilityValue(sound ? "\(count) \(count == 1 ? "episode" : "episodes")" : "\(count)")
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Activity")
    }
}

private struct EmptyVisits: View {
    @Environment(\.dogPalette) private var palette

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "pawprint.fill")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(palette.accent)
                .frame(width: 36, height: 36)
                .background(palette.accent.opacity(0.10), in: Circle())
                .accessibilityHidden(true)
            Text("No confirmed visits in this session.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.subtle, in: RoundedRectangle(cornerRadius: 14))
    }
}
