import Foundation
import CouchWatch

/// Session commands. Remote validates the browser and CSRF token before
/// dispatch. Standby uses a one-use grant, distinct from a running watch.
@MainActor struct DashboardActions {
    let monitor: RemoteWatch
    let dashboardActive: Bool
    let pairingID: UUID?
    private var startController: Monitor? { monitor as? Monitor }

    func standby(_ request: Request) -> Response {
        guard ["/standby/start", "/standby/end", "/standby/new", "/standby/entry-alert"].contains(request.path) else { return Response(404) }
        guard request.method == "POST", dashboardActive, let controller = startController,
              let grant = controller.standby, let pairing = grant.pairing, pairing == pairingID,
              request.headers["x-standby"] == grant.token,
              request.headers["x-outlines"] == nil else { return Response(409) }
        if request.path == "/standby/entry-alert" {
            guard controller.phase == .idle, !controller.paused,
                  let id = request.headers["x-area"].flatMap(UUID.init(uuidString:)),
                  grant.areas.contains(where: { $0.id == id }) else { return Response(409) }
            guard let value = request.headers["x-enabled"], ["on", "off"].contains(value) else { return Response(400) }
            controller.setEntryAlert(for: id, enabled: value == "on")
            return Response(204)
        }
        let minutes = request.headers["x-minutes"], until = request.headers["x-until"]
        let tracking = request.headers["x-tracking"]
        let barks = request.headers["x-barks"]
        let whimpers = request.headers["x-whimpers"]
        let changes = [tracking, barks, whimpers].compactMap { $0 }
        guard changes.allSatisfy({ $0 == "on" || $0 == "off" }) else { return Response(400) }
        if controller.paused && (minutes != nil || until != nil || !changes.isEmpty) { return Response(409) }
        if request.path != "/standby/start" {
            guard controller.paused, controller.phase == .idle else { return Response(409) }
            if request.path == "/standby/new" {
                return finishToStandby(controller)
            }
            return Response(controller.stop() ? 204 : 507)
        }
        if controller.paused { return Response(controller.startFromPhone() ? 204 : 409) }
        guard let choice = Monitor.SessionLength(minutes: minutes, until: until) else { return Response(409) }
        return Response(controller.startFromPhone(choice, tracking: tracking.map { $0 == "on" },
                                                  barks: barks.map { $0 == "on" },
                                                  whimpers: whimpers.map { $0 == "on" }) ? 204 : 409)
    }

    private func finishToStandby(_ controller: Monitor) -> Response {
        if controller.endAndReturnToStandby() { return Response(204) }
        return Response(controller.hasPendingSave ? 507 : 409)
    }

    private enum Command: String {
        case standby = "/return-to-standby"
        case pause = "/pause"
        case sound = "/sound-detection"
        case tracking = "/tracking"
        case extend = "/extend"
        case disarm = "/disarm"
        case live = "/live"
    }

    func watch(_ request: Request, startLive: () -> Response) -> Response {
        guard request.method == "POST", let command = Command(rawValue: request.path) else { return Response(404) }
        guard monitor.phase == .armed, request.headers["x-watch"] == monitor.watchID else { return Response(409) }
        switch command {
        case .live:
            return startLive()
        case .standby:
            guard dashboardActive, request.headers["x-minutes"] == nil, request.headers["x-until"] == nil,
                  request.headers["x-outlines"] == nil else { return Response(409) }
            guard let controller = startController else { return Response(409) }
            return finishToStandby(controller)
        case .pause:
            if startController?.pauseFromPhone() == true { return Response(204) }
            return Response(startController?.hasPendingSave == true ? 507 : 409)
        case .sound:
            let setting: Monitor.SoundSetting
            switch request.headers["x-detector"] {
            case "barks": setting = .detectBarks
            case "whimpers": setting = .detectWhimpersAndHowls
            default: return Response(400)
            }
            guard let value = request.headers["x-enabled"], ["on", "off"].contains(value) else { return Response(400) }
            return Response(startController?.setSessionSound(setting, enabled: value == "on") == true ? 204 : 409)
        case .tracking:
            guard let setting = request.headers["x-tracking"], ["on", "off"].contains(setting)
            else { return Response(400) }
            guard setting == "off" || monitor.canTrack else { return Response(409) }
            monitor.setSessionTracking(setting == "on")
            if startController?.hasPendingSave == true { return Response(507) }
            return Response(monitor.phase == .armed ? 204 : 409)
        case .extend:
            guard monitor.canExtend else { return Response(409) }
            monitor.extend()
            return Response(204)
        case .disarm:
            return Response(monitor.stop(stalled: false) ? 204 : 507)
        }
    }
}

extension Monitor.SessionLength {
    // The phone sends exactly one preset or a whole-minute Unix timestamp.
    // The Mac enforces the six-hour limit again when it starts the timer.
    init?(minutes: String?, until: String?) {
        if let minutes, until == nil, let value = Int(minutes), String(value) == minutes,
           Monitor.durations.contains(value) {
            self = .minutes(value)
        } else if let until, minutes == nil, let value = Int(until), String(value) == until,
                  value > 0, value.isMultiple(of: 60) {
            self = .until(Date(timeIntervalSince1970: Double(value)))
        } else {
            return nil
        }
    }
}
