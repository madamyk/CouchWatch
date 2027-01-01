import SwiftUI
import CouchWatch

@MainActor final class CouchWatchDelegate: NSObject, NSApplicationDelegate {
    var showDashboard: (() -> Void)?
    weak var monitor: Monitor?

    enum QuitChoice { case retry, cancel, discard }

    func prepareToQuit(decide: (String) -> QuitChoice) -> NSApplication.TerminateReply {
        guard let monitor else { return .terminateNow }
        monitor.remote.talk.stop()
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
    private let contentWidth: CGFloat = 1220

    private enum Page: String {
        case general = "General"
        case monitoring = "Monitoring"
    }

    var body: some View {
        GeometryReader { bounds in
            let layout = SettingsLayout(size: bounds.size)
            ScrollView {
                VStack(spacing: layout.gap) {
                    HStack(alignment: .top, spacing: layout.gap) {
                        column(.general, layout: layout) { general(layout) }
                        column(.monitoring, layout: layout) { monitoring }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .environment(\.settingsLayout, layout)
                    if updates.enabled {
                        softwareUpdates
                    } else {
                        Text("CouchWatch " + AppVersion.label)
                            .font(.callout).monospacedDigit().foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: contentWidth)
                .padding(.horizontal, bounds.size.width < 1100 ? 18 : 32)
                .padding(.vertical, layout.gap)
                .frame(maxWidth: .infinity, minHeight: max(0, bounds.size.height - layout.gap))
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .overlay {
            GeometryReader { bounds in
                // Keep the photo in the left margin, even when the controls scroll.
                let margin = max(18, (bounds.size.width - contentWidth) / 2)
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

    private func column(_ section: Page, layout: SettingsLayout, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: layout.compact ? 10 : 20) {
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
                if section == .monitoring {
                    Spacer()
                    Button { monitor.showingLogs = true } label: {
                        Label("Show Logs", systemImage: "list.bullet.rectangle")
                    }
                    .buttonStyle(.plain).foregroundStyle(palette.accent).font(.callout)
                    .help("Show Logs (⌥⌘L)")
                }
            }
            content()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(layout.short ? 9 : layout.compact ? 12 : 24)
        .background(palette.sidebar, in: RoundedRectangle(cornerRadius: 20))
        .overlay {
            RoundedRectangle(cornerRadius: 20).strokeBorder(Color.primary.opacity(0.07))
                .allowsHitTesting(false)
        }
    }

    private var softwareUpdates: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 14) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(palette.accent)
                    .frame(width: 34, height: 34)
                    .background(palette.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Software updates").font(.headline)
                    HStack(spacing: 6) {
                        Text(AppVersion.label).monospacedDigit().foregroundStyle(.secondary)
                        Text("·").foregroundStyle(.secondary)
                        Link("Release notes", destination: URL(string: "https://github.com/madamyk/CouchWatch/releases")!)
                            .foregroundStyle(palette.accent)
                    }
                    .font(.callout)
                }
                Spacer(minLength: 0)
                Toggle("Check daily", isOn: Binding(get: { updates.automaticChecks }, set: updates.setAutomaticChecks))
                    .accessibilityLabel("Check daily for updates")
                    .help("Check GitHub for signed CouchWatch updates every day.")
                Toggle("Download and install on quit", isOn: Binding(
                    get: { updates.automaticChecks && updates.automaticDownloads },
                    set: updates.setAutomaticDownloads))
                    .disabled(!updates.automaticChecks)
                Button(updates.actionTitle, action: updates.check)
                    .buttonStyle(PrimaryButtonStyle(updates.readyVersion == nil ? .secondary : .primary, compact: true))
                    .font(.callout)
                    .disabled(!updates.canCheck || !monitor.canRestartForUpdate)
            }
            .toggleStyle(.switch).controlSize(.small)
            if !monitor.canRestartForUpdate {
                hint("Updates can download now. Restart after setup or monitoring ends and your session is saved.")
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(palette.sidebar, in: RoundedRectangle(cornerRadius: 16))
        .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(Color.primary.opacity(0.07)).allowsHitTesting(false) }
    }

    @ViewBuilder private func general(_ layout: SettingsLayout) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 16) {
                Text("Dog’s name").font(.headline).fixedSize()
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
            }
            hint("“" + DogObservation.onCouch.text(name: monitor.dogName, area: monitor.areas.first?.name ?? "Couch") + "”")
        }

        if !layout.short { Divider() }
        AppearanceSettings(compact: layout.compact)
        if !layout.short { Divider() }

        VStack(alignment: .leading, spacing: 8) {
            Text("Mac preferences").font(.headline)
            SettingsGroup {
                SettingsPair {
                    SettingsToggle(title: "Show in Dock", symbol: "dock.rectangle", isOn: Binding(
                        get: { !hidden },
                        set: { show in
                            if NSApp.setActivationPolicy(show ? .regular : .accessory) {
                                hidden = !show
                                if show { CouchWatchDelegate.applyDockIcon() }
                                NSApp.activate()
                            }
                        }
                    ))
                    .help("The paw menu stays available in the menu bar.")
                } right: {
                    SettingsToggle(title: "Keep display awake", symbol: "sun.max", isOn: $monitor.keepDisplayAwake)
                }
            }
            DisplayHint(keepAwake: monitor.keepDisplayAwake)
        }

        TalkVolumeSettings(talk: monitor.remote.talk)
    }

    @ViewBuilder private var monitoring: some View {
        DetectionSettings(monitor: monitor, mode: .settings)
        NotificationSettings(monitor: monitor, push: monitor.remote.push)
        VStack(alignment: .leading, spacing: 10) {
            Text("Saved media").font(.headline)
            SettingsGroup {
                SettingsPair {
                    SettingsToggle(title: "Save exit photos", symbol: "photo", isOn: $monitor.saveExitPhotos)
                        .help("Save a photo when a visit ends. Exit photos are visible in Mac Activity.")
                } right: {
                    SettingsToggle(title: "Save sound clips", symbol: "waveform", isOn: $monitor.saveSoundClips)
                        .help("Save up to 5 seconds per detected episode for playback on your Mac and paired iPhone.")
                }
            }
            hint("Clips last up to 5s. Media expires after 24h or 7 days if archived.")
        }
    }

    private func hint(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.secondary)
            .lineSpacing(2).fixedSize(horizontal: false, vertical: true)
    }
}

private struct TalkVolumeSettings: View {
    @ObservedObject var talk: TalkPlayback

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Talk volume").font(.headline)
                Spacer()
                Text("\(talk.volume)%").monospacedDigit().foregroundStyle(.secondary)
            }
            SettingsGroup {
                HStack(spacing: 12) {
                    Image(systemName: "speaker.wave.2.fill").accessibilityHidden(true)
                    Slider(value: Binding(get: { Double(talk.volume) }, set: { talk.setVolume(Int($0.rounded())) }),
                           in: 1...100)
                        .accessibilityLabel("Talk volume")
                        .accessibilityValue("\(talk.volume)%")
                    Button { talk.preview() } label: {
                        Label("Preview", systemImage: "play.fill")
                    }
                    .help("Play a short chime on the built-in speakers")
                }
                .disabled(talk.playing)
            }
            if let issue = talk.issue {
                Text(issue).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct EntryAlertToggle: View {
    @Environment(\.dogPalette) private var palette
    @ObservedObject var monitor: Monitor
    let area: WatchArea

    var body: some View {
        Toggle(isOn: Binding(
            get: { monitor.alerts.areaIDs.contains(area.id) },
            set: { monitor.setEntryAlert(for: area.id, enabled: $0) }
        )) {
            HStack(spacing: 8) {
                Circle().fill(Accent(area.color).color).frame(width: 11, height: 11)
                    .frame(width: 20).accessibilityHidden(true)
                Text(area.name).fontWeight(.medium).lineLimit(1).truncationMode(.tail)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(.switch).controlSize(.small).tint(palette.accent)
        .disabled(!monitor.trackingEnabled)
        .accessibilityLabel("Notify on entry to " + area.name)
        .help(monitor.trackingEnabled ? "Notify on entry to " + area.name : "Turn on Track visits to manage entry alerts.")
    }
}

private struct NotificationSettings: View {
    @ObservedObject var monitor: Monitor
    @ObservedObject var push: WebPush

    var body: some View {
        let areas = monitor.savedAreas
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
                SettingsPair {
                    SettingsToggle(title: "Barking", symbol: DogSound.Kind.bark.symbol, isOn: $monitor.alerts.barking)
                } right: {
                    SettingsToggle(title: "Whimpering & howling", symbol: DogSound.Kind.whimper.symbol,
                                   isOn: $monitor.alerts.whimperingAndHowling)
                }
                if areas.isEmpty {
                    Divider()
                    Text("Save a watch area in camera setup to enable entry alerts.")
                        .font(.callout).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !areas.isEmpty {
                    Divider()
                    Text("Notify on entry").font(.callout.weight(.semibold))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                ForEach(Array(stride(from: 0, to: areas.count, by: 2)), id: \.self) { index in
                    Divider()
                    if index + 1 < areas.count {
                        SettingsPair {
                            EntryAlertToggle(monitor: monitor, area: areas[index])
                        } right: {
                            EntryAlertToggle(monitor: monitor, area: areas[index + 1])
                        }
                    } else {
                        EntryAlertToggle(monitor: monitor, area: areas[index]).font(.callout)
                    }
                }
            }
            Text(push.subscription == nil
                 ? "Enable alerts on your iPhone and matching detection above."
                 : "Enable matching detection above. Repeats are muted for 1 min.")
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
            DisplayHint(keepAwake: monitor.keepDisplayAwake)
        }
    }
}

private struct DisplayHint: View {
    let keepAwake: Bool
    var body: some View {
        Text(keepAwake
             ? "Applies to sessions started on this Mac. You can still lock it."
             : "The display can sleep while monitoring with the lid open.")
            .font(.callout).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct VisitTrackingSettings: View {
    @ObservedObject var monitor: Monitor

    var body: some View {
        SettingsToggle(title: "Track visits", symbol: "pawprint.fill", isOn: $monitor.trackingEnabled)
            .disabled(monitor.startingApprovedWatch || (!monitor.canTrack && !monitor.trackingEnabled))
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
    enum Mode { case live, settings }

    @ObservedObject var monitor: Monitor
    var mode: Mode = .live

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Detection").font(.headline)
            SettingsGroup {
                VisitTrackingSettings(monitor: monitor)
                if mode == .settings {
                    Divider()
                    VisitBreakSetting(seconds: $monitor.visitBreakSeconds)
                    Divider()
                    SettingsToggle(title: "Count any animal as my pet", symbol: "cat", isOn: $monitor.anyAnimal)
                        .help("Other pets that meet the confidence threshold can trigger visits and alerts.")
                    Divider()
                    PetConfidenceSetting(percent: $monitor.petFilter.minimumPercent)
                }
                Divider().padding(.leading, mode == .settings ? 0 : 28)
                SoundDetectionRows(monitor: monitor, paired: mode == .settings)
            }
            if let issue = monitor.soundIssue {
                Text(issue).font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

}

private struct VisitBreakSetting: View {
    @Environment(\.settingsLayout) private var layout
    @Environment(\.dogPalette) private var palette
    @Binding var seconds: Int

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    if !layout.narrow {
                        Image(systemName: "timer").frame(width: 20)
                            .foregroundStyle(seconds > 0 ? palette.accent : .secondary)
                            .accessibilityHidden(true)
                    }
                    Text("Ignore short breaks").fontWeight(.medium)
                }
                Text("A quick return to the same area counts as one visit.")
                    .font(.callout).foregroundStyle(.secondary)
                    .padding(.leading, layout.narrow ? 0 : 28)
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            Picker("Ignore short breaks", selection: $seconds) {
                Text("Off").tag(0)
                ForEach([5, 10, 15, 20, 30, 45, 60, 90, 120, 150, 180], id: \.self) { value in
                    Text(Duration.seconds(value).formatted(.units(allowed: [.minutes, .seconds], width: .abbreviated)))
                        .tag(value)
                }
            }
            .labelsHidden().pickerStyle(.menu).frame(width: 130)
        }
    }
}

private struct PetConfidenceSetting: View {
    @Binding var percent: Int
    @State private var draft: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Minimum pet confidence").fontWeight(.medium)
                Spacer()
                Text("\(draft ?? percent)%").monospacedDigit()
            }
            HStack {
                // Commit once per drag so the camera keeps following during adjustment.
                Slider(value: Binding(get: { Double(draft ?? percent) }, set: { draft = Int($0.rounded()) }),
                       in: 0...100) { editing in
                    if !editing, let value = draft {
                        percent = value
                        draft = nil
                    }
                }
                .accessibilityLabel("Minimum pet confidence")
                .accessibilityValue("\(draft ?? percent)%")
                Button("Reset to default") { percent = PetFilter.defaultPercent }
                    .controlSize(.small)
                    .disabled(percent == PetFilter.defaultPercent)
            }
            Text("Lower values can catch more sightings and increase false alerts.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct SoundDetectionRows: View {
    @ObservedObject var monitor: Monitor
    var paired = false

    var body: some View {
        let bark = soundToggle(.detectBarks, "Barking", symbol: DogSound.Kind.bark.symbol)
        let whimper = soundToggle(.detectWhimpersAndHowls, "Whimpering & howling", symbol: DogSound.Kind.whimper.symbol)
        if paired {
            SettingsPair { bark } right: { whimper }
        } else {
            bark
            Divider().padding(.leading, 28)
            whimper
        }
    }

    private func soundToggle(_ setting: Monitor.SoundSetting, _ title: String, symbol: String) -> some View {
        let enabled = setting == .detectBarks ? monitor.detectBarks : monitor.detectWhimpersAndHowls
        return SettingsToggle(title: title, symbol: symbol, isOn: Binding(get: { enabled }, set: { value in
            Task { await monitor.setSoundDetection(setting, enabled: value) }
        }))
        .disabled(!monitor.canChangeSoundDetection)
    }
}

private struct SettingsPair<Left: View, Right: View>: View {
    @ViewBuilder let left: () -> Left
    @ViewBuilder let right: () -> Right

    var body: some View {
        HStack(spacing: 10) {
            left().frame(minWidth: 0, maxWidth: .infinity)
            Divider()
            right().frame(minWidth: 0, maxWidth: .infinity)
        }
        .font(.callout)
        .fixedSize(horizontal: false, vertical: true)
    }
}

// Shared controls in the camera sidebar keep their normal spacing and icons.
private struct SettingsLayout: EnvironmentKey {
    static let defaultValue = SettingsLayout(size: CGSize(width: CGFloat.infinity, height: CGFloat.infinity))
    let size: CGSize
    var compact: Bool { size.height < 670 || size.width < 1090 }
    var short: Bool { size.height < 550 }
    var narrow: Bool { size.width < 1030 }
    var gap: CGFloat { short ? 8 : compact ? 12 : 20 }
}

private extension EnvironmentValues {
    var settingsLayout: SettingsLayout {
        get { self[SettingsLayout.self] }
        set { self[SettingsLayout.self] = newValue }
    }
}

private struct SettingsGroup<Content: View>: View {
    @Environment(\.settingsLayout) private var layout
    @Environment(\.dogPalette) private var palette
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(spacing: layout.short ? 5 : 8, content: content)
            .padding(.horizontal, layout.narrow ? 8 : 12).padding(.vertical, layout.short ? 6 : 10)
            .background(palette.subtle, in: RoundedRectangle(cornerRadius: 12))
    }
}

private struct SettingsToggle: View {
    @Environment(\.settingsLayout) private var layout
    @Environment(\.dogPalette) private var palette
    let title: String
    let symbol: String
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) {
            HStack(spacing: 8) {
                if !layout.narrow {
                    Image(systemName: symbol).frame(width: 20).foregroundStyle(isOn ? palette.accent : .secondary)
                        .accessibilityHidden(true)
                }
                Text(title).fontWeight(.medium)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(.switch).controlSize(.small).tint(palette.accent)
    }
}
