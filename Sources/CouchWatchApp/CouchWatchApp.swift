import SwiftUI
import CouchWatch

@main struct CouchWatchApp: App {
    @NSApplicationDelegateAdaptor(CouchWatchDelegate.self) private var delegate
    @StateObject private var monitor = Monitor()
    @State private var navigation = DashboardNavigation()
    #if DEBUG
    @State private var previewPhone = false
    #endif
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        Window("CouchWatch", id:"watch") {
            Dashboard(monitor: monitor, navigation: $navigation)
                #if DEBUG
                .sheet(isPresented: $previewPhone) { PhonePreview() }
                #endif
                .sheet(isPresented: $monitor.showingLogs) { DebugLogView(closeUps: monitor.closeUps) }
                .modifier(CameraWindowStyle())
                .task { await monitor.remote.resumeIfRequested() }
                .onAppear { delegate.showDashboard = { openWindow(id: "watch") } }
                .onDisappear { if monitor.phase == .preparing && !monitor.startingApprovedWatch { monitor.stop() } }
                .onReceive(NotificationCenter.default.publisher(for:NSApplication.willTerminateNotification)) { _ in
                    monitor.stop()
                }
                .onReceive(NSWorkspace.shared.notificationCenter.publisher(for:NSWorkspace.didWakeNotification)) { _ in
                    monitor.tick()
                }
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 1040, height: 640)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("Settings…", action: showSettings).keyboardShortcut(",", modifiers: .command)
            }
            #if DEBUG
            CommandMenu("Developer") {
                developerActions
            }
            #endif
            CommandGroup(after: .toolbar) {
                Button("Camera") { show(.camera) }.keyboardShortcut("1")
                Button("History") { show(.timeline) }.keyboardShortcut("2")
                Button("Show Logs…", action: showLogs).keyboardShortcut("l", modifiers: [.command, .option])
            }
        }

        MenuBarExtra {
            Button("Show CouchWatch") { show(.camera) }
            Button("History") { show(.timeline) }
            Button("Settings…", action: showSettings)
            Button("Show Logs…", action: showLogs)
            #if DEBUG
            Menu("Developer") { developerActions }
            #endif
            if monitor.standby != nil {
                if monitor.paused && monitor.phase == .idle {
                    Button("Resume monitoring") { monitor.resumeOnMac() }.disabled(!monitor.canPrepare)
                }
                Button(monitor.paused ? "End session" : "End standby") { monitor.stop() }
            } else if monitor.phase != .idle {
                Text(monitor.phase == .armed ? "Watching until \(Date().addingTimeInterval(Double(monitor.countdown)).warsaw)" : "Setting up")
                if monitor.phase == .armed {
                    Button("Pause") { monitor.pause() }
                }
                Button("Stop camera") { monitor.stop() }
            }
            Divider()
            Button("Quit CouchWatch") { monitor.stop(); NSApp.terminate(nil) }
        } label: {
            Label("CouchWatch",systemImage:monitor.standby != nil ? "iphone.radiowaves.left.and.right" : monitor.phase == .idle ? "pawprint" : "pawprint.fill")
        }
    }

    #if DEBUG
    @ViewBuilder private var developerActions: some View {
        Button("Preview iPhone Dashboard…") {
            openWindow(id: "watch")
            NSApp.activate(ignoringOtherApps: true)
            previewPhone = true
        }.keyboardShortcut("p", modifiers: [.command, .option])
        Button("Show Logs…", action: showLogs)
    }
    #endif

    private func showLogs() {
        openWindow(id: "watch")
        NSApp.activate(ignoringOtherApps: true)
        monitor.showingLogs = true
    }

    private func showSettings() {
        show(.settings)
    }

    private func show(_ page: DashboardPage) {
        navigation.page = page
        openWindow(id: "watch")
        NSApp.activate(ignoringOtherApps: true)
    }
}

enum DashboardPage: String, CaseIterable {
    case camera = "Camera"
    case timeline = "History"
    case settings = "Settings"

    var icon: String {
        switch self {
        case .camera: return "video"
        case .timeline: return "chart.bar.xaxis"
        case .settings: return "slider.horizontal.3"
        }
    }

    var shortcut: String {
        switch self {
        case .camera: return "⌘1"
        case .timeline: return "⌘2"
        case .settings: return "⌘,"
        }
    }
}

enum TimelineSelection: Equatable {
    case event(String)
    case time(Date)
}

struct DashboardNavigation {
    var page: DashboardPage = .camera
    var session: UUID?
    var playhead: TimelineSelection?

    mutating func reviewLatest(event: String? = nil) {
        session = nil
        playhead = event.map(TimelineSelection.event)
        page = .timeline
    }
}

struct Dashboard: View {
    @Environment(\.dogPalette) private var palette
    @ObservedObject var monitor: Monitor
    @Binding var navigation: DashboardNavigation
    @State private var selected: String?
    @State private var pendingDelete: Visit?
    @State private var phoneSetup = false
    @State private var remindBeforeStart = false
    @State private var choosingStopTime = false
    @State private var setupHint: String?
    private var standbyHint: String {
        PhoneSetupProgress(monitor.remote).readyForCheckIns
            ? "Start, pause and resume from your iPhone until the deadline."
            : "Set up your iPhone first to start a watch remotely."
    }
    private var startHint: String {
        monitor.trackingEnabled ? "Track visits now until the selected end time." :
            "Start now without tracking visits or saving visit photos."
    }
    @AppStorage("mirrorPreview") private var mirrorPreview = true

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            switch navigation.page {
            case .camera, .settings:
                camera
            case .timeline:
                SessionTimeline(monitor: monitor, selection: $navigation.session, pinned: $navigation.playhead)
            }
        }
        .background(palette.surface)
        .onChange(of: monitor.phase) { _, phase in
            if phase != .preparing { remindBeforeStart = false; setupHint = nil }
            if phase == .preparing && !monitor.startingApprovedWatch { navigation.page = .camera }
            if phase == .armed {
                navigation.session = nil
                navigation.playhead = nil
            }
        }
        .frame(minWidth: 910, minHeight: 560)
        .sheet(isPresented: $choosingStopTime) {
            StopTimePicker(initial: monitor.stopAt ?? Date().addingTimeInterval(Double(monitor.minutes * 60))) {
                monitor.stopAt = $0
            }
        }
        .sheet(isPresented: $phoneSetup) { PhoneSetup(remote: monitor.remote) }
        .alert("Microphone access needed", isPresented: $monitor.microphoneDenied) {
            Button("Open System Settings") {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                    NSWorkspace.shared.open(url)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Allow CouchWatch to use the microphone, then try again. To continue without sound detection, turn off both sound switches.")
        }
        .alert("Start without iPhone access?", isPresented: $remindBeforeStart) {
            Button("Check iPhone setup…") { phoneSetup = true }
            Button("Start anyway") { Task { await monitor.arm() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(monitor.remote.access?.csrf == nil && !monitor.remote.hasSavedPairing
                ? "Your iPhone isn’t paired. Pair it before you leave to check the camera and timeline from your phone."
                : "The iPhone connection is off or reconnecting. Check iPhone setup before you leave so you can reach this Mac.")
        }
        .sheet(isPresented:Binding(get:{selected != nil},set:{if !$0 {selected = nil}})) {
            VStack(alignment:.trailing) {
                if let latest = monitor.sessions.first, let event = SessionReview(latest, visits: monitor.visits, now: Date())
                    .events.first(where: { $0.id == selected }) {
                    EventImage(event: event).frame(width: 720)
                    Text(event.title + " · " + event.date.visitTime)
                } else { Text("Photo expired") }
                Button("Done") { selected = nil }.keyboardShortcut(.defaultAction)
            }.padding()
        }
        .alert("Delete this visit and its photos?", isPresented:Binding(get:{pendingDelete != nil},
                set:{if !$0 {pendingDelete = nil}}),presenting:pendingDelete) { visit in
            Button("Delete",role:.destructive) { monitor.remove(visit) }
            Button("Cancel",role:.cancel) {}
        }
    }

    private var camera: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 18) {
                cameraPreview
                HStack(spacing: 10) {
                    if let error = monitor.error {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    } else if monitor.phase != .armed, monitor.watchLength(at: Date()) == nil {
                        Text("Choose a new end time within the next six hours.").foregroundStyle(.orange)
                    } else {
                        details
                    }
                }
                controls
            }
            .padding(22)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            DashboardSidebar(monitor: monitor, showSettings: navigation.page == .settings,
                             selected: $selected, pendingDelete: $pendingDelete) { event in
                navigation.reviewLatest(event: event)
            }
            .frame(width: 326)
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: monitor.trackingEnabled ? "pawprint.fill" : "video.fill")
                    .font(.system(size: 19, weight: .semibold))
                    .frame(width: 38, height: 38)
                    .background(palette.onChrome.opacity(0.09), in: RoundedRectangle(cornerRadius: 12))
                VStack(alignment: .leading, spacing: 2) {
                    Text(monitor.header)
                        .lineLimit(1).minimumScaleFactor(0.78).help(monitor.header)
                        .font(.system(size: 20, weight: .bold, design: .rounded))
                    if monitor.standby != nil {
                        Text(monitor.startingApprovedWatch ? (monitor.paused ? "Resuming…" : "Starting from iPhone…") : (monitor.paused ? "Paused · " : "Standby · ") + monitor.timeLeft)
                            .font(.callout.weight(.medium).monospacedDigit())
                    } else if monitor.phase != .idle {
                        let status = monitor.phase == .preparing ? "Setup" :
                            monitor.soundListening ? "Mic on · Dog sounds" :
                            monitor.soundIssue != nil && monitor.soundEnabled ? "Sound detection off" :
                            monitor.trackingEnabled ? "Monitoring" : "Camera on"
                        Text(navigation.page == .timeline ? status + " · " + monitor.timeLeft : status)
                            .font(.callout.weight(.medium).monospacedDigit()).opacity(0.85)
                            .lineLimit(1).minimumScaleFactor(0.75)
                    }
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            DashboardSwitch(options: DashboardPage.allCases, selection: $navigation.page,
                            foreground: palette.onFill, highlight: palette.fill,
                            inactive: palette.onChrome, background: palette.onChrome.opacity(0.08)) { page in
                Label(page.rawValue, systemImage: page.icon)
                    .help(page.rawValue + " (" + page.shortcut + ")")
            }
            .frame(width: 330)

            HStack(spacing: 10) {
                if navigation.page == .timeline && (monitor.phase != .idle || monitor.standby != nil) {
                    Button(role: .destructive) { monitor.stop() } label: {
                        Label("Stop", systemImage: "stop.fill").accessibilityLabel("Stop camera").help("Stop camera")
                            .fontWeight(.medium).foregroundStyle(.white)
                            .padding(.horizontal, 10).frame(height: 34)
                            .background(Color(red: 0.76, green: 0.16, blue: 0.20), in: RoundedRectangle(cornerRadius: 10))
                    }.buttonStyle(.plain).fixedSize()
                }
                PhoneButton(remote: monitor.remote, settings: $phoneSetup)
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .trailing)
        }
        .foregroundStyle(palette.onChrome)
        .padding(.horizontal, 22)
        .frame(height: 66)
        .background(palette.chrome, ignoresSafeAreaEdges: .top)
    }

    private var cameraPreview: some View {
        ZStack {
            if let image = monitor.image {
                Color.black
                Image(decorative: image, scale: 1).resizable().scaledToFit()
                    .scaleEffect(x: mirrorPreview ? -1 : 1, y: 1)
                    .overlay {
                        if monitor.trackingEnabled {
                            AreaOverlay(monitor: monitor, transform: PreviewTransform(mirrored: mirrorPreview))
                        }
                    }
            } else {
                RadialGradient(colors: palette.preview, center: UnitPoint(x: 0.5, y: 0.38), startRadius: 8, endRadius: 340)
                VStack(spacing: 10) {
                    if monitor.phase == .idle {
                        if let artwork = Self.artwork {
                            Image(nsImage: artwork).resizable().scaledToFit()
                                .frame(maxWidth: 350, maxHeight: 190).accessibilityHidden(true)
                        } else {
                            Image(systemName: "video.slash").font(.largeTitle).foregroundStyle(palette.accent)
                        }
                        Text(monitor.paused ? "Watch paused" : monitor.standby == nil ? "Camera off" : "Ready for your iPhone")
                            .font(.system(size: 21, weight: .bold, design: .rounded))
                        Text(monitor.paused ? (monitor.standby?.pairing == nil ? "Camera and microphone off · Resume on this Mac." : "Camera and microphone off · Resume here or on your iPhone.") :
                             monitor.standby != nil ? "Camera and microphone off · Open the dashboard to start." :
                             "Check the view, then start now or go on standby for your iPhone.")
                            .foregroundStyle(.secondary)
                    } else {
                        ProgressView().controlSize(.small)
                        Text("Waiting for camera").font(.headline)
                        Text(monitor.startingApprovedWatch ? "Starting your watch…" : "Check the camera permission prompt on your Mac.").foregroundStyle(.secondary)
                    }
                }
                .multilineTextAlignment(.center).padding(20)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 20))
        .overlay {
            RoundedRectangle(cornerRadius: 20).strokeBorder(Color.primary.opacity(0.075), lineWidth: 1)
        }
    }

    private static let artwork = Bundle(for: CouchWatchDelegate.self).url(forResource: "RestingDog", withExtension: "svg")
        .flatMap { NSImage(contentsOf: $0) }

    @ViewBuilder private var details: some View {
        switch monitor.phase {
        case .idle:
            if let end = monitor.standbyEnd {
                Label(monitor.paused ? "Session ends at " + end.warsaw : "Standby until " + end.warsaw + " · Keep the lid open", systemImage: monitor.paused ? "pause.circle" : "iphone.radiowaves.left.and.right")
                    .foregroundStyle(palette.accent)
            }
        case .preparing:
            VStack(alignment: .leading, spacing: 5) {
                Text(monitor.startingApprovedWatch ? (monitor.paused ? "Resuming your watch…" : "Starting the watch requested by your iPhone.") :
                    monitor.drawing ? "Drag on the camera view to draw a new area." :
                    setupHint ?? "Standby turns the camera off until your paired iPhone starts it.")
                    .font(.headline).fixedSize(horizontal: false, vertical: true)
                Text("Setup ends in \(monitor.timeLeft)  ·  \(monitor.observation)")
                    .monospacedDigit().foregroundStyle(.secondary)
            }
        case .armed:
            HStack {
                VStack(alignment:.leading,spacing:5) {
                    Text(monitor.observation).font(.headline)
                    if let check = monitor.lastDetection {
                        Text("Last dog check  \(check.formatted(date:.omitted,time:.standard))").foregroundStyle(.secondary)
                    } else if let last = monitor.lastFrame {
                        Text("Last frame  \(last.formatted(date:.omitted,time:.standard))").foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Text(monitor.timeLeft).font(.title.monospacedDigit()).foregroundStyle(palette.accent)
            }
        }
    }

    private var controls: some View {
        HStack {
            if monitor.phase != .armed && monitor.standby == nil {
                let duration = monitor.stopAt.map { "Until " + $0.warsaw } ?? durationLabel(monitor.minutes)
                Menu {
                    Button { choosingStopTime = true } label: {
                        Label("Until…", systemImage: "clock")
                    }
                    Divider()
                    ForEach(Monitor.durations, id: \.self) { m in
                        Button {
                            monitor.stopAt = nil
                            monitor.minutes = m
                        } label: {
                            if monitor.stopAt == nil && monitor.minutes == m {
                                Label(durationLabel(m), systemImage: "checkmark")
                            } else {
                                Text(durationLabel(m))
                            }
                        }
                    }
                } label: {
                    Label(duration, systemImage: "clock")
                }
                .menuStyle(.borderlessButton).fixedSize()
                .padding(.horizontal, 9).frame(height: 40)
                .background(palette.subtle, in: RoundedRectangle(cornerRadius: 11))
                .accessibilityLabel("Duration, " + duration)
            }
            if monitor.image != nil {
                Toggle(isOn: $mirrorPreview) {
                    Image(systemName: "flip.horizontal")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(mirrorPreview ? palette.accent : Color.secondary)
                        .frame(width: 40, height: 40)
                        .background(mirrorPreview ? palette.accent.opacity(0.13) : palette.subtle,
                                    in: RoundedRectangle(cornerRadius: 11))
                        .contentShape(Rectangle())
                }
                .toggleStyle(.button).buttonStyle(.plain)
                .accessibilityLabel("Mirror camera preview")
                .help("Mirror the Mac preview. The iPhone view and saved photos stay unchanged.")
            }
            Spacer(minLength: 0)
            if monitor.standby != nil {
                if monitor.paused && monitor.phase == .idle {
                    primary("Resume monitoring", "play.fill") { monitor.resumeOnMac() }
                        .disabled(!monitor.canPrepare)
                        .help("Continue this session with the original end time.")
                }
                endButton(monitor.paused ? "End session" : "End standby")
                    .help(monitor.paused ? "Finish this session and close any remote access to it." : "Cancel the iPhone’s permission to start this watch.")
            } else {
                watchControls
            }
        }.controlSize(.large)
    }

    @ViewBuilder private var watchControls: some View {
        switch monitor.phase {
            case .idle:
                primary("Prepare camera", "video", monitor.prepare).disabled(!monitor.canPrepare)
                    .help("Check the view, areas and sound settings before starting or choosing standby.")
            case .preparing:
                Button("Cancel") { monitor.stop() }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                    .keyboardShortcut(.cancelAction)
                    .help("Turn off the camera and keep your settings.")
                Button {
                    if PhoneSetupProgress(monitor.remote).readyForCheckIns { Task { await monitor.enableStandby() } }
                    else { phoneSetup = true }
                } label: {
                    Label("Standby", systemImage: "iphone.radiowaves.left.and.right")
                        .fontWeight(.semibold).foregroundStyle(palette.accent)
                        .padding(.horizontal, 14).frame(height: 40)
                        .background(palette.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 11))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!monitor.ready || !monitor.fresh)
                .help(standbyHint)
                .onHover { inside in setupHint = inside ? standbyHint : nil }
                primary(monitor.trackingEnabled ? "Start monitoring" : "Start camera", "checkmark") {
                    if PhoneSetupProgress(monitor.remote).readyForCheckIns { Task { await monitor.arm() } }
                    else { remindBeforeStart = true }
                }
                .disabled(!monitor.ready || !monitor.fresh)
                .help(startHint)
                .onHover { inside in setupHint = inside ? startHint : nil }
            case .armed:
                if !monitor.remoteWatch {
                    Button("+30 min") { monitor.extend() }
                        .buttonStyle(PrimaryButtonStyle(.secondary))
                        .disabled(!monitor.canExtend)
                }
                Button { monitor.pause() } label: {
                    Label("Pause", systemImage: "pause.fill")
                }
                .buttonStyle(PrimaryButtonStyle(.secondary))
                .help("Turn off the camera and microphone until you resume. The end time stays the same.")
                endButton(monitor.trackingEnabled ? "Stop monitoring" : "Stop camera")
        }
    }

    private func endButton(_ title: String) -> some View {
        Button(role: .destructive) { monitor.stop() } label: {
            Label(title, systemImage: "stop.fill")
        }
        .buttonStyle(PrimaryButtonStyle(.secondary))
    }

    private func durationLabel(_ minutes: Int) -> String {
        if minutes < 60 { return "\(minutes) min" }
        return minutes == 60 ? "1 hour" : "\(minutes / 60) hours"
    }

    private func primary(_ title: String, _ symbol: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
        }.buttonStyle(PrimaryButtonStyle(.primary))
    }

}

func elapsed(_ interval: TimeInterval) -> String {
    let seconds = max(0, Int(interval))
    if seconds >= 3600 { return "\(seconds/3600)h \((seconds/60)%60)m" }
    return seconds < 60 ? "\(seconds)s" : "\(seconds/60)m \(seconds%60)s"
}

extension Date {
    var warsaw: String {
        let parts = WatchTimer.calendar.dateComponents([.hour, .minute], from: self)
        return String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
    }
}

struct StopTimePicker: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dogPalette) private var palette
    @State private var hour: Int
    @State private var minute: Int
    let choose: (Date) -> Void

    init(initial: Date, choose: @escaping (Date) -> Void) {
        let parts = WatchTimer.calendar.dateComponents([.hour, .minute], from: initial)
        _hour = State(initialValue: parts.hour ?? 0)
        _minute = State(initialValue: parts.minute ?? 0)
        self.choose = choose
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let now = context.date
            let date = WatchTimer.nextStop(hour: hour, minute: minute, after: now)
            VStack(alignment: .leading, spacing: 16) {
                Label("Monitor until", systemImage: "clock").font(.title2.bold())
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
                if let date {
                    let day = WatchTimer.calendar.isDate(now, inSameDayAs: date) ? "Today" : "Tomorrow"
                    Text(day + " at " + date.warsaw + " · Warsaw time").foregroundStyle(.secondary)
                } else {
                    Text("Choose a Warsaw time within the next six hours.").foregroundStyle(.orange)
                }
                HStack {
                    Spacer()
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("Set end time") {
                        if let date { choose(date); dismiss() }
                    }
                    .keyboardShortcut(.defaultAction).disabled(date == nil).tint(palette.accent)
                }
            }
            .padding(22).frame(width: 336)
        }
    }
}

struct PrimaryButtonStyle: ButtonStyle {
    @Environment(\.dogPalette) private var palette
    @Environment(\.isEnabled) private var enabled
    enum Appearance { case setup, primary, secondary }
    let appearance: Appearance

    init(_ appearance: Appearance = .setup) {
        self.appearance = appearance
    }

    func makeBody(configuration: Configuration) -> some View {
        let watchControl = appearance != .setup
        let secondary = appearance == .secondary
        let destructive = Accent(palette.dark ? 0xFF8A83 : 0xAC251C).color
        let tint = configuration.role == .destructive ? destructive : palette.accent
        let shape = RoundedRectangle(cornerRadius: 11)
        configuration.label
            .fontWeight(.semibold)
            .padding(.horizontal, watchControl ? 12 : 0).frame(height: watchControl ? 40 : nil)
            .foregroundStyle(secondary ? tint : palette.onFill)
            .background(secondary ? tint.opacity(0.12) : palette.fill, in: shape)
            .overlay { shape.strokeBorder(tint.opacity(secondary ? 0.22 : 0.38)) }
            .contentShape(shape)
            .opacity(enabled ? (configuration.isPressed ? 0.75 : 1) : 0.4)
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
    }
}

private struct PhoneButton: View {
    @Environment(\.dogPalette) private var palette
    @ObservedObject var remote: Remote
    @Binding var settings: Bool
    private var status: String {
        if remote.reconnecting { return "Reconnecting…" }
        if remote.live != nil { return remote.microphoneOn ? "Live · Mic on" : "Live" }
        if remote.dashboardNeedsReload { return "Reload iPhone page" }
        if remote.dashboardActive { return "iPhone connected" }
        if remote.access?.csrf != nil { return "iPhone paired" }
        if remote.starting { return "Connecting…" }
        return remote.hasSavedPairing ? "iPhone connection" : "Set up iPhone"
    }
    var body: some View {
        Button { settings = true } label: {
            HStack(spacing: 7) {
                Image(systemName: "iphone")
                    .font(.system(size: 16, weight: .medium))
                    .overlay(alignment: .bottomTrailing) {
                        if remote.dashboardActive {
                            Circle().fill(Color(red: 0.18, green: 0.85, blue: 0.42))
                                .frame(width: 9, height: 9)
                                .overlay(Circle().strokeBorder(.black.opacity(0.35)))
                                .background(Circle().fill(palette.chrome).padding(-1.5))
                                .offset(x: 4, y: 1)
                                .accessibilityHidden(true)
                        } else if remote.access?.csrf != nil && !remote.reconnecting && remote.live == nil {
                            Image(systemName: "link")
                                .font(.system(size: 10, weight: .bold))
                                .frame(width: 14, height: 14)
                                .background(palette.chrome, in: Circle())
                                .offset(x: 7, y: 3)
                                .accessibilityHidden(true)
                        }
                    }
                    .padding(.trailing, 4)
                if remote.live != nil {
                    Image(systemName: "video.fill").accessibilityHidden(true)
                }
                Text(status).fontWeight(.medium).lineLimit(1).minimumScaleFactor(0.86)
                Image(systemName: "chevron.right").font(.caption.bold()).opacity(0.55)
            }
            .foregroundStyle(palette.onChrome)
            .padding(.horizontal, 12).frame(height: 34)
            .background(palette.onChrome.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
    }
}
