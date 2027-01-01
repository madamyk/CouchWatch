import SwiftUI
import CouchWatch

@main struct CouchWatchApp: App {
    @NSApplicationDelegateAdaptor(CouchWatchDelegate.self) private var delegate
    @StateObject private var monitor = Monitor()
    @StateObject private var updates = SoftwareUpdates()
    @State private var navigation = DashboardNavigation()
    #if DEBUG
    @State private var previewPhone = false
    #endif
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        Window("CouchWatch", id:"watch") {
            Dashboard(monitor: monitor, navigation: $navigation)
                .environmentObject(updates)
                #if DEBUG
                .sheet(isPresented: $previewPhone) { PhonePreview() }
                #endif
                .sheet(isPresented: $monitor.showingLogs) { DebugLogView(petFilter: monitor.petFilter) }
                .modifier(CameraWindowStyle())
                .task(id: monitor.canTrack) {
                    if monitor.canTrack { await monitor.remote.resumeIfRequested() }
                }
                .task(id: monitor.canTrack) {
                    if monitor.canTrack { await monitor.restoreStandbyOnMac() }
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    if monitor.standbyCameraDenied { Task { await monitor.restoreStandbyOnMac() } }
                }
                .onAppear {
                    delegate.monitor = monitor
                    delegate.showDashboard = { openWindow(id: "watch") }
                    updates.start(monitor: monitor)
                }
                .onDisappear { monitor.cancelPreparation() }
                .onReceive(NSWorkspace.shared.notificationCenter.publisher(for:NSWorkspace.didWakeNotification)) { _ in
                    monitor.tick()
                }
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 1040, height: 640)
        .commands {
            CommandGroup(after: .appInfo) { updateButton }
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
            updateButton
            Button("Show Logs…", action: showLogs)
            #if DEBUG
            Menu("Developer") { developerActions }
            #endif
            if monitor.phase == .armed || monitor.paused {
                if monitor.phase == .armed {
                    Button("Pause") { monitor.pause() }
                } else if monitor.phase == .idle {
                    Button("Resume") { monitor.resumeOnMac() }.disabled(!monitor.canPrepare)
                }
                Button("End session") { monitor.endAndReturnToStandby() }
                    .disabled(monitor.phase == .preparing)
            } else if monitor.phase == .preparing {
                Button("Cancel") {
                    if monitor.startingApprovedWatch { monitor.cancelStart() }
                    else { monitor.cancelPreparation() }
                }
            } else if monitor.standby != nil {
                Button("Start monitoring") {
                    show(.camera)
                    navigation.choosingDuration = true
                }.disabled(!monitor.canPrepare)
                if monitor.standby?.pairing == nil, monitor.remote.access?.pairing != nil {
                    Button("Enable standby for paired iPhone") { Task { await monitor.restoreStandbyOnMac(requested: true) } }
                }
                Button("End standby") { monitor.disableStandby() }
            } else if monitor.hasSavedView {
                Button("Enable standby") { Task { await monitor.restoreStandbyOnMac(requested: true) } }
            }
            Divider()
            Button("Quit CouchWatch") { NSApp.terminate(nil) }
        } label: {
            Label("CouchWatch",systemImage:monitor.standby != nil ? "iphone.radiowaves.left.and.right" : monitor.phase == .idle ? "pawprint" : "pawprint.fill")
        }
    }

    @ViewBuilder private var updateButton: some View {
        if updates.enabled {
            Button(updates.actionTitle, action: updates.check)
                .disabled(!updates.canCheck || !monitor.canRestartForUpdate)
        }
    }

    #if DEBUG
    @ViewBuilder private var developerActions: some View {
        switch monitor.movieState {
        case .off:
            Button(monitor.phase == .armed ? "Record Session to File" : "Record Next Session to File",
                   action: monitor.toggleDebugMovie)
        case .requested:
            Button("Cancel Scheduled Recording", action: monitor.toggleDebugMovie)
        case .recording:
            Button("Stop Recording", action: monitor.toggleDebugMovie)
        case .saving:
            Text("Saving Recording…")
        }
        if let error = monitor.movieError { Text("Recording failed · " + error) }
        if let url = monitor.lastMovie {
            Button("Show Last Recording in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        }
        Divider()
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

struct DashboardNavigation {
    var page: DashboardPage = .camera
    var session: UUID?
    var playhead: TimelineSelection?
    var choosingDuration = false

    mutating func reviewLatest(event: String? = nil) {
        session = nil
        playhead = event.map(TimelineSelection.event)
        page = .timeline
    }
}

struct Dashboard: View {
    @EnvironmentObject private var updates: SoftwareUpdates
    @Environment(\.dogPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var monitor: Monitor
    @Binding var navigation: DashboardNavigation
    @State private var selected: String?
    @State private var pendingDelete: Visit?
    @State private var phoneSetup = false
    @State private var remindBeforeStart = false
    private var startHint: String {
        monitor.trackingEnabled ? "Choose how long to monitor visits." :
            "Choose how long to run the camera without visit tracking."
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
            navigation.choosingDuration = false
            if phase == .preparing && !monitor.startingApprovedWatch { navigation.page = .camera }
            if phase == .armed {
                navigation.session = nil
                navigation.playhead = nil
            }
        }
        .frame(minWidth: 910, minHeight: 560)
        .sheet(isPresented: $navigation.choosingDuration) {
            SessionDurationPicker(monitor: monitor) { choice in
                let editing = preparing
                navigation.choosingDuration = false
                Task {
                    if editing { await monitor.arm(choice) }
                    else { await monitor.startOnMac(choice) }
                }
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
            Button("Choose duration…") { navigation.choosingDuration = true }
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
        monitor.phase == .idle && !monitor.paused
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
        if monitor.checkingStandbyAccess {
            Label("Checking permissions for standby…", systemImage: "lock")
        } else if monitor.standbyCameraDenied {
            HStack {
                Label("Standby needs camera access.", systemImage: "video.slash")
                Button("Open Camera Settings") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") {
                        NSWorkspace.shared.open(url)
                    }
                }
            }
        } else if let error = monitor.error {
            Label(error, systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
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
                        if monitor.standby != nil {
                            Text(monitor.paused ? "Watch paused" : "Standby")
                                .font(.system(size: compact ? 24 : 28, weight: .bold, design: .rounded))
                                .accessibilityAddTraits(.isHeader)
                            Text(restingHint).foregroundStyle(.secondary)
                        }
                    }
                    cameraWarning
                    if cameraIdle {
                        NewSessionSetup(monitor: monitor) { navigation.choosingDuration = true }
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
        return monitor.standby?.pairing == nil ? "Camera and microphone off · Start on this Mac." :
            "Camera and microphone off · Start here or on your iPhone."
    }

    private func tabLabel(_ page: DashboardPage) -> some View {
        let cameraOn = page == .camera && monitor.fresh
        let live = cameraOn && monitor.phase == .armed
        let ready = page == .settings ? updates.readyVersion : nil
        let status = cameraOn ? (live ? "Camera live" : "Camera preview") :
            ready.map { "Update to v\($0) ready to install" } ?? ""
        return HStack(spacing: 6) {
            if page == .camera {
                VStack(spacing: 2) {
                    Image(systemName: cameraOn && !live ? "video.fill" : page.icon)
                        // Center the icon when the 9 pt badge and 2 pt gap are hidden.
                        .offset(y: live ? 0 : 5.5)
                    Text("LIVE")
                        .font(.system(size: 6, weight: .heavy))
                        .tracking(0.2)
                        .blendMode(.destinationOut)
                        .padding(.horizontal, 2)
                        .padding(.vertical, 0.5)
                        .background(.foreground.opacity(0.72), in: RoundedRectangle(cornerRadius: 2))
                        .compositingGroup()
                        .scaleEffect(live ? 1 : 0.8, anchor: .bottom)
                        .opacity(live ? 1 : 0)
                }
                .fixedSize()
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.24), value: live)
                .accessibilityHidden(true)
                Text(page.rawValue)
            } else {
                Label(page.rawValue, systemImage: page.icon)
            }
            if ready != nil {
                Circle().fill(palette.fill)
                    .overlay(Circle().stroke(palette.onFill.opacity(0.85), lineWidth: 1.5))
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(status)
        .help(page.rawValue + " (" + page.shortcut + ")" + (status.isEmpty ? "" : " · " + status))
    }

    private var header: some View {
        HStack(spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: monitor.trackingEnabled ? "pawprint.fill" : "video.fill")
                    .font(.system(size: 19, weight: .semibold))
                    .frame(width: 38, height: 38)
                    .background(palette.onChrome.opacity(0.09), in: RoundedRectangle(cornerRadius: 12))
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        #if DEBUG
                        if monitor.movieState == .recording {
                            Label("REC", systemImage: "record.circle.fill")
                                .font(.caption.bold()).foregroundStyle(.red).fixedSize()
                        } else if monitor.movieState == .requested {
                            Text("REC next").font(.caption.bold()).fixedSize()
                        }
                        #endif
                        Text(monitor.header)
                            .lineLimit(1).minimumScaleFactor(0.78).help(monitor.header)
                            .font(.system(size: 20, weight: .bold, design: .rounded))
                    }
                    if monitor.standby != nil && (!cameraIdle || navigation.page != .camera) {
                        Text(monitor.startingApprovedWatch ? (monitor.paused ? "Resuming…" : "Starting camera…") :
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
                tabLabel(page)
            }
            .frame(width: 330)

            HStack(spacing: 8) {
                if navigation.page != .camera && !cameraIdle {
                    if preparing {
                        Button("Cancel") { monitor.cancelPreparation() }
                            .buttonStyle(PrimaryButtonStyle(.neutral, compact: true))
                            .help("Keep your previous camera view and close the preview.")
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
                    ProgressView().progressViewStyle(PawProgressStyle(size: 42))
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
                Text("Mirror preview").font(.callout.weight(.medium))
                Spacer()
                mirrorControl.disabled(monitor.image == nil)
            }

            Group {
                Button {
                    Task { await monitor.enableStandby() }
                } label: {
                    Label("Save and return to standby", systemImage: "checkmark")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(PrimaryButtonStyle(.primary))
                .help("Save the camera view and return to standby with the camera and microphone off.")

                Button {
                    if PhoneSetupProgress(monitor.remote).readyForCheckIns { navigation.choosingDuration = true }
                    else { remindBeforeStart = true }
                } label: {
                    Label(monitor.trackingEnabled ? "Start monitoring" : "Start camera", systemImage: "play.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(PrimaryButtonStyle(.secondary))
                .help(startHint)
            }
            .disabled(!monitor.ready || !monitor.fresh)

            Button { monitor.cancelPreparation() } label: {
                Text("Cancel").frame(maxWidth: .infinity)
            }
            .buttonStyle(PrimaryButtonStyle(.neutral))
            .keyboardShortcut(.cancelAction)
            .help("Keep your previous camera view and close the preview.")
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

        Button(role: .destructive) {
            if monitor.phase == .preparing { monitor.cancelStart() }
            else { monitor.endAndReturnToStandby() }
        } label: {
            Label(monitor.phase == .preparing ? "Cancel" : "End session", systemImage: "stop.fill")
                .frame(maxWidth: compact ? nil : .infinity)
        }
        .buttonStyle(PrimaryButtonStyle(.secondary, compact: compact))
        .help("Turn off the camera and microphone, save the session and return to standby.")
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
