import SwiftUI
import CouchWatch

struct NewSessionSetup: View {
    @Environment(\.dogPalette) private var palette
    @ObservedObject var monitor: Monitor
    let chooseDuration: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            if monitor.canTrack {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .top, spacing: 22) {
                        HomeVisitTracking(monitor: monitor)
                        Divider()
                        VStack(spacing: 10) {
                            SoundDetectionRows(monitor: monitor)
                        }
                    }
                    if monitor.hasSavedView {
                        Divider()
                        Text("Notify on entry").font(.headline)
                        LazyVGrid(columns: [GridItem(.flexible(), spacing: 44), GridItem(.flexible())], spacing: 10) {
                            ForEach(monitor.savedAreas) { area in
                                EntryAlertToggle(monitor: monitor, area: area)
                            }
                        }
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 24).padding(.vertical, 20)
                .background(palette.sidebar, in: RoundedRectangle(cornerRadius: 20))
                .overlay {
                    RoundedRectangle(cornerRadius: 20).strokeBorder(Color.primary.opacity(0.08))
                }
                if let issue = monitor.soundIssue {
                    Text(issue).font(.callout).foregroundStyle(.orange)
                }
                HStack(spacing: 12) {
                    if monitor.hasSavedView {
                        Button(action: chooseDuration) {
                            Label("Start monitoring", systemImage: "play.fill").frame(minWidth: 0, maxWidth: .infinity)
                        }
                        .buttonStyle(PrimaryButtonStyle(.primary, height: 44))
                        .disabled(!monitor.canPrepare)
                        Button(action: monitor.prepare) {
                            Label("Edit camera view", systemImage: "viewfinder").frame(minWidth: 0, maxWidth: .infinity)
                        }
                        .buttonStyle(PrimaryButtonStyle(.secondary, height: 44))
                        .disabled(!monitor.canPrepare)
                        .help("Preview the camera and adjust your saved areas.")
                    } else {
                        Button(action: monitor.prepare) {
                            Label("Prepare camera", systemImage: "video").frame(width: 200)
                        }
                        .buttonStyle(PrimaryButtonStyle(.primary))
                        .disabled(!monitor.canPrepare)
                        .help("Preview the camera and mark the areas to watch.")
                    }
                }
                .padding(.horizontal, 24)
            } else if monitor.loadingHistory {
                ProgressView("Opening Activity…").progressViewStyle(PawProgressStyle(size: 32))
            } else {
                Label("CouchWatch needs access to Activity to save your session.", systemImage: "exclamationmark.triangle")
                Button(action: monitor.retryHistory) {
                    Label("Retry opening Activity", systemImage: "arrow.clockwise")
                }
                .buttonStyle(PrimaryButtonStyle(.primary))
            }
        }
        .frame(maxWidth: 620)
    }
}

struct SessionDurationPicker: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dogPalette) private var palette
    @ObservedObject var monitor: Monitor
    @State private var minutes: Int
    @State private var useClock = false
    @State private var hour: Int
    @State private var minute: Int
    let start: (Monitor.SessionLength) -> Void

    init(monitor: Monitor, start: @escaping (Monitor.SessionLength) -> Void) {
        self.monitor = monitor
        self.start = start
        _minutes = State(initialValue: monitor.minutes)
        let end = Date().addingTimeInterval(Double(monitor.minutes * 60))
        let parts = WatchTimer.calendar.dateComponents([.hour, .minute], from: end)
        _hour = State(initialValue: parts.hour ?? 0)
        _minute = State(initialValue: parts.minute ?? 0)
    }

    var body: some View {
        VStack(spacing: 24) {
            Label("Session duration", systemImage: "clock")
                .font(.system(size: 21, weight: .bold, design: .rounded))
            DashboardSwitch(options: [false, true], selection: $useClock,
                            foreground: palette.onFill, highlight: palette.fill,
                            inactive: .primary, background: Color.primary.opacity(0.08)) { clock in
                Text(clock ? "Until…" : "Duration")
            }
            .frame(width: 222)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Session duration")
            if useClock {
                HStack(spacing: 8) {
                    Picker("Hour", selection: $hour) {
                        ForEach(0..<24, id: \.self) { Text(String(format: "%02d", $0)).tag($0) }
                    }
                    Text(":").font(.title2)
                    Picker("Minute", selection: $minute) {
                        ForEach(0..<60, id: \.self) { Text(String(format: "%02d", $0)).tag($0) }
                    }
                }
                .labelsHidden().controlSize(.large).monospacedDigit()
            } else {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 3), spacing: 12) {
                    ForEach(Monitor.durations, id: \.self) { value in
                        Button { minutes = value } label: {
                            Text(value < 60 ? "\(value) min" : value == 60 ? "1 hour" : "\(value / 60) hours")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(PrimaryButtonStyle(minutes == value ? .primary : .neutral))
                        .accessibilityAddTraits(minutes == value ? .isSelected : [])
                    }
                }
            }
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let now = context.date
                let end = useClock ? WatchTimer.nextStop(hour: hour, minute: minute, after: now)
                    : now.addingTimeInterval(Double(minutes * 60))
                VStack(spacing: 24) {
                    if let end {
                        let day = WatchTimer.calendar.isDate(now, inSameDayAs: end) ? "today" : "tomorrow"
                        Text("Ends \(day) at \(end.warsaw) · Warsaw time").foregroundStyle(.secondary)
                        if monitor.trackingEnabled && end.timeIntervalSince(now) <= 2 {
                            Text("There may be too little time to confirm a visit.").foregroundStyle(.orange)
                        }
                    } else {
                        Text("Choose a Warsaw time within the next six hours.").foregroundStyle(.orange)
                    }
                    HStack(spacing: 12) {
                        Button { dismiss() } label: {
                            Text("Cancel").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(PrimaryButtonStyle(.neutral))
                        .keyboardShortcut(.cancelAction)
                        Button {
                            if let end { start(useClock ? .until(end) : .minutes(minutes)) }
                        } label: {
                            Label("Start", systemImage: "play.fill").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(PrimaryButtonStyle(.primary))
                        .keyboardShortcut(.defaultAction)
                        .disabled(end == nil || !monitor.canPrepare || monitor.startingApprovedWatch ||
                                  (monitor.phase == .preparing && (!monitor.ready || !monitor.fresh)))
                    }
                }
            }
        }
        .padding(32).frame(width: 432)
        .background(palette.surface)
    }
}
