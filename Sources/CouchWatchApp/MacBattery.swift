import Foundation
import IOKit.ps

struct MacBattery {
    enum Power { case battery, charging, external, unknown }

    let power: Power
    let percent: Int
    var low: Bool { percent < 10 }

    var dashboardStatus: [String: Any]? {
        guard power == .battery else { return nil }
        return ["percent": percent, "low": low]
    }

    init?(current: Int, maximum: Int, power: Power) {
        guard maximum > 0, (0...maximum).contains(current) else { return nil }
        self.power = power
        percent = Int(100 * Double(current) / Double(maximum))
    }

    static func read() -> MacBattery? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        for source in sources {
            guard let details = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  details[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                  let current = details[kIOPSCurrentCapacityKey] as? Int,
                  let maximum = details[kIOPSMaxCapacityKey] as? Int else { continue }
            let power: Power
            if details[kIOPSIsChargingKey] as? Bool == true {
                power = .charging
            } else {
                // The internal battery can discharge even while the Mac reports AC power.
                switch IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? {
                case kIOPMBatteryPowerKey: power = .battery
                case kIOPMACPowerKey, kIOPMUPSPowerKey: power = .external
                default: power = .unknown
                }
            }
            return MacBattery(current: current, maximum: maximum, power: power)
        }
        return nil
    }
}
