// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore

/// A launch's immutable context. Recovery uses this snapshot, never today's recipe or settings.
public struct LaunchSession: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable {
        case preparing, spawning, running, ending, restoring, done, recoveryConflict, recoveryPending
    }
    public let sessionID: UUID
    public let game: String
    public let installRoot: URL
    public let installIdentity: FileSystemIdentity
    public let prefix: URL
    public let bundleID: String
    public let runtimeDigest: Digest
    public let wineBinary: URL
    public let wineserver: URL
    public let componentIDs: [String]
    public let recipeVersion: Int
    public let settings: LaunchSettings
    public var configuration: LaunchConfiguration?
    public var historyRetry: Bool?
    public var state: State
    public var processes: [ProcessIdentity]
    /// Only groups created by our spawner. Observed Wine PIDs are not group IDs.
    /// nil decodes snapshots written before group-based inspection scoping.
    public var processGroupIDs: Set<Int32>?
    /// Group IDs alone are reusable. Claims require this boot plus the exact
    /// recorded leader identity or a verified surviving recorded group member.
    public let bootSessionUUID: String?
    public let sessionStartTime: UInt64?
    public var hides: [HideEntry]
    public var proxyPort: UInt16?
    /// At-most-once best-effort end notification. nil supports older journals.
    public var endLogged: Bool?
    /// Retains startup grace when inspection uncertainty changes state to pending.
    public var startupPending: Bool?
    /// Wall-clock dates for last played and bounded recovery estimates.
    public var runningSince: Date?
    public var verifiedEndedAt: Date?
    public var playTimeEndRecovered: Bool?
    /// CLOCK_MONOTONIC_RAW seconds at the first game observation, scoped to bootSessionUUID.
    public var runningMonotonicSeconds: Double?
    /// Last positive process observation, persisted with the existing observation write.
    public var lastLifeAt: Date?
    public var lastLifeMonotonicSeconds: Double?
    /// One-time recovery evidence, including an explicit absence, before log mutation.
    public var sessionLogEvidenceCaptured: Bool?
    public var sessionLogEvidenceAt: Date?
    /// Frozen monotonic duration at verified end, retained for accounting retries.
    public var supervisedPlaySeconds: Double?
    /// Durable qualification for automatic runtime cleanup, absent in legacy journals.
    public var reachedRunning: Bool?
    public var reachedReady: Bool?
    /// Confirmed intervals between live process observations, excluding time while closed.
    public var confirmedRunningSeconds: Double?
    public var recoveryLocation: LaunchRecoveryLocation?
    /// Additive recovery context: never rediscover a different launch's log or executable.
    public var sessionLogURL: URL?
    /// Local recording folder name. Recovery still uses the ordinary session log.
    public var recording: String?
    /// An experimental launch cannot qualify as a baseline even if recording failed.
    public var launchOptionsApplied: Bool?
    public let gameExecutable: SafeRelativePath?
    public let createdAt: Date

    public init(sessionID: UUID, game: String, installRoot: URL, installIdentity: FileSystemIdentity, prefix: URL,
        bundleID: String, runtimeDigest: Digest, wineBinary: URL, wineserver: URL, componentIDs: [String],
        recipeVersion: Int, settings: LaunchSettings, state: State = .preparing, processes: [ProcessIdentity] = [],
        hides: [HideEntry] = [], proxyPort: UInt16? = nil, createdAt: Date = Date(),
        sessionLogURL: URL? = nil, gameExecutable: SafeRelativePath? = nil, processGroupIDs: Set<Int32>? = nil,
        bootSessionUUID: String? = nil, sessionStartTime: UInt64? = nil, endLogged: Bool? = nil,
        recoveryLocation: LaunchRecoveryLocation? = nil, startupPending: Bool? = nil,
        reachedRunning: Bool? = nil, reachedReady: Bool? = nil, confirmedRunningSeconds: Double? = nil,
        runningSince: Date? = nil, verifiedEndedAt: Date? = nil, playTimeEndRecovered: Bool? = nil, supervisedPlaySeconds: Double? = nil, runningMonotonicSeconds: Double? = nil, lastLifeAt: Date? = nil, lastLifeMonotonicSeconds: Double? = nil, sessionLogEvidenceCaptured: Bool? = nil, sessionLogEvidenceAt: Date? = nil, recording: String? = nil) {
        self.sessionID = sessionID; self.game = game; self.installRoot = installRoot; self.installIdentity = installIdentity
        self.prefix = prefix; self.bundleID = bundleID; self.runtimeDigest = runtimeDigest; self.wineBinary = wineBinary
        self.wineserver = wineserver; self.componentIDs = componentIDs; self.recipeVersion = recipeVersion
        self.settings = settings; self.state = state; self.processes = processes; self.hides = hides
        self.proxyPort = proxyPort; self.createdAt = createdAt
        self.recording = recording
        self.sessionLogURL = sessionLogURL; self.gameExecutable = gameExecutable; self.processGroupIDs = processGroupIDs
        self.bootSessionUUID = bootSessionUUID; self.sessionStartTime = sessionStartTime
        self.endLogged = endLogged
        self.recoveryLocation = recoveryLocation
        self.startupPending = startupPending
        self.reachedRunning = reachedRunning; self.reachedReady = reachedReady
        self.confirmedRunningSeconds = confirmedRunningSeconds
        self.runningSince = runningSince; self.verifiedEndedAt = verifiedEndedAt
        self.playTimeEndRecovered = playTimeEndRecovered
        self.supervisedPlaySeconds = supervisedPlaySeconds
        self.runningMonotonicSeconds = runningMonotonicSeconds
        self.lastLifeAt = lastLifeAt; self.lastLifeMonotonicSeconds = lastLifeMonotonicSeconds
        self.sessionLogEvidenceCaptured = sessionLogEvidenceCaptured; self.sessionLogEvidenceAt = sessionLogEvidenceAt
    }

    /// Display-only URL. Session log ownership and play-time recovery use sessionLogURL.
    public func recordingLogURL(in logs: URL) -> URL? {
        guard let recording, RecordingStore.game(for: recording) == game else { return nil }
        return logs.appendingPathComponent("Recordings").appendingPathComponent(recording).appendingPathComponent("wine.log")
    }

    func validate() throws {
        guard [runningSince, verifiedEndedAt, lastLifeAt, sessionLogEvidenceAt].compactMap({ $0 }).allSatisfy({ $0.timeIntervalSinceReferenceDate.isFinite }) else {
            throw LauncherError.journalCorrupt("Invalid play time interval")
        }
        guard [runningMonotonicSeconds, lastLifeMonotonicSeconds].compactMap({ $0 }).allSatisfy({ $0.isFinite && $0 >= 0 && bootSessionUUID != nil }) else {
            throw LauncherError.journalCorrupt("Invalid monotonic play time start")
        }
        guard supervisedPlaySeconds.map({ $0.isFinite && $0 >= 0 }) ?? true else {
            throw LauncherError.journalCorrupt("Invalid supervised play time")
        }
        guard confirmedRunningSeconds.map({ $0.isFinite && $0 >= 0 && $0 <= 31_536_000 }) ?? true else {
            throw LauncherError.journalCorrupt("Invalid running qualification")
        }
        _ = try SafeIdentifier(game); _ = try SafeIdentifier(bundleID)
        for id in componentIDs { _ = try SafeIdentifier(id) }
        for url in [installRoot, prefix, wineBinary, wineserver] + (sessionLogURL.map { [$0] } ?? []) {
            guard url.isFileURL, url.path.hasPrefix("/"), !url.path.utf8.contains(0),
                url.host == nil || url.host == "" || url.host == "localhost" else { throw LauncherError.journalCorrupt("Invalid session URL") }
        }
        guard recipeVersion > 0, runtimeDigest.algorithm == .sha256, componentIDs.count <= 64,
            Set(componentIDs).count == componentIDs.count, processes.count <= 1024, hides.count <= 256,
            processes.allSatisfy({ $0.pid > 0 }), (processGroupIDs?.count ?? 0) <= 1024,
            processGroupIDs?.allSatisfy({ $0 > 0 }) ?? true, createdAt.timeIntervalSinceReferenceDate.isFinite else {
            throw LauncherError.journalCorrupt("Invalid launch snapshot")
        }
        if let bootSessionUUID, UUID(uuidString: bootSessionUUID) == nil {
            throw LauncherError.journalCorrupt("Invalid launch boot session")
        }
        if let location = recoveryLocation {
            let expected = installRoot.deletingLastPathComponent().appendingPathComponent(".macgacha-recovery/\(game)/\(sessionID.uuidString)")
            guard location.root.isFileURL, location.root.standardizedFileURL == expected.standardizedFileURL,
                !location.root.path.contains("\0"),
                location.root.host == nil || location.root.host == "" || location.root.host == "localhost",
                !location.root.path.lowercased().hasPrefix(installRoot.standardizedFileURL.path.lowercased() + "/"),
                location.identity.volume == installIdentity.volume,
                location.parentIdentity.volume == installIdentity.volume else { throw LauncherError.journalCorrupt("Invalid recovery location") }
        }
        try configuration?.validate(game: game)
        try settings.validate()
        var originals = Set<String>(), hidden = Set<String>()
        for entry in hides {
            guard entry.size >= 0, entry.sha256.algorithm == .sha256,
                entry.hiddenName == entry.path.components.last! + ".macgacha-hidden-" + sessionID.uuidString,
                !Self.pathKey(entry.path).contains(".macgacha-hidden"),
                originals.insert(Self.pathKey(entry.path)).inserted,
                hidden.insert(Self.pathKey(try hiddenPath(entry))).inserted else {
                throw LauncherError.journalCorrupt("Invalid or duplicate hide entry")
            }
        }
        guard originals.isDisjoint(with: hidden) else { throw LauncherError.journalCorrupt("Overlapping hide entries") }
    }

    func inspectionScope(runtimesRoot: URL) -> ProcessInspectionScope {
        ProcessInspectionScope(executableRoots: [runtimesRoot, installRoot], processGroupIDs: processGroupIDs ?? [],
            identities: Set(processes), bootSessionUUID: bootSessionUUID, sessionStartTime: sessionStartTime)
    }

    func hiddenPath(_ entry: HideEntry) throws -> SafeRelativePath {
        try SafeRelativePath((Array(entry.path.components.dropLast()) + [entry.hiddenName]).joined(separator: "/"))
    }
    static func pathKey(_ path: SafeRelativePath) -> String {
        path.description.decomposedStringWithCanonicalMapping.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
    }
}

public struct LaunchRecoveryLocation: Codable, Equatable, Sendable {
    public let root: URL
    public let parentIdentity: FileSystemIdentity
    public let identity: FileSystemIdentity
    public init(root: URL, parentIdentity: FileSystemIdentity, identity: FileSystemIdentity) {
        self.root = root; self.parentIdentity = parentIdentity; self.identity = identity
    }
}

public struct HideEntry: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable { case planned, done }
    public let path: SafeRelativePath
    public let hiddenName: String
    public let size: Int64
    public let sha256: Digest
    public var status: Status
    public init(path: SafeRelativePath, hiddenName: String, size: Int64, sha256: Digest, status: Status) {
        self.path = path; self.hiddenName = hiddenName; self.size = size; self.sha256 = sha256; self.status = status
    }
}
