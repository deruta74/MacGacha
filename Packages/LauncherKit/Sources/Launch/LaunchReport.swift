// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore

/// Public version numbers from the launch, never a machine name or user account.
public struct LaunchEnvironment: Codable, Equatable, Sendable {
    public let macOSVersion: String
    public let macOSBuild: String?
    public let appVersion: String?
    public let legacy: Bool

    public init(macOSVersion: String, macOSBuild: String?, appVersion: String?, legacy: Bool) {
        self.macOSVersion = macOSVersion
        self.macOSBuild = macOSBuild?.wholeMatch(of: /[0-9]{1,3}[A-Z][0-9]{1,5}[a-z]?/) == nil ? nil : macOSBuild
        self.appVersion = LaunchIssueDraft.version(appVersion)
        self.legacy = legacy
    }

    func validate() throws {
        for value in [macOSVersion, macOSBuild, appVersion].compactMap({ $0 }) {
            guard !value.isEmpty, value.utf8.count <= 32,
                value.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 46 || $0 == 45 })
            else { throw LauncherError.journalCorrupt("Invalid launch environment") }
        }
    }
}

/// A manual observation. No window content, game memory or log text is inspected.
public enum FreezeStage: String, CaseIterable, Codable, Sendable {
    case login, worldLoading, playing, exit
}

public struct RecentLaunch: Codable, Equatable, Sendable {
    public let sessionID: UUID
    public let configuration: LaunchConfiguration
    public let endedAt: Date?
    public internal(set) var freezeStage: FreezeStage?
    public let recording: String?

    public init(sessionID: UUID, configuration: LaunchConfiguration, endedAt: Date?, freezeStage: FreezeStage? = nil, recording: String? = nil) {
        self.sessionID = sessionID
        self.configuration = configuration
        self.endedAt = endedAt
        self.freezeStage = freezeStage
        self.recording = recording
    }
}

public struct LaunchHistorySnapshot: Equatable, Sendable {
    public var successful: [String: SuccessfulLaunch]
    public var recent: [String: RecentLaunch]

    public init(successful: [String: SuccessfulLaunch] = [:], recent: [String: RecentLaunch] = [:]) {
        self.successful = successful
        self.recent = recent
    }
}
