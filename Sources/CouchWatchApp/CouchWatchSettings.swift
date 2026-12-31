import SwiftUI
import CouchWatch

@MainActor final class CouchWatchDelegate: NSObject, NSApplicationDelegate {
    var showDashboard: (() -> Void)?
    weak var monitor: Monitor?

    enum QuitChoice { case retry, cancel, discard }

    func prepareToQuit(decide: (String) -> QuitChoice) -> NSApplication.TerminateReply {
        guard let monitor else { return .terminateNow }
        monitor.stop()
        if monitor.writing { return .terminateLater }
        while monitor.hasPendingSave {
            switch decide(monitor.saveIssue ?? "The session could not be saved.") {
            case .retry:
                monitor.retrySessionSave()
                if monitor.writing { return .terminateLater }
            case .cancel: return .terminateCancel
            case .discard: return .terminateNow
            }
        }
        return .terminateNow
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let reply = decideTermination()
        if reply == .terminateLater {
            Task {
                var decision = reply
                while decision == .terminateLater {
                    await monitor?.waitForWrites()
                    decision = decideTermination()
                }
                sender.reply(toApplicationShouldTerminate: decision == .terminateNow)
            }
        }
        return reply
    }

    private func decideTermination() -> NSApplication.TerminateReply {
        prepareToQuit { issue in
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Save your session before quitting?"
            alert.informativeText = issue + "\n\nQuitting without saving will lose the pending changes."
            alert.addButton(withTitle: "Retry Save")
            alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
            alert.addButton(withTitle: "Quit Without Saving").hasDestructiveAction = true
            switch alert.runModal() {
            case .alertFirstButtonReturn: return .retry
            case .alertThirdButtonReturn: return .discard
            default: return .cancel
            }
        }
    }

    private static var pendingIcon: Task<Void, Never>?

    static func scheduleDockIconUpdate() {
        pendingIcon?.cancel()
        pendingIcon = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, NSApp.activationPolicy() == .regular else { return }
            applyDockIcon()
        }
    }

    static func applyDockIcon() {
        // Load the bundled image directly even if the Dock cached a generic tile.
        if let file = Bundle.main.url(forResource: "CouchWatch", withExtension: "icns"),
           let icon = NSImage(contentsOf: file), icon.isValid {
            let rgb = UserDefaults.standard.object(forKey: "accentRGB") as? Int ?? Accent.original
            NSApp.applicationIconImage = DockIcon.tinted(icon, rgb: rgb) ?? icon
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if UserDefaults.standard.bool(forKey: "hideDockIcon") {
            NSApp.setActivationPolicy(.accessory)
        } else {
            Self.applyDockIcon()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        guard let showDashboard else { return true }
        showDashboard()
        return false
    }
}

struct CouchWatchSettings: View {
    @EnvironmentObject private var updates: SoftwareUpdates
    @Environment(\.dogPalette) private var palette
    @ObservedObject var monitor: Monitor
    @AppStorage("hideDockIcon") private var hidden = false
    @FocusState private var editingName: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let zara = Bundle(for: CouchWatchDelegate.self)
        .url(forResource: "Zara", withExtension: "png")
        .flatMap { NSImage(contentsOf: $0) }

    private var showZara: Bool { monitor.dogName.lowercased() == "zara" }
    private let contentWidth: CGFloat = 1040

    private enum Page: String {
        case general = "General"
        case monitoring = "Monitoring"
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                HStack(alignment: .top, spacing: 22) {
                    column(.general) { general }
                    column(.monitoring) { monitoring }
                }
                .fixedSize(horizontal: false, vertical: true)
                footer.padding(.horizontal, 6)
            }
            .frame(maxWidth: contentWidth)
            .padding(.horizontal, 32).padding(.top, 28).padding(.bottom, 8)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .overlay {
            GeometryReader { bounds in
                // Keep the photo in the left margin, even when the controls scroll.
                let margin = max(32, (bounds.size.width - contentWidth) / 2)
                ZStack(alignment: .bottomLeading) {
                    if showZara, let photo = Self.zara {
                        Image(nsImage: photo).resizable().scaledToFit()
                            .frame(width: min(150, margin + 12))
                            .offset(x: -12)
                            .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: 24)))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                .animation(.easeInOut(duration: 0.32), value: showZara)
            }
            .clipped()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .tint(palette.accent)
    }

    private func column(_ section: Page, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 10) {
                Image(systemName: section == .general ? "gearshape.fill" : "pawprint.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(palette.accent)
                    .frame(width: 34, height: 34)
                    .background(palette.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                    .accessibilityHidden(true)
                Text(section.rawValue)
                    .font(.system(size: 21, weight: .bold, design: .rounded))
                    .accessibilityAddTraits(.isHeader)
            }
            content()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(24)
        .background(palette.sidebar, in: RoundedRectangle(cornerRadius: 20))
        .overlay {
            RoundedRectangle(cornerRadius: 20).strokeBorder(Color.primary.opacity(0.07))
                .allowsHitTesting(false)
        }
    }

    private var footer: some View {
        HStack {
            Button { monitor.showingLogs = true } label: {
                Label("Show Logs", systemImage: "list.bullet.rectangle")
            }
            .buttonStyle(.plain).foregroundStyle(palette.accent)
            .help("Show Logs (⌥⌘L)")
            Spacer()
            Text("CouchWatch " + AppVersion.label)
                .monospacedDigit().foregroundStyle(.secondary)
        }
        .font(.callout).padding(.vertical, 14)
    }

    @ViewBuilder private var general: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("Dog’s name").font(.headline)
            TextField("Optional", text: Binding(
                get: { monitor.dogName },
                set: { monitor.dogName = String($0.prefix(40)) }
            ))
            .accessibilityLabel("Dog’s name")
            .textFieldStyle(.plain).focused($editingName)
            .onSubmit { editingName = false }
            .padding(.horizontal, 12).frame(height: 36)
            .background(palette.inset, in: RoundedRectangle(cornerRadius: 9))
            .overlay {
                RoundedRectangle(cornerRadius: 9).strokeBorder(editingName ? palette.accent : Color.primary.opacity(0.14))
                    .allowsHitTesting(false)
            }
            hint("“" + DogObservation.onCouch.text(name: monitor.dogName, area: monitor.areas.first?.name ?? "Couch") + "”")
        }

        Divider()
        AppearanceSettings()
        Divider()

        VStack(alignment: .leading, spacing: 6) {
            Toggle(isOn: Binding(
                get: { !hidden },
                set: { show in
                    if NSApp.setActivationPolicy(show ? .regular : .accessory) {
                        hidden = !show
                        if show { CouchWatchDelegate.applyDockIcon() }
                        NSApp.activate()
                    }
                }
            )) {
                Label("Show in Dock", systemImage: "dock.rectangle")
                    .fontWeight(.medium).frame(maxWidth: .infinity, alignment: .leading)
            }.toggleStyle(.switch).controlSize(.small)
            hint("The paw menu stays available in the menu bar.")
        }
        DisplaySettings(monitor: monitor)
        if updates.enabled {
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                Text("Software updates").font(.headline)
                SettingsGroup {
                    SettingsToggle(title: "Check daily for updates", symbol: "arrow.triangle.2.circlepath",
                                   isOn: Binding(get: { updates.automaticChecks }, set: updates.setAutomaticChecks))
                    Divider().padding(.leading, 28)
                    SettingsToggle(title: "Download and install on quit", symbol: "arrow.down.circle",
                                   isOn: Binding(get: { updates.automaticChecks && updates.automaticDownloads },
                                                 set: updates.setAutomaticDownloads))
                        .disabled(!updates.automaticChecks)
                }
                HStack {
                    Button(updates.actionTitle, action: updates.check)
                        .disabled(!updates.canCheck || !monitor.canRestartForUpdate)
                    Spacer()
                    Link("Release notes", destination: URL(string: "https://github.com/madamyk/CouchWatch/releases")!)
                }
                hint(monitor.canRestartForUpdate
                     ? "CouchWatch checks GitHub for signed updates when automatic checks are on."
                     : "Updates can download in the background. Restart is available after setup or monitoring ends and your session is saved.")
            }
        }
    }

    @ViewBuilder private var monitoring: some View {
        DetectionSettings(monitor: monitor, mode: .settings)
        NotificationSettings(monitor: monitor, push: monitor.remote.push)
        VStack(alignment: .leading, spacing: 10) {
            Text("Saved media").font(.headline)
            SettingsGroup {
                SettingsToggle(title: "Save exit photos", symbol: "photo", isOn: $monitor.saveExitPhotos)
                    .help("Save a photo when a visit ends. Exit photos are visible in Mac Activity.")
                Divider().padding(.leading, 28)
                SettingsToggle(title: "Save sound clips", symbol: "waveform", isOn: $monitor.saveSoundClips)
                    .help("Save up to 5 seconds per detected episode for playback on your Mac and paired iPhone.")
            }
            hint("Clips last up to 5 seconds. Media expires after 24 hours, or 7 days when archived.")
        }
    }

    private func hint(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.secondary)
            .lineSpacing(2).fixedSize(horizontal: false, vertical: true)
    }
}

private struct NotificationSettings: View {
    @ObservedObject var monitor: Monitor
    @ObservedObject var push: WebPush

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("iPhone notifications").font(.headline)
                Spacer()
                TimelineView(.explicit([Date(), push.subscription?.mutedUntil].compactMap { $0 }.sorted())) { context in
                    let muted = push.muted(for: monitor.currentSessionID, at: context.date)
                    if muted {
                        let deadline = push.subscription?.mutedUntil
                        Label(deadline.map { "Muted until " + $0.formatted(date: .omitted, time: .shortened) }
                              ?? "Muted this session", systemImage: "bell.slash.fill")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .help("Unmute in the notification menu on your iPhone.")
                    } else {
                        Image(systemName: push.subscription == nil ? "bell.slash" : "bell.badge.fill")
                            .foregroundStyle(.secondary)
                            .accessibilityLabel(push.subscription == nil ? "Not enabled" : "Enabled")
                    }
                }
            }
            SettingsGroup {
                SettingsToggle(title: "Barking", symbol: DogSound.Kind.bark.symbol, isOn: $monitor.alerts.barking)
                Divider().padding(.leading, 28)
                SettingsToggle(title: "Whimpering & howling", symbol: DogSound.Kind.whimper.symbol,
                               isOn: $monitor.alerts.whimperingAndHowling)
                ForEach(monitor.areas) { area in
                    Divider().padding(.leading, 28)
                    SettingsToggle(title: "Entered " + area.name, symbol: "rectangle.dashed", isOn: Binding(
                        get: { monitor.alerts.areaIDs.contains(area.id) },
                        set: { enabled in
                            if enabled { monitor.alerts.areaIDs.insert(area.id) }
                            else { monitor.alerts.areaIDs.remove(area.id) }
                        }
                    ))
                }
            }
            Text(push.subscription == nil
                 ? "Enable notifications on your paired iPhone. Alerts require the corresponding detection above."
                 : "Alerts require the corresponding detection above. Repeats are muted for one minute per sound or area.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct DisplaySettings: View {
    @ObservedObject var monitor: Monitor
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Mac display").font(.headline)
            SettingsGroup {
                SettingsToggle(title: "Keep display awake", symbol: "sun.max",
                               isOn: $monitor.keepDisplayAwake)
            }
            Text(monitor.keepDisplayAwake
                 ? "Keeps the display on for sessions started on this Mac. You can still lock it manually."
                 : "macOS controls display sleep and locking. Monitoring continues with the lid open.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct VisitTrackingSettings: View {
    enum Mode { case live, settings }

    @ObservedObject var monitor: Monitor
    let mode: Mode

    private var showInterval: Bool {
        mode == .settings || (monitor.trackingEnabled && !monitor.startingApprovedWatch)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SettingsToggle(title: "Track visits", symbol: "pawprint.fill", isOn: $monitor.trackingEnabled)
                .disabled(monitor.startingApprovedWatch || (!monitor.canTrack && !monitor.trackingEnabled))
            if showInterval {
                DetectionIntervalPicker(monitor: monitor)
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("Check interval")
                if mode == .settings {
                    Text(monitor.trackingEnabled
                        ? "Visits take about \(monitor.detectionInterval.rawValue)s to confirm."
                        : "Applies when you turn on tracking.")
                        .font(.callout).foregroundStyle(.secondary)
                        .help("Two checks confirm arrival and three confirm departure. Longer intervals can miss short visits.")
                }
            }
        }
    }
}

struct DetectionIntervalPicker: View {
    @ObservedObject var monitor: Monitor
    @Environment(\.dogPalette) private var palette

    var body: some View {
        HStack(spacing: 2) {
            ForEach(DetectionInterval.allCases, id: \.self) { interval in
                let selected = monitor.detectionInterval == interval
                Button {
                    monitor.detectionInterval = interval
                } label: {
                    Text("\(interval.rawValue)s")
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .frame(maxWidth: .infinity, minHeight: 26)
                        .foregroundStyle(selected ? palette.onFill : Color.primary)
                        .background(selected ? palette.fill : Color.clear, in: RoundedRectangle(cornerRadius: 7))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Check every \(interval.rawValue) seconds for this and future watches.")
                .accessibilityLabel("Every \(interval.rawValue) seconds")
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(3)
        .background(palette.inset, in: RoundedRectangle(cornerRadius: 9))
    }
}

enum AppVersion {
    static var label: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        guard let version, let build else { return "Development" }
        return "v\(version) (\(build))"
    }
}

struct DetectionSettings: View {
    @ObservedObject var monitor: Monitor
    var mode: VisitTrackingSettings.Mode = .live

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Detection").font(.headline)
            SettingsGroup {
                VisitTrackingSettings(monitor: monitor, mode: mode)
                Divider().padding(.leading, 28)
                SoundDetectionRows(monitor: monitor)
            }
            if let issue = monitor.soundIssue {
                Text(issue).font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

}

struct SoundDetectionRows: View {
    @ObservedObject var monitor: Monitor

    var body: some View {
        soundToggle(.detectBarks, "Barking", symbol: DogSound.Kind.bark.symbol)
        Divider().padding(.leading, 28)
        soundToggle(.detectWhimpersAndHowls, "Whimpering & howling", symbol: DogSound.Kind.whimper.symbol)
    }

    private func soundToggle(_ setting: Monitor.SoundSetting, _ title: String, symbol: String) -> some View {
        let enabled = setting == .detectBarks ? monitor.detectBarks : monitor.detectWhimpersAndHowls
        return SettingsToggle(title: title, symbol: symbol, isOn: Binding(get: { enabled }, set: { value in
            Task { await monitor.setSoundDetection(setting, enabled: value) }
        }))
        .disabled(!monitor.canChangeSoundDetection)
    }
}

private struct SettingsGroup<Content: View>: View {
    @Environment(\.dogPalette) private var palette
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(spacing: 8, content: content)
            .padding(.horizontal, 12).padding(.vertical, 10)
            .background(palette.subtle, in: RoundedRectangle(cornerRadius: 12))
    }
}

private struct SettingsToggle: View {
    @Environment(\.dogPalette) private var palette
    let title: String
    let symbol: String
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) {
            HStack(spacing: 8) {
                Image(systemName: symbol).frame(width: 20).foregroundStyle(isOn ? palette.accent : .secondary)
                Text(title).fontWeight(.medium)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(.switch).controlSize(.small).tint(palette.accent)
    }
}
