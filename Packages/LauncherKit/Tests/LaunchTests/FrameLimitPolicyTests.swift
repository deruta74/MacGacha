// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Launch
import Testing

@Suite struct FrameLimitPolicyTests {
    @Test(arguments: [
        (60, nil as Double?, true),
        (60, 60, true), (120, 60, true), (60, 60.06, true), (60, 60.07, false),
        (60, 120, true), (60, 180, true), (60, 119.88, true), (60, 59.94, true),
        (60, 120.12, true), (60, 119.87, false), (60, 120.13, false),
        (30, 120, true), (30, 144, false), (60, 144, false), (120, 144, false),
        (120, 165, false), (50, 180, false), (90, 120, false)
    ])
    func appliesOnlyWhenRefreshIsUnknownOrTheCapDoesNotQuantize(limit: Int, refreshHz: Double?, expected: Bool) {
        #expect(FrameLimitPolicy.backendCapApplies(limit: limit, refreshHz: refreshHz) == expected)
    }
}
