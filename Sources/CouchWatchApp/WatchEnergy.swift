import Foundation
import Darwin

/// Process counters, including camera preview, UI and any live encoder. Hardware outside
/// this process may draw additional power. Keep only the start of the current minute.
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

    private var start: Sample?
    private var mode = ""
    private var checks = 0
    private var errors = 0

    mutating func recordCheck(failed: Bool) {
        checks += 1
        if failed { errors += 1 }
    }

    mutating func update(mode next: String, uptime: TimeInterval = ProcessInfo.processInfo.systemUptime,
                         read: () -> Sample? = Sample.read) -> String? {
        if let start, next == mode, uptime - start.uptime < 60 { return nil }
        let end = read()
        defer {
            start = end
            mode = next
            checks = 0
            errors = 0
        }
        guard let start, let end, next == mode else { return nil }
        let seconds = end.uptime - start.uptime
        guard seconds >= 60, end.cpuSeconds >= start.cpuSeconds else { return nil }
        let cpu = 100 * (end.cpuSeconds - start.cpuSeconds) / seconds
        var line = mode + String(format: " · %.0fs · App CPU %.1f%%", seconds, cpu)
        if let before = start.nanojoules, let after = end.nanojoules, after > before {
            line += String(format: " · Est. %.1f mW", Double(after - before) / 1e6 / seconds)
        }
        line += " · \(checks) checks"
        if errors > 0 { line += " (\(errors) failed)" }
        return line
    }
}
