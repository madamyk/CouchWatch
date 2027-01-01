import Foundation
import Darwin

/// Process counters, including camera preview, UI and any live encoder. Hardware outside
/// this process may draw additional power. Keep only the current minute of counters.
struct WatchEnergy {
    struct Sample {
        let uptime: TimeInterval
        let cpuSeconds: Double
        let nanojoules: UInt64?

        static func read() -> Sample? {
            var usage = rusage()
            guard getrusage(RUSAGE_SELF, &usage) == 0 else { return nil }
            let seconds = Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
            let micros = Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec)
            var info = rusage_info_v6()
            let status = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(getpid(), RUSAGE_INFO_V6, $0)
                }
            }
            return Sample(uptime: ProcessInfo.processInfo.systemUptime, cpuSeconds: seconds + micros / 1e6,
                          nanojoules: status == 0 && info.ri_energy_nj > 0 ? info.ri_energy_nj : nil)
        }
    }

    enum Activity: String {
        case search = "No pet detected"
        case active = "Active tracking"
        case other = "Other"

        init(rate: CheckRate?, observation: VisitObservation) {
            if rate == .every(.ten), observation.assessment == .notDetected {
                self = .search
            } else if rate == .fast, observation.detection?.box != nil {
                self = .active
            } else {
                // Resting, checking for a return and retrying missed sightings
                // have different costs from both comparison groups.
                self = .other
            }
        }
    }

    private struct Totals {
        var seconds: Double = 0
        var cpu: Double = 0
        var joules: Double? = 0

        mutating func add(from first: Sample, to last: Sample) {
            seconds += last.uptime - first.uptime
            cpu += last.cpuSeconds - first.cpuSeconds
            if let before = first.nanojoules, let after = last.nanojoules, after >= before {
                joules? += Double(after - before) / 1e9
            } else {
                joules = nil
            }
        }

        var description: String {
            var text = String(format: "%.0fs · App CPU %.1f%%", seconds, 100 * cpu / seconds)
            if let joules, joules > 0 {
                text += String(format: " · Est. %.1f mW", 1000 * joules / seconds)
            }
            return text
        }
    }

    private var segmentStart: Sample?
    private var activity = Activity.other
    private var totals: [Activity: Totals] = [:]
    private var start: Sample?
    private var mode = ""
    private var checks = 0
    private var errors = 0

    mutating func recordCheck(failed: Bool) {
        checks += 1
        if failed { errors += 1 }
    }

    mutating func update(mode next: String, activity nextActivity: Activity = .other,
                         uptime: TimeInterval = ProcessInfo.processInfo.systemUptime,
                         read: () -> Sample? = Sample.read) -> String? {
        // Read counters only at a transition or the minute boundary.
        if let start, next == mode, activity == nextActivity, uptime - start.uptime < 60 { return nil }
        let end = read()
        defer {
            activity = nextActivity
            segmentStart = end
        }
        guard let start, let segmentStart, let end, next == mode,
              end.uptime >= segmentStart.uptime, end.cpuSeconds >= segmentStart.cpuSeconds else {
            self.start = end
            mode = next
            totals.removeAll()
            checks = 0
            errors = 0
            return nil
        }
        totals[activity, default: Totals()].add(from: segmentStart, to: end)
        guard end.uptime - start.uptime >= 60 else { return nil }

        var overall = Totals()
        overall.add(from: start, to: end)
        var line = mode + " · " + overall.description + " · \(checks) checks"
        if errors > 0 { line += " (\(errors) failed)" }
        for kind in [Activity.search, .active] {
            guard let bucket = totals[kind], bucket.seconds >= 5 else { continue }
            line += "\n" + kind.rawValue + " · " + bucket.description
        }
        self.start = end
        totals.removeAll()
        checks = 0
        errors = 0
        return line
    }
}
