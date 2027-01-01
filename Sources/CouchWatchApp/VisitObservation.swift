import Foundation
import CouchWatch

enum DogObservation {
    case waiting, watching, unavailable, notDetected, rechecking, offCouch, onCouch, visiting, likelyPresent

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
        case .likelyPresent: return "\(subject) is likely still on \(place)"
        }
    }
}

struct PhoneObservation {
    enum Indicator: String { case confirmed, likelyPresent, checking, notDetected, outside, unavailable }
    let title: String
    var indicator: Indicator?
}

/// Build the status for one camera check before publishing it to both views.
/// AreaTracker owns visit confirmation. This value only describes its progress.
struct VisitObservation {
    struct Sighting {
        let area: WatchArea
        let date: Date
        let checks: Int
        let animalName: String?
        let dogScore: Float?
        var pending: Bool
        var progress: String { "\(checks)/\(Tracker.entryChecksRequired)" }
    }

    var detection: DogDetection?
    private(set) var trackedBox: CGRect?
    var date: Date?
    var interval: DetectionInterval = .two
    var checkRate: CheckRate?
    var sighting: Sighting?
    var assessment: DogObservation = .waiting
    var observedArea: String?
    var dogScore: Float? { detection?.box == nil ? nil : detection?.dogScore }

    func previewBox(at now: Date) -> CGRect? {
        guard let date, now.timeIntervalSince(date) < Double(interval.rawValue) + 1 else { return nil }
        return detection?.box ?? trackedBox
    }

    mutating func assess(_ match: WatchArea.Location, in areas: [WatchArea]) -> String {
        guard let result = detection else { return "" }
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
        return location
    }

    mutating func updateProgress(_ tracker: AreaTracker?, area: WatchArea?,
                                 previousVisit: UUID?, previousExitChecks: Int?, visual: VisitPresence.Match?) -> String {
        guard let result = detection, let date else { return "" }
        var progress = ""
        if let pending = tracker?.pendingEntry {
            sighting = Sighting(area: pending.area, date: date, checks: pending.checks,
                                animalName: result.animalName, dogScore: dogScore, pending: true)
            progress = "Confirming visit \(pending.checks)/\(Tracker.entryChecksRequired) · "
        } else if let open = tracker?.current, open.area.id == area?.id || open.id != previousVisit {
            sighting = nil
            if open.area.id == area?.id { assessment = .visiting }
        } else if let last = sighting {
            if last.pending { progress = "Visit reset after \(last.progress) · " }
            // A newer detection outside the area supersedes an old partial visit.
            if result.box != nil || date.timeIntervalSince(last.date) > Double(interval.rawValue) + 2 {
                sighting = nil
            } else {
                sighting?.pending = false
            }
        }
        if tracker?.awaitingReturn == true {
            progress += "Waiting for return · "
        } else if let exit = tracker?.pendingExit {
            progress += "Confirming exit \(exit.checks)/\(Tracker.exitChecksRequired) · "
        } else if let previousExitChecks, previousVisit == tracker?.current?.id {
            progress += "Exit reset after \(previousExitChecks)/\(Tracker.exitChecksRequired) · "
        }
        if !result.failed, result.box == nil, let open = tracker?.current {
            observedArea = open.area.name
            // A transfer can close the old visit and confirm a different
            // one on this check. Visual evidence belongs to the old visit.
            let match = open.id == previousVisit ? visual : nil
            if case .occupied(let box) = match {
                trackedBox = box
                assessment = .likelyPresent
                progress += "Visit continues · Shape matched · "
            } else {
                assessment = .rechecking
                progress += match == .empty ? "Area appears empty · " : "Visit still open · "
            }
        }
        return progress
    }
}

extension Monitor {
    var sighting: VisitObservation.Sighting? { latest.sighting }

    var exitProgress: String? {
        if awaitingReturn { return "Waiting for return" }
        guard let exit = pendingExit else { return nil }
        return "\(exit.area.name) · Confirming exit \(exit.checks)/\(Tracker.exitChecksRequired)"
    }

    private func observationText(_ state: DogObservation) -> String {
        state.text(name: dogName, area: latest.observedArea ?? areas.first?.name ?? "Couch", multiple: areas.count > 1)
    }

    var phoneObservation: PhoneObservation {
        guard trackingEnabled else {
            return PhoneObservation(title: soundEnabled ? "Area visit tracking off" : "Camera only")
        }
        if awaitingReturn { return PhoneObservation(title: observation, indicator: .checking) }
        switch latest.assessment {
        case .visiting:
            return PhoneObservation(title: observationText(.onCouch), indicator: .confirmed)
        case .likelyPresent:
            return PhoneObservation(title: observationText(.likelyPresent), indicator: .likelyPresent)
        case .rechecking:
            return PhoneObservation(title: "Checking " + (latest.observedArea ?? "again"), indicator: .checking)
        case .notDetected:
            let name = dogName.trimmingCharacters(in: .whitespacesAndNewlines)
            return PhoneObservation(title: (name.isEmpty ? "Dog" : name) + " not detected", indicator: .notDetected)
        case .offCouch:
            return PhoneObservation(title: observationText(.offCouch), indicator: pendingExit == nil ? .outside : .checking)
        case .unavailable:
            return PhoneObservation(title: "Detection unavailable", indicator: .unavailable)
        default:
            let checking = sighting?.pending == true || pendingExit != nil
            return PhoneObservation(title: observationText(latest.assessment), indicator: checking ? .checking : nil)
        }
    }

    var observation: String {
        guard trackingEnabled else { return soundEnabled ? "Area visit tracking off" : "Camera only · Tracking off" }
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
        let status = observationText(latest.assessment)
        if let sighting, sighting.pending { return status + " · Confirming visit \(sighting.progress)" }
        return status
    }
}
