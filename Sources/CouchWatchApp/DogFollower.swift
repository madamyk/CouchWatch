import CoreGraphics
import Foundation

/// Runs only on the capture queue. Preview frames can move a search box
/// and wake recognition, but cannot create sightings or write history.
struct DogFollower {
    private var motion: DogMotion?
    private var shape: DogShape?
    private var reference: VisitImage?
    private var nextProbe: ContinuousClock.Instant?
    private(set) var position: CGRect?

    mutating func accept(_ frame: Frame, confirmed: Bool, schedule: inout DetectionSchedule) {
        if let dog = frame.detection?.box {
            // A newly recognized dog may have moved between quiet probes.
            if let previous = position,
               abs(previous.midX - dog.midX) > previous.width * 0.3 ||
               abs(previous.midY - dog.midY) > previous.height * 0.3 {
                schedule.retry()
            }
            motion = DogMotion(frame: frame)
            shape = frame.appearance.flatMap { DogShape(image: $0, box: dog) }
            position = dog
        } else if let supported = frame.trackedBox {
            position = supported
        } else {
            // No current visual support. Retry promptly without teaching
            // the tracker that an occluder or an empty seat is the dog.
            schedule.retry()
            return
        }
        schedule.update(following: true, confirmed: confirmed)
        if schedule.fast || reference == nil { reference = frame.appearance }
    }

    mutating func advance(_ image: CGImage, at now: ContinuousClock.Instant,
                          schedule: inout DetectionSchedule) -> VisitImage? {
        guard let box = position, nextProbe.map({ now >= $0 }) ?? true else { return nil }
        guard let current = VisitImage(image) else {
            schedule.moved(at: now)
            return nil
        }
        if reference?.changed(in: box, comparedTo: current) != false {
            schedule.moved(at: now)
            reference = current
        }
        if schedule.fast {
            nextProbe = nil
            let prediction = motion?.position(in: image)
            if prediction == nil { motion = nil }
            // Vision can follow a translation well but keep the standing
            // rectangle when a dog lies down. Refit to the visible coat.
            position = shape?.fit(current, near: box, prediction: prediction) ?? prediction ?? box
        } else {
            // A small local comparison can interrupt even a 20-second wait.
            nextProbe = now + .milliseconds(schedule.interval == .two ? 250 : 500)
        }
        return current
    }
}
