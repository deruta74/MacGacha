// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Diagnostics
import Foundation
import Launch

/// Capture public system versions once for the launch journal. Hardware details
/// stay out of the journal and are only included in a requested preview.
struct LaunchSystemInfo: Sendable {
    let system: SystemInfo
    let legacy: Bool

    static func current() -> Self {
        #if DEBUG
        if UserDefaults.standard.string(forKey: "MacGachaDebugGameState") != nil {
            return Self(system: SystemInfo(macOSVersion: "27.3.0", macOSBuild: "26C62",
                hardwareModel: "Mac16,1", chip: "Apple M4", memoryBytes: 16 << 30, appVersion: "0.5.1"), legacy: false)
        }
        #endif
        let bundle = Bundle.main
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        // The feed identifies the legacy download even if its minimum macOS changes.
        let feed = bundle.object(forInfoDictionaryKey: "SUFeedURL") as? String
        return Self(system: .current(appVersion: version), legacy: feed?.hasSuffix("/appcast-legacy.xml") == true)
    }

    var environment: LaunchEnvironment {
        LaunchEnvironment(macOSVersion: system.macOSVersion, macOSBuild: system.macOSBuild,
            appVersion: system.appVersion, legacy: legacy)
    }
}

extension LaunchIssueDraft {
    init(system: SystemInfo, legacy: Bool, context: LaunchIssueContext? = nil) {
        self.init(hardwareModel: system.hardwareModel, chip: system.chip, memoryBytes: system.memoryBytes,
            current: LaunchSystemInfo(system: system, legacy: legacy).environment, context: context)
    }
}
