#if DEBUG
import SwiftUI
import WebKit
import CouchWatch

struct PhonePreview: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dogPalette) private var palette
    @State private var revision = 0

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("iPhone · Sample data", systemImage: "iphone").font(.headline)
                Spacer()
                Button("Reset") { revision += 1 }
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding(14)
            PhoneWebView(accent: Accent(palette.fill)?.value ?? Accent.original).id(revision)
        }
        .frame(width: 390, height: min(760, (NSScreen.main?.visibleFrame.height ?? 800) - 120))
    }
}

private struct PhoneWebView: NSViewRepresentable {
    let accent: Int
    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.setURLSchemeHandler(PreviewDashboard(accent: accent), forURLScheme: "dogcam-preview")
        let browser = WKWebView(frame: .zero, configuration: config)
        browser.isInspectable = true
        browser.uiDelegate = context.coordinator
        browser.load(URLRequest(url: URL(string: "dogcam-preview://phone/")!))
        return browser
    }
    func updateNSView(_ view: WKWebView, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator() }
    final class Coordinator: NSObject, WKUIDelegate {
        func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                     initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
            guard let window = webView.window else { completionHandler(false); return }
            let alert = NSAlert()
            alert.messageText = message
            alert.informativeText = "This only affects the preview."
            alert.addButton(withTitle: "Stop")
            alert.addButton(withTitle: "Cancel")
            alert.beginSheetModal(for: window) { completionHandler($0 == .alertFirstButtonReturn) }
        }
    }
}

// Serve the actual web assets in memory. No listener, camera, history or pairing.
@MainActor final class PreviewDashboard: NSObject, WKURLSchemeHandler {
    private let resources: URL = {
        if let root = Bundle.main.resourceURL,
           FileManager.default.fileExists(atPath: root.appendingPathComponent("Web/index.html").path) { return root }
        return URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources")
    }()
    private var assets: DashboardAssets?
    private let rgb: Int
    private let accent: String
    private let start = Date().timeIntervalSince1970 - 3600
    private var barks = true
    private var whimpers = true
    private var running = true
    private var waiting = false
    private var startedFromPhone = false
    private var live = false
    private var talkVolume = 60
    private var tracking = true
    private var entryAlerts = ["Couch": false, "Bed": false]
    private var length = 7200
    private var stopped: TimeInterval?
    private var pausedAt: TimeInterval?
    private var pauses: [[TimeInterval]] = []

    init(accent: Int) {
        rgb = accent
        self.accent = String(format: "#%06X", Accent(accent).readable(dark: true).value)
    }

    private func status() -> Response {
        let now = Date().timeIntervalSince1970
        let end = stopped ?? pausedAt ?? now
        let spans = pauses + (pausedAt.map { [[$0,end]] } ?? [])
        let active = max(1, end - start - spans.reduce(0) { $0 + $1[1] - $1[0] })
        let areas: [[String:Any]] = [
            ["name":"Couch", "color":"#82EBC4", "seconds":1080, "fraction":1080 / active],
            ["name":"Bed", "color":"#FFAF73", "seconds":900, "fraction":900 / active]
        ]
        let missing = max(0, active - 2280)
        let totals = areas + [
            ["id":"outside", "name":"Other place", "color":"#88A8E8", "seconds":300, "fraction":300 / active],
            ["id":"unknown", "name":"Not detected", "seconds":Int(missing), "fraction":missing / active]
        ]
        let sessions: [[String:Any]] = [
            ["id":"latest", "start":start, "end":end, "active":running || pausedAt != nil, "paused":pausedAt != nil, "pauses":spans, "areas":totals,
             "sounds":[["label":"Barking", "time":start+720], ["label":"Whimpering", "time":start+1500],
                       ["label":"Howling", "time":start+1770]], "outside":[[start+2250,start+2550]], "outsideColor":"#88A8E8"],
            ["id":"previous", "start":start - 7200, "end":start - 5400, "active":false, "areas":[]]
        ]
        let visits: [[String:Any]] = areas.enumerated().map { index, area in
            let offset = index == 0 ? 240.0 : 1320.0
            let seconds = index == 0 ? 1080.0 : 900.0
            return ["id":String(index), "session":"latest", "area":area["name"]!, "color":area["color"]!,
                    "start":start + offset, "end":start + offset + seconds,
                    "entryTitle":index == 0 ? "Entered Couch" : "Moved from Couch to Bed",
                    "outcome":index == 0 ? "Moved to Bed" : "Bed · Last sighting",
                    "move":index == 0, "reason":index == 0 ? "exit" : "lost",
                    "duration":seconds, "offset":offset / active, "width":seconds / active]
        }
        let observation = tracking ? "Francis is on the couch" : (barks || whimpers ? "Area visit tracking off" : "Camera only")
        var data: [String:Any] = ["csrf":"preview", "title":"Francis CouchWatch", "accent":accent,
                      "watch":running ? "latest" : "", "now":now, "until":start + Double(length),
                      "last":running ? now : 0, "lastDetection":running && tracking ? now - 2 : 0,
                      "canTrack":true, "tracking":tracking,
                      "canExtend":running && !startedFromPhone && length < 21600, "fresh":running, "live":live ? "sample" : "",
                      "fallback":true, "audio":false, "observation":running ? observation : "Camera off",
                      "visitIndicator":running && tracking ? "checking" : "",
                      "sessions":sessions, "visits":Array(visits.reversed()),
                      "soundEnabled":barks || whimpers, "soundListening":running && (barks || whimpers), "remoteWatch":running && startedFromPhone]
        data["talkVolume"] = talkVolume
        data["paused"] = pausedAt != nil
        data["version"] = AppVersion.label
        data["barks"] = barks
        data["whimpers"] = whimpers
        data["microphoneAuthorized"] = true
        data["canChangeSound"] = running
        data["saveSoundClips"] = true
        if waiting || pausedAt != nil {
            data["standby"] = "sample-standby"
            if pausedAt == nil {
                data["defaultMinutes"] = 60
                data["entryAlerts"] = areas.compactMap { area -> [String:Any]? in
                    guard let name = area["name"] as? String else { return nil }
                    return ["id": name, "name": name, "color": area["color"] ?? "", "enabled": entryAlerts[name] == true]
                }
            }
            else { data["standbyUntil"] = start + Double(length) }
        }
        return .json(data)
    }

    func response(for request: URLRequest) throws -> Response {
        if assets == nil { assets = try DashboardAssets(resources: resources) }
        guard let path = request.url?.path else { return Response(404) }
        if let file = assets?.response(for: path, accent: rgb) { return file }
        switch path {
        case "/status": return status()
        case "/talk-volume":
            guard live, let raw = request.value(forHTTPHeaderField: "X-Talk-Volume"),
                  let percent = Int(raw), (1...100).contains(percent) else { return Response(400) }
            talkVolume = percent
        case "/sound-detection":
            guard running, let value = request.value(forHTTPHeaderField: "X-Enabled"),
                  ["on", "off"].contains(value) else { return Response(400) }
            switch request.value(forHTTPHeaderField: "X-Detector") {
            case "barks": barks = value == "on"
            case "whimpers": whimpers = value == "on"
            default: return Response(400)
            }
        case "/tracking":
            guard let value = request.value(forHTTPHeaderField: "X-Tracking"),
                  ["on", "off"].contains(value) else { return Response(400) }
            tracking = value == "on"
        case "/pause":
            guard running else { return Response(409) }
            running = false
            live = false
            pausedAt = Date().timeIntervalSince1970
        case "/disarm", "/standby/end", "/return-to-standby", "/standby/new":
            waiting = request.url?.path == "/return-to-standby" || request.url?.path == "/standby/new"
            running = false
            live = false
            let now = Date().timeIntervalSince1970
            if let pausedAt { pauses.append([pausedAt, now]) }
            pausedAt = nil
            startedFromPhone = false
            stopped = now
        case "/standby/entry-alert":
            guard waiting, let name = request.value(forHTTPHeaderField: "X-Area"), entryAlerts[name] != nil,
                  let enabled = request.value(forHTTPHeaderField: "X-Enabled") else { return Response(409) }
            entryAlerts[name] = enabled == "on"
        case "/standby/start":
            guard !running, waiting || pausedAt != nil else { return Response(409) }
            let minutes = request.value(forHTTPHeaderField: "X-Minutes")
            let until = request.value(forHTTPHeaderField: "X-Until")
            if let pausedAt {
                guard minutes == nil, until == nil else { return Response(409) }
                pauses.append([pausedAt, Date().timeIntervalSince1970])
                self.pausedAt = nil
            } else {
                guard let timer = Monitor.SessionLength(minutes: minutes, until: until)?.timer() else { return Response(409) }
                if let value = request.value(forHTTPHeaderField: "X-Tracking") { tracking = value == "on" }
                if let value = request.value(forHTTPHeaderField: "X-Barks") { barks = value == "on" }
                if let value = request.value(forHTTPHeaderField: "X-Whimpers") { whimpers = value == "on" }
                length = Int(Date().timeIntervalSince1970 - start) + timer.remaining()
                startedFromPhone = true
            }
            waiting = false
            stopped = nil
            running = true
        case "/extend": length += 1800
        case "/live": live = true; return .json(["id":"sample"])
        case "/end": live = false
        case "/renew": break
        case "/thumbnail/0", "/thumbnail/1", "/photo/0", "/photo/1", "/media/sample/still.jpg":
            let bytes = try Data(contentsOf: resources.appendingPathComponent("RestingDog.svg"))
            var photo = Response(200, bytes, "image/svg+xml")
            photo.fields["X-Captured"] = String(Date().timeIntervalSince1970)
            return photo
        default: return Response(404)
        }
        return Response(204)
    }

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        do {
            let result = try response(for: task.request)
            var fields = result.fields
            fields["Content-Type"] = result.type
            fields["Cache-Control"] = "no-store"
            guard let url = task.request.url, let response = HTTPURLResponse(url: url, statusCode: result.status,
                httpVersion: nil, headerFields: fields) else { throw URLError(.badServerResponse) }
            task.didReceive(response)
            if !result.data.isEmpty { task.didReceive(result.data) }
            task.didFinish()
        } catch { task.didFailWithError(error) }
    }
    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
}
#endif
