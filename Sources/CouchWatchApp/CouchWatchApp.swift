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
                .sheet(isPresented: $monitor.showingLogs) { DebugLogView() }
                .modifier(CameraWindowStyle())
                .task(id: monitor.canTrack) {
                    if monitor.canTrack { await monitor.remote.resumeIfRequested() }
                }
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
                Button("Activity") { show(.timeline) }.keyboardShortcut("2")
                Button("Show Logs…", action: showLogs).keyboardShortcut("l", modifiers: [.command, .option])
            }
        }

        MenuBarExtra {
            Button("Show CouchWatch") { show(.camera) }
            Button("Activity") { show(.timeline) }
            Button("Settings…", action: showSettings)
            Button("Show Logs…", action: showLogs)
            #if DEBUG
            Menu("Developer") { developerActions }
            #endif
            if monitor.standby != nil {
                if monitor.paused && monitor.phase == .idle {
                    Button("Resume") { monitor.resumeOnMac() }.disabled(!monitor.canPrepare)
                }
                if monitor.paused {
                    Button("End session…", action: requestSessionEnd)
                } else {
                    Button("End standby") { monitor.stop() }
                }
            } else if monitor.phase != .idle {
                Text(monitor.phase == .armed ? "Watching until \(Date().addingTimeInterval(Double(monitor.countdown)).warsaw)" : "Setting up")
                if monitor.phase == .armed {
                    Button("Pause") { monitor.pause() }
                    Button("End session…", action: requestSessionEnd)
                } else {
                    Button("Cancel") { monitor.stop() }
                }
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

    private func requestSessionEnd() {
        guard let request = monitor.endRequest else { return }
        show(navigation.page)
        navigation.endRequest = request
    }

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
    case timeline = "Activity"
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

struct SessionEndRequest: Identifiable, Equatable {
    let id: String
    let pairing: UUID?
}

extension Monitor {
    var endRequest: SessionEndRequest? {
        guard phase == .armed || paused else { return nil }
        return SessionEndRequest(id: standby?.token ?? watchID, pairing: remote.access?.pairing?.id)
    }
}

struct DashboardNavigation {
    var endRequest: SessionEndRequest?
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
    private var standbyHint: String {
        PhoneSetupProgress(monitor.remote).readyForCheckIns
            ? (monitor.stopAt == nil
                ? "Keep the camera off until your paired iPhone starts the full session. Standby has no time limit."
                : "Keep the camera off until your paired iPhone starts monitoring. The selected end time still applies.")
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
            if let issue = monitor.saveIssue {
                HStack {
                    Label(issue, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button(monitor.hasPendingSave ? "Retry save" : "Reload Activity", action: monitor.retrySessionSave)
                }
                .padding(.horizontal, 22).padding(.vertical, 10)
                .background(Color.orange.opacity(0.08))
            }
            switch navigation.page {
            case .camera:
                camera
            case .settings:
                CouchWatchSettings(monitor: monitor)
            case .timeline:
                SessionTimeline(monitor: monitor, selection: $navigation.session, pinned: $navigation.playhead)
            }
        }
        .background(palette.surface)
        .onChange(of: monitor.phase) { _, phase in
            if phase != .preparing { remindBeforeStart = false }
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
        .sheet(item: $navigation.endRequest) { request in
            EndSessionSheet(monitor: monitor, request: request)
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

    private var cameraIdle: Bool {
        monitor.phase == .idle && monitor.standby == nil
    }

    private var preparing: Bool { monitor.phase == .preparing && !monitor.startingApprovedWatch }

    @ViewBuilder private var camera: some View {
        if monitor.phase == .idle {
            restingCamera
        } else {
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 18) {
                    cameraPreview
                    cameraWarning
                }
                .padding(22)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                Divider()
                dashboardPanel.frame(width: 326)
            }
        }
    }

    private var dashboardPanel: some View {
        DashboardPanel(monitor: monitor,
                       selected: $selected, pendingDelete: $pendingDelete,
                       reviewLatest: { navigation.reviewLatest(event: $0) }) {
            if preparing { preparationControls }
            else { sessionControls }
        }
    }

    @ViewBuilder private var cameraWarning: some View {
        if let error = monitor.error {
            Label(error, systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
        } else if navigation.page == .camera, monitor.phase != .armed, monitor.standby == nil, monitor.watchLength(at: Date()) == nil {
            Text("Choose a new end time within the next six hours.").foregroundStyle(.orange)
        }
    }

    private var restingCamera: some View {
        GeometryReader { bounds in
            let height = bounds.size.height
            let compact = height < 590
            let artworkHeight = min(220, max(110, height * (cameraIdle ? 0.28 : 0.21)))
            ScrollView {
                VStack(spacing: compact ? 16 : 28) {
                    VStack(spacing: 8) {
                        if let artwork = Self.artwork {
                            Image(nsImage: artwork).resizable().scaledToFit()
                                .frame(height: artworkHeight).accessibilityHidden(true)
                        } else {
                            Image(systemName: "video.slash").font(.largeTitle).foregroundStyle(palette.accent)
                        }
                        if !cameraIdle {
                            Text(monitor.paused ? "Watch paused" : "Ready for your iPhone")
                                .font(.system(size: compact ? 24 : 28, weight: .bold, design: .rounded))
                                .accessibilityAddTraits(.isHeader)
                            Text(restingHint).foregroundStyle(.secondary)
                        }
                    }
                    cameraWarning
                    if cameraIdle {
                        NewSessionSetup(monitor: monitor) { choosingStopTime = true }
                    } else {
                        dashboardPanel
                            .frame(width: 480, height: max(monitor.paused ? 390 : 260, height * 0.48))
                            .clipShape(RoundedRectangle(cornerRadius: 20))
                    }
                }
                .multilineTextAlignment(.center)
                .padding(24)
                .frame(maxWidth: .infinity, minHeight: height)
            }
            .scrollBounceBehavior(.basedOnSize)
            .background {
                RadialGradient(colors: [palette.accent.opacity(0.13), .clear],
                               center: UnitPoint(x: 0.5, y: 0.33), startRadius: 0, endRadius: height * 0.55)
            }
        }
    }

    private var restingHint: String {
        if monitor.paused {
            return monitor.standby?.pairing == nil ? "Camera and microphone off · Resume on this Mac." :
                "Camera and microphone off · Resume here or on your iPhone."
        }
        return "Camera and microphone off · Open the dashboard to start."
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
                        Text(monitor.startingApprovedWatch ? (monitor.paused ? "Resuming…" : "Starting from iPhone…") :
                                monitor.paused ? "Paused · " + monitor.timeLeft : "Standby")
                            .font(.callout.weight(.medium).monospacedDigit())
                    } else if monitor.phase != .idle {
                        let status = monitor.phase == .preparing ? "Setup" :
                            monitor.soundListening ? "Mic on · Dog sounds" :
                            monitor.soundIssue != nil && monitor.soundEnabled ? "Sound detection off" :
                            monitor.trackingEnabled ? "Monitoring" : "Camera on"
                        Text(preparing || navigation.page != .camera ? status + " · " + monitor.timeLeft : status)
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

            HStack(spacing: 8) {
                if navigation.page != .camera && !cameraIdle {
                    if preparing {
                        Button("Cancel") { monitor.stop() }
                            .buttonStyle(PrimaryButtonStyle(.neutral, compact: true))
                            .help("Turn off the camera and keep your settings.")
                    } else {
                        sessionActions(compact: true)
                            .font(.callout)
                            .fixedSize()
                    }
                }
                ViewThatFits(in: .horizontal) {
                    PhoneButton(remote: monitor.remote, settings: $phoneSetup).fixedSize()
                    PhoneButton(remote: monitor.remote, settings: $phoneSetup, compact: true)
                }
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
                    ProgressView().controlSize(.small)
                    Text(monitor.requestingSound ? "Waiting for microphone access" : "Waiting for camera").font(.headline)
                    if monitor.startingApprovedWatch {
                        Text("Starting your watch…").foregroundStyle(.secondary)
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

    private var mirrorControl: some View {
        Toggle(isOn: $mirrorPreview) {
            Image(systemName: "flip.horizontal")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(mirrorPreview ? palette.accent : Color.secondary)
                .frame(width: 34, height: 34)
                .background(mirrorPreview ? palette.accent.opacity(0.13) : palette.subtle,
                            in: RoundedRectangle(cornerRadius: 11))
                .contentShape(Rectangle())
        }
        .toggleStyle(.button).buttonStyle(.plain)
        .accessibilityLabel("Mirror camera preview")
        .help("Mirror the Mac preview. The iPhone view and saved photos stay unchanged.")
    }

    private var preparationControls: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                WatchDurationMenu(monitor: monitor, expanded: true) { choosingStopTime = true }
                mirrorControl.disabled(monitor.image == nil)
            }

            Group {
                Button {
                    if PhoneSetupProgress(monitor.remote).readyForCheckIns { Task { await monitor.arm() } }
                    else { remindBeforeStart = true }
                } label: {
                    Label(monitor.trackingEnabled ? "Start monitoring" : "Start camera", systemImage: "play.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(PrimaryButtonStyle(.primary))
                .help(startHint)

                Button {
                    if PhoneSetupProgress(monitor.remote).readyForCheckIns { Task { await monitor.enableStandby() } }
                    else { phoneSetup = true }
                } label: {
                    Label("Standby", systemImage: "iphone.radiowaves.left.and.right")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(PrimaryButtonStyle(.secondary))
                .help(standbyHint)
            }
            .disabled(!monitor.ready || !monitor.fresh)

            Button { monitor.stop() } label: {
                Text("Cancel").frame(maxWidth: .infinity)
            }
            .buttonStyle(PrimaryButtonStyle(.neutral))
            .keyboardShortcut(.cancelAction)
            .help("Turn off the camera and keep your settings.")
        }
    }

    private var sessionControls: some View {
        VStack(spacing: 8) {
            if monitor.phase == .armed {
                HStack(spacing: 8) {
                    Label(monitor.timeLeft + " left", systemImage: "clock")
                        .font(.callout.weight(.medium)).monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if !monitor.remoteWatch {
                        Button { monitor.extend() } label: {
                            Label("30 min", systemImage: "plus")
                        }
                        .buttonStyle(PrimaryButtonStyle(.secondary))
                        .disabled(!monitor.canExtend)
                        .accessibilityLabel("Add 30 minutes")
                    }
                }
            }
            sessionActions(compact: false)
        }
    }

    @ViewBuilder private func sessionActions(compact: Bool) -> some View {
        if monitor.phase == .armed {
            Button { monitor.pause() } label: {
                Label("Pause", systemImage: "pause.fill")
                    .frame(maxWidth: compact ? nil : .infinity)
            }
            .buttonStyle(PrimaryButtonStyle(.primary, compact: compact))
            .help("Turn off the camera and microphone until you resume. The end time stays the same.")
        } else if monitor.paused && monitor.phase == .idle {
            Button { monitor.resumeOnMac() } label: {
                Label("Resume", systemImage: "play.fill")
                    .frame(maxWidth: compact ? nil : .infinity)
            }
            .buttonStyle(PrimaryButtonStyle(.primary, compact: compact))
            .disabled(!monitor.canPrepare)
            .help("Continue this session with the original end time.")
        }

        let waiting = monitor.standby != nil && !monitor.paused
        Button(role: .destructive) {
            if waiting { monitor.stop() }
            else { navigation.endRequest = monitor.endRequest }
        } label: {
            Label(waiting ? "End standby" : "End session", systemImage: "stop.fill")
                .frame(maxWidth: compact ? nil : .infinity)
        }
        .buttonStyle(PrimaryButtonStyle(.secondary, compact: compact))
        .help(waiting ? "Cancel the iPhone’s permission to start this watch." :
              "Save the current session and choose whether to return to standby.")
    }
}

struct EndSessionSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dogPalette) private var palette
    @ObservedObject var monitor: Monitor
    let request: SessionEndRequest

    private var explanation: String {
        switch monitor.nextSessionTiming {
        case .duration(let minutes):
            return "Your paired iPhone can start a new \(elapsed(Double(minutes * 60))) session with the same settings. Standby has no time limit."
        case .deadline(let timer):
            let time = Date().addingTimeInterval(Double(timer.remaining())).warsaw
            return "Your paired iPhone can start a new session with the same settings until \(time). Monitoring still ends at \(time)."
        case nil:
            return "Standby requires an available paired iPhone."
        }
    }

    var body: some View {
        VStack(spacing: 10) {
            Text("End session?").font(.title2.bold())
            Text("This session will be saved to Activity.")
                .foregroundStyle(.secondary)
            Button {
                guard monitor.endRequest == request, monitor.endAndReturnToStandby() else { return }
                dismiss()
            } label: {
                Label("Return to standby", systemImage: "iphone.radiowaves.left.and.right")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(PrimaryButtonStyle(.primary))
            .disabled(monitor.nextSessionTiming == nil || monitor.endRequest != request)
            .help(explanation)
            .accessibilityHint(Text(explanation))
            .padding(.top, 6)
            Button(role: .destructive) {
                guard monitor.endRequest == request else { return }
                monitor.stop()
                dismiss()
            } label: {
                Label("Turn off", systemImage: "power").frame(maxWidth: .infinity)
            }
            .buttonStyle(PrimaryButtonStyle(.secondary))
            .help("Turn off the camera and microphone. Starting again requires setup on this Mac.")
            .accessibilityHint("Starting again requires setup on this Mac.")
            Button("Cancel") { dismiss() }
                .buttonStyle(.plain).keyboardShortcut(.cancelAction).padding(.top, 8)
        }
        .multilineTextAlignment(.center)
        .padding(24).frame(width: 330)
        .background(palette.surface)
        .onChange(of: monitor.endRequest, initial: true) { _, current in
            if current != request { dismiss() }
        }
    }
}

func elapsed(_ interval: TimeInterval) -> String {
    let seconds = max(0, Int(interval))
    if seconds < 60 { return "\(seconds)s" }
    if seconds < 300, seconds % 60 != 0 { return "\(seconds / 60)m \(seconds % 60)s" }
    let minutes = (seconds + 30) / 60
    if minutes < 60 { return "\(minutes)m" }
    return minutes % 60 == 0 ? "\(minutes / 60)h" : "\(minutes / 60)h \(minutes % 60)m"
}

extension Date {
    var warsaw: String {
        let parts = WatchTimer.calendar.dateComponents([.hour, .minute], from: self)
        return String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
    }
}

struct WatchDurationMenu: View {
    @Environment(\.dogPalette) private var palette
    @ObservedObject var monitor: Monitor
    var expanded = false
    let chooseStopTime: () -> Void

    var body: some View {
        let duration = monitor.stopAt.map { "Until " + $0.warsaw } ?? durationLabel(monitor.minutes)
        Menu {
            Button { chooseStopTime() } label: {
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
            HStack(spacing: 4) {
                Image(systemName: "clock").frame(width: 20)
                Text(duration).lineLimit(1).minimumScaleFactor(0.85)
                    .frame(maxWidth: expanded ? .infinity : nil, alignment: .leading)
                Image(systemName: "chevron.down").font(.caption2.bold()).fixedSize()
            }
            .font(.callout.weight(.semibold)).foregroundStyle(palette.accent)
            .padding(.horizontal, 12).frame(height: expanded ? 34 : 40)
            .background(palette.subtle, in: RoundedRectangle(cornerRadius: 11))
        }
        .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.plain)
        .accessibilityLabel("Duration, " + duration)
    }

    private func durationLabel(_ minutes: Int) -> String {
        if minutes < 60 { return "\(minutes) min" }
        return minutes == 60 ? "1 hour" : "\(minutes / 60) hours"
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
    enum Appearance { case setup, primary, secondary, neutral }
    let appearance: Appearance

    let compact: Bool

    init(_ appearance: Appearance = .setup, compact: Bool = false) {
        self.appearance = appearance
        self.compact = compact
    }

    func makeBody(configuration: Configuration) -> some View {
        let watchControl = appearance != .setup
        let secondary = appearance == .secondary
        let neutral = appearance == .neutral
        let destructive = Accent(palette.dark ? 0xFF8A83 : 0xAC251C).color
        let tint = configuration.role == .destructive ? destructive : palette.accent
        let shape = RoundedRectangle(cornerRadius: 11)
        configuration.label
            .fontWeight(.semibold)
            .padding(.horizontal, watchControl ? (compact ? 9 : 12) : 0)
            .frame(height: watchControl ? (compact ? 34 : 40) : nil)
            .foregroundStyle(neutral ? Color.primary : secondary ? tint : palette.onFill)
            .background(neutral ? palette.subtle : secondary ? tint.opacity(0.12) : palette.fill, in: shape)
            .overlay { if !neutral { shape.strokeBorder(tint.opacity(secondary ? 0.22 : 0.38)) } }
            .contentShape(shape)
            .opacity(enabled ? (configuration.isPressed ? 0.75 : 1) : 0.4)
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
    }
}

private struct PhoneButton: View {
    @Environment(\.dogPalette) private var palette
    @ObservedObject var remote: Remote
    @Binding var settings: Bool
    var compact = false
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
                if !compact {
                    if remote.live != nil {
                        Image(systemName: "video.fill").accessibilityHidden(true)
                    }
                    Text(status).fontWeight(.medium).lineLimit(1)
                    Image(systemName: "chevron.right").font(.caption.bold()).opacity(0.55)
                }
            }
            .foregroundStyle(palette.onChrome)
            .padding(.horizontal, compact ? 9 : 12).frame(height: 34)
            .background(palette.onChrome.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(status)
        .help(status)
    }
}
