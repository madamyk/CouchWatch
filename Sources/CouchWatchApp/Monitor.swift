import SwiftUI
import CouchWatch

enum DogObservation {
    case waiting, watching, unavailable, notDetected, rechecking, offCouch, onCouch, visiting

    func text(name: String, area: String = "Couch", multiple: Bool = false) -> String {
        let place = ["couch","bed","sofa"].contains(area.lowercased()) ? "the " + area.lowercased() : area
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let subject = trimmed.isEmpty ? "Your dog" : trimmed
        switch self {
        case .waiting: return "Waiting for camera"
        case .watching: return multiple ? "Watching all areas" : "Watching \(place)"
        case .unavailable: return "Detection unavailable · Retrying"
        case .notDetected: return "No dog detected on this check"
        case .rechecking: return "Checking again · \(area) visit still open"
        case .offCouch: return multiple ? "\(subject) is outside the marked areas" : "\(subject) is off \(place)"
        case .onCouch: return "\(subject) is on \(place)"
        case .visiting: return "\(subject) is on \(place) · Visit in progress"
        }
    }
}

struct PhoneObservation {
    enum Indicator: String { case confirmed, checking, notDetected, outside, unavailable }
    let title: String
    var indicator: Indicator?
}

@MainActor final class Monitor: ObservableObject {
    enum Phase { case idle, preparing, armed }

    @Published var showingLogs = false
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var image: CGImage?
    @Published private var detection: DogDetection?
    var dog: CGRect? { detection?.box }
    var areaMatch: WatchArea.Location { WatchArea.location(dog, in: areas) }
    var dogScore: Float? { dog == nil ? nil : detection?.dogScore }
    @Published private var detectionID: UUID?
    @Published private var assessment: DogObservation = .waiting
    @Published var dogName: String {
        didSet { defaults.set(dogName, forKey: "dogName") }
    }
    @Published private var currentInterval: DetectionInterval {
        didSet {
            if currentInterval != oldValue { diagnostic(.tracking, "Detection interval changed to \(currentInterval.rawValue)s") }
            tracker?.interval = currentInterval
            if hasAccess && trackingEnabled { camera.setTracking(schedule) }
        }
    }
    var detectionInterval: DetectionInterval {
        get { currentInterval }
        set {
            defaults.set(newValue.rawValue, forKey: "detectionIntervalSeconds")
            currentInterval = newValue
        }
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
    private var clips = SoundClipBuffer()
    private var pendingClips: [Date:TimeInterval] = [:]
    @Published private(set) var requestingSound = false
    var soundEnabled: Bool { detectBarks || detectWhimpersAndHowls }

    @Published private(set) var soundListening = false
    @Published private(set) var soundIssue: String?
    @Published var microphoneDenied = false
    private let requestMicrophone: () async -> Bool
    private let makeDogSoundSource: () -> DogSoundSource
    private var dogSoundSource: DogSoundSource?
    private var barkCapture = BarkCapture()

    enum SoundSetting: String { case detectBarks, detectWhimpersAndHowls }

    var canChangeSoundDetection: Bool {
        canTrack && !requestingSound && (phase != .preparing || (!startingApprovedWatch && image != nil))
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
        if !detectBarks { barkCapture = BarkCapture() }
        if !soundEnabled || dogSoundSource == nil { updateDogSoundSource() }
    }

    func barkPhoto(_ id: UUID, includeArchived: Bool = false) -> Data? {
        try? history?.barkPhoto(id, includeArchived: includeArchived)
    }

    private func captureBark(_ start: Date, at midpoint: Date) {
        guard trackingEnabled, detectBarks, let watch = session,
              let episode = watch.sounds.last(where: { $0.kind == .bark }),
              episode.time == start, episode.photo == nil, let frame = barkCapture.begin(at: midpoint) else { return }
        let sessionID = watch.id
        let tracking = detectionID
        let captureID = barkCapture.id
        let worker = Task.detached(priority: .utility) { BarkCapture.jpeg(frame) }
        Task { [weak self] in
            let jpeg = await worker.value
            guard let self, self.session?.id == sessionID, self.detectionID == tracking,
                  self.barkCapture.id == captureID else { return }
            self.barkCapture.finish()
            guard let jpeg, self.soundListening, self.detectBarks,
                  let index = self.session?.sounds.lastIndex(where: { $0.time == start }),
                  let row = self.allSessions.firstIndex(where: { $0.id == sessionID }) else { return }
            do {
                guard let photo = try self.history?.saveBarkPhoto(session: sessionID, episode: start,
                                                                 captured: frame.time, jpeg: jpeg) else { return }
                self.session?.sounds[index].photo = photo
                self.allSessions[row].sounds[index].photo = photo
                diagnostic(.tracking, "Barking · Saved dog photo")
            } catch {
                diagnostic(.tracking, "Barking · Couldn’t save dog photo")
            }
        }
    }

    func soundClip(_ id: UUID, includeArchived: Bool = false) -> Data? {
        try? history?.soundClip(id, includeArchived: includeArchived)
    }

    private func finishClips(stopping: Bool = false) {
        guard !pendingClips.isEmpty, let watch = session, saveSoundClips,
              let row = allSessions.firstIndex(where: { $0.id == watch.id }) else { return }
        let through = clips.through
        let stale = Date().addingTimeInterval(-7)
        for (time, midpoint) in pendingClips where stopping || through >= midpoint + 4 || time < stale {
            pendingClips[time] = nil
            guard let index = watch.sounds.lastIndex(where: { $0.time == time }) else { continue }
            do {
                guard let wav = clips.clip(midpoint: midpoint),
                      let id = try history?.saveSoundClip(session: watch.id, episode: time, wav: wav) else {
                    diagnostic(.tracking, "Sound clip unavailable")
                    continue
                }
                session?.sounds[index].clipID = id
                allSessions[row].sounds[index].clipID = id
            } catch {
                diagnostic(.tracking, "Couldn’t save sound clip")
            }
        }
    }

    private func stopDogSoundSource() {
        finishClips(stopping: true)
        pendingClips.removeAll()
        clips.setEnabled(false)
        clips = SoundClipBuffer()
        barkCapture = BarkCapture()
        dogSoundSource?.stop()
        dogSoundSource = nil
        soundListening = false
    }

    private func updateDogSoundSource() {
        stopDogSoundSource()
        guard soundEnabled, phase == .armed, let id = session?.id, history != nil else { return }
        soundIssue = nil
        let source = makeDogSoundSource()
        dogSoundSource = source
        clips.setEnabled(saveSoundClips)
        source.start(clips: clips) { [weak self, weak source] signal in
            Task { @MainActor in
                guard let self, let source, self.dogSoundSource === source, self.phase == .armed,
                      self.session?.id == id else { return }
                switch signal {
                case .listening:
                    self.soundListening = true
                    diagnostic(.camera, "Dog sound detection listening · Local analysis")
                case .failed:
                    self.stopDogSoundSource()
                    self.soundIssue = "Dog sound detection unavailable. Check the microphone and toggle detection to retry."
                    diagnostic(.camera, "Dog sound detection unavailable")
                case let .continuedBark(start, time):
                    self.captureBark(start, at: time)
                case let .episode(sound, score, midpoint):
                    let enabled = sound.kind == .bark ? self.detectBarks : self.detectWhimpersAndHowls
                    guard enabled, let watch = self.session, sound.time >= watch.start else { return }
                    do {
                        try self.history?.recordSound(sound, session: id)
                        self.session?.sounds.append(sound)
                        if let index = self.allSessions.firstIndex(where: { $0.id == id }) {
                            self.allSessions[index].sounds.append(sound)
                        }
                        if self.saveSoundClips { self.pendingClips[sound.time] = midpoint }
                        if sound.kind == .bark { self.captureBark(sound.time, at: sound.time) }
                        diagnostic(.tracking, "\(sound.kind.title) detected · \(Int(score * 100))%")
                    } catch {
                        self.soundIssue = "Couldn’t save sound events. Check available storage."
                        self.stopDogSoundSource()
                    }
                }
            }
        }
    }

    @Published var saveSoundClips: Bool {
        didSet {
            defaults.set(saveSoundClips, forKey: "saveSoundClips")
            if !saveSoundClips { pendingClips.removeAll() }
            clips.setEnabled(saveSoundClips)
        }
    }

    @Published var saveExitPhotos: Bool {
        didSet { defaults.set(saveExitPhotos, forKey: "saveExitPhotos") }
    }
    private var schedule: DetectionSchedule {
        DetectionSchedule(id: detectionID, interval: detectionInterval)
    }
    private let defaults: UserDefaults
    var header: String {
        let name = dogName.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = "CouchWatch"
        return name.isEmpty ? title : "\(name) \(title)"
    }
    struct Sighting {
        let area: WatchArea
        let date: Date
        let checks: Int
        let dogScore: Float?
        var pending: Bool
        var progress: String { "\(checks)/\(Tracker.requiredChecks)" }
    }
    @Published private(set) var sighting: Sighting?
    var exitProgress: String? {
        guard phase == .armed, let exit = tracker?.pendingExit else { return nil }
        return "\(exit.area.name) · Confirming exit \(exit.checks)/\(Tracker.requiredChecks)"
    }
    private var observedArea: String?
    private func observationText(_ state: DogObservation) -> String {
        state.text(name: dogName, area: observedArea ?? areas.first?.name ?? "Couch", multiple: areas.count > 1)
    }

    var phoneObservation: PhoneObservation {
        guard trackingEnabled else { return PhoneObservation(title: "Camera only") }
        switch assessment {
        case .visiting:
            return PhoneObservation(title: observationText(.onCouch), indicator: .confirmed)
        case .rechecking:
            return PhoneObservation(title: "Checking " + (observedArea ?? "again"), indicator: .checking)
        case .notDetected:
            return PhoneObservation(title: "Dog not detected", indicator: .notDetected)
        case .offCouch:
            return PhoneObservation(title: observationText(.offCouch), indicator: tracker?.pendingExit == nil ? .outside : .checking)
        case .unavailable:
            return PhoneObservation(title: "Detection unavailable", indicator: .unavailable)
        default:
            let checking = sighting?.pending == true || tracker?.pendingExit != nil
            return PhoneObservation(title: observationText(assessment), indicator: checking ? .checking : nil)
        }
    }

    var observation: String {
        guard trackingEnabled else { return "Camera only · Tracking off" }
        // Preview edits change the match immediately, without counting another sample.
        if phase == .preparing, dog != nil {
            let match = areaMatch
            if let best = match.best { return "\(match.percent)% in \(best.name) · " + (match.area == nil ? "Needs 50%" : "In area") }
            return "Outside marked areas · 0% overlap"
        }
        if let exitProgress {
            if let sighting, sighting.pending {
                return exitProgress + " · \(sighting.area.name) entry \(sighting.progress)"
            }
            return exitProgress
        }
        let status = observationText(assessment)
        if let sighting, sighting.pending { return status + " · Confirming visit \(sighting.progress)" }
        return status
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
    func setSessionTracking(_ interval: DetectionInterval?) {
        guard phase == .armed, interval == nil || canTrack else { return }
        if let interval, interval != currentInterval { currentInterval = interval }
        applyTracking(interval != nil)
    }

    private func applyTracking(_ newValue: Bool) {
        guard newValue != trackingEnabled else { return }
        diagnostic(.tracking, newValue ? "Tracking enabled" : "Tracking disabled")
        barkCapture = BarkCapture()
        detectionID = newValue ? UUID() : nil
        guard phase != .idle else { return }
        if hasAccess { camera.setTracking(schedule) }
        detection = nil
        drawing = false
        observedArea = nil
        sighting = nil
        lastDetection = nil
        assessment = .watching
        if !newValue {
            do {
                let now = Date()
                session?.recordLocation(.unknown, at: now, interval: detectionInterval)
                if let session {
                    let changes = tracker?.finish(.trackingOff, at: now) ?? []
                    try history?.record(changes, session: session.id, at: now, outside: session.outside)
                    try refresh()
                }
            } catch { self.error = error.localizedDescription }
        }
    }

    @Published private(set) var visits: [Visit] = []
    @Published private(set) var countdown = 0
    @Published private(set) var lastFrame: Date?
    @Published private(set) var lastDetection: Date?
    static let durations = [1, 15, 30, 60, 120, 180, 240, 300, 360]
    @Published var minutes: Int {
        didSet { defaults.set(minutes, forKey: "watchMinutes") }
    }
    @Published var stopAt: Date? {
        didSet { defaults.set(stopAt, forKey: "pendingStopAt") }
    }
    func watchLength(at now: Date) -> TimeInterval? {
        guard let stopAt else { return Double(minutes * 60) }
        let seconds = stopAt.timeIntervalSince(now)
        return seconds > 0 && seconds <= Double(WatchTimer.maxSeconds) ? seconds : nil
    }
    @Published private(set) var allSessions: [WatchSession] = []
    var sessions: [WatchSession] { allSessions.filter { !$0.archived } }
    @Published var areas: [WatchArea] = [.couch]
    @Published var selectedArea = WatchArea.couch.id
    @Published var drawing = false
    private var session: WatchSession?
    private var sessionTiming: Standby.Timing?
    private var nextHeartbeat = ContinuousClock.now
    @Published var error: String?
    private var key: String?
    private let camera: CameraSource
    let remote: Remote
    struct Standby {
        // Only this browser can start or resume. A nil pairing allows Mac resume only.
        var pairing: UUID?
        // A duration starts on the first approved frame. An explicit stop time
        // or a paused session already has a deadline that cannot move.
        enum Timing {
            case duration(minutes: Int)
            case deadline(WatchTimer)

            var limit: WatchTimer? {
                if case let .deadline(timer) = self { return timer }
                return nil
            }

            func sessionTimer(at now: ContinuousClock.Instant = .now) -> WatchTimer {
                switch self {
                case let .duration(minutes): return WatchTimer(minutes: minutes, now: now)
                case let .deadline(timer): return timer
                }
            }
        }

        let timing: Timing
        var expired: Bool { timing.limit?.remaining() == 0 }
        let cameraKey: String
        let areas: [WatchArea]
        let token = UUID().uuidString
    }
    @Published private(set) var standby: Standby?
    // Resuming a Mac-started session from the phone doesn't change its origin.
    private var remoteStartPairing: UUID?
    var remoteWatch: Bool { phase == .armed && remoteStartPairing != nil }
    var paused: Bool { session?.paused == true }
    var startingApprovedWatch: Bool { standby != nil && phase == .preparing }
    var standbyEnd: Date? {
        standby?.timing.limit.map { Date().addingTimeInterval(Double($0.remaining())) }
    }
    private(set) var watchID = ""
    var fresh: Bool { image != nil && lastUpdate.duration(to: .now) < .seconds(3) }
    var canExtend: Bool {
        guard phase == .armed, !remoteWatch, let timer else { return false }
        return timer.remaining() > 0 && timer.deadline < timer.started + .seconds(WatchTimer.maxSeconds)
    }
    func stream(to view: LiveCapture?) { camera.stream(to: view) }
    private var timer: WatchTimer?
    private var ticker: Timer?
    private var activity: NSObjectProtocol?
    private var tracker: AreaTracker?
    private var history: History?
    private var generation = UUID()
    private var lastUpdate = ContinuousClock.now
    private var nextCleanup = ContinuousClock.now
    private var hasAccess = false
    var ready: Bool { !requestingSound && watchLength(at: Date()) != nil && image != nil && (!trackingEnabled || (!drawing && WatchArea.valid(areas) && history != nil)) }
    var canPrepare: Bool { !requestingSound && (!trackingEnabled || history != nil) }
    var canTrack: Bool { history != nil }
    var timeLeft: String {
        if countdown < 300 { return String(format: "%d:%02d", countdown / 60, countdown % 60) }
        // Round up so an hour-long watch doesn't immediately read as 59 minutes.
        return elapsed(Double((countdown + 59) / 60 * 60))
    }

    private static func openHistory() throws -> History {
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
         makeDogSoundSource: @escaping () -> DogSoundSource = { DogSoundDetector() }) {
        self.makeDogSoundSource = makeDogSoundSource
        saveSoundClips = defaults.object(forKey: "saveSoundClips") as? Bool ?? true
        detectBarks = defaults.bool(forKey: "detectBarks")
        detectWhimpersAndHowls = defaults.bool(forKey: "detectWhimpersAndHowls")
        let dashboard = remote ?? Remote(pairings: PairingStore(storage: PairingKeychain(
            service: (Bundle.main.bundleIdentifier ?? "local.dogcam.CouchWatch") + ".pairing")))
        self.remote = dashboard
        self.requestMicrophone = requestMicrophone ?? { await dashboard.allowMicrophone() }
        self.camera = camera
        self.defaults = defaults
        let savedMinutes = defaults.integer(forKey: "watchMinutes")
        minutes = Self.durations.contains(savedMinutes) ? savedMinutes : 180
        // An absolute deadline can be restored while pending, never repeated the next day.
        if let end = defaults.object(forKey: "pendingStopAt") as? Date,
           end.timeIntervalSinceNow > 0, end.timeIntervalSinceNow <= Double(WatchTimer.maxSeconds) {
            stopAt = end
        }
        currentInterval = DetectionInterval(rawValue: defaults.integer(forKey: "detectionIntervalSeconds")) ?? .two
        saveExitPhotos = defaults.object(forKey: "saveExitPhotos") as? Bool ?? true
        dogName = defaults.string(forKey: "dogName") ?? ""
        detectionID = (defaults.object(forKey: "trackCouchVisits") as? Bool ?? true) ? UUID() : nil
        self.remote.monitor = self
        do {
            self.history = try history ?? Self.openHistory()
            try refresh()
        } catch { self.error = error.localizedDescription }
        ticker = Timer(timeInterval:1,repeats:true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        RunLoop.main.add(ticker!,forMode:.common)
    }

    deinit { ticker?.invalidate(); dogSoundSource?.stop() }

    // A local preview authorizes one future watch for the currently paired browser.
    func enableStandby() async {
        guard let pairing = remote.access?.pairing?.id, !remote.reconnecting,
              await canBeginLocally(), pairing == remote.access?.pairing?.id, !remote.reconnecting,
              let key, let seconds = watchLength(at: Date()) else { return }
        trimAreaNames()
        let timing: Standby.Timing = stopAt == nil ? .duration(minutes: minutes) : .deadline(WatchTimer(seconds: seconds))
        let grant = Standby(pairing: pairing, timing: timing,
                            cameraKey: key, areas: WatchArea.valid(areas) ? areas : [.couch])
        stopAt = nil
        stop()
        enterStandby(grant)
    }

    private func enterStandby(_ grant: Standby) {
        remoteStartPairing = grant.pairing
        standby = grant
        timer = grant.timing.limit
        countdown = timer?.remaining() ?? 0
        error = nil
        activity = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled, .userInitiated],
                                                        reason: "Waiting for a paired CouchWatch check-in")
        diagnostic(.camera, "Standby enabled · Camera off")
    }

    private func trimAreaNames() {
        for i in areas.indices {
            let trimmed = areas[i].name.trimmingCharacters(in: .whitespacesAndNewlines)
            if areas[i].name != trimmed { areas[i].name = trimmed }
        }
    }

    private func savePreparedAreas() {
        guard let key, WatchArea.valid(areas) else { return }
        if let data = try? JSONEncoder().encode(areas) {
            defaults.set(data, forKey: "areas." + key)
        }
    }

    func resumeOnMac() {
        guard paused, phase == .idle, canPrepare, let grant = standby else { return }
        guard !grant.expired else { stop(); return }
        if remoteStartPairing == nil { standby?.pairing = nil }
        beginPreparation()
    }

    func revokeRemoteStart() {
        if remoteStartPairing != nil { stop(); return }
        // Revoke a phone resume without ending a locally started session.
        guard let grant = standby, grant.pairing != nil else { return }
        if startingApprovedWatch {
            releaseCamera()
            timer = grant.timing.limit
            countdown = timer?.remaining() ?? 0
        }
        standby?.pairing = nil
    }

    func startFromPhone() -> Bool {
        guard phase == .idle, canPrepare, let grant = standby, !grant.expired,
              let pairing = grant.pairing, pairing == remote.access?.pairing?.id, !remote.reconnecting else { return false }
        // The phase change rejects duplicate starts while the camera warms up.
        beginPreparation()
        return true
    }

    func prepare() {
        guard phase == .idle, standby == nil, canPrepare else { return }
        beginPreparation()
    }

    private func beginPreparation() {
        error = nil
        diagnostic(.camera, "Preparing camera")
        phase = .preparing
        timer = WatchTimer(seconds: min(120, Double(standby?.timing.limit?.remaining() ?? 120)))
        countdown = timer?.remaining() ?? 0
        assessment = .waiting
        let token = generation
        Task {
            guard generation == token, phase == .preparing else { return }
            let allowed = startingApprovedWatch ? camera.authorized : await camera.requestAccess()
            guard generation == token, phase == .preparing else { return }
            guard allowed else {
                stop()
                diagnostic(.camera, "Camera permission denied")
                error = "Allow CouchWatch in System Settings → Privacy & Security → Camera."
                return
            }
            // Ask locally in camera → microphone order. A denied mic still allows
            // the preview so the user can turn off sound and start a silent watch.
            if !startingApprovedWatch && soundEnabled {
                _ = await checkMicrophone()
                guard generation == token, phase == .preparing else { return }
            }
            hasAccess = true
            lastUpdate = .now
            camera.start(tracking: schedule) { [weak self] result in
                DispatchQueue.main.async {
                    guard let self, self.generation == token else { return }
                    do { try self.receive(result.get()) }
                    catch {
                        diagnostic(.camera, "Camera or recording error (\((error as NSError).code))")
                        self.stop()
                        self.error = error.localizedDescription
                    }
                }
            }
        }
    }

    private func receive(_ frame: Frame) throws {
        guard let timer, timer.remaining() > 0 else {
            stop()
            return
        }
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
            diagnostic(.tracking, trackingEnabled ? "Checking every \(detectionInterval.rawValue)s" : "Tracking off")
            let name = "seat.\(frame.cameraID).\(frame.image.width)x\(frame.image.height)"
            key = name
            if let grant = standby {
                guard grant.cameraKey == name, grant.pairing == nil || grant.pairing == remote.access?.pairing?.id,
                      !grant.expired else {
                    stop()
                    error = "Couldn’t use the approved camera setup. Prepare the camera again."
                    return
                }
                areas = grant.areas
            } else if let data = defaults.data(forKey: "areas." + name),
               let saved = try? JSONDecoder().decode([WatchArea].self, from: data), WatchArea.valid(saved) {
                areas = saved
            } else {
                var couch = WatchArea.couch
                couch.color = accentRGB
                if let data = defaults.data(forKey: name),
                   let saved = try? JSONDecoder().decode(Seat.self, from: data), saved.valid { couch.seat = saved }
                areas = [couch]
            }
            selectedArea = areas[0].id
            drawing = false
        }
        image = frame.image
        if let grant = standby {
            // Commit the watch only after the approved camera delivers a fresh frame.
            startWatch(limit: grant.timing.sessionTimer())
            if phase != .armed {
                stop()
                error = error ?? "Couldn’t start the watch. Prepare the camera again."
            }
            return
        }
        if phase == .armed, trackingEnabled, soundListening, detectBarks,
           frame.detectionID == nil || frame.detectionID == detectionID {
            barkCapture.remember(frame)
        }
        guard let detectionID, frame.detectionID == detectionID, let result = frame.detection else { return }
        if phase == .armed { energy.recordCheck(failed: result.failed) }
        lastDetection = frame.time
        detection = result
        let match = areaMatch
        let area = match.area, evidence = match.evidence
        var location = ""
        if let best = match.best, let index = areas.firstIndex(where: { $0.id == best.id }) {
            location = "Area \(index + 1) · \(match.percent)% overlap · "
            if area == nil { location += "Below 50% · " }
        } else if evidence == .off {
            location = "Outside marked areas · 0% overlap · "
        }
        observedArea = area?.name
        switch evidence {
        case .unknown: assessment = result.failed ? .unavailable : .notDetected
        case .off: assessment = .offCouch
        case .on: assessment = .onCouch
        }
        guard phase == .armed, session != nil else {
            diagnostic(.tracking, location + result.summary)
            return
        }
        session?.recordLocation(evidence, at: frame.time, interval: detectionInterval)
        guard let session else { return }
        if let index = allSessions.firstIndex(where: { $0.id == session.id }),
           allSessions[index].outside != session.outside {
            allSessions[index] = session
        }
        let previous = tracker?.current?.id
        let previousExit = tracker?.pendingExit
        let changes = tracker?.sample(area: area, evidence: evidence, at: frame.time, saveExitPhotos: saveExitPhotos) {
            NSBitmapImageRep(cgImage: frame.image).representation(using: .jpeg, properties: [.compressionFactor: 0.76]) ?? Data()
        } ?? []
        var progress = ""
        if let pending = tracker?.pendingEntry {
            sighting = Sighting(area: pending.area, date: frame.time, checks: pending.checks,
                                dogScore: dogScore, pending: true)
            progress = "Confirming visit \(pending.checks)/\(Tracker.requiredChecks) · "
        } else if let area, tracker?.current?.area.id == area.id {
            sighting = nil
            assessment = .visiting
        } else if let last = sighting {
            if last.pending { progress = "Visit reset after \(last.progress) · " }
            // A newer detection outside the area supersedes an old partial visit.
            if dog != nil || frame.time.timeIntervalSince(last.date) > Double(detectionInterval.rawValue) + 2 {
                sighting = nil
            } else {
                sighting?.pending = false
            }
        }
        if let exit = tracker?.pendingExit {
            progress += "Confirming exit \(exit.checks)/\(Tracker.requiredChecks) · "
        } else if let previousExit, previous == tracker?.current?.id {
            progress += "Exit reset after \(previousExit.checks)/\(Tracker.requiredChecks) · "
        }
        if !result.failed, dog == nil, let open = tracker?.current {
            observedArea = open.area.name
            assessment = .rechecking
            progress += "Visit still open · "
        }
        diagnostic(.tracking, location + progress + result.summary)
        if !changes.isEmpty {
            try history?.record(changes, session: session.id, at: frame.time,
                                outside: previous != tracker?.current?.id ? session.outside : nil)
            if previous != tracker?.current?.id {
                if let closed = changes.first(where: { $0.end != nil }) {
                    if closed.reason == .lost {
                        diagnostic(.tracking, "Visit ended at last sighting · No confirmed exit")
                    } else {
                        diagnostic(.tracking, tracker?.current == nil ? "Confirmed exit" : "Confirmed move between areas")
                    }
                } else {
                    diagnostic(.tracking, "Confirmed entry")
                }
                try refresh()
            }
        }
    }

    func arm() async {
        guard await canBeginLocally() else { return }
        startWatch()
    }

    private func startWatch(limit: WatchTimer? = nil) {
        guard phase == .preparing, ready,
              timer?.remaining() ?? 0 > 0, lastUpdate.duration(to:.now) < .seconds(3) else { return }
        if !WatchArea.valid(areas) { areas = [.couch] }
        trimAreaNames()
        let now = Date()
        let resuming = paused
        var watch = session ?? WatchSession(start: now, areas: areas)
        guard let seconds = watchLength(at: now) else { return }
        let watchTimer = limit ?? WatchTimer(seconds: seconds)
        guard watchTimer.remaining() > 0 else { return }
        do {
            if resuming {
                guard limit != nil else { return }
                watch.resume(at: now)
                try history?.record([], session: watch.id, at: now, pauses: watch.pauses)
            } else {
                try history?.begin(watch)
            }
        } catch { self.error = error.localizedDescription; return }
        if limit == nil { savePreparedAreas() }
        if !resuming {
            sessionTiming = standby?.timing ?? (stopAt == nil ? .duration(minutes: minutes) : .deadline(watchTimer))
        }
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
        tracker = AreaTracker(session: watch, interval: detectionInterval)
        // Each run gets a new control token even when resuming the same history.
        watchID = UUID().uuidString
        diagnostic(.camera, "Watch started · " + elapsed(Double(watchTimer.remaining())))
        phase = .armed
        energy = WatchEnergy()
        sampleEnergy()
        updateDogSoundSource()
        sighting = nil
        lastDetection = nil
        detection = nil
        observedArea = nil
        assessment = .watching
        timer = watchTimer
        stopAt = nil
        countdown = timer?.remaining() ?? 0
        activity = activity ?? ProcessInfo.processInfo.beginActivity(options:[.idleSystemSleepDisabled,.userInitiated],
                                                              reason:"Keeping CouchWatch available for check-ins")
    }
    func extend() {
        guard canExtend else { return }
        diagnostic(.camera, "Watch extended")
        timer?.extend()
        if case .deadline = sessionTiming, let timer { sessionTiming = .deadline(timer) }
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
        let grant = Standby(pairing: remoteStartPairing ?? remote.access?.pairing?.id,
                            timing: .deadline(timer), cameraKey: key, areas: layout)
        releaseCamera()
        standby = grant
        countdown = timer.remaining()
        session?.pause(at: now)
        guard let watch = session, watch.paused else { stop(); return false }
        do {
            let changes = tracker?.finish(.paused, at: now) ?? []
            try history?.record(changes, session: watch.id, at: now, outside: watch.outside, pauses: watch.pauses)
            tracker = nil
            try refresh()
            diagnostic(.camera, "Watch paused · Camera and microphone off")
            return true
        } catch {
            stop()
            self.error = error.localizedDescription
            return false
        }
    }

    private func releaseCamera() {
        stopDogSoundSource()
        requestingSound = false
        microphoneDenied = false
        soundIssue = nil
        remote.endLive()
        generation = UUID()
        camera.stop()
        image = nil
        key = nil
        detection = nil
        lastFrame = nil
        sighting = nil
        lastDetection = nil
        phase = .idle
        hasAccess = false
        drawing = false
    }

    // A paused session keeps its deadline. A new session reuses the original
    // duration or the explicit end time, with a new one-use standby token.
    var nextSessionTiming: Standby.Timing? {
        guard phase == .armed || (paused && phase == .idle),
              let pairing = remote.access?.pairing?.id, !remote.reconnecting,
              remoteStartPairing == nil || remoteStartPairing == pairing,
              !paused || standby?.pairing == pairing,
              !requestingSound, history != nil, let timer, timer.remaining() > 0 else { return nil }
        return sessionTiming
    }

    @discardableResult func endAndReturnToStandby() -> Bool {
        guard let timing = nextSessionTiming, let pairing = remote.access?.pairing?.id,
              let cameraKey = standby?.cameraKey ?? key, let session else { return false }
        let next = Standby(pairing: pairing, timing: timing, cameraKey: cameraKey, areas: session.areas)
        finish(stalled: false, next: next)
        return standby?.token == next.token
    }

    func stop(stalled: Bool = false) {
        finish(stalled: stalled, next: nil)
    }

    private func finish(stalled: Bool, next: Standby?) {
        guard phase != .idle || standby != nil else { return }
        // Keep valid edits on cancel, timeout and standby. Never save a remote preview.
        if phase == .preparing, standby == nil, image != nil {
            trimAreaNames()
            savePreparedAreas()
        }
        standby = nil
        remoteStartPairing = nil
        diagnostic(.camera, stalled ? "Camera stalled" : "Camera stopped")
        releaseCamera()
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        timer = nil
        defer {
            session = nil
            sessionTiming = nil
            tracker = nil
            // Keep phone overrides only when explicitly continuing on standby.
            if standby == nil {
                detectBarks = defaults.bool(forKey: "detectBarks")
                detectWhimpersAndHowls = defaults.bool(forKey: "detectWhimpersAndHowls")
                applyTracking(defaults.object(forKey: "trackCouchVisits") as? Bool ?? true)
                currentInterval = DetectionInterval(rawValue: defaults.integer(forKey: "detectionIntervalSeconds")) ?? .two
            }
        }
        do {
            if var session {
                let now = Date()
                session.resume(at: now)
                let end = stalled ? tracker?.current?.lastSeen ?? now : now
                let changes = tracker?.finish(stalled ? .interrupted : .stopped, at: end) ?? []
                try history?.record(changes, session: session.id, at: now, ending: true, outside: session.outside, pauses: session.pauses)
            }
            try refresh()
            if let next, !next.expired { enterStandby(next) }
        } catch { self.error = error.localizedDescription }
    }

    func remove(_ visit: Visit) {
        do { try history?.delete(visit.id); try refresh() }
        catch { self.error = error.localizedDescription }
    }
    func updateSession(_ id: UUID, action: History.SessionAction) throws {
        try history?.updateSession(id, action: action)
        try refresh()
    }

    private func refresh() throws {
        let retained = try history?.visits(now: Date()) ?? []
        var catalog = try history?.catalog(visits: retained) ?? []
        if phase == .armed, let session, let index = catalog.firstIndex(where: { $0.id == session.id }) {
            catalog[index] = session
        }
        visits = retained
        allSessions = catalog
        nextCleanup = .now + .seconds(60)
    }

    private var energy = WatchEnergy()

    private func sampleEnergy() {
        let vision = trackingEnabled ? "\(detectionInterval.rawValue)s + crops" : "off"
        let mode = "Vision \(vision) · Sound \(soundListening ? "on" : "off") · Live \(remote.live == nil ? "off" : "on")"
        if let report = energy.update(mode: mode) { diagnostic(.energy, report) }
    }

    func tick() {
        if phase == .armed {
            sampleEnergy()
            finishClips()
        }
        defer { remote.tick() }
        let now = Date()
        // Duration-based standby has no running timer, but still requires the same pairing.
        if let grant = standby, grant.expired || (grant.pairing != nil && grant.pairing != remote.access?.pairing?.id) {
            stop()
        } else if let timer {
            countdown = timer.remaining()
            if countdown == 0 {
                stop()
            } else if hasAccess && lastUpdate.duration(to:.now) > .seconds(10) {
                stop(stalled:true)
                error = "Camera stopped delivering frames. Monitoring ended. Prepare again to retry."
            }
        }
        if let session, ContinuousClock.now >= nextHeartbeat {
            nextHeartbeat = .now + .seconds(30)
            do { try history?.record([], session: session.id, at: now, outside: session.outside) }
            catch { self.error = error.localizedDescription }
        }
        if ContinuousClock.now >= nextCleanup || visits.contains(where: { !$0.visible(at: now) }) {
            do { try refresh() }
            catch { visits = []; self.error = error.localizedDescription }
        }
    }
}
