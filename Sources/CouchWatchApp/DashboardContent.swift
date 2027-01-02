import AppKit
import ImageIO
import CouchWatch

/// Only immutable snapshots leave the control actor. Storage work must
/// use the same serial executor as the monitor, including lazy photo reads.
struct DashboardReply {
    enum Kind { case ready, report, storage, live, video }
    let kind: Kind
    let render: () -> Response
    init(_ kind: Kind, render: @escaping () -> Response) {
        self.kind = kind
        self.render = render
    }
    init(_ value: Response) { self.init(.ready) { value } }
    init(_ status: Int) { self.init(Response(status)) }
}

/// Read-only responses for an already authenticated browser. Remote owns
/// authentication, lease changes, cookie renewal and connection state.
@MainActor struct DashboardContent {
    let monitor: RemoteWatch
    let remote: Remote
    private var startController: Monitor? { monitor as? Monitor }

    func status(csrf: String, dashboardVersion: String?, outdated: Bool, compact: Bool, cookie: String?, now: Date = Date()) -> DashboardReply {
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
        status["battery"] = remote.battery?.dashboardStatus
        status["talkVolume"] = remote.talk.volume
        status["visitIndicator"] = observation.indicator?.rawValue
        status["title"] = monitor.header
        status["canTrack"] = monitor.canTrack
        let split = compact && startController != nil
        if split, let controller = startController {
            status["historyRevision"] = controller.historyUnavailable ? "pending" : controller.historyRevision.uuidString
        }
        let watches = split ? [] : monitor.sessions
        let rows = split ? [] : monitor.visits
        addNotifications(to: &status, now: now)
        addStandby(to: &status, now: now, outdated: outdated)
        addDetection(to: &status, armed: armed)
        addAppearance(to: &status)
        let live = remote.live
        if live != nil {
            let display = remote.videoDisplay.snapshot()
            status["videoState"] = display.state.rawValue
            status["videoTicket"] = display.ticket
        }
        let media: [String:Any] = [
            "live": live?.lease.id ?? "", "ready": live?.ready ?? false,
            "audio": live?.hasSound ?? false, "fallback": live?.fallback ?? false,
            "restartForAudio": remote.restartForAudio, "liveSoundOff": remote.liveSound == .off]
        status.merge(media) { _, value in value }
        return DashboardReply(.report) { [status] in
            var fields = status
            if !split { Self.addHistory(to: &fields, watches: watches, rows: rows, now: now, outdated: outdated) }
            var response = Response.json(fields)
            response.fields["Set-Cookie"] = cookie
            return response
        }
    }

    func history(_ path: String, revision: UUID, now: Date = Date()) -> DashboardReply {
        let watches = monitor.sessions
        if path == "/history" {
            return DashboardReply(.report) {
                let list: [[String:Any]] = watches.map {
                    ["id": $0.id.uuidString, "start": $0.start.timeIntervalSince1970,
                     "end": ($0.end ?? now).timeIntervalSince1970, "active": $0.end == nil]
                }
                return .json(["sessions": list, "revision": revision.uuidString])
            }
        }
        guard let id = UUID(uuidString: String(path.dropFirst("/session/".count))),
              let watch = watches.first(where: { $0.id == id }) else { return DashboardReply(404) }
        let rows = monitor.visits
        return DashboardReply(.report) {
            var fields: [String:Any] = ["revision": revision.uuidString]
            Self.addHistory(to: &fields, watches: [watch], rows: rows.filter { $0.session == id }, now: now, outdated: false)
            return .json(fields)
        }
    }

    nonisolated private static func addHistory(to status: inout [String:Any], watches: [WatchSession],
                                               rows: [Visit], now: Date, outdated: Bool) {
        let retained = rows.filter { $0.visible(at: now) }
        let groups = Dictionary(grouping: retained, by: \.session)
        var visits: [[String:Any]] = []
        var sessions: [[String:Any]] = []
        for watch in watches {
            let report = SessionReview(watch, visits: groups[watch.id] ?? [], now: now)
            let summaries: [[String:Any]] = report.breakdown.map { item in
                let icon = item.icon?.rawValue ?? ""
                return ["id": item.id, "name": item.name, "icon": icon,
                 "color": String(format: "#%06X", item.color ?? 0x849095),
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
                if sound.kind.isMessage { item["talk"] = true }
                if sound.kind == .video { item["video"] = true }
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
                    "area": visit.area.name, "icon": visit.area.icon.rawValue, "color": String(format: "#%06X", visit.area.color),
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
            status["limitDogAlerts"] = subscription.limitDogAlerts == true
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
            if controller.paused, let timer = grant.limit {
                status["standbyUntil"] = now.timeIntervalSince1970 + Double(timer.remaining())
            } else {
                status["defaultMinutes"] = controller.minutes
                status["entryAlerts"] = grant.areas.map { area -> [String:Any] in
                    ["id": area.id.uuidString, "name": area.name, "icon": area.icon.rawValue,
                     "color": String(format: "#%06X", area.color),
                     "enabled": controller.alerts.areaIDs.contains(area.id)]
                }
            }
            status["startingWatch"] = controller.startingApprovedWatch
        }
        status["paused"] = startController?.paused == true
        status["remoteWatch"] = startController?.remoteWatch == true
    }

    private func addDetection(to status: inout [String:Any], armed: Bool) {
        if let rate = startController?.liveCheckRate {
            status["checkRate"] = ["label": rate.label, "energy": rate.energy, "detail": CheckRate.detail]
        }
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

    nonisolated private static func thumbnail(_ jpeg: Data) -> Data? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 168
        ]
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.7])
    }

    func media(_ request: Request) -> DashboardReply {
        let path = request.path
        let db = startController?.history
        if path.hasPrefix("/sound-clip/"), let db,
           let id = UUID(uuidString: String(path.dropFirst("/sound-clip/".count))) {
            return DashboardReply(.storage) {
                guard let wav = try? db.soundClip(id) else { return Response(404) }
                var response = Response(200, wav, "audio/wav")
                response.fields["Accept-Ranges"] = "bytes"
                return response.ranged(request.headers["range"])
            }
        }
        if path.hasPrefix("/bark-photo/"), let db,
           let id = UUID(uuidString: String(path.dropFirst("/bark-photo/".count))) {
            return DashboardReply(.storage) {
                guard let jpeg = try? db.barkPhoto(id) else { return Response(404) }
                return Response(200, jpeg, "image/jpeg")
            }
        }
        let thumbnail = path.hasPrefix("/thumbnail/")
        if thumbnail || path.hasPrefix("/photo/") {
            let prefix = thumbnail ? "/thumbnail/" : "/photo/"
            guard let id = UUID(uuidString: String(path.dropFirst(prefix.count))),
                  let visit = monitor.visits.first(where: { $0.id == id }), visit.visible(at: Date()),
                  monitor.sessions.contains(where: { $0.id == visit.session }) else { return DashboardReply(404) }
            let fallback = db == nil ? monitor.dashboardPhoto(id) : nil
            return DashboardReply(.storage) {
                guard let jpeg = (try? db?.dashboardPhoto(id)) ?? fallback, !jpeg.isEmpty else { return Response(404) }
                if thumbnail {
                    guard let preview = Self.thumbnail(jpeg) else { return Response(404) }
                    return Response(200, preview, "image/jpeg")
                }
                return Response(200, jpeg, "image/jpeg")
            }
        }
        if ["/sound-clip/", "/bark-photo/"].contains(where: path.hasPrefix) { return DashboardReply(404) }
        guard let live = remote.live, live.lease.valid(), monitor.phase == .armed, monitor.fresh else { return DashboardReply(410) }
        let prefix = "/media/" + live.lease.id + "/"
        guard path.hasPrefix(prefix) else { return DashboardReply(404) }
        let name = String(path.dropFirst(prefix.count))
        let image = monitor.image, time = monitor.lastFrame
        return DashboardReply(.live) {
            if name == "still.jpg", let image, let time,
               let jpeg = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.65]) {
                var response = Response(200, jpeg, "image/jpeg")
                response.fields["X-Captured"] = String(time.timeIntervalSince1970)
                return response
            }
            return live.media(name, range: request.headers["range"])
        }
    }
}
