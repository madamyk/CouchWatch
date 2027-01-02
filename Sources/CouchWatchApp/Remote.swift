import AppKit
import AVFoundation
import Network
import CouchWatch

@MainActor protocol RemoteWatch: AnyObject {
    var phase: Monitor.Phase { get }
    var watchID: String { get }
    var phoneObservation: PhoneObservation { get }
    var trackingEnabled: Bool { get }
    var canTrack: Bool { get }
    var accentRGB: Int { get }
    func setSessionTracking(_ enabled: Bool)
    var error: String? { get }
    var countdown: Int { get }
    var canExtend: Bool { get }
    var fresh: Bool { get }
    var lastFrame: Date? { get }
    var lastDetection: Date? { get }
    var image: CGImage? { get }
    var visits: [Visit] { get }
    func dashboardPhoto(_ id: UUID) -> Data?
    var sessions: [WatchSession] { get }
    var header: String { get }
    var dogName: String { get }
    func stream(to view: LiveCapture?)
    func extend()
    @discardableResult func stop(stalled: Bool) -> Bool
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
    typealias ServerFactory = @MainActor (NWEndpoint.Port, @escaping LoopbackServer.Handler) throws -> DashboardServer
    private let makeServer: ServerFactory
    private var server: DashboardServer?
    private var assets: DashboardAssets?
    @Published private(set) var dashboardNeedsReload = false
    let push: WebPush
    let talk: TalkPlayback
    let videoDisplay: VideoDisplay
    private var preparingVideo = false
    var makeVideoPlayer: (Data) async throws -> TalkPlayer = { try await VideoPlayer($0) }
    weak var monitor: RemoteWatch?
    private var startController: Monitor? { monitor as? Monitor }

    private let makeView: (() -> LiveCapture)?
    private let defaults: UserDefaults
    enum LiveSound: String { case detection, always, off }
    @Published var liveSound: LiveSound {
        didSet {
            defaults.set(liveSound.rawValue, forKey: "liveSound")
            updateLiveSound()
        }
    }

    var audioSource: LiveCapture.AudioSource {
        guard liveSound != .off, microphoneAuthorized else { return .none }
        if startController?.soundListening == true { return .detector }
        return liveSound == .always ? .microphone : .none
    }

    // Audio and video share a start time. If a new source is needed, let
    // the visible player request a fresh lease and start both tracks muted.
    private(set) var restartForAudio = false
    func updateLiveSound() {
        guard let live else { return }
        let desired = audioSource
        if live.source != desired { live.disableAudio() }
        restartForAudio = desired != .none && (live.source != desired || live.audioDisabled)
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

    init(access: Access? = nil, pairings: PairingStore? = nil, push: WebPush? = nil,
         defaults: UserDefaults = .standard,
         locateCLI: @escaping () -> TailscaleCLI? = { TailscaleCLI.installed },
         resourceURL: URL? = Bundle.main.resourceURL,
         talk: TalkPlayback? = nil, videoDisplay: VideoDisplay? = nil,
         makeServer: @escaping ServerFactory = { try LoopbackServer(port: $0, handle: $1) },
         checkAudioAuthorization: @escaping () -> Bool = { AVCaptureDevice.authorizationStatus(for: .audio) == .authorized },
         makeView: (() -> LiveCapture)? = nil) {
        self.videoDisplay = videoDisplay ?? VideoDisplay()
        self.talk = talk ?? TalkPlayback(defaults: defaults)
        self.checkAudioAuthorization = checkAudioAuthorization
        self.defaults = defaults
        // Honor explicit choices made with the original on/off switch.
        let previous = defaults.object(forKey: "liveSoundEnabled") as? Bool
        liveSound = defaults.string(forKey: "liveSound").flatMap(LiveSound.init(rawValue:))
            ?? previous.map { $0 ? .always : .off } ?? .detection
        self.pairings = pairings
        self.resumeOnLaunch = pairings?.resumeOnLaunch ?? false
        self.makeServer = makeServer
        self.locateCLI = locateCLI
        self.resourceURL = resourceURL
        self.access = access
        self.makeView = makeView
        self.push = push ?? WebPush()
        self.push.reset(restoring: access?.pairing?.push)
        self.push.onChange = { [weak self] subscription in
            guard let self, let pairing = self.access?.pairing else { return }
            self.pairings?.updatePush(subscription, for: pairing) { [weak self] success in
                if !success && subscription != nil {
                    self?.pairingNotice = "Keychain couldn’t save notifications. Enable them again after restarting CouchWatch."
                }
            }
        }
    }

    func requestSound() {
        Task { _ = await allowMicrophone() }
    }

    func allowMicrophone() async -> Bool {
        permission = AVCaptureDevice.authorizationStatus(for: .audio)
        if permission == .notDetermined {
            _ = await AVCaptureDevice.requestAccess(for: .audio)
            permission = AVCaptureDevice.authorizationStatus(for: .audio)
        }
        return permission == .authorized
    }

    @Published private(set) var detected: Access?
    @Published private(set) var routes: ServeRoutes?
    var preferredHTTPSPort: UInt16 { pairings?.httpsPort ?? 443 }
    var suggestedHTTPSPort: UInt16 {
        // Never move a saved browser to a different origin on launch or retry.
        if hasSavedPairing { return preferredHTTPSPort }
        return routes?.suggestedPort(preferred: preferredHTTPSPort) ?? preferredHTTPSPort
    }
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
        routes = nil
        guard let cli = locateCLI() else { return }
        do {
            detected = try await cli.identity()
            routes = try await cli.routes()
        } catch { message = error.localizedDescription }
    }

    func setResumeOnLaunch(_ enabled: Bool) {
        resumeOnLaunch = enabled && hasSavedPairing && !manualSetup
        pairings?.resumeOnLaunch = resumeOnLaunch
    }

    // Revocation and failed saves turn resume off. Only inherit a saved choice
    // when restoring an existing pairing or replacing its browser.
    private func selectResumeDefault(freshPairing: Bool = false) {
        guard let pairings, pairings.hasPairing, freshPairing || !pairings.hasResumePreference,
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
            guard (saved.httpsPort ?? 443) == identity.httpsPort else {
                throw SetupError.pairedPort(saved.httpsPort ?? 443)
            }
            guard result.restore(saved) else {
                forgetPairing()
                throw SetupError.changed
            }
        }
        return result
    }

    func connect(httpsPort: UInt16? = nil, restoringOnly: Bool = false) {
        guard !checking, !starting, server == nil, let detected,
              let expected = Access(host: detected.host, login: detected.login,
                                    httpsPort: httpsPort ?? suggestedHTTPSPort),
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

    func enable(host: String, login: String, httpsPort: UInt16 = 443) {
        guard server == nil, !starting, !checking else { return }
        guard let access = Access(host: host, login: login, httpsPort: httpsPort) else {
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
            assets = try DashboardAssets(resources: root)
            // Automatic sessions don't need a fixed port and can't accidentally
            // forward to an unrelated service already using port 8080.
            let listener = try makeServer(cli == nil ? 8080 : .any) { [weak self] in
                await self?.serve($0) ?? Response(503)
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
        let currentRoutes = try await cli.routes()
        try Task.checkCancellation()
        routes = currentRoutes
        try currentRoutes.requireAvailable(expected.httpsPort)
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
        let session = ServeSession(cli: cli, httpsPort: identity.httpsPort, localPort: port)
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
            if try config.ready(host: identity.host, httpsPort: identity.httpsPort, localPort: port) {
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
                    guard try routes.ready(host: identity.host, httpsPort: identity.httpsPort, localPort: port) else { throw SetupError.failed }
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
            push.reset(restoring: identity.pairing?.push)
            if identity.pairing == nil { issueCode() }
            else { selectResumeDefault() }
        }
        reconnecting = false
        diagnostic(.connection, access?.csrf == nil ? "Dashboard ready · Waiting for pairing" : "Dashboard ready · Paired")
        listening = true
        starting = false
        if access?.pairing != nil { startController?.restoreStandby() }
    }

    func issueCode() { access?.issue() }

    private func savePairing(_ value: SavedPairing) {
        guard let pairings else { return }
        pairingNotice = nil
        savingPairing = true
        let freshPairing = !pairings.hasPairing
        pairings.replace(with: value) { [weak self] success in
            guard let self else { return }
            diagnostic(.connection, success ? "Pairing saved" : "Could not save pairing")
            self.savingPairing = false
            if success {
                self.selectResumeDefault(freshPairing: freshPairing)
            } else {
                self.setResumeOnLaunch(false)
                self.pairingNotice = "Keychain couldn’t save this pairing. It will work until CouchWatch quits."
            }
        }
    }

    private func forgetPairing() {
        if access?.pairing != nil || hasSavedPairing { startController?.requireStandbyApproval() }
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
        forgetPairing()
        stopAccess()
    }

    func stopAccess() {
        push.reset()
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

    private func startLive(on monitor: RemoteWatch) -> Response {
        guard monitor.fresh else { return Response(409) }
        endLive()
        let view = makeView?() ?? LiveCapture(source: audioSource, playback: talk.gate)
        live = view
        diagnostic(.connection, "Live check requested")
        view.start()
        monitor.stream(to: view)
        return .json(["id": view.lease.id])
    }

    func endLive() {
        guard let live else { return }
        diagnostic(.connection, "Live check ended")
        talk.stop()
        live.stop()
        monitor?.stream(to: nil)
        self.live = nil
        restartForAudio = false
        microphoneOn = false
    }

    private(set) var battery: MacBattery?
    private var nextBatteryCheck: ContinuousClock.Instant?

    func tick(now: ContinuousClock.Instant = .now) {
        if access?.pairing != nil, now >= (nextBatteryCheck ?? now) {
            nextBatteryCheck = now + .seconds(15)
            battery = MacBattery.read()
            if let battery {
                push.updateBattery(battery, session: startController?.currentSessionID)
            }
        }
        // The visible dashboard requests status every two seconds. Allow a few
        // missed polls without losing the browser pairing or the live lease.
        if let lastDashboardContact, lastDashboardContact.duration(to: now) >= .seconds(8) {
            clearContact()
        }
        if access?.code != nil { access?.expire(now: now) }
        guard let live else { return }
        if !live.lease.valid() || monitor?.fresh != true || monitor?.phase != .armed { endLive() }
        else {
            updateLiveSound()
            if microphoneOn != live.hasSound { microphoneOn = live.hasSound }
        }
    }

    private var pairingBudget = RequestBudget()
    private var budgetID: UUID?
    private var reports = 0
    private(set) var reads = 0

    // In-process callers supplying their own synchronous store.
    func respond(_ request: Request) -> Response { route(request).render() }

    func serve(_ request: Request) async -> Response {
        guard !Task.isCancelled else { return Response(503) }
        let pairing = access?.pairing?.id
        if access?.authorized(request) == true {
            if pairing != budgetID { pairingBudget = RequestBudget(); budgetID = pairing }
            guard pairingBudget.admit(request) else { return Response(429) }
        }
        let job = route(request)
        let controller = startController
        let revision = controller?.historyRevision
        let lease = live?.lease
        let result: Response
        switch job.kind {
        case .ready:
            let response = job.render()
            if response.status == 204, let controller, controller.writing,
               ["/pause", "/tracking", "/disarm", "/return-to-standby", "/standby/end", "/standby/new"].contains(request.path) {
                await controller.waitForWrites()
                guard pairing == access?.pairing?.id else { return Response(401) }
                if controller.hasPendingSave { return Response(507) }
            }
            return response
        case .video:
            guard !preparingVideo, !talk.playing else { return Response(409) }
            preparingVideo = true
            defer { preparingVideo = false }
            guard let player = try? await makeVideoPlayer(request.body) else { return Response(422) }
            // Loading media yields the control actor. Recheck pairing, watch, live
            // lease and display before changing the speakers or showing anything.
            guard !Task.isCancelled, pairing == access?.pairing?.id else { return Response(410) }
            let checked = route(request)
            guard checked.kind == .video else { return checked.render() }
            let ticket = request.headers["x-video-ticket"]
            guard let lease, lease === live?.lease else { return Response(410) }
            let response = await talk.startVideo(player) { [videoDisplay] in
                lease.valid() && videoDisplay.accepts(ticket)
            }
            if response.status == 204 { controller?.recordTalk(at: Date(), video: true) }
            return response
        case .storage:
            guard reads < 4, controller?.historyUnavailable != true else { return Response(429) }
            reads += 1
            defer { reads -= 1 }
            result = (try? await (controller?.worker ?? HistoryWorker()).read(job.render)) ?? Response(503)
        case .live, .report:
            guard reports < 4 else { return Response(429) }
            reports += 1
            defer { reports -= 1 }
            result = await Task.detached(priority: .userInitiated, operation: job.render).value
        }
        // A pairing, archive or lease may have changed while work was queued.
        guard !Task.isCancelled, !reconnecting, pairing == access?.pairing?.id,
              access?.authorized(request) == true else { return Response(401) }
        if job.kind == .live {
            guard lease === live?.lease, lease?.valid() == true, monitor?.fresh == true else { return Response(410) }
        } else if request.path != "/status" || request.headers["x-history-mode"] != "split" {
            guard revision == controller?.historyRevision, controller?.historyUnavailable != true else { return Response(409) }
        }
        return result
    }

    private func route(_ request: Request) -> DashboardReply {
        guard !reconnecting else { return DashboardReply(503) }
        guard access?.accepts(request) == true else { return DashboardReply(403) }
        let path = request.path
        if request.method != "POST",
           let response = assets?.response(for: path, accent: monitor?.accentRGB ?? Accent.original) {
            return DashboardReply(response)
        }
        if path == "/pair" {
            let replacing = access?.pairing != nil
            let response = access?.pair(request) ?? Response(403)
            if response.status == 204, let pairing = access?.pairing {
                push.reset()
                if replacing { startController?.requireStandbyApproval() }
                startController?.revokeRemoteStart()
                if !replacing { startController?.restoreStandby() }
                savePairing(pairing)
                clearContact()
                endLive()
            }
            return DashboardReply(response)
        }
        guard access?.authorized(request) == true, let csrf = access?.csrf else { return DashboardReply(401) }
        guard let monitor else { return DashboardReply(503) }
        monitor.tick()
        let actions = DashboardActions(monitor: monitor, dashboardActive: dashboardActive, pairingID: access?.pairing?.id)
        if path.hasPrefix("/standby/") { return DashboardReply(actions.standby(request)) }
        if request.method == "POST" {
            switch path {
            case "/push/enable", "/push/check", "/push/disable", "/push/test", "/push/mute", "/push/limit":
                return DashboardReply(push.configure(request, session: startController?.currentSessionID))
            case "/talk", "/talk-volume", "/talk-video", "/talk-video-check":
                guard monitor.phase == .armed, monitor.fresh,
                      request.headers["x-watch"] == monitor.watchID else { return DashboardReply(409) }
                guard let live, request.headers["x-view"] == live.lease.id,
                      live.lease.valid() else { return DashboardReply(410) }
                if path == "/talk-video" || path == "/talk-video-check" {
                    guard videoDisplay.accepts(request.headers["x-video-ticket"]) else { return DashboardReply(423) }
                    if path == "/talk-video-check" { return DashboardReply(204) }
                    return DashboardReply(.video) { Response(503) }
                }
                if path == "/talk-volume" {
                    guard let raw = request.headers["x-talk-volume"], let percent = Int(raw),
                          String(percent) == raw, (1...100).contains(percent) else { return DashboardReply(400) }
                    talk.setVolume(percent)
                    return DashboardReply(204)
                }
                let response = talk.play(request.body)
                if response.status == 204 { startController?.recordTalk(at: Date()) }
                return DashboardReply(response)
            case "/renew", "/end":
                guard let live, let id = request.headers["x-view"], live.lease.id == id else { return DashboardReply(410) }
                if path == "/end" { endLive(); return DashboardReply(204) }
                return DashboardReply(live.lease.renew(id) ? 204 : 410)
            default:
                return DashboardReply(actions.watch(request) {
                    if let replacing = request.headers["x-replace-view"], live?.lease.id != replacing { return Response(410) }
                    // A viewer may have started since the returning phone last polled /status.
                    if let previous = request.headers["x-resume-view"], let live, live.lease.id != previous {
                        return Response(410)
                    }
                    return startLive(on: monitor)
                })
            }
        }

        let content = DashboardContent(monitor: monitor, remote: self)
        if path == "/status" {
            let dashboardVersion = assets?.version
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
            let compact = request.headers["x-history-mode"] == "split"
            if !compact && startController?.historyUnavailable == true { return DashboardReply(503) }
            return content.status(csrf: csrf, dashboardVersion: dashboardVersion, outdated: outdated,
                                  compact: compact, cookie: access?.renewCookie(request))
        }
        if path == "/history" || path.hasPrefix("/session/") {
            guard let controller = startController, !controller.historyUnavailable else { return DashboardReply(503) }
            return content.history(path, revision: controller.historyRevision)
        }
        return content.media(request)
    }
}
