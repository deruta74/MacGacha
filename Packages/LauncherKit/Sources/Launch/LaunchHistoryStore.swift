// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore
import DownloadEngine

/// One bounded baseline per edition, atomically merged under a cross-process lock.
/// Blocking API: callers must use BlockingIO.
public struct LaunchHistoryStore: Sendable {
    /// Keep at most two configurations. When the last session became the
    /// baseline, hold its predecessor until the next game session replaces it.
    private enum Latest: Codable {
        case promoted(sessionID: UUID, replacing: SuccessfulLaunch?)
        case other(RecentLaunch)
    }

    private struct State: Codable {
        var schemaVersion = 1
        var games: [String: SuccessfulLaunch] = [:]
        var latest: [String: Latest]? // absent in older snapshots

        func last(_ game: String) -> RecentLaunch? {
            switch latest?[game] {
            case .promoted(let sessionID, _):
                guard let baseline = games[game], baseline.sessionID == sessionID else { return nil }
                return RecentLaunch(sessionID: sessionID, configuration: baseline.configuration, endedAt: baseline.endedAt)
            case .other(let recent): return recent
            case nil: return nil
            }
        }

        mutating func setLast(_ value: Latest, for game: String) {
            if latest == nil { latest = [:] }
            latest?[game] = value
        }
    }

    private static let maxBytes = 1 << 20
    private let paths: AppPaths
    private let log: EventLog?
    private let file = try! SafeRelativePath("LaunchHistory/last-successful.json")
    public init(paths: AppPaths, log: EventLog? = nil) {
        self.paths = paths
        self.log = log
    }

    public func load() throws -> [String: SuccessfulLaunch] {
        try snapshot().successful
    }

    func snapshot() throws -> LaunchHistorySnapshot {
        do {
            let state = try loadState(in: ContainedFileSystem(root: paths.root)) ?? State()
            var result = LaunchHistorySnapshot(successful: state.games)
            for game in (state.latest ?? [:]).keys { result.recent[game] = state.last(game) }
            return result
        } catch LauncherError.io {
            return LaunchHistorySnapshot()
        }
    }

    /// A missing file has no history. A rejected snapshot returns nil so the
    /// writer can log its replacement once, even if display read it repeatedly.
    private func loadState(in fs: ContainedFileSystem) throws -> State? {
        guard try fs.itemType(at: file) != nil else { return State() }
        let bytes: Data
        do {
            bytes = try fs.readFile(at: file, maxBytes: Self.maxBytes)
        } catch LauncherError.fileTooLarge {
            return nil
        }
        guard let state = try? JSONDecoder().decode(State.self, from: bytes),
            state.schemaVersion == 1, state.games.count <= GameDefinition.all.count,
            (state.latest?.count ?? 0) <= GameDefinition.all.count else { return nil }
        do {
            for (game, value) in state.games {
                try value.configuration.validate(game: game)
                guard value.endedAt.timeIntervalSinceReferenceDate.isFinite else { return nil }
            }
            for (game, entry) in state.latest ?? [:] {
                switch entry {
                case .promoted(let id, let prior):
                    guard let baseline = state.games[game], baseline.sessionID == id else { return nil }
                    if let prior {
                        try prior.configuration.validate(game: game)
                        guard prior.sessionID != id, prior.endedAt.timeIntervalSinceReferenceDate.isFinite,
                            prior.endedAt <= baseline.endedAt else { return nil }
                    }
                case .other(let recent):
                    try recent.configuration.validate(game: game)
                    guard recent.sessionID != state.games[game]?.sessionID,
                        recent.recording.map({ RecordingStore.game(for: $0) == game }) ?? true,
                        recent.endedAt?.timeIntervalSinceReferenceDate.isFinite ?? (recent.freezeStage != nil) else { return nil }
                }
            }
        } catch {
            return nil
        }
        return state
    }

    public func recordVerifiedSession(_ session: LaunchSession, normal: Bool) throws {
        _ = try recordAndCheckFreeze(session, normal: normal)
    }

    /// Returns whether a human observation excludes this session from success.
    func recordAndCheckFreeze(_ session: LaunchSession, normal: Bool) throws -> Bool {
        guard session.reachedRunning == true, let configuration = session.configuration,
            let endedAt = session.verifiedEndedAt else { return false }
        let game = session.game, id = session.sessionID
        try configuration.validate(game: game)
        guard endedAt.timeIntervalSinceReferenceDate.isFinite else { throw LauncherError.journalCorrupt("Invalid launch history date") }
        var frozen = false
        try update { state in
            let last = state.last(game)
            let stage = last?.sessionID == id ? last?.freezeStage : nil
            frozen = stage != nil
            // Recovery can replay a verified end. Never promote it twice or
            // erase a report made after the first durable write.
            if let last, let date = last.endedAt, last.sessionID == id || date > endedAt { return false }
            if let old = state.games[game], old.sessionID == id || old.endedAt > endedAt { return false }
            if !frozen, session.qualifiesSuccessfulLaunch(normal: normal) {
                state.setLast(.promoted(sessionID: id, replacing: state.games[game]), for: game)
                state.games[game] = SuccessfulLaunch(sessionID: id, endedAt: endedAt, configuration: configuration)
            } else {
                let recent = RecentLaunch(sessionID: id, configuration: configuration, endedAt: endedAt, freezeStage: stage, recording: session.recording)
                state.setLast(.other(recent), for: game)
            }
            return true
        }
        return frozen
    }

    func isFrozen(game: String, sessionID: UUID) throws -> Bool {
        let last = try loadState(in: ContainedFileSystem(root: paths.root))?.last(game)
        return last?.sessionID == sessionID && last?.freezeStage != nil
    }

    /// Only the manager may supply a live configuration, under its session lock.
    /// A race with verified end is safe in either order under the history lock.
    func markFreeze(game: String, sessionID: UUID, stage: FreezeStage, live: LaunchConfiguration? = nil, recording: String? = nil) throws {
        try live?.validate(game: game)
        try update { state in
            var recent: RecentLaunch
            if let last = state.last(game), last.sessionID == sessionID {
                recent = last
                if case .promoted(_, let previous) = state.latest?[game] { state.games[game] = previous }
            } else if let live {
                recent = RecentLaunch(sessionID: sessionID, configuration: live, endedAt: nil, recording: recording)
            } else {
                throw LauncherError.busy("Launch session changed")
            }
            recent.freezeStage = stage
            state.setLast(.other(recent), for: game)
            return true
        }
    }

    private func update(_ change: (inout State) throws -> Bool) throws {
        let root = try ContainedFileSystem(root: paths.root)
        try root.createRootDurably()
        let fs = try root.pinRoot()
        try fs.createDirectoryDurably(at: SafeRelativePath("LaunchHistory"))
        let lock = try InstallLock(fs: fs, path: SafeRelativePath("LaunchHistory/.lock"), retries: 20)
        defer { withExtendedLifetime(lock) {} }
        let stored = try loadState(in: fs)
        var state = stored ?? State()
        guard try change(&state) else { return }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let bytes = try encoder.encode(state)
        guard bytes.count <= Self.maxBytes else { throw LauncherError.journalCorrupt("Launch history exceeds limit") }
        try fs.writeLaunchAtomically(bytes, to: file)
        if stored == nil {
            (log ?? EventLog(directory: paths.logs)).post(.warning, "launch", "Invalid launch history replaced")
        }
    }
}
