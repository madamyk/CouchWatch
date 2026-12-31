import Combine
import Sparkle

@MainActor final class SoftwareUpdates: NSObject, ObservableObject, SPUUpdaterDelegate, SPUStandardUserDriverDelegate {
    private weak var monitor: Monitor?
    private var controller: SPUStandardUpdaterController?

    struct PendingUpdate {
        let version: String
        let stage: SPUUserUpdateStage

        var readyToInstall: Bool { stage == .downloaded || stage == .installing }
    }

    @Published private(set) var canCheck = false
    @Published private(set) var automaticChecks = false
    @Published private(set) var automaticDownloads = false
    @Published private(set) var pendingUpdate: PendingUpdate?

    var readyVersion: String? {
        guard let pendingUpdate, pendingUpdate.readyToInstall else { return nil }
        return pendingUpdate.version
    }
    var enabled: Bool { controller != nil }
    var actionTitle: String {
        pendingUpdate.map { "Review Update to v\($0.version)…" } ?? "Check for Updates…"
    }

    func start(monitor: Monitor) {
        // Only packaged releases include the feed. Never overwrite a development build.
        guard controller == nil, Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil else { return }
        self.monitor = monitor
        let controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: self)
        self.controller = controller
        controller.startUpdater()
        let updater = controller.updater
        updater.publisher(for: \.canCheckForUpdates).assign(to: &$canCheck)
        updater.publisher(for: \.automaticallyChecksForUpdates).assign(to: &$automaticChecks)
        updater.publisher(for: \.automaticallyDownloadsUpdates).assign(to: &$automaticDownloads)
    }

    func setAutomaticChecks(_ enabled: Bool) { controller?.updater.automaticallyChecksForUpdates = enabled }
    func setAutomaticDownloads(_ enabled: Bool) { controller?.updater.automaticallyDownloadsUpdates = enabled }

    func check() {
        guard canCheck, monitor?.canRestartForUpdate == true else { return }
        controller?.checkForUpdates(nil)
    }

    // Downloads can continue during a watch. Surface reminders in Settings and
    // the paw menu instead of bringing a scheduled alert over the camera.
    nonisolated var supportsGentleScheduledUpdateReminders: Bool { true }

    nonisolated func standardUserDriverShouldHandleShowingScheduledUpdate(
        _ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool
    ) -> Bool {
        MainActor.assumeIsolated { monitor?.canRestartForUpdate == true }
    }

    nonisolated func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState
    ) {
        MainActor.assumeIsolated {
            pendingUpdate = PendingUpdate(version: update.displayVersionString, stage: state.stage)
        }
    }

    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                 immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        pendingUpdate = PendingUpdate(version: item.displayVersionString, stage: .installing)
        return false // Leave installation on normal quit to Sparkle.
    }

    func updater(_ updater: SPUUpdater, userDidMake choice: SPUUserUpdateChoice, forUpdate updateItem: SUAppcastItem,
                 state: SPUUserUpdateState) {
        if choice == .skip { pendingUpdate = nil }
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: Error) {
        pendingUpdate = nil
    }

    // An iPhone can start a watch after an update dialog has already opened.
    // Recheck synchronously at Sparkle's final decision, then exclude new starts.
    func updaterShouldRelaunchApplication(_ updater: SPUUpdater) -> Bool {
        monitor?.beginUpdateRestart() == true
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        monitor?.cancelUpdateRestart()
    }
}
