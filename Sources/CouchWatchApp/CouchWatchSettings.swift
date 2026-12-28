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

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            AppearanceSettings()
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("Dog detection interval", systemImage: "timer")
                        .font(.headline)
                    Spacer()
                    Button("Show Logs…") { monitor.showingLogs = true }
                        .buttonStyle(.link)
                }
                DetectionIntervalPicker(monitor: monitor)
                hint(monitor.trackingEnabled
                    ? "Visits take about \(monitor.detectionInterval.rawValue * 2) seconds to confirm. Short visits may be missed."
                    : "This interval applies the next time you turn on tracking.")
                Toggle(isOn: $monitor.closeUps) {
                    Text("Check for small dogs").fontWeight(.medium)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.toggleStyle(.switch).controlSize(.small)
                hint("If no animal is found, check the last sighting and up to three closer views. Uses extra processing.")
                Toggle(isOn: $monitor.saveExitPhotos) {
                    Text("Save exit photos").fontWeight(.medium)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.toggleStyle(.switch).controlSize(.small)
                hint("Save each confirmed exit in Mac History. Photos last 24 hours, or 7 days when archived.")
                Toggle(isOn: $monitor.saveSoundClips) {
                    Text("Save sound clips").fontWeight(.medium)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.toggleStyle(.switch).controlSize(.small)
                hint("With sound detection on, save up to 5 seconds per episode for playback here and on your paired iPhone. Clips expire with the session.")
            }
            Divider()
            SoundDetectionSettings(monitor: monitor)
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                Label("Dog’s name", systemImage: "tag").font(.headline)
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
            VStack(alignment: .leading, spacing: 7) {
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
                    Label("Show CouchWatch in the Dock", systemImage: "dock.rectangle")
                        .font(.headline).frame(maxWidth: .infinity, alignment: .leading)
                }.toggleStyle(.switch).controlSize(.small)
                hint("The paw menu is always available.")
            }
            Divider()
            HStack {
                Text("CouchWatch").fontWeight(.medium)
                Spacer()
                Text(AppVersion.label).monospacedDigit()
            }.font(.caption).foregroundStyle(.secondary)
        }
        .tint(palette.accent)
    }

    private func hint(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.secondary)
            .lineSpacing(2).fixedSize(horizontal: false, vertical: true)
    }
}

struct DetectionIntervalPicker: View {
    @ObservedObject var monitor: Monitor
    @Environment(\.dogPalette) private var palette

    var body: some View {
        HStack(spacing: 5) {
            ForEach(DetectionInterval.allCases, id: \.self) { interval in
                let selected = monitor.detectionInterval == interval
                Button {
                    monitor.detectionInterval = interval
                } label: {
                    Text("\(interval.rawValue)s")
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .frame(maxWidth: .infinity, minHeight: 32)
                        .foregroundStyle(selected ? palette.onFill : Color.primary)
                        .background(selected ? palette.fill : palette.subtle,
                                    in: RoundedRectangle(cornerRadius: 8))
                        .overlay {
                            RoundedRectangle(cornerRadius: 8)
                                .strokeBorder(selected ? palette.accent.opacity(0.6) : Color.clear)
                        }
                }
                .buttonStyle(.plain)
                .help("Check every \(interval.rawValue) seconds for this and future watches.")
                .accessibilityLabel("Every \(interval.rawValue) seconds")
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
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

struct SoundDetectionSettings: View {
    @Environment(\.dogPalette) private var palette
    @ObservedObject var monitor: Monitor

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Sound detection").font(.headline)
            VStack(spacing: 8) {
                soundToggle(.detectBarks, "Barking", symbol: DogSound.Kind.bark.symbol)
                Divider().padding(.leading, 28)
                soundToggle(.detectWhimpersAndHowls, "Whimpering & howling", symbol: DogSound.Kind.whimper.symbol)
            }
            .padding(.horizontal, 12).padding(.vertical, 10)
            .background(palette.subtle, in: RoundedRectangle(cornerRadius: 12))
            if let issue = monitor.soundIssue {
                Text(issue).font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func soundToggle(_ setting: Monitor.SoundSetting, _ title: String, symbol: String) -> some View {
        let enabled = setting == .detectBarks ? monitor.detectBarks : monitor.detectWhimpersAndHowls
        return Toggle(isOn: Binding(get: { enabled }, set: { value in
            Task { await monitor.setSoundDetection(setting, enabled: value) }
        })) {
            HStack(spacing: 8) {
                Image(systemName: symbol).frame(width: 20).foregroundStyle(enabled ? palette.accent : .secondary)
                Text(title).fontWeight(.medium)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(.switch).controlSize(.small).tint(palette.accent)
        .disabled(!monitor.canChangeSoundDetection)
    }
}
