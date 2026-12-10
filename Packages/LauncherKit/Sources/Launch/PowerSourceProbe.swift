// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import IOKit.ps

public protocol PowerSourceProbing: Sendable {
    /// nil means the current power source could not be determined.
    func isOnBattery() -> Bool?
}

public struct SystemPowerSourceProbe: PowerSourceProbing {
    public init() {}

    public func isOnBattery() -> Bool? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let source = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else { return nil }
        switch source as String {
        case kIOPSBatteryPowerValue: return true
        case kIOPSACPowerValue: return false
        default: return nil
        }
    }
}
