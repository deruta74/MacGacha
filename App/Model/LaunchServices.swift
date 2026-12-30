// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore
import Launch
import GameLibrary
import RuntimeManager

struct LaunchObservation: Sendable {
    let session: LaunchSession
    let hasEnded: Bool
    let recording: LaunchRecordingActivity?

    init(session: LaunchSession, hasEnded: Bool, recording: LaunchRecordingActivity? = nil) {
        self.session = session; self.hasEnded = hasEnded; self.recording = recording
    }
}

protocol LaunchServices: Sendable {
    func startupReattachment() async throws -> LaunchStartupResult
    func reattach() async throws -> [String: LaunchSession]
    func launch(game: GameDefinition, record: GameRecord, profile: LaunchProfileChoice) async throws -> AsyncStream<LaunchEvent>
    func retryLastSuccessful(game: GameDefinition, record: GameRecord, retryID: UUID) async throws -> AsyncStream<LaunchEvent>
    func launchHistory() async throws -> LaunchHistorySnapshot
    func recordingUpdates() async -> AsyncStream<LaunchRecordingUpdate>
    func recordingActivity(game: String) async -> LaunchRecordingActivity?
    func markRecording(game: String, name: String) async -> Bool
    func captureFreeze(game: String) async throws -> FreezeCaptureResult
    func markFreeze(game: String, sessionID: UUID, stage: FreezeStage) async throws
    func diagnose(game: String, gameBuild: String, gameBuildID: String?, reason: LaunchFailureReason) async -> LaunchDiagnosis
    func observation(_ id: String) async throws -> LaunchObservation?
    func recover(_ id: String) async throws
    func session(_ id: String) async -> LaunchSession?
    func gameProcessIDs(_ id: String) async -> [Int32]
    func markReady(_ id: String) async
    func notices() async throws -> [RecoveryNotice]
    func acknowledge(_ id: UUID) async throws
}

extension LaunchServices {
    func retryLastSuccessful(game: GameDefinition, record: GameRecord, retryID: UUID) async throws -> AsyncStream<LaunchEvent> { throw LaunchConfigurationError.previousUnavailable }
    func launchHistory() async throws -> LaunchHistorySnapshot { LaunchHistorySnapshot() }
    func recordingUpdates() async -> AsyncStream<LaunchRecordingUpdate> {
        AsyncStream { continuation in continuation.yield(.init()); continuation.finish() }
    }
    func recordingActivity(game: String) async -> LaunchRecordingActivity? { nil }
    func markRecording(game: String, name: String) async -> Bool { false }
    func captureFreeze(game: String) async throws -> FreezeCaptureResult {
        throw LauncherError.busy("Launch session unavailable")
    }
    func markFreeze(game: String, sessionID: UUID, stage: FreezeStage) async throws {
        throw LauncherError.busy("Launch session unavailable")
    }
    func diagnose(game: String, gameBuild: String, gameBuildID: String?, reason: LaunchFailureReason) async -> LaunchDiagnosis { LaunchDiagnosis(reason: reason, previous: nil, attempted: nil) }

    func startupReattachment() async throws -> LaunchStartupResult { LaunchStartupResult(sessions: try await reattach()) }
}

/// The same lazy manager backs launch, startup recovery and GameLibrary's guard.
/// Construction performs no I/O; callers join startup before any game operation.
actor LiveLaunchServices: LaunchServices, GameOperationGuard {
    private let paths: AppPaths
    private let catalog: (any RuntimeCatalogAccess)?
    private let icons: any GameModeIconProviding
    private let log: EventLog?
    private var construction: Task<LaunchManager, any Error>?
    private var startup: Task<LaunchStartupResult, Never>?
    init(paths: AppPaths, log: EventLog? = nil, icons: any GameModeIconProviding = BundleGameModeIcons(), catalog: (any RuntimeCatalogAccess)? = nil) {
        self.paths = paths; self.log = log; self.icons = icons; self.catalog = catalog
    }
    private func manager() async throws -> LaunchManager {
        if let construction { return try await construction.value }
        let paths = paths, log = log, icons = icons, catalog = catalog
        let task = Task {
            let manifest = try await BundledRuntimeManifest.load()
            let runner = SystemProcessRunner(), store = RuntimeStore(paths: paths)
            let consent = ConsentStore(url: paths.root.appendingPathComponent("consent.json"), root: paths.root)
            let bundles = RuntimeBundleManager(manifest: manifest, store: store, consent: consent,
                installer: ComponentInstaller(store: store, consent: consent))
            let runtimes: LiveLaunchRuntimes
            if let catalog { runtimes = LiveLaunchRuntimes(paths: paths, manager: bundles, store: store, snapshot: { try await catalog.snapshot() }) }
            else { runtimes = LiveLaunchRuntimes(manifest: manifest, manager: bundles, store: store) }
            let environment = try? await BlockingIO.run { LaunchSystemInfo.current().environment }
            return LaunchManager(paths: paths, runtimes: runtimes,
                prefixes: PrefixManager(paths: paths, runner: runner), preparation: LaunchPreparation(paths: paths, runner: runner),
                spawner: SystemProcessSpawner(), inspector: SystemProcessInspector(), runner: runner, clock: ContinuousClock(), log: log,
                gameMode: GameModeHelper(paths: paths, icons: icons), environment: environment)
        }
        construction = task
        return try await task.value
    }
    func reattach() async throws -> [String: LaunchSession] {
        try await startupReattachment().sessions
    }
    func startupReattachment() async throws -> LaunchStartupResult {
        if let startup { return await startup.value }
        let manager = try await manager()
        if let startup { return await startup.value }
        let task = Task { await manager.reattachStartup() }
        startup = task
        let result = await task.value
        // Single-flight construction, not a permanent cache of failed recovery.
        if !result.unresolved.isEmpty { startup = nil }
        return result
    }
    func willOperate(on game: String) async throws {
        _ = try await reattach()
        try await manager().recoverIfNeeded(game: game)
    }
    func launch(game: GameDefinition, record: GameRecord, profile: LaunchProfileChoice) async throws -> AsyncStream<LaunchEvent> {
        _ = try await reattach()
        return await (try manager()).launch(game: game, installRoot: record.installPath, gameBuild: record.installed?.tag ?? "unknown", gameBuildID: record.installed?.buildID, profile: profile)
    }
    func retryLastSuccessful(game: GameDefinition, record: GameRecord, retryID: UUID) async throws -> AsyncStream<LaunchEvent> {
        _ = try await reattach()
        return try await manager().retryLastSuccessful(game: game, installRoot: record.installPath,
            gameBuild: record.installed?.tag ?? "unknown", gameBuildID: record.installed?.buildID, retryID: retryID)
    }
    func launchHistory() async throws -> LaunchHistorySnapshot { try await manager().launchHistory() }
    func recordingUpdates() async -> AsyncStream<LaunchRecordingUpdate> {
        guard let manager = try? await manager() else {
            return AsyncStream { continuation in continuation.yield(.init()); continuation.finish() }
        }
        return await manager.recordingUpdates()
    }
    func recordingActivity(game: String) async -> LaunchRecordingActivity? {
        try? await manager().recordingActivity(game: game)
    }
    func markRecording(game: String, name: String) async -> Bool {
        (try? await manager().markRecording(game: game, name: name)) ?? false
    }
    func captureFreeze(game: String) async throws -> FreezeCaptureResult {
        try await manager().captureFreeze(game: game)
    }
    func markFreeze(game: String, sessionID: UUID, stage: FreezeStage) async throws {
        try await manager().markFreeze(game: game, sessionID: sessionID, stage: stage)
    }
    func diagnose(game: String, gameBuild: String, gameBuildID: String?, reason: LaunchFailureReason) async -> LaunchDiagnosis {
        guard let manager = try? await manager() else { return LaunchDiagnosis(reason: reason, previous: nil, attempted: nil) }
        return await manager.diagnose(game: game, gameBuild: gameBuild, gameBuildID: gameBuildID, reason: reason)
    }
    func observation(_ id: String) async throws -> LaunchObservation? {
        try await manager().sessionObservation(for: id).map {
            LaunchObservation(session: $0.session, hasEnded: $0.hasEnded, recording: $0.recording)
        }
    }
    func recover(_ id: String) async throws { try await manager().recoverIfNeeded(game: id) }
    func session(_ id: String) async -> LaunchSession? { try? await manager().liveSession(for: id) }
    func gameProcessIDs(_ id: String) async -> [Int32] {
        guard let session = await session(id) else { return [] }
        let recipe = Recipes.recipe(for: id)
        guard let executable = session.gameExecutable ?? (recipe?.recipeVersion == session.recipeVersion ? recipe?.executable : nil) else { return [] }
        let roots = [paths.runtimes, session.installRoot]
        return (try? await BlockingIO.run {
            let scope = ProcessInspectionScope(executableRoots: roots, processGroupIDs: session.processGroupIDs ?? [],
                identities: Set(session.processes), bootSessionUUID: session.bootSessionUUID, sessionStartTime: session.sessionStartTime)
            let processes = try SystemProcessInspector().processes(environmentContains: "WINEPREFIX", value: session.prefix.path, scope: scope)
            let name = Self.basename(executable.description)
            return processes.filter {
                let binary = Self.basename($0.executablePath)
                return binary == name || (["wine", "wine64", "wine-preloader", "wine64-preloader"].contains(binary)
                    && $0.arguments.first.map { Self.basename($0) == name } == true)
            }.map { $0.identity.pid }
        }) ?? []
    }
    private nonisolated static func basename(_ path: String) -> String {
        path.replacingOccurrences(of: "\\", with: "/").split(separator: "/").last.map(String.init)?.lowercased() ?? ""
    }
    func markReady(_ id: String) async { try? await manager().markReady(game: id) }
    func notices() async throws -> [RecoveryNotice] { try await manager().pendingRecoveryNotices() }
    func acknowledge(_ id: UUID) async throws { try await manager().acknowledgeRecoveryNotice(id: id) }
}

actor PreviewLaunchServices: LaunchServices {
    private var history: LaunchHistorySnapshot
    init(history: LaunchHistorySnapshot = LaunchHistorySnapshot()) { self.history = history }
    func launchHistory() async throws -> LaunchHistorySnapshot { history }
    func markFreeze(game: String, sessionID: UUID, stage: FreezeStage) async throws {
        guard let recent = history.recent[game], recent.sessionID == sessionID else { throw LauncherError.busy("") }
        history.recent[game] = RecentLaunch(sessionID: sessionID, configuration: recent.configuration,
            endedAt: recent.endedAt, freezeStage: stage, recording: recent.recording)
    }
    func reattach() async throws -> [String: LaunchSession] { [:] }
    func launch(game: GameDefinition, record: GameRecord, profile: LaunchProfileChoice) async throws -> AsyncStream<LaunchEvent> {
        AsyncStream { $0.finish() }
    }
    func observation(_ id: String) async throws -> LaunchObservation? { nil }
    func recover(_ id: String) async throws {}
    func session(_ id: String) async -> LaunchSession? { nil }
    func gameProcessIDs(_ id: String) async -> [Int32] { [] }
    func markReady(_ id: String) async {}
    func notices() async throws -> [RecoveryNotice] { [] }
    func acknowledge(_ id: UUID) async throws {}
}

/// Blocking preferences storage is injectable; the model always calls it on BlockingIO.
protocol LaunchPreferencesPersistence: Sendable {
    func loadGames() throws -> [String: LaunchSettings]
    func loadGlobal() throws -> GlobalLaunchSettings
    func save(_ settings: LaunchSettings, game: String) throws
    func saveGlobal(_ settings: GlobalLaunchSettings) throws
}
struct LiveLaunchPreferencesPersistence: LaunchPreferencesPersistence {
    let paths: AppPaths
    func loadGames() throws -> [String: LaunchSettings] {
        let store = LaunchSettingsStore(paths: paths)
        return try Dictionary(uniqueKeysWithValues: GameDefinition.all.map { ($0.id, try store.load($0.id)) })
    }
    func loadGlobal() throws -> GlobalLaunchSettings { try GlobalLaunchSettingsStore(paths: paths).load() }
    func save(_ settings: LaunchSettings, game: String) throws { try LaunchSettingsStore(paths: paths).save(settings, for: game) }
    func saveGlobal(_ settings: GlobalLaunchSettings) throws { try GlobalLaunchSettingsStore(paths: paths).save(settings) }
}
