import SwiftUI
import CouchWatch

@MainActor final class CouchWatchDelegate: NSObject, NSApplicationDelegate {
    var showDashboard: (() -> Void)?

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
    @Environment(\.dogPalette) private var palette
    @ObservedObject var monitor: Monitor
    @AppStorage("hideDockIcon") private var hidden = false
    @FocusState private var editingName: Bool

    enum Page: String, CaseIterable {
        case general = "General"
        case monitoring = "Monitoring"
    }

    @State var page: Page = .general

    var body: some View {
        VStack(spacing: 0) {
            DashboardSwitch(options: Page.allCases, selection: $page,
                            foreground: palette.accent, highlight: palette.accent.opacity(0.13),
                            background: palette.inset) { page in
                Label(page.rawValue, systemImage: page == .general ? "gearshape" : "pawprint")
            }
            .padding(.bottom, 6)

            ScrollView {
                VStack(alignment: .leading, spacing: page == .general ? 20 : 13) {
                    switch page {
                    case .general:
                        general
                    case .monitoring:
                        monitoring
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 12).padding(.bottom, 18)
            }
            .id(page)
            .scrollIndicators(.automatic)

            Divider()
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
        .tint(palette.accent)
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
    }

    @ViewBuilder private var monitoring: some View {
        DetectionSettings(monitor: monitor, mode: .settings)
        VStack(alignment: .leading, spacing: 10) {
            Text("Saved media").font(.headline)
            SettingsGroup {
                SettingsToggle(title: "Save exit photos", symbol: "photo", isOn: $monitor.saveExitPhotos)
                    .help("Save a photo when a visit ends. Exit photos are visible in Mac History.")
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

struct VisitTrackingSettings: View {
    enum Mode { case summary, live, settings }

    @ObservedObject var monitor: Monitor
    let mode: Mode

    private var showInterval: Bool {
        mode == .settings || (mode != .summary && monitor.trackingEnabled && !monitor.startingApprovedWatch)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SettingsToggle(title: "Track visits", symbol: "pawprint.fill", isOn: $monitor.trackingEnabled)
                .disabled(monitor.startingApprovedWatch || (!monitor.canTrack && !monitor.trackingEnabled))
            if mode == .summary {
                Text(monitor.trackingEnabled ? "Every \(monitor.detectionInterval.rawValue) seconds" :
                        "Camera only · No visit photos")
                    .font(.callout).foregroundStyle(.secondary).padding(.leading, 28)
            }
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
            if monitor.trackingEnabled && (monitor.watchLength(at: Date()) ?? 0) <= Double(monitor.detectionInterval.rawValue)
                && monitor.phase != .armed && monitor.standby == nil {
                Text("Choose a longer watch or shorter interval to allow two checks.")
                    .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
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
                soundToggle(.detectBarks, "Barking", symbol: DogSound.Kind.bark.symbol)
                Divider().padding(.leading, 28)
                soundToggle(.detectWhimpersAndHowls, "Whimpering & howling", symbol: DogSound.Kind.whimper.symbol)
            }
            if let issue = monitor.soundIssue {
                Text(issue).font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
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
