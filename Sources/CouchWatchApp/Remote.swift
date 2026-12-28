import AppKit
import AVFoundation
import Network
import CryptoKit
import CouchWatch

@MainActor protocol RemoteWatch: AnyObject {
    var phase: Monitor.Phase { get }
    var watchID: String { get }
    var phoneObservation: PhoneObservation { get }
    var trackingEnabled: Bool { get }
    var canTrack: Bool { get }
    var detectionInterval: DetectionInterval { get }
    var accentRGB: Int { get }
    func setSessionTracking(_ interval: DetectionInterval?)
    var error: String? { get }
    var countdown: Int { get }
    var canExtend: Bool { get }
    var fresh: Bool { get }
    var lastFrame: Date? { get }
    var lastDetection: Date? { get }
    var image: CGImage? { get }
    var visits: [Visit] { get }
    var sessions: [WatchSession] { get }
    var header: String { get }
    var dogName: String { get }
    func stream(to view: LiveCapture?)
    func extend()
    func stop(stalled: Bool)
    func tick()
}

extension Monitor: RemoteWatch {}

@MainActor final class Remote: ObservableObject {
    @Published private(set) var access: Access?
    @Published private(set) var listening = false
    @Published private(set) var dashboardActive = false
    private var lastDashboardContact: ContinuousClock.Instant?
    var manualSetup: Bool { access != nil && serve == nil && !reconnecting }

    private func clearContact() {
        lastDashboardContact = nil
        dashboardNeedsReload = false
        if dashboardActive {
            diagnostic(.connection, "Dashboard inactive")
            dashboardActive = false
        }
    }
    @Published private(set) var message: String?
    @Published private(set) var live: LiveCapture?
    @Published private(set) var microphoneOn = false
    @Published private(set) var permission = AVCaptureDevice.authorizationStatus(for: .audio)
    typealias ServerFactory = @MainActor (NWEndpoint.Port, @escaping (Request) -> Response) throws -> DashboardServer
    private let makeServer: ServerFactory
    private var server: DashboardServer?
    private var assets: [String:Response] = [:]
    private var dashboardVersion: String?
    @Published private(set) var dashboardNeedsReload = false
    private var homeIcon = HomeScreenIcon()
    weak var monitor: RemoteWatch?
    private var startController: Monitor? { monitor as? Monitor }

    private let makeView: (() -> LiveCapture)?
    @Published var liveSoundEnabled: Bool {
        didSet {
            UserDefaults.standard.set(liveSoundEnabled, forKey: "liveSoundEnabled")
            if !liveSoundEnabled { endLive() }
        }
    }

    private let pairings: PairingStore?
    private var triedLaunch = false
    @Published private(set) var pairingNotice: String?
    @Published private(set) var savingPairing = false
    @Published private(set) var resumeOnLaunch: Bool
    var hasSavedPairing: Bool { pairings?.hasPairing == true }

    private let checkAudioAuthorization: () -> Bool
    var microphoneAuthorized: Bool { checkAudioAuthorization() }
    private let locateCLI: () -> TailscaleCLI?
    private let resourceURL: URL?

    init(access: Access? = nil, pairings: PairingStore? = nil, locateCLI: @escaping () -> TailscaleCLI? = { TailscaleCLI.installed },
         resourceURL: URL? = Bundle.main.resourceURL,
         makeServer: @escaping ServerFactory = { try LoopbackServer(port: $0, handle: $1) },
         checkAudioAuthorization: @escaping () -> Bool = { AVCaptureDevice.authorizationStatus(for: .audio) == .authorized },
         makeView: (() -> LiveCapture)? = nil) {
        self.checkAudioAuthorization = checkAudioAuthorization
        liveSoundEnabled = UserDefaults.standard.object(forKey: "liveSoundEnabled") as? Bool
            ?? (AVCaptureDevice.authorizationStatus(for: .audio) == .authorized)
        self.pairings = pairings
        self.resumeOnLaunch = pairings?.resumeOnLaunch ?? false
        self.makeServer = makeServer
        self.locateCLI = locateCLI
        self.resourceURL = resourceURL
        self.access = access
        self.makeView = makeView
    }

    func requestSound() {
        Task { liveSoundEnabled = await allowMicrophone() }
    }

    func allowMicrophone() async -> Bool {
        // Preserve the live-audio preference before local sound detection grants mic access.
        UserDefaults.standard.set(liveSoundEnabled, forKey: "liveSoundEnabled")
        permission = AVCaptureDevice.authorizationStatus(for: .audio)
        if permission == .notDetermined {
            _ = await AVCaptureDevice.requestAccess(for: .audio)
            permission = AVCaptureDevice.authorizationStatus(for: .audio)
        }
        return permission == .authorized
    }

    @Published private(set) var detected: Access?
    @Published private(set) var checking = false
    @Published private(set) var starting = false
    @Published private(set) var approval: URL?
    @Published private(set) var reconnecting = false
    private var serve: ServeSession?
    private var setupTask: Task<Void, Never>?

    func detect() async {
        guard server == nil, !starting, !checking else { return }
        checking = true
        defer { checking = false }
        message = nil
        detected = nil
        guard let cli = locateCLI() else { return }
        do {
            detected = try await cli.identity()
        } catch { message = error.localizedDescription }
    }

    func setResumeOnLaunch(_ enabled: Bool) {
        resumeOnLaunch = enabled && hasSavedPairing && !manualSetup
        pairings?.resumeOnLaunch = resumeOnLaunch
    }

    // Apply the default only after successful managed setup. A saved choice
    // takes precedence, including when a replacement browser is paired.
    private func selectResumeDefault() {
        guard let pairings, !pairings.hasResumePreference, pairings.hasPairing,
              access?.pairing != nil, !manualSetup else { return }
        setResumeOnLaunch(true)
    }

    func resumeIfRequested() async {
        guard !triedLaunch else { return }
        triedLaunch = true
        guard resumeOnLaunch, server == nil, !starting, !checking else { return }
        await detect()
        guard !Task.isCancelled, resumeOnLaunch, detected != nil else { return }
        connect(restoringOnly: true)
    }

    private func restoredIdentity(_ identity: Access) async throws -> Access {
        var result = identity
        let record: SavedPairing?
        do {
            record = try await pairings?.load()
        } catch {
            diagnostic(.connection, "Keychain read failed")
            pairingNotice = "Couldn’t read the saved iPhone pairing from Keychain. Allow access and try again, or forget the pairing in Options."
            throw error
        }
        try Task.checkCancellation()
        pairingNotice = nil
        if let saved = record {
            guard result.restore(saved) else {
                forgetPairing()
                throw SetupError.changed
            }
        }
        return result
    }

    func connect(restoringOnly: Bool = false) {
        guard !checking, !starting, server == nil, let expected = detected,
              let cli = locateCLI() else { return }
        starting = true
        message = nil
        setupTask = Task {
            do {
                let identity = try await restoredIdentity(expected)
                try Task.checkCancellation()
                if restoringOnly && identity.pairing == nil {
                    setResumeOnLaunch(false)
                    fail("No saved iPhone pairing. Start the connection and pair again.")
                    return
                }
                try await checkDestination(cli, expected: identity)
                bind(identity, cli: cli)
            } catch {
                if !Task.isCancelled { fail(error.localizedDescription) }
            }
        }
    }

    func enable(host: String, login: String) {
        guard server == nil, !starting, !checking else { return }
        guard let access = Access(host: host, login: login) else {
            message = "Use the full Mac hostname ending in .ts.net and your Tailscale login."
            return
        }
        starting = true
        message = nil
        setupTask = Task {
            do {
                let identity = try await restoredIdentity(access)
                try Task.checkCancellation()
                setResumeOnLaunch(false)
                bind(identity, cli: nil)
            } catch {
                if !Task.isCancelled { fail(error.localizedDescription) }
            }
        }
    }

    private func bind(_ identity: Access, cli: TailscaleCLI?) {
        do {
            guard let root = resourceURL else { throw CocoaError(.fileNoSuchFile) }
            var revision = SHA256()
            assets.removeAll()
            for (file, type) in [("index.html","text/html"),("app.js","text/javascript"),("style.css","text/css"),
                                 ("apple-touch-icon.png","image/png"), ("walking-dog.svg","image/svg+xml")] {
                let bytes = try Data(contentsOf: root.appendingPathComponent("Web/" + file))
                revision.update(data: bytes)
                assets[file == "index.html" ? "/" : "/" + file] = Response(200, bytes, type.hasPrefix("text/") ? type + "; charset=utf-8" : type)
            }
            // A Home Screen app can stay open across Mac updates. Version the entire
            // dashboard together, without changing the paired bookmark.
            let version = revision.finalize().prefix(12).map { String(format: "%02x", $0) }.joined()
            dashboardVersion = version
            if var page = assets["/"] {
                let html = String(decoding: page.data, as: UTF8.self)
                    .replacingOccurrences(of: "/app.js\"", with: "/app.js?v=\(version)\"")
                    .replacingOccurrences(of: "/style.css\"", with: "/style.css?v=\(version)\"")
                page.data = Data(html.utf8)
                assets["/"] = page
            }
            // Automatic sessions don't need a fixed port and can't accidentally
            // forward to an unrelated service already using port 8080.
            let listener = try makeServer(cli == nil ? 8080 : .any) { [weak self] in
                self?.respond($0) ?? Response(503)
            }
            server = listener
            listener.start { [weak self, weak listener] ready in
                guard let self, let listener, self.server === listener else { return }
                guard ready, let port = listener.port?.rawValue else {
                    self.fail(cli == nil ? "Cannot open 127.0.0.1:8080. Check whether it is in use."
                              : "Couldn’t open a private local port. Try again.")
                    return
                }
                if let cli {
                    self.startServe(cli, port: port, identity: identity)
                } else {
                    self.finishSetup(identity)
                    UserDefaults.standard.set(identity.host, forKey: "remote.host")
                    UserDefaults.standard.set(identity.login, forKey: "remote.login")
                }
            }
        } catch {
            fail("Cannot open the dashboard. Launch the packaged CouchWatch.app and try again.")
        }
    }

    private func checkDestination(_ cli: TailscaleCLI, expected: Access) async throws {
        let current = try await cli.identity()
        try Task.checkCancellation()
        guard current.host == expected.host, current.login == expected.login else { throw SetupError.changed }
        try await cli.routes().requireAvailable()
        try Task.checkCancellation()
    }

    private func startServe(_ cli: TailscaleCLI, port: UInt16, identity: Access) {
        setupTask = Task { [weak self] in
            do {
                try Task.checkCancellation()
                try await self?.openRoute(cli, port: port, identity: identity)
            } catch {
                if !Task.isCancelled { self?.fail(error.localizedDescription) }
            }
        }
    }

    private func openRoute(_ cli: TailscaleCLI, port: UInt16, identity: Access) async throws {
        let session = ServeSession(cli: cli, port: port)
        serve = session
        try session.start(onApproval: { [weak self] url in
            if self?.starting == true || self?.reconnecting == true { self?.approval = url }
        }, onExit: { [weak self, weak session] in
            // Startup failures are handled by the task waiting for readiness.
            guard let self, self.serve === session, self.listening else { return }
            self.recover(cli, port: port, identity: identity)
        })
        let start = ContinuousClock.now
        while session.running {
            try await Task.sleep(for: approval == nil ? .milliseconds(500) : .seconds(2))
            let config = try await cli.routes()
            try Task.checkCancellation()
            guard session.running else { throw SetupError.failed }
            if try config.ready(host: identity.host, port: port) {
                finishSetup(identity)
                monitorRoute(cli, port: port, identity: identity)
                return
            }
            if start.duration(to: .now) > (approval == nil ? .seconds(20) : .seconds(180)) {
                throw SetupError.timeout
            }
        }
        throw SetupError.failed
    }

    // Serve can lose its route without the foreground process exiting.
    private func monitorRoute(_ cli: TailscaleCLI, port: UInt16, identity: Access) {
        setupTask = Task { [weak self] in
            do {
                while !Task.isCancelled {
                    try await Task.sleep(for: .seconds(30))
                    let routes = try await cli.routes()
                    guard try routes.ready(host: identity.host, port: port) else { throw SetupError.failed }
                }
            } catch {
                if !Task.isCancelled { self?.recover(cli, port: port, identity: identity) }
            }
        }
    }

    // Keep the loopback port reserved and the latest pairing in memory. An
    // outage invalidates live media immediately, but never stops a local watch.
    private func recover(_ cli: TailscaleCLI, port: UInt16, identity: Access) {
        guard listening, server != nil else { return }
        setupTask?.cancel()
        listening = false
        diagnostic(.connection, "Tailscale disconnected · Retrying")
        reconnecting = true
        clearContact()
        endLive()
        serve?.stop()
        serve = nil
        setupTask = Task { [weak self] in
            var delay = 1
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(delay))
                    guard let self else { return }
                    try await self.checkDestination(cli, expected: identity)
                    self.message = nil
                    try await self.openRoute(cli, port: port, identity: identity)
                    return
                } catch {
                    guard !Task.isCancelled, let self else { return }
                    self.serve?.stop()
                    self.serve = nil
                    self.approval = nil
                    if case SetupError.changed = error {
                        self.detected = nil
                        self.forgetPairing()
                        self.fail(error.localizedDescription)
                        return
                    }
                    self.message = error.localizedDescription
                    delay = min(delay * 2, 15)
                }
            }
        }
    }

    private func finishSetup(_ identity: Access) {
        setupTask = nil
        approval = nil
        message = nil
        if !reconnecting {
            access = identity
            if identity.pairing == nil { issueCode() }
            else { selectResumeDefault() }
        }
        reconnecting = false
        diagnostic(.connection, access?.csrf == nil ? "Dashboard ready · Waiting for pairing" : "Dashboard ready · Paired")
        listening = true
        starting = false
    }

    func issueCode() { access?.issue() }

    private func savePairing(_ value: SavedPairing) {
        guard let pairings else { return }
        pairingNotice = nil
        savingPairing = true
        pairings.replace(with: value) { [weak self] success in
            guard let self else { return }
            diagnostic(.connection, success ? "Pairing saved" : "Could not save pairing")
            self.savingPairing = false
            if success {
                self.selectResumeDefault()
            } else {
                self.setResumeOnLaunch(false)
                self.pairingNotice = "Keychain couldn’t save this pairing. It will work until CouchWatch quits."
            }
        }
    }

    private func forgetPairing() {
        setResumeOnLaunch(false)
        savingPairing = false
        pairingNotice = nil
        guard hasSavedPairing else { return }
        pairings?.replace(with: nil) { [weak self] success in
            if !success {
                self?.pairingNotice = "Pairing revoked. Keychain couldn’t remove the old record."
            }
        }
    }

    private func fail(_ reason: String) {
        diagnostic(.connection, "Connection setup failed")
        stopAccess()
        message = reason
    }

    func disable() {
        diagnostic(.connection, "Access disabled · Pairing revoked")
        stopAccess()
        forgetPairing()
    }

    func stopAccess() {
        startController?.revokeRemoteStart()
        setupTask?.cancel()
        setupTask = nil
        starting = false
        reconnecting = false
        message = nil
        approval = nil
        clearContact()
        endLive()
        access = nil
        serve?.stop()
        serve = nil
        server?.stop()
        server = nil
        listening = false
    }

    func endLive() {
        guard let live else { return }
        diagnostic(.connection, "Live check ended")
        live.stop()
        monitor?.stream(to: nil)
        self.live = nil
        microphoneOn = false
    }

    func tick(now: ContinuousClock.Instant = .now) {
        // The visible dashboard requests status every two seconds. Allow a few
        // missed polls without losing the browser pairing or the live lease.
        if let lastDashboardContact, lastDashboardContact.duration(to: now) >= .seconds(8) {
            clearContact()
        }
        if access?.code != nil { access?.expire(now: now) }
        guard let live else { return }
        if !live.lease.valid() || monitor?.fresh != true || monitor?.phase != .armed { endLive() }
        else if microphoneOn != live.hasSound { microphoneOn = live.hasSound }
    }

    // Called after host, Tailscale identity, cookie and POST origin/CSRF checks.
    private func standbyRequest(_ request: Request) -> Response {
        guard ["/standby/start", "/standby/end", "/standby/new"].contains(request.path) else { return Response(404) }
        guard request.method == "POST", dashboardActive, let controller = startController,
              let grant = controller.standby, let pairing = grant.pairing, pairing == access?.pairing?.id,
              request.headers["x-standby"] == grant.token,
              request.headers["x-minutes"] == nil, request.headers["x-outlines"] == nil else { return Response(409) }
        if request.path != "/standby/start" {
            guard controller.paused, controller.phase == .idle else { return Response(409) }
            if request.path == "/standby/new" {
                return Response(controller.endAndReturnToStandby() ? 204 : 409)
            }
            controller.stop()
            return Response(204)
        }
        return Response(controller.startFromPhone() ? 204 : 409)
    }

    func respond(_ request: Request) -> Response {
        guard !reconnecting else { return Response(503) }
        guard access?.accepts(request) == true else { return Response(403) }
        let path = request.path
        if request.method != "POST" {
            if path == "/", var page = assets[path] {
                page.data = HomeScreenIcon.page(page.data, rgb: monitor?.accentRGB ?? Accent.original)
                return page
            }
            // The query is a cache key. Only the Mac's saved accent controls rendering.
            if path == HomeScreenIcon.path || path.hasPrefix(HomeScreenIcon.path + "?v="),
               let root = resourceURL, var icon = assets[HomeScreenIcon.path] {
                icon.data = homeIcon.png(resources: root, rgb: monitor?.accentRGB ?? Accent.original) ?? icon.data
                return icon
            }
            for file in ["/app.js", "/style.css"] where path.hasPrefix(file + "?v=") {
                if let asset = assets[file] { return asset }
            }
            if let asset = assets[path] { return asset }
        }
        if path == "/pair" {
            let response = access?.pair(request) ?? Response(403)
            if response.status == 204, let pairing = access?.pairing {
                startController?.revokeRemoteStart()
                savePairing(pairing)
                clearContact()
                endLive()
            }
            return response
        }
        guard access?.authorized(request) == true, let csrf = access?.csrf else { return Response(401) }
        guard let monitor else { return Response(503) }
        monitor.tick()
        if path.hasPrefix("/standby/") { return standbyRequest(request) }
        if request.method == "POST" {
            switch path {
            case "/extend", "/disarm", "/return-to-standby", "/live", "/tracking", "/pause", "/sound-detection":
                guard monitor.phase == .armed, request.headers["x-watch"] == monitor.watchID else {
                    return Response(409)
                }
                if path == "/return-to-standby" {
                    guard dashboardActive, request.headers["x-minutes"] == nil,
                          request.headers["x-outlines"] == nil else { return Response(409) }
                    return Response(startController?.endAndReturnToStandby() == true ? 204 : 409)
                }
                if path == "/pause" {
                    return Response(startController?.pauseFromPhone() == true ? 204 : 409)
                }
                if path == "/sound-detection" {
                    let setting: Monitor.SoundSetting
                    switch request.headers["x-detector"] {
                    case "barks": setting = .detectBarks
                    case "whimpers": setting = .detectWhimpersAndHowls
                    default: return Response(400)
                    }
                    guard let value = request.headers["x-enabled"], ["on", "off"].contains(value) else { return Response(400) }
                    return Response(startController?.setSessionSound(setting, enabled: value == "on") == true ? 204 : 409)
                }
                if path == "/tracking" {
                    let setting = request.headers["x-tracking"]
                    if setting == "off" {
                        monitor.setSessionTracking(nil)
                    } else {
                        guard let interval = DetectionInterval.allCases.first(where: { String($0.rawValue) == setting })
                        else { return Response(400) }
                        guard monitor.canTrack else { return Response(409) }
                        monitor.setSessionTracking(interval)
                    }
                    return Response(204)
                }
                if path == "/extend" {
                    guard monitor.canExtend else { return Response(409) }
                    monitor.extend()
                    return Response(204)
                }
                if path == "/disarm" { monitor.stop(stalled: false); return Response(204) }
                guard monitor.fresh else { return Response(409) }
                endLive()
                let view = makeView?() ?? LiveCapture(allowAudio: liveSoundEnabled)
                live = view
                diagnostic(.connection, "Live check requested")
                view.start()
                monitor.stream(to: view)
                return .json(["id": view.lease.id])
            case "/renew", "/end":
                guard let live, let id = request.headers["x-view"], live.lease.id == id else { return Response(410) }
                if path == "/end" { endLive(); return Response(204) }
                return Response(live.lease.renew(id) ? 204 : 410)
            default: return Response(404)
            }
        }

        if path == "/status" {
            let outdated = dashboardVersion != nil && request.headers["x-dashboard-version"] != dashboardVersion
            if request.method == "GET" {
                if dashboardNeedsReload != outdated {
                    dashboardNeedsReload = outdated
                    diagnostic(.connection, outdated ? "Dashboard update available · Reload the iPhone page" : "Dashboard up to date")
                }
                lastDashboardContact = .now
                if !dashboardActive {
                    diagnostic(.connection, "Dashboard connected")
                    dashboardActive = true
                }
            }
            let now = Date()
            let armed = monitor.phase == .armed
            let retained = monitor.visits.filter { $0.visible(at: now) }
            let groups = Dictionary(grouping: retained, by: \.session)
            var visits: [[String:Any]] = []
            var sessions: [[String:Any]] = []
            for watch in monitor.sessions {
                let report = SessionReview(watch, visits: groups[watch.id] ?? [], now: now)
                let summaries: [[String:Any]] = report.breakdown.map { item in
                    ["id": item.id, "name": item.name, "color": String(format: "#%06X", item.color ?? 0x849095),
                     "seconds": Int(item.seconds), "fraction": item.fraction ?? -1]
                }
                var details: [String:Any] = ["id": watch.id.uuidString, "start": watch.start.timeIntervalSince1970,
                    "end": report.chart.end.timeIntervalSince1970, "active": watch.end == nil, "areas": summaries]
                details["paused"] = watch.paused
                details["pauses"] = report.pauses.map {
                    [$0.start.timeIntervalSince1970, min($0.end, report.chart.end).timeIntervalSince1970]
                }
                details["sounds"] = watch.sounds.map { sound -> [String:Any] in
                    var item: [String:Any] = ["label":sound.kind.title, "time":sound.time.timeIntervalSince1970]
                    if let clip = sound.clipID { item["clip"] = clip.uuidString }
                    if let photo = sound.photo {
                        item["photo"] = photo.id.uuidString
                        item["captured"] = photo.time.timeIntervalSince1970
                    }
                    return item
                }
                // Dashboard versions predating sound types display a list of barking timestamps.
                if outdated {
                    details["barks"] = watch.sounds.filter { $0.kind == .bark }.map { $0.time.timeIntervalSince1970 }
                }
                if watch.outside != nil {
                    details["outside"] = report.outside.map { [$0.start.timeIntervalSince1970, $0.end.timeIntervalSince1970] }
                    details["outsideColor"] = String(format: "#%06X", SessionReview.outsideColor)
                }
                sessions.append(details)
                for row in report.activity.reversed() {
                    let event = row.interval
                    let visit = row.entry.visit
                    visits.append(["id": visit.id.uuidString, "session": watch.id.uuidString,
                        "area": visit.area.name, "color": String(format: "#%06X", visit.area.color),
                        "start": visit.start.timeIntervalSince1970, "end": visit.end?.timeIntervalSince1970 ?? 0,
                        "entryTitle": row.entry.title, "outcome": row.outcome?.outcomeLabel ?? "In progress",
                        "gapDuration": row.gapDuration ?? "",
                        "move": row.outcome?.movedFrom != nil, "reason": visit.reason?.rawValue ?? "open",
                        "duration": Int(event.seconds), "offset": event.offset, "width": event.width])
                }
            }
            let observation: PhoneObservation
            if !armed {
                observation = PhoneObservation(title: monitor.error == nil ? "Camera off" : "Monitoring stopped · check the Mac")
            } else if !monitor.fresh {
                observation = PhoneObservation(title: "Camera stalled")
            } else {
                observation = monitor.phoneObservation
            }
            var status: [String:Any] = ["csrf": csrf, "watch": armed ? monitor.watchID : "",
                "dogName": monitor.dogName.trimmingCharacters(in: .whitespacesAndNewlines),
                "tracking": monitor.trackingEnabled,
                "until": armed ? now.timeIntervalSince1970 + Double(monitor.countdown) : 0,
                "canExtend": monitor.canExtend, "now": now.timeIntervalSince1970,
                "lastDetection": armed && monitor.trackingEnabled ? monitor.lastDetection?.timeIntervalSince1970 ?? 0 : 0,
                "last": armed ? monitor.lastFrame?.timeIntervalSince1970 ?? 0 : 0,
                "observation": observation.title,
                "fresh": armed && monitor.fresh, "visits": visits]
            status["dashboardVersion"] = dashboardVersion
            status["version"] = AppVersion.label
            status["visitIndicator"] = observation.indicator?.rawValue
            if let controller = startController, let grant = controller.standby,
               let pairing = grant.pairing, pairing == access?.pairing?.id {
                status["observation"] = outdated ? "Standby · Reload this page to start" :
                    (controller.startingApprovedWatch ? "Starting camera…" : "Ready to start")
                status["standby"] = grant.token
                switch grant.timing {
                case let .duration(minutes):
                    status["sessionSeconds"] = minutes * 60
                case let .deadline(timer):
                    status["standbyUntil"] = now.timeIntervalSince1970 + Double(timer.remaining())
                }
                status["startingWatch"] = controller.startingApprovedWatch
            }
            if let timing = startController?.nextSessionTiming {
                switch timing {
                case let .duration(minutes): status["nextSessionSeconds"] = minutes * 60
                case let .deadline(timer): status["nextSessionUntil"] = now.timeIntervalSince1970 + Double(timer.remaining())
                }
            }
            status["paused"] = startController?.paused == true
            status["remoteWatch"] = startController?.remoteWatch == true
            status["saveSoundClips"] = startController?.saveSoundClips == true
            status["barks"] = startController?.detectBarks == true
            status["whimpers"] = startController?.detectWhimpersAndHowls == true
            status["microphoneAuthorized"] = microphoneAuthorized
            status["canChangeSound"] = armed && startController?.canChangeSoundDetection == true
            status["soundListening"] = startController?.soundListening == true
            status["soundEnabled"] = startController?.soundEnabled == true
            status["soundIssue"] = startController?.soundIssue != nil
            status["sessions"] = sessions
            status["title"] = monitor.header
            status["canTrack"] = monitor.canTrack
            status["interval"] = monitor.detectionInterval.rawValue
            status["icon"] = HomeScreenIcon.url(for: monitor.accentRGB)
            let dark = startController?.darkAppearance ?? true
            let tint = Accent(monitor.accentRGB)
            status["theme"] = dark ? "dark" : "light"
            status["accent"] = String(format: "#%06X", tint.readable(dark: dark).value)
            status["fill"] = String(format: "#%06X", tint.value)
            status["onFill"] = tint.luminance > 0.179 ? "#101116" : "#ffffff"
            let media: [String:Any] = [
                "live": live?.lease.id ?? "", "ready": live?.ready ?? false,
                "audio": live?.hasSound ?? false, "fallback": live?.fallback ?? false]
            status.merge(media) { _, value in value }
            var response = Response.json(status)
            if let cookie = access?.renewCookie(request) { response.fields["Set-Cookie"] = cookie }
            return response
        }
        if path.hasPrefix("/sound-clip/") {
            guard let id = UUID(uuidString: String(path.dropFirst("/sound-clip/".count))),
                  let wav = startController?.soundClip(id) else { return Response(404) }
            var response = Response(200, wav, "audio/wav")
            response.fields["Accept-Ranges"] = "bytes"
            return response.ranged(request.headers["range"])
        }
        if path.hasPrefix("/bark-photo/") {
            guard let id = UUID(uuidString: String(path.dropFirst("/bark-photo/".count))),
                  let jpeg = startController?.barkPhoto(id) else { return Response(404) }
            return Response(200, jpeg, "image/jpeg")
        }
        if path.hasPrefix("/photo/") {
            guard let visit = monitor.visits.first(where: { "/photo/" + $0.id.uuidString == path }),
                  visit.visible(at: Date()), monitor.sessions.contains(where: { $0.id == visit.session }) else {
                return Response(404)
            }
            return Response(200, visit.photo, "image/jpeg")
        }
        guard let live, live.lease.valid(), monitor.phase == .armed, monitor.fresh else { return Response(410) }
        let prefix = "/media/" + live.lease.id + "/"
        guard path.hasPrefix(prefix) else { return Response(404) }
        let name = String(path.dropFirst(prefix.count))
        if name == "still.jpg", let image = monitor.image, let time = monitor.lastFrame,
           let jpeg = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.65]) {
            var response = Response(200, jpeg, "image/jpeg")
            response.fields["X-Captured"] = String(time.timeIntervalSince1970)
            return response
        }
        return live.media(name, range: request.headers["range"])
    }
}
