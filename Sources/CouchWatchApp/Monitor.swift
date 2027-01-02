import SwiftUI
import CouchWatch

@MainActor final class Monitor: ObservableObject {
    enum Phase { case idle, preparing, armed }

    @Published var keepDisplayAwake: Bool {
        didSet {
            defaults.set(keepDisplayAwake, forKey: "keepDisplayAwake")
            updateDisplayActivity()
        }
    }
    private var localDisplayControl = false
    private var displayActivity: NSObjectProtocol?
    var keepingDisplayAwake: Bool { displayActivity != nil }

    // Display sleep is independent of the system sleep assertion retained in standby.
    private func updateDisplayActivity() {
        let needed = localDisplayControl && keepDisplayAwake
        guard needed != keepingDisplayAwake else { return }
        if needed {
            displayActivity = ProcessInfo.processInfo.beginActivity(
                options: .idleDisplaySleepDisabled, reason: "Keeping the CouchWatch camera preview visible")
        } else if let displayActivity {
            ProcessInfo.processInfo.endActivity(displayActivity)
            self.displayActivity = nil
        }
    }

    #if DEBUG
    enum MovieState { case off, requested, recording, saving }
    @Published private(set) var movieState: MovieState = .off
    @Published private(set) var lastMovie: URL?
    @Published private(set) var movieError: String?

    func toggleDebugMovie() {
        switch movieState {
        case .off:
            movieError = nil
            movieState = .requested
            if phase == .armed { beginDebugMovie() }
        case .requested: movieState = .off
        case .recording: stopDebugMovie()
        case .saving: break
        }
    }

    private func beginDebugMovie() {
        guard movieState == .requested else { return }
        movieState = .recording
        camera.setDebugMovie(DebugMovie { [weak self] result in
            guard let self else { return }
            if self.movieState == .recording { self.camera.setDebugMovie(nil) }
            self.movieState = .off
            switch result {
            case .success(let url):
                self.lastMovie = url
                diagnostic(.camera, "Debug movie saved")
            case .failure(let error):
                self.movieError = error.localizedDescription
                diagnostic(.camera, "Debug movie could not be saved")
            }
            self.notifyWaiters()
        })
        diagnostic(.camera, "Debug video recording started")
    }

    private func stopDebugMovie() {
        guard movieState == .recording else { return }
        movieState = .saving
        camera.setDebugMovie(nil)
    }
    #endif

    @Published var showingLogs = false
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var image: CGImage?
    @Published private(set) var latest = VisitObservation()
    var dog: CGRect? { latest.detection?.box }
    var areaMatch: WatchArea.Location { WatchArea.location(dog, in: areas) }
    var animalName: String? { latest.detection?.animalName }
    var dogScore: Float? { latest.dogScore }
    @Published private var detectionID: UUID?
    @Published var alerts: AlertPreferences {
        didSet { defaults.set(try? JSONEncoder().encode(alerts), forKey: "alertPreferences") }
    }

    func setEntryAlert(for id: UUID, enabled: Bool) {
        if enabled { alerts.areaIDs.insert(id) }
        else { alerts.areaIDs.remove(id) }
    }

    @Published var dogName: String {
        didSet { defaults.set(dogName, forKey: "dogName") }
    }
    var darkAppearance: Bool {
        switch defaults.string(forKey: "appearance") {
        case "Light": return false
        case "System": return NSApp?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) != .aqua
        default: return true
        }
    }
    var accentRGB: Int { defaults.object(forKey: "accentRGB") as? Int ?? Accent.original }

    @Published private(set) var detectBarks: Bool
    @Published private(set) var detectWhimpersAndHowls: Bool
    @Published private(set) var requestingSound = false
    var soundEnabled: Bool { detectBarks || detectWhimpersAndHowls }

    @Published private(set) var soundListening = false
    @Published private(set) var soundIssue: String?
    @Published var microphoneDenied = false
    private let requestMicrophone: () async -> Bool
    private let makeDogSoundSource: () -> DogSoundSource
    private var audio: SessionAudio?

    enum SoundSetting: String { case detectBarks, detectWhimpersAndHowls }

    var canChangeSoundDetection: Bool {
        canTrack && !requestingSound && !checkingStandbyAccess && (phase != .preparing || (!startingApprovedWatch && image != nil))
    }

    private func checkMicrophone() async -> Bool {
        let token = generation
        requestingSound = true
        let allowed = await requestMicrophone()
        guard generation == token else { return false }
        requestingSound = false
        microphoneDenied = !allowed
        soundIssue = allowed ? nil : "Allow microphone access in System Settings or turn off sound detection."
        return allowed
    }

    private func canBeginLocally() async -> Bool {
        guard phase == .preparing, standby == nil, ready else { return false }
        // Saved preferences can outlive the app's macOS microphone permission.
        if soundEnabled, !(await checkMicrophone()) { return false }
        return phase == .preparing && standby == nil && ready && fresh && (timer?.remaining() ?? 0) > 0
    }

    func setSoundDetection(_ setting: SoundSetting, enabled: Bool) async {
        guard canChangeSoundDetection else { return }
        // Editing idle defaults should not request microphone access before camera setup.
        if enabled, phase != .idle || standby != nil, !(await checkMicrophone()) { return }
        defaults.set(enabled, forKey: setting.rawValue)
        applySoundDetection(setting, enabled: enabled)
    }

    // Phone changes never prompt on the unattended Mac or overwrite its saved preferences.
    func setSessionSound(_ setting: SoundSetting, enabled: Bool) -> Bool {
        guard phase == .armed, canChangeSoundDetection, !enabled || remote.microphoneAuthorized else { return false }
        applySoundDetection(setting, enabled: enabled)
        return true
    }

    private func applySoundDetection(_ setting: SoundSetting, enabled: Bool) {
        switch setting {
        case .detectBarks: detectBarks = enabled
        case .detectWhimpersAndHowls: detectWhimpersAndHowls = enabled
        }
        if !soundEnabled { microphoneDenied = false }
        if !microphoneDenied { soundIssue = nil }
        if soundEnabled, let audio {
            audio.setEnabled(barks: detectBarks, whimpersAndHowls: detectWhimpersAndHowls)
        } else {
            updateDogSoundSource()
        }
    }

    func dashboardPhoto(_ id: UUID) -> Data? {
        try? history?.dashboardPhoto(id)
    }

    func barkPhoto(_ id: UUID, includeArchived: Bool = false) -> Data? {
        try? history?.barkPhoto(id, includeArchived: includeArchived)
    }

    func soundClip(_ id: UUID, includeArchived: Bool = false) -> Data? {
        try? history?.soundClip(id, includeArchived: includeArchived)
    }

    private func stopDogSoundSource() {
        safety.attach(microphone: nil)
        audio?.stop()
        audio = nil
        soundListening = false
        remote.updateLiveSound()
    }

    private func updateDogSoundSource() {
        stopDogSoundSource()
        guard soundEnabled, phase == .armed, let session, let history else { return }
        soundIssue = nil
        let recording = SessionAudio(session: session, history: history, worker: worker) { [weak self, id = session.id] change in
            guard let self, self.session?.id == id else { return }
            self.receiveAudio(change, sessionID: id)
        }
        recording.petFilter = petFilter
        audio = recording
        let source = makeDogSoundSource()
        recording.start(source, barks: detectBarks, whimpersAndHowls: detectWhimpersAndHowls,
                        saveClips: saveSoundClips)
        safety.attach(microphone: source)
    }

    func recordTalk(at time: Date, video: Bool = false) {
        guard phase == .armed, let id = session?.id, let history else { return }
        let marker = DogSound(kind: video ? .video : .talk, time: time)
        worker.submit({ try history.recordSound(marker, session: id) }) { [weak self] result in
            guard let self, self.session?.id == id else { return }
            if case .success = result { self.receiveAudio(.episode(marker), sessionID: id) }
            else { diagnostic(.tracking, "Couldn’t save message timestamp.") }
        }
    }

    private func receiveAudio(_ change: SessionAudio.Change, sessionID: UUID) {
        switch change {
        case .listening:
            soundListening = true
            remote.updateLiveSound()
            return
        case let .failed(message):
            soundIssue = message
            stopDogSoundSource()
            return
        case let .episode(sound):
            // The classifier can deliver an earlier sound after a talk marker.
            if let index = session?.sounds.firstIndex(where: { $0.time > sound.time }) {
                session?.sounds.insert(sound, at: index)
            } else {
                session?.sounds.append(sound)
            }
            if !sound.kind.isMessage {
                remote.push.notify(.sound(sound.kind), session: sessionID, preferences: alerts, dogName: dogName)
            }
        case let .photo(time, photo):
            guard let index = session?.sounds.lastIndex(where: { $0.time == time }) else { return }
            session?.sounds[index].photo = photo
        case let .clip(time, clip):
            guard let index = session?.sounds.lastIndex(where: { $0.time == time }) else { return }
            session?.sounds[index].clipID = clip
        }
        if let session, let row = allSessions.firstIndex(where: { $0.id == sessionID }) {
            allSessions[row] = session
        }
    }

    @Published var saveSoundClips: Bool {
        didSet {
            defaults.set(saveSoundClips, forKey: "saveSoundClips")
            audio?.saveClips = saveSoundClips
        }
    }

    @Published var visitBreakSeconds: Int {
        didSet { defaults.set(visitBreakSeconds, forKey: "visitBreakSeconds") }
    }

    @Published var saveExitPhotos: Bool {
        didSet { defaults.set(saveExitPhotos, forKey: "saveExitPhotos") }
    }
    var anyAnimal: Bool {
        get { petFilter.anyAnimal }
        set { petFilter.anyAnimal = newValue }
    }
    @Published var petFilter: PetFilter {
        didSet {
            guard petFilter != oldValue else { return }
            defaults.set(anyAnimal, forKey: "anyAnimal")
            defaults.set(petFilter.minimumPercent, forKey: "petConfidencePercent")
            diagnostic(.tracking, "Pet filter · " + petFilter.summary)
            audio?.petFilter = petFilter
            audio?.resetFrames()
            guard trackingEnabled else { return }
            // Discard in-flight checks and visual matches from the previous filter.
            detectionID = UUID()
            presence = VisitPresence()
            latest = VisitObservation(assessment: .watching)
            if phase != .idle && hasAccess { camera.setTracking(schedule) }
        }
    }
    private var schedule: DetectionSchedule {
        DetectionSchedule(id: detectionID, petFilter: petFilter)
    }
    private let defaults: UserDefaults
    private let layouts: AreaLayoutStore
    var header: String {
        let name = dogName.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = "CouchWatch"
        return name.isEmpty ? title : "\(name) \(title)"
    }
    var awaitingReturn: Bool { phase == .armed && tracker?.awaitingReturn == true }

    var pendingExit: (area: WatchArea, checks: Int)? {
        phase == .armed ? tracker?.pendingExit : nil
    }
    var trackingEnabled: Bool {
        get { detectionID != nil }
        set {
            guard !newValue || canTrack else { return }
            defaults.set(newValue, forKey: "trackCouchVisits")
            applyTracking(newValue)
        }
    }

    // Phone changes apply only to the watch the request was issued for.
    func setSessionTracking(_ enabled: Bool) {
        guard phase == .armed, !enabled || canTrack else { return }
        applyTracking(enabled)
    }

    private func applyTracking(_ newValue: Bool) {
        guard newValue != trackingEnabled else { return }
        diagnostic(.tracking, newValue ? "Tracking enabled" : "Tracking disabled")
        presence = VisitPresence()
        audio?.resetFrames()
        detectionID = newValue ? UUID() : nil
        guard phase != .idle else { return }
        if hasAccess { camera.setTracking(schedule) }
        latest = VisitObservation(assessment: .watching)
        drawing = false
        if !newValue {
            let now = Date()
            session?.recordLocation(.unknown, at: now, interval: .two)
            if let session {
                let changes = tracker?.finish(.trackingOff, at: now) ?? []
                recordVisits(changes, session: session.id, at: now, outside: session.outside, reload: true)
            }
        }
    }

    @Published private(set) var visits: [Visit] = []
    @Published private(set) var countdown = 0
    @Published private(set) var lastFrame: Date?
    var lastDetection: Date? { latest.date }
    var liveCheckRate: CheckRate? {
        guard phase == .armed, trackingEnabled, fresh, lastDetection != nil else { return nil }
        return latest.checkRate
    }
    nonisolated static let durations = [1, 15, 30, 60, 120, 180, 240, 300, 360]
    @Published var minutes: Int {
        didSet { defaults.set(minutes, forKey: "watchMinutes") }
    }

    enum SessionLength {
        case minutes(Int)
        case until(Date)

        func timer(at now: Date = Date()) -> WatchTimer? {
            switch self {
            case .minutes(let value):
                guard Monitor.durations.contains(value) else { return nil }
                return WatchTimer(minutes: value)
            case .until(let date):
                let seconds = date.timeIntervalSince(now)
                guard seconds > 0, seconds <= Double(WatchTimer.maxSeconds) else { return nil }
                return WatchTimer(seconds: seconds)
            }
        }
    }

    @Published private(set) var allSessions: [WatchSession] = []
    var sessions: [WatchSession] { allSessions.filter { !$0.archived } }
    @Published var areas: [WatchArea] = [.couch]
    @Published var selectedArea = WatchArea.couch.id
    @Published var drawing = false
    private var session: WatchSession?
    private var nextHeartbeat = ContinuousClock.now
    @Published var error: String?
    @Published private(set) var saveIssue: String?
    private var pendingFinish: (watch: WatchSession, visits: [Visit], time: Date)?
    var hasPendingSave: Bool { pendingFinish != nil && !saving }
    private var key: String?
    @Published private(set) var savedAreas: [WatchArea] = []
    var hasSavedView: Bool { !savedAreas.isEmpty }
    @Published private(set) var checkingStandbyAccess = false
    @Published private(set) var standbyCameraDenied = false
    private let camera: CameraSource
    let remote: Remote
    struct Standby {
        // Only this browser can start or resume. A nil pairing allows Mac resume only.
        var pairing: UUID?
        // Idle standby is untimed. Only a confirmed start or a pause has a deadline.
        var limit: WatchTimer?
        var expired: Bool { limit?.remaining() == 0 }
        let cameraKey: String
        let areas: [WatchArea]
        let token = UUID().uuidString
    }
    @Published private(set) var standby: Standby?
    // Resuming a Mac-started session from the phone doesn't change its origin.
    private var remoteStartPairing: UUID?
    var remoteWatch: Bool { phase == .armed && remoteStartPairing != nil }
    var paused: Bool { session?.paused == true }
    var currentSessionID: UUID? { session?.id }
    var startingApprovedWatch: Bool { standby != nil && phase == .preparing }
    var standbyEnd: Date? {
        standby?.limit.map { Date().addingTimeInterval(Double($0.remaining())) }
    }
    private(set) var watchID = ""
    var fresh: Bool { image != nil && lastUpdate.duration(to: .now) < .seconds(3) }
    var canExtend: Bool {
        guard phase == .armed, !remoteWatch, let timer else { return false }
        return timer.remaining() > 0 && timer.deadline < timer.started + .seconds(WatchTimer.maxSeconds)
    }
    func stream(to view: LiveCapture?) {
        safety.attach(live: view)
        camera.stream(to: view)
        audio?.stream(to: view)
    }
    private var timer: WatchTimer?
    private let safety = CaptureSafety()
    private var ticker: Timer?
    private var activity: NSObjectProtocol?
    private var tracker: AreaTracker?
    private var presence = VisitPresence()
    private let loadHistory: () throws -> History
    private(set) var history: History?
    let worker: HistoryWorker
    @Published private(set) var loadingHistory = false
    @Published private(set) var saving = false
    private var finishing: Standby?
    @Published private var startingSession = false
    private var startingChecks: [Frame] = []
    private var pendingClosures: [UUID: Visit] = [:]
    @Published private var pendingWrites = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private(set) var historyRevision = UUID()
    private var refreshing = false
    private var mutations = 0
    var historyChanging: Bool { mutations > 0 }
    private var expiry: Date?
    var historyUnavailable: Bool { historyChanging || (expiry.map { $0 <= Date() } ?? false) }
    var writing: Bool {
        #if DEBUG
        if movieState == .saving { return true }
        #endif
        return loadingHistory || pendingWrites > 0 || saving || startingSession || historyChanging
    }

    func waitForWrites() async {
        if writing { await withCheckedContinuation { waiters.append($0) } }
    }

    private func notifyWaiters() {
        guard !writing else { return }
        let ready = waiters
        waiters.removeAll()
        for waiter in ready { waiter.resume() }
    }
    private var generation = UUID()
    private var lastUpdate = ContinuousClock.now
    private var nextCleanup = ContinuousClock.now
    private var hasAccess = false
    var ready: Bool { canPrepare && image != nil && (!trackingEnabled || (!drawing && WatchArea.valid(areas))) }
    @Published private(set) var restartingForUpdate = false
    var canPrepare: Bool {
        !restartingForUpdate && !checkingStandbyAccess && !requestingSound && history != nil &&
            saveIssue == nil && !saving && !startingSession && !hasPendingSave && (!paused || pendingWrites == 0)
    }
    var canRestartForUpdate: Bool {
        phase == .idle && session == nil && !writing && !hasPendingSave && !checkingStandbyAccess && !requestingSound && !restartingForUpdate
    }

    func beginUpdateRestart() -> Bool {
        guard canRestartForUpdate else { return false }
        restartingForUpdate = true
        return true
    }

    func cancelUpdateRestart() {
        if restartingForUpdate { restartingForUpdate = false }
    }

    var canTrack: Bool { history != nil }
    var timeLeft: String {
        if countdown < 300 { return String(format: "%d:%02d", countdown / 60, countdown % 60) }
        // Round up so an hour-long watch doesn't immediately read as 59 minutes.
        return elapsed(Double((countdown + 59) / 60 * 60))
    }

    nonisolated private static func openHistory() throws -> History {
        #if DEBUG
        let folder = "DogCamDebug"
        #else
        let folder = "DogCam"
        #endif
        var directory = try FileManager.default.url(for:.applicationSupportDirectory, in:.userDomainMask,
            appropriateFor:nil, create:true).appendingPathComponent(folder,isDirectory:true)
        try FileManager.default.createDirectory(at:directory, withIntermediateDirectories:true,
                                               attributes:[.posixPermissions:0o700])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        return try History(path:directory.appendingPathComponent("visits.sqlite").path)
    }

    init(defaults: UserDefaults = .standard, history: History? = nil, camera: CameraSource = Camera(),
         remote: Remote? = nil, requestMicrophone: (() async -> Bool)? = nil,
         loadHistory: (() throws -> History)? = nil, worker: HistoryWorker? = nil,
         makeDogSoundSource: (() -> DogSoundSource)? = nil) {
        self.worker = worker ?? HistoryWorker(callerOwned: history != nil)
        self.loadHistory = loadHistory ?? { try history ?? Self.openHistory() }
        keepDisplayAwake = defaults.bool(forKey: "keepDisplayAwake")
        saveSoundClips = defaults.object(forKey: "saveSoundClips") as? Bool ?? true
        detectBarks = defaults.bool(forKey: "detectBarks")
        detectWhimpersAndHowls = defaults.bool(forKey: "detectWhimpersAndHowls")
        let dashboard = remote ?? Remote(pairings: PairingStore(defaults: defaults, storage: PairingKeychain(
            service: (Bundle.main.bundleIdentifier ?? "local.dogcam.CouchWatch") + ".pairing")), defaults: defaults)
        self.remote = dashboard
        self.makeDogSoundSource = makeDogSoundSource ?? { [gate = dashboard.talk.gate] in DogSoundDetector(playback: gate) }
        self.requestMicrophone = requestMicrophone ?? { await dashboard.allowMicrophone() }
        self.camera = camera
        self.defaults = defaults
        layouts = AreaLayoutStore(defaults: defaults)
        let savedMinutes = defaults.integer(forKey: "watchMinutes")
        minutes = Self.durations.contains(savedMinutes) ? savedMinutes : 180
        // Older versions saved a pending end time before the user started.
        defaults.removeObject(forKey: "pendingStopAt")
        visitBreakSeconds = min(180, max(0, defaults.object(forKey: "visitBreakSeconds") as? Int ?? 20))
        saveExitPhotos = defaults.object(forKey: "saveExitPhotos") as? Bool ?? true
        alerts = defaults.data(forKey: "alertPreferences").flatMap {
            try? JSONDecoder().decode(AlertPreferences.self, from: $0)
        } ?? AlertPreferences()
        let percent = defaults.object(forKey: "petConfidencePercent") as? Int ?? PetFilter.defaultPercent
        petFilter = PetFilter(anyAnimal: defaults.bool(forKey: "anyAnimal"),
                              minimumPercent: (0...100).contains(percent) ? percent : PetFilter.defaultPercent)
        dogName = defaults.string(forKey: "dogName") ?? ""
        detectionID = (defaults.object(forKey: "trackCouchVisits") as? Bool ?? true) ? UUID() : nil
        if let layout = layouts.lastLayout() {
            savedAreas = layout.areas
            applyLayout(layout)
            selectedArea = areas[0].id
        }
        self.remote.monitor = self
        retryHistory()
        ticker = Timer(timeInterval:1,repeats:true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        RunLoop.main.add(ticker!,forMode:.common)
    }

    deinit {
        ticker?.invalidate()
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        if let displayActivity { ProcessInfo.processInfo.endActivity(displayActivity) }
    }

    func retryHistory() {
        guard history == nil, phase == .idle, !loadingHistory else { return }
        loadingHistory = true
        worker.submit({ [loadHistory] in
            let db = try loadHistory()
            return (db, try HistoryWorker.Catalog(db))
        }) { [weak self] result in
            guard let self else { return }
            self.loadingHistory = false
            defer { self.notifyWaiters() }
            do {
                let (db, catalog) = try result.get()
                self.history = db
                self.install(catalog)
                self.error = nil
                self.restoreStandby()
            } catch {
                self.error = "Monitoring unavailable. " + error.localizedDescription
            }
        }
    }

    // Pairing a replacement browser must not transfer an existing approval,
    // even if the new pairing has already been saved to Keychain on relaunch.
    private var standbyPairing: UUID? {
        guard !defaults.bool(forKey: "standbyApprovalRequired"),
              let id = remote.access?.pairing?.id else { return nil }
        if let saved = defaults.string(forKey: "standbyPairingID"), saved != id.uuidString { return nil }
        return id
    }

    private func approveStandby() {
        defaults.removeObject(forKey: "standbyDisabled")
        if let id = remote.access?.pairing?.id {
            defaults.set(id.uuidString, forKey: "standbyPairingID")
            defaults.removeObject(forKey: "standbyApprovalRequired")
        }
    }

    // The first browser may have paired mid-watch, before any standby ID
    // could be saved. Remember replacement even across an app restart.
    func requireStandbyApproval() {
        defaults.set(true, forKey: "standbyApprovalRequired")
    }

    // A rebuilt app can have a saved layout but no current macOS permissions.
    // Only the local window or menu can prompt. Neither starts capture.
    func restoreStandbyOnMac(requested: Bool = false) async {
        guard phase == .idle, !paused, canPrepare, hasSavedView,
              requested || !defaults.bool(forKey: "standbyDisabled") else { return }
        let pairing = remote.access?.pairing?.id
        guard await checkStandbyAccess(), !requested || pairing == remote.access?.pairing?.id else { return }
        restoreStandby(requested: requested)
    }

    private func checkStandbyAccess() async -> Bool {
        let token = generation
        checkingStandbyAccess = true
        defer { checkingStandbyAccess = false }
        if !camera.authorized {
            // After a denial, wait for the user to grant access in Settings.
            guard !standbyCameraDenied else { return false }
            diagnostic(.camera, "Standby waiting for camera permission")
            let allowed = await camera.requestAccess()
            guard generation == token else { return false }
            guard allowed else {
                standbyCameraDenied = true
                diagnostic(.camera, "Standby unavailable · Camera permission denied")
                return false
            }
        }
        standbyCameraDenied = false
        if soundEnabled && !remote.microphoneAuthorized {
            _ = await checkMicrophone()
        }
        return generation == token
    }

    // Only an already saved camera layout may bypass the editor. Restoring
    // standby never opens a device or presents a permission prompt.
    func restoreStandby(requested: Bool = false) {
        guard phase == .idle, !paused, canPrepare, hasSavedView, camera.authorized,
              requested || !defaults.bool(forKey: "standbyDisabled"), let key = layouts.lastKey,
              let layout = layouts.lastLayout() else { return }
        standbyCameraDenied = false
        if requested { approveStandby() }
        let pairing = standbyPairing
        if let standby, standby.pairing == pairing { return }
        applyLayout(layout)
        enterStandby(Standby(pairing: pairing, cameraKey: key, areas: layout.areas))
    }

    func disableStandby() {
        guard phase == .idle, !paused else { return }
        defaults.set(true, forKey: "standbyDisabled")
        stop()
    }

    func enableStandby() async {
        guard await canBeginLocally(), let key else { return }
        trimAreaNames()
        if !WatchArea.valid(areas) { applyLayout(layouts.layout(for: key, accent: accentRGB)) }
        savePreparedAreas()
        let grant = Standby(pairing: remote.access?.pairing?.id,
                            cameraKey: key, areas: areas)
        releaseCamera()
        approveStandby()
        enterStandby(grant)
    }

    private func enterStandby(_ grant: Standby) {
        remoteStartPairing = grant.pairing
        standby = grant
        timer = grant.limit
        countdown = timer?.remaining() ?? 0
        error = nil
        if let pairing = grant.pairing, activity == nil {
            defaults.set(pairing.uuidString, forKey: "standbyPairingID")
            activity = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled, .userInitiated],
                                                            reason: "Waiting for a paired CouchWatch check-in")
        }
        diagnostic(.camera, "Standby enabled · Camera off")
    }

    func startOnMac(_ length: SessionLength? = nil) async {
        let choice = length ?? .minutes(minutes)
        guard phase == .idle, !paused, canPrepare, hasSavedView, let limit = choice.timer() else { return }
        if soundEnabled, !(await checkMicrophone()) { return }
        guard phase == .idle, !paused, canPrepare, let key = layouts.lastKey,
              let layout = layouts.lastLayout(), limit.remaining() > 0 else { return }
        if case .minutes(let value) = choice { minutes = value }
        remoteStartPairing = nil
        standby = Standby(pairing: nil, limit: limit, cameraKey: key, areas: layout.areas)
        beginPreparation()
    }

    private func trimAreaNames() {
        for i in areas.indices {
            let trimmed = areas[i].name.trimmingCharacters(in: .whitespacesAndNewlines)
            if areas[i].name != trimmed { areas[i].name = trimmed }
        }
    }

    private func applyLayout(_ layout: AreaLayoutStore.Layout) {
        areas = layout.areas
        guard let id = layout.replacementForDefaultAlert, alerts.areaIDs.contains(WatchArea.couch.id) else { return }
        var updated = alerts
        updated.areaIDs.remove(WatchArea.couch.id)
        updated.areaIDs.insert(id)
        alerts = updated
    }

    private func savePreparedAreas() {
        if let key, WatchArea.valid(areas) {
            layouts.save(areas, for: key)
            savedAreas = areas
        }
    }

    func resumeOnMac() {
        guard paused, phase == .idle, canPrepare, let grant = standby else { return }
        guard !grant.expired else { expire(); return }
        if remoteStartPairing == nil { standby?.pairing = nil }
        beginPreparation()
    }

    func revokeRemoteStart() {
        finishing = nil
        if remoteStartPairing != nil { stop(); return }
        // Revoke a phone resume without ending a locally started session.
        guard let grant = standby, grant.pairing != nil else { return }
        if startingApprovedWatch {
            releaseCamera()
            timer = grant.limit
            countdown = timer?.remaining() ?? 0
        }
        standby?.pairing = nil
    }

    func startFromPhone(_ length: SessionLength? = nil, tracking: Bool? = nil,
                        barks: Bool? = nil, whimpers: Bool? = nil) -> Bool {
        guard phase == .idle, canPrepare, let grant = standby, !grant.expired,
              let pairing = grant.pairing, pairing == remote.access?.pairing?.id, !remote.reconnecting else { return false }
        if paused {
            guard length == nil, grant.limit != nil, tracking == nil, barks == nil, whimpers == nil else { return false }
        } else {
            guard let limit = length?.timer(),
                  (barks != true && whimpers != true) || remote.microphoneAuthorized else { return false }
            // Apply phone choices only after validating the grant and all options.
            if let tracking { applyTracking(tracking) }
            if let barks { applySoundDetection(.detectBarks, enabled: barks) }
            if let whimpers { applySoundDetection(.detectWhimpersAndHowls, enabled: whimpers) }
            standby?.limit = limit
        }
        // The phase change rejects duplicate starts while the camera warms up.
        beginPreparation()
        return true
    }

    private var editingFromStandby = false

    func prepare() {
        guard phase == .idle, !paused, canPrepare else { return }
        editingFromStandby = standby != nil
        if standby != nil { stop() }
        beginPreparation()
    }

    var canSaveCameraView: Bool {
        phase == .preparing && !startingApprovedWatch && ready && fresh && key != nil &&
            !drawing && WatchArea.valid(areas) && (timer?.remaining() ?? 0) > 0
    }

    func saveCameraView() {
        guard canSaveCameraView else { return }
        trimAreaNames()
        savePreparedAreas()
        releaseCamera()
        timer = nil
        // Saving a layout alone must not grant remote access, including on relaunch.
        if editingFromStandby { restoreStandby() }
        else { defaults.set(true, forKey: "standbyDisabled") }
    }

    func cancelPreparation() {
        guard phase == .preparing, !startingApprovedWatch else { return }
        releaseCamera()
        timer = nil
        if let layout = layouts.lastLayout() { applyLayout(layout) }
        restoreStandby()
    }

    func cancelStart() {
        guard startingApprovedWatch, let grant = standby else { return }
        if paused {
            // Preserve the paused watch, but invalidate delayed resume requests.
            releaseCamera()
            standby = Standby(pairing: grant.pairing, limit: grant.limit,
                              cameraKey: grant.cameraKey, areas: grant.areas)
            timer = grant.limit
            countdown = timer?.remaining() ?? 0
        } else {
            stop()
            restoreStandby()
        }
    }

    private func beginPreparation() {
        error = nil
        diagnostic(.camera, "Preparing camera")
        phase = .preparing
        timer = WatchTimer(seconds: min(120, Double(standby?.limit?.remaining() ?? 120)))
        countdown = timer?.remaining() ?? 0
        latest = VisitObservation()
        let token = generation
        Task {
            guard generation == token, phase == .preparing else { return }
            let localStart = startingApprovedWatch && !paused && standby?.pairing == nil
            let allowed = startingApprovedWatch && !localStart ? camera.authorized : await camera.requestAccess()
            guard generation == token, phase == .preparing else { return }
            guard allowed else {
                stop()
                diagnostic(.camera, "Camera permission denied")
                error = "Allow CouchWatch in System Settings → Privacy & Security → Camera."
                return
            }
            standbyCameraDenied = false
            // Ask locally in camera → microphone order. A denied mic still allows
            // the preview so the user can turn off sound and start a silent watch.
            if !startingApprovedWatch && soundEnabled {
                _ = await checkMicrophone()
                guard generation == token, phase == .preparing else { return }
            }
            hasAccess = true
            lastUpdate = .now
            guard let timer, timer.remaining() > 0 else { expire(); return }
            let inbox = FrameInbox { [weak self] result in
                guard let self, self.generation == token else { return }
                do { try self.receive(result.get()) }
                catch {
                    diagnostic(.camera, "Camera or recording error (\((error as NSError).code))")
                    self.stop()
                    self.error = error.localizedDescription
                }
            }
            camera.start(tracking: schedule, inbox.offer)
            let limit = min(timer.deadline, standby?.limit?.deadline ?? timer.deadline)
            safety.arm(until: limit, authorized: { [camera] in camera.authorized }, stop: camera.stop)
        }
    }

    private func receive(_ frame: Frame) throws {
        guard let timer, timer.remaining() > 0, standby?.expired != true else {
            expire()
            return
        }
        guard safety.check() else { stop(stalled: true); return }
        guard Date().timeIntervalSince(frame.time) < 3 else {
            if let result = frame.detection, frame.detectionID == detectionID {
                diagnostic(.tracking, "Discarded frame older than 3s · " + result.summary)
            }
            return
        }
        lastFrame = frame.time
        lastUpdate = .now
        if key == nil {
            diagnostic(.camera, "First frame received · \(frame.image.width)×\(frame.image.height)")
            diagnostic(.tracking, trackingEnabled ? "Automatic checks · \(petFilter.summary)" : "Tracking off")
            let name = "seat.\(frame.cameraID).\(frame.image.width)x\(frame.image.height)"
            key = name
            if let grant = standby {
                guard grant.cameraKey == name, grant.pairing == nil || grant.pairing == remote.access?.pairing?.id else {
                    stop()
                    savedAreas = []
                    error = "The camera or resolution changed. Prepare the camera again to check the areas."
                    return
                }
                areas = grant.areas
            } else {
                applyLayout(layouts.layout(for: name, accent: accentRGB))
            }
            selectedArea = areas[0].id
            drawing = false
        }
        image = frame.image
        if startingSession {
            if frame.detectionID != nil {
                guard startingChecks.count < 8 else {
                    stop()
                    error = "Monitoring stopped because storage fell behind."
                    return
                }
                startingChecks.append(frame)
            }
            return
        }
        if let limit = standby?.limit {
            startWatch(limit, at: frame.time, first: frame)
            return
        }
        process(frame)
    }

    private func process(_ frame: Frame) {
        if phase == .armed, trackingEnabled,
           frame.detectionID == nil || frame.detectionID == detectionID {
            audio?.remember(frame)
        }
        guard let detectionID else { return }
        // Following or losing the dog can change the next delay between checks.
        if frame.detectionID == nil {
            if let update = frame.checkRate, update.id == detectionID, latest.checkRate != update.rate {
                latest.checkRate = update.rate
            }
            return
        }
        guard frame.detectionID == detectionID, var result = frame.detection else { return }
        let match = result.selectDog(in: areas, tracker: tracker, trackedBox: frame.trackedBox)
        var frame = frame
        frame.detection = result
        if phase == .armed { energy.recordCheck(failed: result.failed) }
        let area = match.area, evidence = match.evidence
        var sample = VisitObservation(detection: result, date: frame.time, interval: frame.interval,
                                      checkRate: frame.checkRate?.rate, sighting: sighting)
        let location = sample.assess(match, in: areas)
        guard phase == .armed, session != nil else {
            latest = sample
            diagnostic(.tracking, location + result.summary)
            return
        }
        // A visible dog outside the areas stays on the active cadence.
        session?.recordLocation(evidence, at: frame.time, interval: .two)
        tracker?.interval = frame.interval
        guard let session else { return }
        if let index = allSessions.firstIndex(where: { $0.id == session.id }),
           allSessions[index].outside != session.outside {
            allSessions[index] = session
        }
        let previous = tracker?.current?.id
        let previousExit = tracker?.pendingExit
        let visual = awaitingReturn ? nil : presence.match(frame, visit: tracker?.current)
        let changes = tracker?.sample(area: area, evidence: evidence, at: frame.time,
                                      occupancy: visual?.occupancy, saveExitPhotos: saveExitPhotos,
                                      breakSeconds: visitBreakSeconds) {
            NSBitmapImageRep(cgImage: frame.image).representation(using: .jpeg, properties: [.compressionFactor: 0.76]) ?? Data()
        } ?? []
        let current = tracker?.current
        presence.observe(frame, areas: session.areas, matched: area, visit: awaitingReturn ? nil : current)
        let progress = sample.updateProgress(tracker, area: area,
                                             previousVisit: previous, previousExitChecks: previousExit?.checks,
                                             visual: visual)
        // Start on the first selected dog. On misses only pass back a box
        // validated against the original visit, never a raw prediction.
        frame.trackedBox = sample.trackedBox
        let supported = current != nil && (current?.area.id == area?.id || sample.trackedBox != nil)
        // Keep short retries for a recent sighting or an unresolved visit.
        // During a confirmed break, check for a return without tracking an empty seat.
        let mode: DetectionSchedule.Mode
        if result.box != nil || sample.sighting != nil || (current != nil && !awaitingReturn) {
            mode = .track(confirmed: supported)
        } else if awaitingReturn || result.failed {
            mode = .recheck
        } else {
            mode = .search
        }
        camera.follow(frame, mode: mode)
        if !supported { sample.interval = .two }
        latest = sample
        diagnostic(.tracking, location + progress + result.summary)
        if !changes.isEmpty {
            let changed = previous != current?.id
            recordVisits(changes, session: session.id, at: frame.time,
                         outside: changed ? session.outside : nil, reload: changed,
                         entered: changed ? current?.area : nil)
            if changed {
                if let closed = changes.first(where: { $0.end != nil }) {
                    if closed.reason == .lost {
                        diagnostic(.tracking, "Visit ended at last sighting · No confirmed exit")
                    } else {
                        diagnostic(.tracking, tracker?.current == nil ? "Confirmed exit" : "Confirmed move between areas")
                    }
                } else {
                    diagnostic(.tracking, "Confirmed entry")
                }
            }
        }
    }

    func arm(_ length: SessionLength? = nil) async {
        let choice = length ?? .minutes(minutes)
        guard let limit = choice.timer(), await canBeginLocally(), limit.remaining() > 0 else { return }
        if case .minutes(let value) = choice { minutes = value }
        startWatch(limit)
        await waitForWrites()
    }

    private func startWatch(_ watchTimer: WatchTimer, at now: Date = Date(), first: Frame? = nil) {
        guard phase == .preparing, ready, let history,
              timer?.remaining() ?? 0 > 0, lastUpdate.duration(to:.now) < .seconds(3) else { return }
        if !WatchArea.valid(areas) { areas = [.couch] }
        trimAreaNames()
        let resuming = paused
        var watch = session ?? WatchSession(start: now, areas: areas)
        guard watchTimer.remaining() > 0, let preparation = timer else { stop(); return }
        let startDeadline = min(watchTimer.deadline, preparation.deadline)
        guard safety.check(renew: startDeadline) else { stop(); return }
        timer = WatchTimer(deadline: startDeadline)
        if resuming { watch.resume(at: now) }
        let token = generation
        startingSession = true
        worker.submit({ [watch] in
            if resuming { try history.record([], session: watch.id, at: now, pauses: watch.pauses) }
            else { try history.begin(watch) }
        }) { [weak self, watch] result in
            guard let self else { return }
            self.startingSession = false
            defer { self.notifyWaiters() }
            if case .failure(let failure) = result {
                if self.generation == token { self.stop(); self.error = failure.localizedDescription }
                return
            }
            guard self.generation == token, self.phase == .preparing,
                  watchTimer.remaining() > 0, self.safety.check(renew: watchTimer.deadline) else {
                // A stop or revoke can win while SQLite is creating the session.
                if self.generation == token { self.stop() }
                if !resuming {
                    self.pendingFinish = (watch, [], Date())
                    self.retrySessionSave()
                } else if let paused = self.session, paused.paused {
                    self.recordVisits([], session: paused.id, at: Date(), outside: paused.outside,
                                      pauses: paused.pauses, reload: true)
                }
                return
            }
            self.completeStart(watch, watchTimer, resuming: resuming)
            let checks = self.startingChecks
            self.startingChecks.removeAll()
            if let first { self.process(first) }
            for frame in checks where self.phase == .armed { self.process(frame) }
        }
    }

    private func completeStart(_ watch: WatchSession, _ watchTimer: WatchTimer, resuming: Bool) {
        historyRevision = UUID()
        if standby == nil {
            savePreparedAreas()
            approveStandby()
            // A preview check must not delay the first check of a short watch.
            if trackingEnabled { camera.restartChecks() }
        } else if !resuming, remoteStartPairing == nil {
            // Starting locally from the saved view is not approval for a new browser.
            defaults.removeObject(forKey: "standbyDisabled")
        }
        // A phone can resume a Mac session without changing its original owner.
        // resumeOnMac clears the grant pairing for locally owned sessions.
        localDisplayControl = remoteStartPairing == nil && standby?.pairing == nil
        standby = nil
        if resuming { diagnostic(.camera, "Watch resumed") }
        else if remoteStartPairing != nil { diagnostic(.camera, "Watch started from paired iPhone") }
        session = watch
        if let index = allSessions.firstIndex(where: { $0.id == watch.id }) {
            allSessions[index] = watch
        } else {
            allSessions.insert(watch, at: 0)
        }
        nextHeartbeat = .now + .seconds(30)
        tracker = AreaTracker(session: watch, interval: .two)
        // Each run gets a new control token even when resuming the same history.
        watchID = UUID().uuidString
        diagnostic(.camera, "Watch started · " + elapsed(Double(watchTimer.remaining())))
        phase = .armed
        #if DEBUG
        beginDebugMovie()
        #endif
        updateDisplayActivity()
        energy = WatchEnergy()
        sampleEnergy()
        updateDogSoundSource()
        latest = VisitObservation(assessment: .watching)
        timer = watchTimer
        countdown = timer?.remaining() ?? 0
        activity = activity ?? ProcessInfo.processInfo.beginActivity(options:[.idleSystemSleepDisabled,.userInitiated],
                                                              reason:"Keeping CouchWatch available for check-ins")
    }
    func extend() {
        guard canExtend else { return }
        diagnostic(.camera, "Watch extended")
        timer?.extend()
        if let timer, !safety.check(renew: timer.deadline) { stop(stalled: true); return }
        tick()
    }
    @discardableResult func pauseFromPhone() -> Bool {
        guard !remote.reconnecting, let pairing = remote.access?.pairing?.id,
              remoteStartPairing == nil || remoteStartPairing == pairing else { return false }
        return pause()
    }

    @discardableResult func pause() -> Bool {
        guard phase == .armed, let timer, timer.remaining() > 0, let key,
              let layout = session?.areas else { return false }
        let now = Date()
        // Bind resume to the current pairing and keep the session's existing deadline.
        let grant = Standby(pairing: remoteStartPairing ?? standbyPairing,
                            limit: timer, cameraKey: key, areas: layout)
        releaseCamera()
        standby = grant
        countdown = timer.remaining()
        session?.pause(at: now)
        guard let watch = session, watch.paused else { stop(); return false }
        let changes = tracker?.finish(.paused, at: now) ?? []
        tracker = nil
        recordVisits(changes, session: watch.id, at: now, outside: watch.outside, pauses: watch.pauses, reload: true)
        diagnostic(.camera, "Watch paused · Camera and microphone off")
        return paused
    }

    private func releaseCamera() {
        #if DEBUG
        stopDebugMovie()
        #endif
        startingChecks.removeAll()
        safety.attach(microphone: nil)
        safety.attach(live: nil)
        safety.disarm()
        localDisplayControl = false
        updateDisplayActivity()
        stopDogSoundSource()
        requestingSound = false
        microphoneDenied = false
        soundIssue = nil
        remote.endLive()
        generation = UUID()
        presence = VisitPresence()
        image = nil
        key = nil
        latest = VisitObservation()
        lastFrame = nil
        phase = .idle
        hasAccess = false
        drawing = false
    }

    @discardableResult func endAndReturnToStandby() -> Bool {
        guard phase == .armed || (paused && phase == .idle),
              let cameraKey = standby?.cameraKey ?? key, let session else { return false }
        let pairing = standbyPairing
        let samePhone = remoteStartPairing == nil || remoteStartPairing == pairing
        let next = Standby(pairing: samePhone ? pairing : nil, cameraKey: cameraKey, areas: session.areas)
        finish(stalled: false, next: next)
        return saving || standby?.token == next.token
    }

    private func expire() {
        if phase == .preparing && paused { cancelStart() }
        if phase == .armed || (phase == .idle && paused) {
            endAndReturnToStandby()
        } else if phase == .preparing && !startingApprovedWatch {
            cancelPreparation()
        } else if startingApprovedWatch {
            cancelStart()
        } else {
            stop()
        }
    }

    @discardableResult func stop(stalled: Bool = false) -> Bool {
        finish(stalled: stalled, next: nil)
        return saving || !hasPendingSave
    }

    private func recordVisits(_ changes: [Visit], session id: UUID, at time: Date,
                              outside: [DateInterval]?, pauses: [WatchSession.Pause]? = nil,
                              reload: Bool, entered: WatchArea? = nil) {
        guard let history else { return }
        // Keep closures until commit. Stop may arrive before the callback.
        for visit in changes where visit.end != nil { pendingClosures[visit.id] = visit }
        guard pendingWrites < 8 else {
            stop()
            error = "Monitoring stopped because storage fell behind."
            return
        }
        pendingWrites += 1
        worker.submit({
            try history.record(changes, session: id, at: time, outside: outside, pauses: pauses)
            return reload ? try HistoryWorker.Catalog(history) : nil
        }) { [weak self] result in
            guard let self else { return }
            self.pendingWrites -= 1
            defer { self.notifyWaiters() }
            guard self.session?.id == id else { return }
            do {
                let catalog = try result.get()
                for visit in changes { self.pendingClosures[visit.id] = nil }
                if let catalog { self.install(catalog) }
                if let entered {
                    self.remote.push.notify(.entry(entered), session: id, preferences: self.alerts, dogName: self.dogName)
                }
            } catch {
                self.stop()
                self.error = error.localizedDescription
            }
        }
    }

    private func finish(stalled: Bool, next: Standby?) {
        if next == nil { finishing = nil }
        guard phase != .idle || standby != nil else { return }
        standby = nil
        remoteStartPairing = nil
        diagnostic(.camera, stalled ? "Camera stalled" : "Camera stopped")
        releaseCamera()
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        timer = nil
        if var watch = session {
            let now = Date()
            watch.resume(at: now)
            let end = stalled ? tracker?.current?.lastSeen ?? now : now
            let changes = Array(pendingClosures.values) + (tracker?.finish(stalled ? .interrupted : .stopped, at: end) ?? [])
            pendingClosures.removeAll()
            pendingFinish = (watch, changes, now)
            historyRevision = UUID()
            finishing = next
            session = nil
            tracker = nil
            visits.removeAll { $0.session == watch.id }
            allSessions.removeAll { $0.id == watch.id }
            retrySessionSave()
        } else {
            resetOverrides()
        }
    }

    private func resetOverrides() {
        detectBarks = defaults.bool(forKey: "detectBarks")
        detectWhimpersAndHowls = defaults.bool(forKey: "detectWhimpersAndHowls")
        applyTracking(defaults.object(forKey: "trackCouchVisits") as? Bool ?? true)
    }

    // Only the original successful save can enter standby. A retry or revoke
    // must never grant a new remote start.
    func retrySessionSave() {
        guard phase == .idle, let history, !saving else { return }
        saving = true
        let pending = pendingFinish
        worker.submit({
            if let pending {
                try history.record(pending.visits, session: pending.watch.id, at: pending.time, ending: true,
                                   outside: pending.watch.outside, pauses: pending.watch.pauses)
            }
            return Result { try HistoryWorker.Catalog(history) }
        }) { [weak self] result in
            guard let self else { return }
            defer { self.notifyWaiters() }
            self.saving = false
            let next = self.finishing
            self.finishing = nil
            do {
                let reload = try result.get()
                self.pendingFinish = nil
                self.historyRevision = UUID()
                try self.apply(reload)
                self.saveIssue = nil
                if let next, !next.expired, next.pairing == nil || next.pairing == self.standbyPairing {
                    self.enterStandby(next)
                    return
                }
            } catch {
                self.saveIssue = (self.hasPendingSave ? "Camera off. Session not saved. Retry before quitting. " :
                                  "Camera off. Couldn’t reload Activity. ") + error.localizedDescription
            }
            self.resetOverrides()
        }
    }

    func remove(_ visit: Visit) {
        mutate({ try $0.delete(visit.id) }) { [weak self] result in
            if case .failure(let issue) = result { self?.error = issue.localizedDescription }
        }
    }

    func updateSession(_ id: UUID, action: History.SessionAction) async throws {
        try await withCheckedThrowingContinuation { continuation in
            mutate({ try $0.updateSession(id, action: action) }) { continuation.resume(with: $0) }
        }
    }

    private func mutate(_ operation: @escaping (History) throws -> Void,
                        complete: @escaping (Result<Void, Error>) -> Void) {
        guard let history else { complete(.failure(CocoaError(.fileReadUnknown))); return }
        mutations += 1
        historyRevision = UUID()
        worker.submit({
            let outcome = Result { try operation(history) }
            return (outcome, Result { try HistoryWorker.Catalog(history) })
        }) { result in
            self.mutations -= 1
            self.historyRevision = UUID()
            defer { self.notifyWaiters() }
            complete(Result {
                let (outcome, reload) = try result.get()
                try self.apply(reload)
                try outcome.get()
            })
        }
    }

    private func apply(_ result: Result<HistoryWorker.Catalog, Error>) throws {
        do { install(try result.get()) }
        catch {
            visits = []
            allSessions = []
            historyRevision = UUID()
            expiry = nil
            nextCleanup = .now + .seconds(5)
            throw error
        }
    }

    private func install(_ snapshot: HistoryWorker.Catalog) {
        // The dashboard refreshes its selected live timeline independently.
        // Heartbeats, new detections and routine maintenance need no menu reload.
        if expiry.map({ $0 <= Date() }) == true || snapshot.sessions.count != allSessions.count {
            historyRevision = UUID()
        }
        expiry = snapshot.expiry
        var catalog = snapshot.sessions
        if let session {
            if let index = catalog.firstIndex(where: { $0.id == session.id }) { catalog[index] = session }
            else { catalog.insert(session, at: 0) }
        }
        if let pending = pendingFinish {
            visits = snapshot.visits.filter { $0.session != pending.watch.id }
            allSessions = catalog.filter { $0.id != pending.watch.id }
        } else {
            visits = snapshot.visits
            allSessions = catalog
        }
        nextCleanup = .now + .seconds(60)
    }

    private var energy = WatchEnergy()

    private func sampleEnergy() {
        let vision = trackingEnabled ? "automatic + crops" : "off"
        let mode = "Vision \(vision) · Sound \(soundListening ? "on" : "off") · Live \(remote.live == nil ? "off" : "on")"
        let activity = WatchEnergy.Activity(rate: liveCheckRate, observation: latest)
        if let report = energy.update(mode: mode, activity: activity) { diagnostic(.energy, report) }
    }

    func tick() {
        defer { remote.tick() }
        guard let history else { return }
        if phase == .armed {
            sampleEnergy()
            audio?.finishClips()
        }
        let now = Date()
        // Waiting for a start has no timer, but still requires the same pairing.
        if let grant = standby, grant.pairing != nil && grant.pairing != remote.access?.pairing?.id {
            stop()
        } else if let grant = standby, grant.expired {
            expire()
        } else if let timer {
            countdown = timer.remaining()
            if countdown == 0 {
                expire()
            } else if hasAccess && (!safety.check(renew: min(timer.deadline, standby?.limit?.deadline ?? timer.deadline))
                                    || lastUpdate.duration(to:.now) > .seconds(10)) {
                stop(stalled:true)
                error = "Camera stopped delivering frames. Monitoring ended. Prepare again to retry."
            }
        }
        if let session, ContinuousClock.now >= nextHeartbeat {
            nextHeartbeat = .now + .seconds(30)
            recordVisits([], session: session.id, at: now, outside: session.outside, reload: false)
        }
        if !refreshing && (ContinuousClock.now >= nextCleanup || expiry.map({ $0 <= now }) == true) {
            refreshing = true
            worker.submit({ try HistoryWorker.Catalog(history) }) { [weak self] result in
                guard let self else { return }
                self.refreshing = false
                do { try self.apply(result) }
                catch { self.error = error.localizedDescription }
            }
        }
    }
}
