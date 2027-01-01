import SwiftUI
import CoreImage.CIFilterBuiltins
import AVFoundation

enum QRCode {
    private static let context = CIContext(options: [.useSoftwareRenderer: true])
    static func image(_ address: String) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(address.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        return output.cgImage ?? context.createCGImage(output, from: output.extent)
    }
}

private struct ScanCode: View {
    let address: String
    @State private var image: CGImage?

    var body: some View {
        Group {
            if let image {
                Image(decorative: image, scale: 1)
                    .interpolation(.none).resizable().aspectRatio(1, contentMode: .fit)
                    .padding(18).background(.white, in: RoundedRectangle(cornerRadius: 12))
                    .accessibilityLabel("QR code")
            } else {
                Image(systemName: "qrcode").font(.largeTitle).foregroundStyle(.secondary)
            }
        }
        .task(id: address) { image = QRCode.image(address) }
    }
}

struct PhoneSetup: View {
    @Environment(\.dogPalette) private var palette
    @ObservedObject var remote: Remote
    @Environment(\.dismiss) private var dismiss
    @AppStorage("remote.host") private var host = ""
    @AppStorage("remote.login") private var login = ""
    @State private var manual = false
    @State private var editedPort: String?
    private var portText: String { editedPort ?? String(remote.suggestedHTTPSPort) }
    private var httpsPort: UInt16? {
        guard let port = UInt16(portText), port > 0 else { return nil }
        return port
    }
    private var canStart: Bool {
        guard let httpsPort else { return false }
        return remote.routes?.occupied(httpsPort) != true
    }
    @State private var extra: Extra?
    private enum Extra: String, Identifiable {
        case connection, install, sound
        var id: String { rawValue }
    }
    private let phoneDownload = "https://tailscale.com/download/ios"
    private var isManual: Bool { remote.access == nil ? manual : remote.manualSetup }
    private var status: PhoneSetupProgress { PhoneSetupProgress(remote, manual: isManual) }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 10) {
                Image(systemName: "iphone").font(.title2)
                Text(status.headline).font(.system(size: 18, weight: .semibold, design: .rounded))
                Spacer()
                Button { dismiss() } label: {
                    Image(systemName: "xmark.circle.fill").font(.title2).foregroundStyle(.secondary)
                }.buttonStyle(.plain).keyboardShortcut(.cancelAction).accessibilityLabel("Close")
            }
            if status.completed < 3 { checklist }
            if let notice = remote.pairingNotice {
                Label(notice, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            if remote.reconnecting {
                progress("Reconnecting to Tailscale…")
                if remote.access?.csrf != nil {
                    Text("Your pairing is saved. Reopen your Safari bookmark when Tailscale reconnects.")
                }
                if let approval = remote.approval {
                    Link("Open Tailscale approval", destination: approval)
                } else if let message = remote.message {
                    Text(message).foregroundStyle(.secondary)
                }
                accessControls
            } else if let access = remote.access {
                connected(access)
                accessControls
            } else if remote.starting {
                starting
            } else if remote.checking {
                progress("Checking Tailscale on this Mac…")
            } else {
                if remote.pairingNotice == nil, let message = remote.message {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
                if manual { advanced } else { automatic }
            }
        }
        .padding(24)
        .frame(width: 448, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(palette.surface)
        .task { await remote.detect() }
    }

    private var checklist: some View {
        HStack(spacing: 0) {
            step(1, isManual ? "Mac details" : "Mac on Tailscale", status.mac)
            step(2, isManual ? "Dashboard" : "Connection", status.access)
            step(3, "Pair iPhone", status.phone)
        }
        .padding(.vertical, 14)
        .background(palette.subtle, in: RoundedRectangle(cornerRadius: 13))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(status.completed) of 3 complete")
    }

    private func step(_ number: Int, _ title: String, _ state: PhoneSetupProgress.Step) -> some View {
        let active = !state.complete && state != .waiting
        return VStack(spacing: 7) {
            ZStack {
                HStack(spacing: 30) {
                    Rectangle().opacity(number == 1 ? 0 : 1)
                    Rectangle().opacity(number == 3 ? 0 : 1)
                }.frame(height: 1).foregroundStyle(.quaternary)
                switch state {
                case .done:
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.secondary)
                case .current:
                    Image(systemName: "\(number).circle.fill").foregroundStyle(palette.accent)
                case .waiting:
                    Image(systemName: "\(number).circle").foregroundStyle(.tertiary)
                }
            }.font(.system(size: 22, weight: .medium))
            Text(title).font(.callout.weight(active ? .semibold : .regular))
                .foregroundStyle(active ? Color.primary : Color.secondary)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(state.complete ? "Complete" : active ? "Current step" : "Waiting")
    }

    private var options: some View {
        Menu("Options") {
            if remote.access == nil {
                if remote.hasSavedPairing {
                    Button("Forget paired iPhone", role: .destructive) { remote.disable() }
                }
                if remote.detected != nil {
                    Button("Check again") { Task { await remote.detect() } }
                }
                Button("Set up Serve manually") { manual = true }
            } else if remote.access?.csrf != nil && remote.access?.code == nil && !remote.reconnecting {
                Button("Pair another browser") { remote.issueCode() }
            }
            if remote.access != nil || remote.detected != nil {
                Button("Connection details…") { extra = .connection }
            }
            Button("Get Tailscale for iPhone…") { extra = .install }
            Button("Sound for live checks…") { extra = .sound }
            if status.showDone {
                Divider()
                disableAccess
            }
        }
        .menuStyle(.borderlessButton).fixedSize()
        .popover(item: $extra) { item in
            VStack(alignment: .leading, spacing: 12) {
                switch item {
                case .connection:
                    if let identity = remote.access ?? remote.detected {
                        Text("Connection details").font(.headline)
                        Label(identity.login, systemImage: "person.crop.circle")
                        Label(identity.host, systemImage: "laptopcomputer")
                        if let port = remote.access?.httpsPort ?? httpsPort {
                            Text("Private HTTPS uses port \(String(port)). Your Tailscale access rules stay unchanged.")
                                .foregroundStyle(.secondary)
                        }
                    }
                case .install: installPhone
                case .sound: sound
                }
            }.textSelection(.enabled).frame(maxWidth: 310).fixedSize(horizontal: false, vertical: true).padding(18)
        }
    }

    private var disableAccess: some View {
        Button("Disable access", role: .destructive) { remote.disable() }
            .help("Stop private access and revoke pairing")
    }

    private var accessControls: some View {
        HStack {
            options
            Spacer()
            if remote.live != nil {
                Button("Close live preview") { remote.endLive() }
            }
            if status.showDone {
                Button { dismiss() } label: {
                    Text("Done").fontWeight(.semibold)
                        .frame(minWidth: 96, minHeight: 36)
                }
                .buttonStyle(PrimaryButtonStyle())
                .keyboardShortcut(.defaultAction)
                .disabled(remote.savingPairing)
                .help("Close setup and keep the dashboard available")
            } else {
                disableAccess
            }
        }
    }

    private func progress(_ text: String) -> some View {
        HStack(spacing: 12) {
            ProgressView().progressViewStyle(PawProgressStyle(size: 22))
            Text(text)
        }
    }

    private var portSettings: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("HTTPS port")
                TextField("443", text: Binding(get: { portText }, set: { editedPort = $0 }))
                    .accessibilityLabel("HTTPS port")
                    .monospacedDigit().frame(width: 72)
                    .disabled(remote.hasSavedPairing)
                if let httpsPort, remote.routes?.occupied(httpsPort) == true {
                    Text("In use").foregroundStyle(.orange)
                    Button("Check again") { Task { await remote.detect() } }.buttonStyle(.link)
                } else if editedPort == nil, remote.suggestedHTTPSPort != remote.preferredHTTPSPort {
                    Text("Port \(String(remote.preferredHTTPSPort)) is in use.")
                        .foregroundStyle(.secondary)
                }
            }
            if httpsPort == nil {
                Text("Enter a port from 1 to 65535.").foregroundStyle(.orange)
            } else if !canStart {
                Text(remote.hasSavedPairing
                     ? "To change ports, choose Options → Forget paired iPhone, then pair again."
                     : "Choose another port. Existing Serve and Funnel routes will stay unchanged.")
                    .foregroundStyle(.secondary)
            }
            if remote.routes?.hasRoutes == true || isManual {
                Text("Only share this hostname with services you trust. Safari can send them your pairing cookie across ports.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }.fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var automatic: some View {
        if let identity = remote.detected {
            VStack(alignment: .leading, spacing: 8) {
                Text(remote.hasSavedPairing
                    ? "Resume the connection to use your saved Safari bookmark."
                    : "Sign in to Tailscale on your iPhone as \(identity.login). Start the connection to get your QR code.")
                    .lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                Text("Public certificate logs may show this Mac’s hostname.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            portSettings
            HStack {
                options
                Spacer()
                Button { remote.connect(httpsPort: httpsPort) } label: {
                    Text(remote.hasSavedPairing ? "Resume connection" : "Start connection").fontWeight(.semibold)
                        .padding(.horizontal, 17).frame(height: 36)
                }.buttonStyle(PrimaryButtonStyle()).disabled(!canStart)
            }
        } else {
            Text("Connect this Mac to Tailscale. On your iPhone, sign in to Tailscale with the same account.")
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                options
                Spacer()
                if FileManager.default.fileExists(atPath: "/Applications/Tailscale.app") {
                    Button("Open Tailscale") {
                        NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications/Tailscale.app"))
                    }
                } else {
                    Link("Get Tailscale for Mac", destination: URL(string: "https://tailscale.com/download/mac")!)
                }
                Button("Check again") { Task { await remote.detect() } }
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    private var installPhone: some View {
        VStack(spacing: 8) {
            ScanCode(address: phoneDownload).frame(width: 146, height: 146)
            Link("Get Tailscale for iPhone", destination: URL(string: phoneDownload)!)
        }
    }

    @ViewBuilder private var starting: some View {
        if let approval = remote.approval {
            Text("Approve HTTPS in Tailscale").font(.headline)
            Text("Use the Tailscale page to enable private Serve. Leave public Funnel off. CouchWatch will continue here after approval.")
                .fixedSize(horizontal: false, vertical: true)
            Link("Open Tailscale approval", destination: approval).font(.headline)
            progress("Waiting for Tailscale…")
        } else {
            progress("Connecting…")
        }
        Button("Cancel setup") { remote.stopAccess() }
    }

    @ViewBuilder private var advanced: some View {
        Button("Back to automatic setup") {
            manual = false
            Task { await remote.detect() }
        }.buttonStyle(.link)
        portSettings
        Text("Check that the port is free with `tailscale serve status`. Enable the local dashboard to see the Terminal command.")
            .fixedSize(horizontal: false, vertical: true)
        TextField("mac.tailnet.ts.net", text: $host)
        TextField("Phone owner’s Tailscale login", text: $login)
        Button("Enable local dashboard") {
            if let httpsPort { remote.enable(host: host, login: login, httpsPort: httpsPort) }
        }.buttonStyle(.borderedProminent).disabled(host.isEmpty || login.isEmpty || !canStart)
    }

    @ViewBuilder private func connected(_ access: Access) -> some View {
        let paired = access.csrf != nil
        if isManual {
            VStack(alignment: .leading, spacing: 6) {
                Text("Run in Terminal. Stop with Control-C before disabling access.")
                Text("tailscale serve --https=\(String(access.httpsPort)) http://127.0.0.1:8080")
                    .font(.callout.monospaced()).textSelection(.enabled)
            }
        }
        if let code = access.code {
            HStack(spacing: 20) {
                ScanCode(address: access.pairingURL ?? access.dashboardURL).frame(width: 174, height: 174)
                VStack(alignment: .leading, spacing: 10) {
                    Text("Scan with your iPhone").font(.headline)
                    Text("Open in Safari to pair automatically.").fixedSize(horizontal: false, vertical: true)
                    Text("Manual code · \(code)").font(.callout.monospaced()).textSelection(.enabled)
                    Text("Expires in \(access.remainingSeconds)s").monospacedDigit().foregroundStyle(.secondary)
                }
            }
            if paired { Text("Pairing again disconnects the current browser.").foregroundStyle(.secondary) }
        } else {
            if paired {
                Text(remote.dashboardNeedsReload
                    ? "Reload the dashboard in Safari to get the latest controls. If you use the Home Screen app, close it fully and reopen it. Keep the existing pairing."
                    : remote.dashboardActive
                    ? "Bookmark the dashboard in Safari for your next check-in."
                    : "Open the dashboard in the same Safari profile to reconnect.")
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Label("Pairing code expired", systemImage: "clock").foregroundStyle(.secondary)
            }
            if !paired { Button("Show a new code") { remote.issueCode() } }
        }
        Text(access.dashboardURL).textSelection(.enabled).foregroundStyle(.secondary)
        if remote.savingPairing {
            progress("Saving pairing in Keychain…")
        } else if paired && remote.hasSavedPairing && !isManual {
            Toggle("Resume connection when CouchWatch opens", isOn: Binding(
                get: { remote.resumeOnLaunch }, set: remote.setResumeOnLaunch))
                .help("Restore standby for this iPhone when a saved camera view is available. The camera stays off until you start a session.")
        }

    }

    @ViewBuilder private var sound: some View {
        Text("Sound for live checks").font(.headline)
        Picker("Live audio", selection: $remote.liveSound) {
            Text("With sound detection").tag(Remote.LiveSound.detection)
            Text("Every live check").tag(Remote.LiveSound.always)
            Text("Off").tag(Remote.LiveSound.off)
        }
        .pickerStyle(.radioGroup).labelsHidden()
        if remote.liveSound == .off {
            Text("Live checks are video only. Dog sound detection can still run on this Mac.")
        } else {
            Text(remote.liveSound == .detection
                 ? "When either dog sound detector is listening, live video includes room audio. Your iPhone starts muted."
                 : "Every live check includes room audio, even when detection is off. Your iPhone starts muted.")
            if remote.permission == .notDetermined {
                Button("Allow microphone access…") { remote.requestSound() }
            } else if remote.permission != .authorized {
                Label("Allow microphone access in System Settings for sound.", systemImage: "mic.slash")
                    .foregroundStyle(.secondary)
            }
        }
    }
}
