// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore

public enum LaunchStage: String, Sendable {
    case preflight, lock, snapshot, prepare, proxy, spawn, watch, restore, report
}

/// A likely reason the game closed before its window appeared.
public enum LaunchFailureCause: String, Sendable, Equatable {
    /// The anti-cheat driver failed at startup, which under Wine means the
    /// game couldn't reach its servers (see `AntiCheatDriverError`).
    case antiCheatOffline
    /// The session had a startup driver failure and preflight found a shared or game-family publisher hostname in the hosts file.
    case hostsFileRedirect

    var diagnosisReason: LaunchFailureReason {
        switch self {
        case .antiCheatOffline, .hostsFileRedirect: .network
        }
    }
}

public enum LaunchLockBlocker: Sendable, Equatable {
    case runningGame(String)
    case recoveryInProgress
}

public struct LaunchFailure: Error, Sendable {
    public let stage: LaunchStage
    public let message: String
    public let logURL: URL?
    public let unverifiedBuild: Bool
    public let cause: LaunchFailureCause?
    public let diagnosis: LaunchDiagnosis?
    public let lockBlocker: LaunchLockBlocker?
    public let hostsFileRedirects: HostsFileRedirects?
    /// Local association only. A new preflight failure must never inherit a prior freeze.
    public let sessionID: UUID?
    public let recordingAttemptID: UUID?
    public init(stage: LaunchStage, message: String, logURL: URL?, unverifiedBuild: Bool, cause: LaunchFailureCause? = nil,
        diagnosis: LaunchDiagnosis? = nil, lockBlocker: LaunchLockBlocker? = nil, hostsFileRedirects: HostsFileRedirects? = nil, sessionID: UUID? = nil, recordingAttemptID: UUID? = nil) {
        self.stage = stage; self.message = message; self.logURL = logURL; self.unverifiedBuild = unverifiedBuild
        self.cause = cause; self.diagnosis = diagnosis; self.lockBlocker = lockBlocker
        self.hostsFileRedirects = hostsFileRedirects
        self.sessionID = sessionID
        self.recordingAttemptID = recordingAttemptID
    }
}

public enum LaunchNote: Sendable, Equatable {
    case starRailSettingsMissing, surroundUnavailable, surroundPreviewUnavailable, fpsUnlockUnavailable
    case hostsFileRedirects(HostsFileRedirects)
    case frameLimitLeftToGame(limit: Int, refreshHz: Int)
}

public enum LaunchEvent: Sendable {
    case stage(LaunchStage), note(LaunchNote), running, ready, ended(normal: Bool), restored(RestoreOutcome), failed(LaunchFailure)
    case recordingChanged
}
