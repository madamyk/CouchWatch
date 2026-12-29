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
        guard ["/standby/start", "/standby/end", "/standby/new"].contains(request.path) else { return Response(404) }
        guard request.method == "POST", dashboardActive, let controller = startController,
              let grant = controller.standby, let pairing = grant.pairing, pairing == pairingID,
              request.headers["x-standby"] == grant.token,
              request.headers["x-minutes"] == nil, request.headers["x-outlines"] == nil else { return Response(409) }
        if request.path != "/standby/start" {
            guard controller.paused, controller.phase == .idle else { return Response(409) }
            if request.path == "/standby/new" {
                return finishToStandby(controller)
            }
            return Response(controller.stop() ? 204 : 507)
        }
        return Response(controller.startFromPhone() ? 204 : 409)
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
            guard dashboardActive, request.headers["x-minutes"] == nil,
                  request.headers["x-outlines"] == nil else { return Response(409) }
            guard let controller = startController else { return Response(409) }
            return finishToStandby(controller)
        case .pause:
            return Response(startController?.pauseFromPhone() == true ? 204 : 409)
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
        case .extend:
            guard monitor.canExtend else { return Response(409) }
            monitor.extend()
            return Response(204)
        case .disarm:
            return Response(monitor.stop(stalled: false) ? 204 : 507)
        }
    }
}
