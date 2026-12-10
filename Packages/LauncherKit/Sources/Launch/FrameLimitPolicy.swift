// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).

public enum FrameLimitPolicy {
    /// Backend pacing rounds a frame up to whole refresh intervals.
    public static func backendCapApplies(limit: Int, refreshHz: Double?) -> Bool {
        guard let refreshHz, refreshHz.isFinite, refreshHz > 0, limit > 0 else { return true }
        let tolerance = 0.001
        let cap = Double(limit)
        if cap >= refreshHz * (1 - tolerance) { return true }
        let ratio = refreshHz / cap
        let multiple = ratio.rounded()
        // Decimal mode rates such as 119.88 can land one float step outside the boundary.
        return abs(ratio - multiple) <= tolerance * multiple + ratio.ulp
    }
}
