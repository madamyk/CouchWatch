import AppKit
import CouchWatch

/// Read-only responses for an already authenticated browser. Remote owns
/// authentication, lease changes, cookie renewal and connection state.
@MainActor struct DashboardContent {
    let monitor: RemoteWatch
    let remote: Remote
    private var startController: Monitor? { monitor as? Monitor }

    func status(csrf: String, dashboardVersion: String?, outdated: Bool, now: Date = Date()) -> Response {
        let armed = monitor.phase == .armed
        let observation: PhoneObservation
        if startController?.hasPendingSave == true {
            observation = PhoneObservation(title: "Camera off · Retry saving on your Mac")
        } else if !armed {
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
            "fresh": armed && monitor.fresh]
        status["dashboardVersion"] = dashboardVersion
        status["savePending"] = startController?.hasPendingSave == true
        status["version"] = AppVersion.label
        status["visitIndicator"] = observation.indicator?.rawValue
        status["title"] = monitor.header
        status["canTrack"] = monitor.canTrack
        status["interval"] = monitor.detectionInterval.rawValue
        addHistory(to: &status, now: now, outdated: outdated)
        addNotifications(to: &status, now: now)
        addStandby(to: &status, now: now, outdated: outdated)
        addDetection(to: &status, armed: armed)
        addAppearance(to: &status)
        let live = remote.live
        let media: [String:Any] = [
            "live": live?.lease.id ?? "", "ready": live?.ready ?? false,
            "audio": live?.hasSound ?? false, "fallback": live?.fallback ?? false,
            "restartForAudio": remote.restartForAudio, "liveSoundOff": remote.liveSound == .off]
        status.merge(media) { _, value in value }
        return Response.json(status)
    }

    private func addHistory(to status: inout [String:Any], now: Date, outdated: Bool) {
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
        status["visits"] = visits
        status["sessions"] = sessions
    }

    private func addNotifications(to status: inout [String:Any], now: Date) {
        let push = remote.push
        status["pushKey"] = push.publicKey
        status["pushEnabled"] = push.subscription != nil
        status["pushResult"] = push.result
        if let subscription = push.subscription {
            status["pushID"] = subscription.id.uuidString
            let current = startController?.currentSessionID
            status["pushSession"] = current?.uuidString
            status["pushMuted"] = push.muted(for: current, at: now)
            if let until = subscription.mutedUntil, until > now {
                status["pushMutedUntil"] = until.timeIntervalSince1970
            }
        }
    }

    private func addStandby(to status: inout [String:Any], now: Date, outdated: Bool) {
        if let controller = startController, let grant = controller.standby,
           let pairing = grant.pairing, pairing == remote.access?.pairing?.id {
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
    }

    private func addDetection(to status: inout [String:Any], armed: Bool) {
        status["saveSoundClips"] = startController?.saveSoundClips == true
        status["barks"] = startController?.detectBarks == true
        status["whimpers"] = startController?.detectWhimpersAndHowls == true
        status["microphoneAuthorized"] = remote.microphoneAuthorized
        status["canChangeSound"] = armed && startController?.canChangeSoundDetection == true
        status["soundListening"] = startController?.soundListening == true
        status["soundEnabled"] = startController?.soundEnabled == true
        status["soundIssue"] = startController?.soundIssue != nil
    }

    private func addAppearance(to status: inout [String:Any]) {
        status["icon"] = HomeScreenIcon.url(for: monitor.accentRGB)
        let dark = startController?.darkAppearance ?? true
        let tint = Accent(monitor.accentRGB)
        status["theme"] = dark ? "dark" : "light"
        status["accent"] = String(format: "#%06X", tint.readable(dark: dark).value)
        status["fill"] = String(format: "#%06X", tint.value)
        status["onFill"] = tint.luminance > 0.179 ? "#101116" : "#ffffff"
    }

    func media(_ request: Request) -> Response {
        let path = request.path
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
            let jpeg = visit.photo
            return jpeg.isEmpty ? Response(404) : Response(200, jpeg, "image/jpeg")
        }
        guard let live = remote.live, live.lease.valid(), monitor.phase == .armed, monitor.fresh else { return Response(410) }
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
