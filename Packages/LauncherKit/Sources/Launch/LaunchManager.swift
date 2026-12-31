// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Darwin
import DownloadEngine
import Foundation
import LauncherCore
import GameLibrary
import RuntimeManager

public struct LaunchStartupResult: Sendable {
    public let sessions: [String: LaunchSession]
    /// Journal discovery/read or ownership failed; absence is not established.
    public let unresolved: Set<String>
    public init(sessions: [String: LaunchSession] = [:], unresolved: Set<String> = []) {
        self.sessions = sessions; self.unresolved = unresolved
    }
}

/// Owns supervision independently of any UI observer. Cancelling or discarding the
/// event stream detaches that observer; it never cancels the game or its restore.
public actor LaunchManager {
    package typealias ProxyFactory = @Sendable ([String], @escaping @Sendable (String) -> Void) async throws -> any LaunchSessionProxy
    private let recipeOverrides: [String: LaunchRecipe]
    private let paths: AppPaths
    private let launchOptionsStore: LaunchOptionsStore
    private let recordingEvents: RecordingEventSource
    private let recordingCollectors: RecordingCollectors?
    private let freezeRunner: any ProcessRunner
    private let recordingDisk: any DiskSpaceProbe
    private let didPrepareRecording: @Sendable (LaunchRecorder?) -> Void
    private let eventLog: EventLog
    private let sessionLogWriter: BestEffortLogWriter<SessionLogWork>
    private let runtimes: any LaunchRuntimeProviding
    private let prefixes: any LaunchPrefixProviding
    private let preparation: any LaunchPreparing
    private let spawner: any ProcessSpawner
    private let fpsInjectorStatus: @Sendable (ProcessIdentity) throws -> SessionChildStatus
    private let inspector: any ProcessInspector
    private let runner: any ProcessRunner
    private let clock: any Clock<Duration>
    private let now: @Sendable () -> Date
    private let playTimeInstant: @Sendable () throws -> (bootSessionUUID: String, seconds: Double)
    private let gameMode: (any GameModeProviding)?
    private let displayProbe: any DisplayProbe
    private let keepsFileIdentity: @Sendable (URL) throws -> Bool
    private let operatingSystemVersion: OperatingSystemVersion
    private let environment: LaunchEnvironment?
    private let proxyFactory: ProxyFactory
    private let inspectHostsFile: @Sendable (GameFamily) async -> HostsFileRedirects?
    private let baseEnvironment: [String: String]
    private let journalFileOps: any FileOps
    private let hideHooks: LaunchFileHooks
    private let beforeJournalRead: @Sendable () throws -> Void
    private let beforeRecoveryRead: @Sendable () async throws -> Void
    private let sessionProvenance: @Sendable () throws -> (bootSessionUUID: String, sessionStartTime: UInt64)
    private var contexts: [String: Context] = [:]
    private var recordingObservers: [UUID: AsyncStream<LaunchRecordingUpdate>.Continuation] = [:]
    private var recordingWork: [UUID: String] = [:]
    private var latestRecordingAttempt: [String: UUID] = [:]
    private var completedRecordingAttempts: [String: LaunchRecordingUpdate.Completion] = [:]
    private var recordingRevision: UInt64 = 0
    private var pendingRecordingResumes: Set<String> = []
    private var unresolvedStartup: Set<String> = []
    private var reservedGame: String?
    private var recovering = false
    private var guardRecoveries: Set<String> = []
    private var freezeWrites: [String: Task<Void, any Error>] = [:]
    private var retries: [UUID: (game: String, baseline: SuccessfulLaunch)] = [:]
    private var supervision: [String: Task<Void, Never>] = [:]

    private final class Context {
        var session: LaunchSession
        // Uncertainty is a recovery state, not evidence that startup completed.
        var watchPhase: LaunchSession.State
        let lock: SessionLock
        let pin: RuntimePin
        // Local diagnostic evidence stays out of journals and logs.
        let hostsFileRedirects: HostsFileRedirects?
        var log: SessionLog?
        var recordingAttempt: LaunchRecordingAttempt?
        var spawnRecorder: LaunchRecorder?
        var recordingPin: InstallLock?
        var displayLogURL: URL? {
            if session.recording != nil { return recordingAttempt?.wineLogURL ?? lifecycleLog?.url }
            return lifecycleLog?.url ?? recordingAttempt?.wineLogURL
        }
        var lifecycleLog: SessionLifecycleLog?
        var recoveredLogEvidenceReady = false
        var proxy: (any LaunchSessionProxy)?
        // Process lifetime is independent of file recovery and journal durability.
        // Reattached UI observers must stop their window timers at verified end.
        var hasEnded = false
        var ready = false
        var runningTimer: (@Sendable () -> Duration)?
        var lastConfirmedElapsed: Duration = .zero
        var qualificationTask: Task<Void, Never>?
        var runningAnnounced = false
        var observedGameInProcess = false
        var lifeObservationRevision: UInt64 = 0
        var endOutcome = "while MacGacha was closed"
        var recordingExitEstimate: Date?
        var restoreEntryCount = 0
        var ownedWrapper: ProcessIdentity?
        var fpsInjector: ResolvedFpsInjector?
        var fpsAttempted = false
        var fpsChild: OwnedSessionChild?
        var fpsWorker: Task<Void, Never>?
        var unverifiedBuild = false
        var deferredFailure: LaunchFailure?
        // Keep the verified restore across unlink/fsync failure. The journal can
        // already be absent, so it cannot reconstruct this finalization retry.
        var finalization: (session: LaunchSession, outcome: RestoreOutcome)?
        var worker: Task<Void, Never>?
        var continuation: AsyncStream<LaunchEvent>.Continuation?
        init(session: LaunchSession, lock: SessionLock, pin: RuntimePin, log: SessionLog? = nil, hostsFileRedirects: HostsFileRedirects? = nil) {
            self.session = session; self.lock = lock; self.pin = pin; self.log = log
            self.hostsFileRedirects = hostsFileRedirects
            self.lifecycleLog = log.map(SessionLifecycleLog.init)
            self.watchPhase = session.state == .running ? .running : .spawning
            self.ready = session.reachedReady == true
        }
    }

    public init(paths: AppPaths, runtimes: any LaunchRuntimeProviding, prefixes: any LaunchPrefixProviding,
        preparation: any LaunchPreparing, spawner: any ProcessSpawner, inspector: any ProcessInspector,
        runner: any ProcessRunner, clock: any Clock<Duration>, log: EventLog? = nil, displayProbe: any DisplayProbe = SystemDisplayProbe(), gameMode: (any GameModeProviding)? = nil,
        now: @escaping @Sendable () -> Date = Date.init,
        operatingSystemVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion,
        environment: LaunchEnvironment? = nil) {
        self.environment = environment
        self.launchOptionsStore = LaunchOptionsStore(paths: paths)
        self.recordingCollectors = RecordingCollectors(paths: paths,
            runner: SystemProcessRunner(stdoutLimit: RecordingCollectors.systemLimit, stderrLimit: 16 << 10),
            crashRoot: RecordingExport.systemCrashRoot)
        self.freezeRunner = SystemProcessRunner(stdoutLimit: FreezeCapture.sampleLimit, stderrLimit: 16 << 10)
        self.recordingEvents = SystemRecordingEvents.observe
        self.recordingDisk = SystemDiskSpaceProbe()
        self.didPrepareRecording = { _ in }
        self.now = now
        self.operatingSystemVersion = operatingSystemVersion
        self.playTimeInstant = Self.currentPlayTimeInstant
        self.gameMode = gameMode ?? GameModeHelper(paths: paths)
        self.eventLog = log ?? EventLog(directory: paths.logs)
        self.sessionLogWriter = Self.makeSessionLogWriter(beforeWrite: {})
        self.paths = paths; self.runtimes = runtimes; self.prefixes = prefixes; self.preparation = preparation
        self.spawner = spawner; self.inspector = inspector; self.runner = runner; self.clock = clock; self.displayProbe = displayProbe
        self.fpsInjectorStatus = OwnedSessionChild.systemStatus
        self.baseEnvironment = ProcessInfo.processInfo.environment; self.journalFileOps = SystemFileOps()
        self.recipeOverrides = [:]
        self.hideHooks = .none; self.beforeJournalRead = {}; self.beforeRecoveryRead = {}
        self.sessionProvenance = Self.currentSessionProvenance
        self.proxyFactory = { hosts, log in try await SessionProxy.start(blockedHosts: hosts, log: log) }
        self.inspectHostsFile = { await HostsFileInspector().inspect(prioritizing: $0) }
        self.keepsFileIdentity = VolumeCapabilities.keepsFileIdentityAcrossRenames
    }

    package init(paths: AppPaths, runtimes: any LaunchRuntimeProviding, prefixes: any LaunchPrefixProviding,
        preparation: any LaunchPreparing, spawner: any ProcessSpawner, inspector: any ProcessInspector,
        runner: any ProcessRunner, clock: any Clock<Duration>, log: EventLog? = nil, displayProbe: any DisplayProbe = FixedDisplayProbe(), gameMode: (any GameModeProviding)? = nil,
        proxyFactory: @escaping ProxyFactory,
        baseEnvironment: [String: String] = [:], journalFileOps: any FileOps = SystemFileOps(),
        hideHooks: LaunchFileHooks = .none, beforeJournalRead: @escaping @Sendable () throws -> Void = {},
        beforeRecoveryRead: @escaping @Sendable () async throws -> Void = {},
        recipeOverrides: [String: LaunchRecipe] = [:],
        sessionProvenance: @escaping @Sendable () throws -> (bootSessionUUID: String, sessionStartTime: UInt64) = LaunchManager.currentSessionProvenance,
        playTimeInstant: @escaping @Sendable () throws -> (bootSessionUUID: String, seconds: Double) = LaunchManager.currentPlayTimeInstant,
        beforeSessionLogWrite: @escaping @Sendable () throws -> Void = {},
        fpsInjectorStatus: @escaping @Sendable (ProcessIdentity) throws -> SessionChildStatus = OwnedSessionChild.systemStatus,
        inspectHostsFile: @escaping @Sendable (GameFamily) async -> HostsFileRedirects? = { _ in nil },
        keepsFileIdentity: @escaping @Sendable (URL) throws -> Bool = { _ in true },
        now: @escaping @Sendable () -> Date = Date.init,
        operatingSystemVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion,
        environment: LaunchEnvironment? = nil, recordingDisk: any DiskSpaceProbe = SystemDiskSpaceProbe(),
        freezeRunner: (any ProcessRunner)? = nil, collectorRunner: (any ProcessRunner)? = nil,
        crashReportDirectory: URL? = nil, recordingEvents: @escaping RecordingEventSource = { _ in },
        didPrepareRecording: @escaping @Sendable (LaunchRecorder?) -> Void = { _ in }, launchOptionsStore: LaunchOptionsStore? = nil) {
        self.environment = environment
        self.launchOptionsStore = launchOptionsStore ?? LaunchOptionsStore(paths: paths)
        self.recordingCollectors = collectorRunner.map {
            RecordingCollectors(paths: paths, runner: $0, crashRoot: crashReportDirectory)
        }
        self.freezeRunner = freezeRunner ?? runner
        self.recordingEvents = recordingEvents
        self.recordingDisk = recordingDisk
        self.didPrepareRecording = didPrepareRecording
        self.keepsFileIdentity = keepsFileIdentity
        self.now = now
        self.operatingSystemVersion = operatingSystemVersion
        self.playTimeInstant = playTimeInstant
        self.gameMode = gameMode
        self.eventLog = log ?? EventLog(directory: paths.logs)
        self.sessionLogWriter = Self.makeSessionLogWriter(beforeWrite: beforeSessionLogWrite)
        self.paths = paths; self.runtimes = runtimes; self.prefixes = prefixes; self.preparation = preparation
        self.spawner = spawner; self.inspector = inspector; self.runner = runner; self.clock = clock; self.displayProbe = displayProbe
        self.fpsInjectorStatus = fpsInjectorStatus
        self.inspectHostsFile = inspectHostsFile
        self.proxyFactory = proxyFactory; self.baseEnvironment = baseEnvironment; self.journalFileOps = journalFileOps
        self.recipeOverrides = recipeOverrides
        self.hideHooks = hideHooks; self.beforeJournalRead = beforeJournalRead; self.beforeRecoveryRead = beforeRecoveryRead
        self.sessionProvenance = sessionProvenance
    }

    private enum SessionLogWork: Sendable {
        case line(SessionLifecycleLog, String), cap(SessionLifecycleLog), finish(SessionLifecycleLog)
        func write() {
            switch self {
            case .line(let log, let line): log.append(line: line)
            case .cap(let log): log.cap()
            case .finish(let log): log.finish()
            }
        }
    }
    private nonisolated static func makeSessionLogWriter(beforeWrite: @escaping @Sendable () throws -> Void) -> BestEffortLogWriter<SessionLogWork> {
        BestEffortLogWriter(maxPendingBytes: 128 << 10) { work in try beforeWrite(); work.write() }
    }
    /// Explicit test barrier; supervision only ever posts to these writers.
    package func flushLogs() async {
        await sessionLogWriter.drain()
        await eventLog.flush()
    }

    package nonisolated static func currentSessionProvenance() throws -> (bootSessionUUID: String, sessionStartTime: UInt64) {
        // Called on BlockingIO before the first durable snapshot and spawn.
        (try SystemProcessInspector.bootSessionUUID(), UInt64(Date().timeIntervalSince1970 * 1_000_000))
    }

    /// Boot-scoped monotonic seconds include sleep and survive launcher restarts.
    /// Read with boot identity on BlockingIO, never on a cooperative worker.
    package nonisolated static func currentPlayTimeInstant() throws -> (bootSessionUUID: String, seconds: Double) {
        let boot = try SystemProcessInspector.bootSessionUUID()
        var instant = timespec()
        guard clock_gettime(CLOCK_MONOTONIC_RAW, &instant) == 0 else {
            throw LauncherError.io("Monotonic play time clock unavailable")
        }
        return (boot, Double(instant.tv_sec) + Double(instant.tv_nsec) / 1e9)
    }

    public func launch(game: GameDefinition, installRoot: URL, gameBuild: String, gameBuildID: String? = nil,
        profile: LaunchProfileChoice = .current) -> AsyncStream<LaunchEvent> {
        launch(game: game, installRoot: installRoot, gameBuild: gameBuild, gameBuildID: gameBuildID, previous: nil, profile: profile)
    }

    public func retryLastSuccessful(game: GameDefinition, installRoot: URL, gameBuild: String, gameBuildID: String? = nil, retryID: UUID) throws -> AsyncStream<LaunchEvent> {
        guard let retry = retries.removeValue(forKey: retryID), retry.game == game.id,
            retry.baseline.configuration.gameBuild == gameBuild, retry.baseline.configuration.gameBuildID == gameBuildID else { throw LaunchConfigurationError.previousUnavailable }
        return launch(game: game, installRoot: installRoot, gameBuild: gameBuild, gameBuildID: gameBuildID, previous: retry.baseline, profile: .current)
    }

    public func successfulLaunches() async throws -> [String: SuccessfulLaunch] {
        let paths = paths
        return try await BlockingIO.run { try LaunchHistoryStore(paths: paths).load() }
    }

    public func launchHistory() async throws -> LaunchHistorySnapshot {
        let paths = paths
        var history = try await BlockingIO.run { try LaunchHistoryStore(paths: paths).snapshot() }
        // Never present an unfinalized marker as live without the exact owner.
        for (game, recent) in history.recent where recent.endedAt == nil {
            if contexts[game]?.session.sessionID != recent.sessionID { history.recent[game] = nil }
        }
        for (game, context) in contexts where !context.hasEnded {
            let session = context.session
            guard session.reachedRunning == true, let configuration = session.configuration else {
                history.recent[game] = nil
                continue
            }
            let last = history.recent[game]
            history.recent[game] = RecentLaunch(sessionID: session.sessionID, configuration: configuration,
                endedAt: nil, freezeStage: last?.sessionID == session.sessionID ? last?.freezeStage : nil, recording: session.recording)
        }
        return history
    }

    public func markFreeze(game: String, sessionID: UUID, stage: FreezeStage) async throws {
        guard GameDefinition.find(game) != nil else { throw LauncherError.busy("Unknown launch edition") }
        let context = contexts[game]
        if let context {
            guard context.session.sessionID == sessionID, context.session.reachedRunning == true else {
                throw LauncherError.busy("Launch session changed")
            }
        } else if reservedGame == game || unresolvedStartup.contains(game) {
            throw LauncherError.busy("Launch session unavailable")
        }
        let paths = paths, owner = context?.lock, live = context?.session.configuration, recording = context?.session.recording
        let earlier = freezeWrites[game]
        let write = Task {
            _ = await earlier?.result
            try await BlockingIO.run {
                let lock = try owner ?? SessionLock.acquire(paths: paths, game: game)
                defer { withExtendedLifetime(lock) {} }
                if owner == nil, try LaunchJournal(paths: paths).read(game: game) != nil {
                    throw LauncherError.busy("Launch recovery is required")
                }
                try LaunchHistoryStore(paths: paths).markFreeze(game: game, sessionID: sessionID, stage: stage, live: live, recording: recording)
                // After the report: verified end writes its proof first and checks for a report second.
                try RuntimeAutomaticUpdateStore(paths: paths).revokeQualification(sessionID: sessionID)
            }
        }
        freezeWrites[game] = write
        defer { if freezeWrites[game] == write { freezeWrites[game] = nil } }
        try await write.value
        retries = retries.filter { $0.value.game != game || $0.value.baseline.sessionID != sessionID }
    }

    /// Also serves failures before the app reaches the core launch boundary.
    public func diagnose(game: String, gameBuild: String, gameBuildID: String? = nil, reason: LaunchFailureReason, attempted: LaunchConfiguration? = nil, allowRetry: Bool = true) async -> LaunchDiagnosis {
        let previous = try? await successfulLaunches()[game]
        let diagnosis = LaunchDiagnosis(reason: reason, previous: previous, attempted: attempted)
        var retryID: UUID?
        if allowRetry, let previous, previous.configuration.gameBuild == gameBuild, previous.configuration.gameBuildID == gameBuildID,
            previous.configuration.recipeVersion == (recipeOverrides[game] ?? Recipes.recipe(for: game))?.recipeVersion,
            (diagnosis.comparison.map { !$0.changes.isEmpty } ?? (reason == .runtime)),
            ![.busy, .rosetta, .location, .gameFiles, .network].contains(reason),
            (try? await runtimes.selection(for: previous.configuration)) != nil {
            let id = UUID(); retryID = id
            retries = retries.filter { $0.value.game != game }
            retries[id] = (game, previous)
        }
        return LaunchDiagnosis(reason: reason, previous: previous, attempted: attempted, retryID: retryID)
    }

    private func launch(game: GameDefinition, installRoot: URL, gameBuild: String, gameBuildID: String?, previous: SuccessfulLaunch?, profile: LaunchProfileChoice) -> AsyncStream<LaunchEvent> {
        let pair = AsyncStream<LaunchEvent>.makeStream()
        // Reserve synchronously, before an actor reentrancy point or any I/O.
        if let busy = reservedGame ?? contexts.keys.sorted().first ?? supervision.keys.sorted().first ?? unresolvedStartup.sorted().first {
            event("Launch failed", game: game.id, level: .error, metadata: Self.failureMetadata(LauncherError.busy("Launch slot unavailable"), stage: .lock))
            pair.continuation.yield(.stage(.lock))
            pair.continuation.yield(.failed(LaunchFailure(stage: .lock, message: String(localized: "\(Self.name(busy)) is running"), logURL: nil,
                unverifiedBuild: (recipeOverrides[game.id] ?? Recipes.recipe(for: game.id))?.isVerified(build: gameBuild) != true,
                diagnosis: LaunchDiagnosis(reason: .busy, previous: nil, attempted: nil), lockBlocker: .runningGame(busy))))
            pair.continuation.finish(); return pair.stream
        }
        if recovering || !guardRecoveries.isEmpty {
            event("Launch failed", game: game.id, level: .error, metadata: Self.failureMetadata(LauncherError.busy("Launch slot unavailable"), stage: .lock))
            pair.continuation.yield(.failed(LaunchFailure(stage: .lock, message: String(localized: "Launch recovery is in progress"), logURL: nil, unverifiedBuild: false,
                diagnosis: LaunchDiagnosis(reason: .busy, previous: nil, attempted: nil), lockBlocker: .recoveryInProgress)))
            pair.continuation.finish(); return pair.stream
        }
        retries = retries.filter { $0.value.game != game.id }
        reservedGame = game.id
        // This owner task is deliberately unrelated to stream termination.
        supervision[game.id] = Task { await self.start(game: game, installRoot: installRoot, gameBuild: gameBuild, gameBuildID: gameBuildID, previous: previous, profile: profile, events: pair.continuation) }
        return pair.stream
    }

    package func waitForSupervision(game: String) async { await supervision[game]?.value }
    package func waitForFpsInjector(game: String) async { await contexts[game]?.fpsWorker?.value }

    public func liveSession(for game: String) -> LaunchSession? { contexts[game]?.session }

    /// Atomic process/recovery observation for clients without an event stream.
    /// An absent context alone is not completion: startup may have been unable to
    /// read or acquire a journal. Confirm its absence before releasing UI ownership.
    public func sessionObservation(for game: String) async throws
        -> (session: LaunchSession, hasEnded: Bool, recording: LaunchRecordingActivity?)? {
        if let context = contexts[game] { return (context.session, context.hasEnded, recordingActivity(game: game)) }
        let snapshot = try await read(game: game)
        if let context = contexts[game] { return (context.session, context.hasEnded, recordingActivity(game: game)) }
        guard snapshot == nil else { throw LauncherError.busy("Launch recovery is required") }
        unresolvedStartup.remove(game)
        return nil
    }

    /// Completed recoveries remain available across restarts until acknowledged.
    public func pendingRecoveryNotices() async throws -> [RecoveryNotice] {
        let paths = paths
        return try await BlockingIO.run { try RecoveryNoticeStore(paths: paths).load() }
    }

    public func acknowledgeRecoveryNotice(id: UUID) async throws {
        let paths = paths
        try await BlockingIO.run { try RecoveryNoticeStore(paths: paths).acknowledge(id: id) }
    }

    public func markReady(game: String) {
        guard let context = contexts[game], context.session.state == .running, !context.hasEnded, !context.ready else { return }
        context.ready = true
        context.session.reachedReady = true
        context.continuation?.yield(.ready)
        note(context, "game window ready")
    }

    private func readLaunchOptions(game: String) async -> LaunchOptions? {
        let store = launchOptionsStore
        do {
            let options = try await BlockingIO.run { try store.load(game) }
            return options.isDefault ? nil : options
        } catch {
            event("Launch options ignored", game: game, level: .warning)
            return nil
        }
    }

    private func start(game: GameDefinition, installRoot: URL, gameBuild: String, gameBuildID: String?, previous baseline: SuccessfulLaunch?, profile requestedProfile: LaunchProfileChoice, events: AsyncStream<LaunchEvent>.Continuation) async {
        let previous = baseline?.configuration
        defer { finishedSupervision(game: game.id) }
        // A report briefly holds the session lock. Wait for it instead of failing as busy.
        _ = await freezeWrites[game.id]?.result
        var stage = LaunchStage.preflight
        var recordingAttempt: LaunchRecordingAttempt?
        var attempted: LaunchConfiguration?
        var hostsFileRedirects: HostsFileRedirects?
        let recipe = recipeOverrides[game.id] ?? Recipes.recipe(for: game.id)
        var unverified = recipe?.isVerified(build: gameBuild) != true
        do {
            events.yield(.stage(stage))
            guard let recipe else { throw LauncherError.io("Unknown launch game") }
            let paths = paths, journalFileOps = journalFileOps
            let input = try await BlockingIO.run { () throws -> (LaunchSettings, GlobalLaunchSettings, Bool)? in
                let saved = try LaunchSettingsStore(paths: paths).load(game.id)
                var settings = previous?.settings ?? saved
                let selected = try saved.requireProfile()
                // Another launcher may have changed the selection during the download.
                switch requestedProfile {
                case .afterUpdate(let expected) where expected != selected: return nil
                case .shortcut(let slot): settings.profileSlot = slot.rawValue
                case .current, .afterUpdate: settings.profileSlot = selected.rawValue
                }
                var global = try GlobalLaunchSettingsStore(paths: paths).load()
                if let mode = previous?.gameModeEnabled { global.gameModeEnabled = mode }
                let refused = GenshinFps.applies(to: game.id) && settings.unlockFPS && !global.genshinFpsRiskAcknowledged
                // Hand-edited or imported settings cannot bypass the one-time warning.
                if refused { settings.unlockFPS = false }
                return (settings, global, refused)
            }
            guard let (settings, globalSettings, riskRefused) = input else {
                events.finish()
                return
            }
            let sessionLock: SessionLock?
            if globalSettings.debugMode.enabled {
                stage = .lock
                sessionLock = try await BlockingIO.run { try SessionLock.acquire(paths: paths, game: game.id) }
                stage = .preflight
                recordingAttempt = startRecording(game: game.id, settings: globalSettings.debugMode, events: events)
                recordingAttempt?.append("stage preflight")
            } else { sessionLock = nil }
            let profile = try settings.requireProfile()
            event("Launch started", game: game.id, metadata: ["backend": settings.backend.rawValue])
            if let matches = await inspectHostsFile(game.family), matches.totalCount > 0 {
                hostsFileRedirects = matches
                eventLog.post(.warning, "launch", "Hosts file redirects detected", metadata: ["count": String(matches.totalCount)])
                events.yield(.note(.hostsFileRedirects(matches)))
            }
            if riskRefused {
                events.yield(.note(.fpsUnlockUnavailable))
                event("FPS unlock unavailable", game: game.id, metadata: ["reason": "riskNotAcknowledged"])
            }
            let logsEnabled = globalSettings.sessionLogsEnabled
            let identity = try await BlockingIO.run {
                let fs = try ContainedFileSystem(root: installRoot).pinRoot()
                guard try fs.itemType(at: recipe.executable) == .regularFile else { throw LaunchConfigurationError.gameFilesMissing }
                return try fs.rootIdentity()
            }
            if let previous {
                guard previous.gameBuild == gameBuild, previous.gameBuildID == gameBuildID, previous.recipeVersion == recipe.recipeVersion else { throw LaunchConfigurationError.previousUnavailable }
            }
            let stable = try await previous.mapSelection(using: runtimes, settings: settings)
            // Capture preferences once so we can pin the exact requested audio module.
            let options = globalSettings.debugMode.enabled && previous == nil ? await readLaunchOptions(game: game.id) : nil
            let trial = if options?.surroundPreview == true {
                try await stable.testingSurround(paths: paths, game: game.id, settings: settings, operatingSystemVersion: operatingSystemVersion)
            } else { nil as LaunchRuntimeSelection? }
            let selection = trial ?? stable
            let bundle = selection.bundle
            // Catalog revisions can ship new bundle IDs for a compiled profile, so verify by profile.
            unverified = !recipe.isVerified(build: gameBuild, settings: settings, runtimeBundleID: selection.runtimeProfileID)
            event("Launch runtime selected", game: game.id, metadata: ["runtimeBundle": bundle.id.rawValue,
                "buildVerification": unverified ? "unverified" : "verified"])
            let namespace = profile.prefixNamespace(for: game.id)
            let prefix = try await prefixes.prefixURL(game: namespace, bundle: bundle)
            let supportsSurround = SurroundAudio.isSupported(on: operatingSystemVersion)
            if settings.surroundSound && !supportsSurround && SurroundAudio.applies(game: game.id, backend: settings.backend, bundleID: selection.runtimeProfileID) {
                events.yield(.note(.surroundUnavailable))
                event("Surround audio skipped; using normal Wine audio", game: game.id, metadata: ["reason": "unsupportedMacOS"])
            }
            let requiredComponents = LaunchResolver.requiredComponents(recipe: recipe, settings: settings, runtimeBundleID: selection.runtimeProfileID,
                operatingSystemVersion: operatingSystemVersion)
            attempted = LaunchConfiguration(gameBuild: gameBuild, gameBuildID: gameBuildID, selection: selection, recipeVersion: recipe.recipeVersion, settings: settings, requiredComponents: requiredComponents, environment: environment)
            guard !selection.componentIDs.isEmpty else { throw LauncherError.io("The runtime bundle has no pinnable components") }
            let compatibilityIDs = try requiredComponents.map { kind in
                guard let id = selection.compatibilityComponentIDs[kind] else { throw LauncherError.io("Required compatibility component has no pin identity") }
                return id
            }
            let ids = Array(Set(selection.componentIDs + compatibilityIDs)).sorted()
            let surroundRequested = requiredComponents.contains(.surroundAudio)
            let surroundModule = surroundRequested ? selection.componentRoots[.surroundAudio].map { SurroundAudio.modulePath.resolved(against: $0) } : nil
            guard !surroundRequested || surroundModule != nil else { throw LauncherError.io("Missing surround component root") }
            var helper: GameModeRuntime?
            if globalSettings.gameModeEnabled || surroundRequested, let gameMode {
                do {
                    let candidate = try await gameMode.prepare(bundle: bundle, game: game, componentIDs: ids,
                        options: GameModeOptions(gameModeEnabled: globalSettings.gameModeEnabled, surroundModule: surroundModule, runtimeProfileID: selection.runtimeProfileID))
                    if supportsSurround || candidate.surroundModule == nil { helper = candidate }
                }
                catch {
                    event("Game Mode unavailable; using normal Wine", game: game.id, metadata: ["reason": "helperPreparationFailed"])
                }
            } else {
                event("Game Mode skipped; using normal Wine", game: game.id,
                    metadata: ["reason": globalSettings.gameModeEnabled ? "helperUnavailable" : "disabled"])
            }
            var previewChoice = try LaunchResolver.resolve(recipe: recipe, settings: settings, installRoot: installRoot, prefix: prefix,
                wineBinary: bundle.wineBinary, proxyPort: 0, componentRoots: selection.componentRoots, baseEnvironment: baseEnvironment,
                runtimeBundleID: selection.runtimeProfileID, displays: displayProbe.connectedDisplays(), gameModeRuntime: helper, gameModeEnabled: globalSettings.gameModeEnabled,
                supportsSystemSpatial: selection.supportsSystemSpatial,
                genshinFpsRiskAcknowledged: globalSettings.genshinFpsRiskAcknowledged, operatingSystemVersion: operatingSystemVersion)
            stage = .lock; events.yield(.stage(stage))
            let (lock, pin) = try await BlockingIO.run {
                let lock = try sessionLock ?? SessionLock.acquire(paths: paths, game: game.id)
                // A late freeze report can withdraw a baseline after diagnosis.
                if let baseline, try LaunchHistoryStore(paths: paths).load()[game.id] != baseline {
                    throw LaunchConfigurationError.previousUnavailable
                }
                let pin = try RuntimePin.pin(paths: paths, componentIDs: ids)
                return (lock, pin)
            }
            // The app's record was captured before preflight awaits. Recheck under
            // session exclusion so another process cannot update/move the game in
            // that interval and make the saved configuration evidence inaccurate.
            if let gameBuildID {
                guard let record = try await GameRecordStore(directory: paths.games).load(game.id),
                    record.installed?.tag == gameBuild, record.installed?.buildID == gameBuildID,
                    record.installPath.standardizedFileURL == installRoot.standardizedFileURL,
                    record.installIdentity == identity, record.pending == nil, !record.uninstalling else {
                    throw LauncherError.busy("Game installation changed before launch")
                }
            }
            let current = try await previous.mapSelection(using: runtimes, settings: settings)
            let validated: LaunchRuntimeSelection
            if trial != nil {
                guard let verified = try await current.testingSurround(paths: paths, game: game.id, settings: settings,
                    operatingSystemVersion: operatingSystemVersion) else {
                    throw LauncherError.io("Surround preview changed before it could be pinned")
                }
                validated = verified
            } else { validated = current }
            guard validated.bundle == bundle, validated.runtimeProfileID == selection.runtimeProfileID,
                !surroundRequested || validated.supportsSystemSpatial == selection.supportsSystemSpatial,
                Set(validated.componentIDs) == Set(selection.componentIDs),
                requiredComponents.allSatisfy({ validated.componentRoots[$0] == selection.componentRoots[$0]
                    && validated.compatibilityComponentIDs[$0] == selection.compatibilityComponentIDs[$0] }) else {
                throw LauncherError.io("The selected runtime changed before it could be pinned")
            }
            if let candidate = helper, let gameMode {
                do {
                    try await gameMode.validate(candidate, bundle: bundle)
                    event(globalSettings.gameModeEnabled ? "Game Mode helper selected" : "Surround audio helper selected", game: game.id)
                } catch {
                    helper = nil
                    previewChoice = try LaunchResolver.resolve(recipe: recipe, settings: settings, installRoot: installRoot, prefix: prefix,
                        wineBinary: bundle.wineBinary, proxyPort: 0, componentRoots: selection.componentRoots, baseEnvironment: baseEnvironment,
                        runtimeBundleID: selection.runtimeProfileID, genshinFpsRiskAcknowledged: globalSettings.genshinFpsRiskAcknowledged,
                        operatingSystemVersion: operatingSystemVersion)
                    event("Game Mode unavailable; using normal Wine", game: game.id, metadata: ["reason": "helperValidationFailed"])
                }
            }
            let surroundActive = surroundRequested && helper?.surroundModule == surroundModule && helper?.gameID == game.id
            if surroundRequested && !surroundActive {
                events.yield(.note(.surroundUnavailable))
                event("Surround audio skipped; using normal Wine audio", game: game.id, metadata: ["reason": "helperUnavailable"])
            } else if surroundActive, options?.surroundPreview == true, trial == nil {
                events.yield(.note(.surroundPreviewUnavailable))
                event("Surround preview unavailable, using the selected catalog component", game: game.id)
            }
            if !globalSettings.gameModeEnabled && !surroundActive { helper = nil }
            let preview = previewChoice
            guard try await read(game: game.id) == nil else { throw LauncherError.busy("Launch recovery is required") }
            let provenance = sessionProvenance
            let (bootSessionUUID, sessionStartTime) = try await BlockingIO.run { try provenance() }
            var session = LaunchSession(sessionID: UUID(), game: game.id, installRoot: installRoot, installIdentity: identity,
                prefix: prefix, bundleID: bundle.id.rawValue, runtimeDigest: bundle.digest, wineBinary: helper?.wineBinary ?? bundle.wineBinary,
                wineserver: helper?.wineserver ?? bundle.wineBinary.deletingLastPathComponent().appendingPathComponent("wineserver"), componentIDs: ids,
                recipeVersion: recipe.recipeVersion, settings: settings, gameExecutable: recipe.executable,
                bootSessionUUID: bootSessionUUID, sessionStartTime: sessionStartTime)
            attempted = LaunchConfiguration(gameBuild: gameBuild, gameBuildID: gameBuildID, selection: selection,
                recipeVersion: recipe.recipeVersion, settings: settings, requiredComponents: requiredComponents,
                gameModeEnabled: globalSettings.gameModeEnabled && helper != nil, environment: environment)
            session.configuration = attempted
            session.historyRetry = previous != nil
            let context = Context(session: session, lock: lock, pin: pin, hostsFileRedirects: hostsFileRedirects)
            context.endOutcome = "startup failure"
            context.recordingAttempt = recordingAttempt
            context.continuation = events; context.unverifiedBuild = unverified; contexts[game.id] = context
            stage = .snapshot; events.yield(.stage(stage))
            try await persist(context.session)
            if logsEnabled {
                let clock = clock
                context.log = try await BlockingIO.run {
                    var loggedSettings = settings
                    loggedSettings.display = nil // Saved display names and UUIDs are private.
                    return try SessionLog.create(paths: paths, game: game.id, header: ["recipe": game.id,
                        "recipeVersion": String(recipe.recipeVersion), "gameBuild": gameBuild, "backend": settings.backend.rawValue,
                        "runtimeBundle": bundle.id.rawValue, "runtimeProfile": selection.runtimeProfileID,
                        "runtimeDigest": bundle.digest.hex, "componentIDs": ids.joined(separator: ","),
                        "settings": String(describing: loggedSettings)], now: Date(), timeZone: .current, maxBytes: 64 << 20,
                        ticker: ClockSessionLogTicker(clock: clock), launchSettings: settings)
                }
                context.lifecycleLog = context.log.map(SessionLifecycleLog.init)
            }
            note(context, "stage snapshot")
            context.session.sessionLogURL = context.log?.url
            try await persist(context.session)
            stage = .prepare; events.yield(.stage(stage)); note(context, "stage prepare")
            let initialized = try await prefixes.createPrefix(game: namespace, bundle: bundle)
            guard initialized.standardizedFileURL == prefix.standardizedFileURL else { throw LauncherError.io("Prefix changed during preparation") }
            let prepared = try await preparation.ensure(prefix: prefix, wineBinary: bundle.wineBinary, request: preview.preparation)
            if let frameRate = prepared.starRailFrameRate, frameRate == .missing || frameRate == .unreadable {
                events.yield(.note(.starRailSettingsMissing))
                let reason = frameRate == .missing ? "missing" : "unreadable"
                note(context, "Star Rail frame-rate setting " + reason)
                event("Star Rail frame-rate setting is unavailable", game: game.id, metadata: ["reason": reason])
            }
            if preview.preparation.petitPlanetBrowser == .preferNative {
                note(context, prepared.nativeBrowserVulkan ? "browser Vulkan: native for ZFGameBrowser" : "browser Vulkan: previous workaround")
            }
            if prepared.wpfSoftwareRenderingFailed {
                event("Could not configure WPF software rendering", game: game.id, level: .warning)
            }
            let original = context.session, log = context.log, hideHooks = hideHooks, keepsFileIdentity = keepsFileIdentity, beforeJournalRead = beforeJournalRead
            let (hiddenSnapshot, hideResult) = try await BlockingIO.run {
                var snapshot = original
                try LaunchCopies.copyIfPresent(preview.copyIfPresent, installRoot: installRoot,
                    system32: prefix.appendingPathComponent("drive_c/windows/system32"), log: log)
                for copy in preview.componentCopies {
                    try LaunchCopies.copyRequired([(copy.source, copy.toSystem32)], componentRoot: copy.root,
                        system32: prefix.appendingPathComponent("drive_c/windows/system32"), log: log)
                }
                let result = Result { try HiddenFiles(hooks: hideHooks, keepsFileIdentity: keepsFileIdentity).hide(preview.filesToHide(after: prepared), session: &snapshot,
                    journal: LaunchJournal(paths: paths, fileOps: journalFileOps, sessionOwned: true, beforeRead: beforeJournalRead)) }
                return (snapshot, result)
            }
            // inout progress survives errors, including a rename followed by a
            // failed done write. The on-disk journal remains authoritative.
            context.session = hiddenSnapshot
            note(context, "files hidden: \(hiddenSnapshot.hides.filter { $0.status == .done }.count)")
            try hideResult.get()
            stage = .proxy; events.yield(.stage(stage)); note(context, "stage proxy")
            let sessionLogWriter = sessionLogWriter, lifecycleLog = context.lifecycleLog
            let recording = context.recordingAttempt
            let logger: @Sendable (String) -> Void = {
                recording?.append($0, networkOnly: true)
                if logsEnabled, let lifecycleLog { sessionLogWriter.post(.line(lifecycleLog, $0), bytes: $0.utf8.count) }
            }
            context.proxy = try await proxyFactory(preview.blockedHosts, logger)
            context.session.proxyPort = context.proxy?.port
            // A dependency can change between selection and pinning. Only the
            // revalidated graphics component can advertise launch variables.
            let runtimeVariables: Set<String>
            if options != nil, settings.backend == .d3dmetal, let root = validated.componentRoots[.d3dmetal] {
                runtimeVariables = try await BlockingIO.run { LaunchOptions.runtimeVariables(at: root) }
            } else { runtimeVariables = [] }
            let displays = displayProbe.connectedDisplays()
            let originalLaunch = try LaunchResolver.resolve(recipe: recipe, settings: settings, installRoot: installRoot, prefix: prefix,
                wineBinary: bundle.wineBinary, proxyPort: context.proxy!.port, componentRoots: selection.componentRoots, baseEnvironment: baseEnvironment, runtimeBundleID: selection.runtimeProfileID, displays: displays, gameModeRuntime: helper, gameModeEnabled: globalSettings.gameModeEnabled,
                supportsSystemSpatial: selection.supportsSystemSpatial,
                genshinFpsRiskAcknowledged: globalSettings.genshinFpsRiskAcknowledged, operatingSystemVersion: operatingSystemVersion,
                launchOptions: options, launchOptionRuntimeVariables: runtimeVariables)
            let recorder: LaunchRecorder?
            do {
                let admission = recordingAttempt?.admitForSpawn()
                recorder = admission?.0
                context.recordingPin = admission?.1
            }
            context.spawnRecorder = recorder
            context.session.recording = recorder?.name
            var changes = originalLaunch.launchOptionChanges, skips = originalLaunch.launchOptionSkips
            if trial != nil {
                changes.append(.init(name: "Surround component", value: SurroundPreview.id,
                    replaced: stable.compatibilityComponentIDs[.surroundAudio]))
            } else if options?.surroundPreview == true {
                skips.append(.init(name: "Surround component", reason: .previewUnavailable))
            }
            context.session.launchOptionsApplied = changes.isEmpty ? nil : true
            let recordingDetails = attempted.map { RecordingLaunchDetails($0, game: game.id, unverified: unverified,
                surroundMode: originalLaunch.environment["MACGACHA_SURROUND"]) }
            if !skips.isEmpty {
                eventLog.post(.warning, "launch", "Launch option lines skipped", metadata: ["count": String(skips.count)])
            }
            recorder?.captureLaunch(prefix, paths: paths, details: recordingDetails,
                changes: changes, skips: skips)
            let resolved = recorder?.plan?.apply(to: originalLaunch, backend: settings.backend) ?? originalLaunch
            context.fpsInjector = resolved.fpsInjector // Fresh launches only; reattachment never resolves a command.
            // The initial settings dump precedes preparation; record the actual spawn decision here.
            note(context, "settings: backendFrameLimitApplied=\(resolved.frameLimit.backendLimit != nil)")
            if case .game(let limit, let refreshHz) = resolved.frameLimit {
                events.yield(.note(.frameLimitLeftToGame(limit: limit, refreshHz: refreshHz)))
                eventLog.post(.info, "launch", "Frame limit left to game", metadata: [
                    "limit": String(limit), "refreshHz": String(refreshHz)
                ])
            }
            if !displays.isEmpty {
                let selection = resolved.displayFallback ? "fallback" : (settings.display == nil ? "main" : "chosen")
                note(context, "display=\(selection)")
                event("Display selected", game: game.id, metadata: ["display": selection])
            }
            stage = .spawn; events.yield(.stage(stage)); note(context, "stage spawn")
            context.session.state = .spawning; try await persist(context.session)
            let spawner = spawner, output = childOutput(context)
            let process = try await BlockingIO.run {
                try spawner.spawn(resolved.executable, arguments: resolved.arguments, environment: resolved.environment,
                    currentDirectory: resolved.currentDirectory, output: output)
            }
            context.ownedWrapper = process
            context.session.processes = [process]
            context.session.processGroupIDs = [process.pid]
            recordingAttempt?.observeProcesses([InspectedProcess(identity: process,
                executablePath: resolved.executable.path, arguments: [])], games: [],
                at: Date(timeIntervalSince1970: Double(process.startTime) / 1e6), source: recordingEvents)
            try await persist(context.session)
            if context.session.recording != nil { events.yield(.recordingChanged) }
            stage = .watch; events.yield(.stage(stage)); note(context, "stage watch")
            await watch(game: game.id, executable: recipe.executable.components.last!)
            return
        } catch {
            event("Launch failed", game: game.id, level: .error, metadata: Self.failureMetadata(error, stage: stage))
            let diagnosis = await diagnose(game: game.id, gameBuild: gameBuild, gameBuildID: gameBuildID, reason: .classify(error), attempted: attempted, allowRetry: previous == nil)
            if let context = contexts[game.id] {
                // hide() may have durably recorded more entries before throwing.
                if let persisted = try? await read(game: game.id), persisted.sessionID == context.session.sessionID { context.session = persisted }
                if let owned = context.ownedWrapper {
                    if !context.session.processes.contains(owned) { context.session.processes.append(owned) }
                    context.session.processGroupIDs = (context.session.processGroupIDs ?? []).union([owned.pid])
                }
                noteFailure(error, stage: stage, context: context)
                if context.ownedWrapper != nil, let executable = Self.executable(context.session) {
                    // A successful spawn is irreversible: retain ownership and
                    // defer its failure report until verified end and restore.
                    context.deferredFailure = Self.failure(error, stage: stage, log: context.displayLogURL,
                        unverified: unverified, diagnosis: diagnosis, hostsFileRedirects: hostsFileRedirects,
                        sessionID: context.session.sessionID, recordingAttemptID: recordingAttempt?.id)
                    await pending(context, reason: "Process state could not be confirmed")
                    await watch(game: game.id, executable: executable)
                } else {
                    context.hasEnded = true
                    await stopProxy(context)
                    // A failed read is not evidence that the snapshot is absent.
                    var confirmedMissing = false
                    if stage == .snapshot {
                        do { confirmedMissing = try await read(game: game.id) == nil } catch {}
                    }
                    if confirmedMissing {
                        recordingAttempt?.finish(reason: "startupFailure")
                        contexts[game.id] = nil; reservedGame = nil
                    }
                    else {
                        finishRecording(context)
                        _ = await restore(context)
                    }
                    await report(error, stage: stage, context: context, unverified: unverified, diagnosis: diagnosis)
                }
            } else {
                recordingAttempt?.append("launch failed during " + stage.rawValue)
                recordingAttempt?.finish(reason: "startupFailure")
                events.yield(.failed(Self.failure(error, stage: stage, log: recordingAttempt?.wineLogURL, unverified: unverified,
                    diagnosis: diagnosis, hostsFileRedirects: hostsFileRedirects, recordingAttemptID: recordingAttempt?.id))); events.finish()
                reservedGame = nil
            }
        }
    }

    private func watch(game: String, executable: String) async {
        guard let context = contexts[game] else { return }
        let watcher = SessionWatcher(runtimesRoot: paths.runtimes, inspector: inspector, runner: runner, clock: clock, now: now)
        let reaper = context.ownedWrapper.map { OwnedWrapperReaper(identity: $0) }
        let supervisionClock = clock
        let reaperClock = AnyLaunchClock(supervisionClock)
        defer { reaper?.continueReaping(clock: reaperClock) }
        while true {
            do {
                try await prepareRecoveredLog(context)
                if context.session.state == .running { await startQualificationMonitor(context) }
                let attempt = context.recordingAttempt, source = recordingEvents
                attempt?.startEvents(source)
                var watching = context.session
                watching.state = context.watchPhase
                context.recordingExitEstimate = try await watcher.watch(session: watching, executable: executable, ownedWrapper: context.ownedWrapper, ownedReaper: reaper,
                    childrenEnded: { try await self.fpsChildHasEnded(game: game) },
                    observedProcesses: { attempt?.observeProcesses($0, games: $1, at: $2, source: source) }) { processes in
                    try await self.observed(game: game, processes: processes)
                }
                context.hasEnded = true
                await checkpointPlayTimeEnd(context)
                context.fpsWorker?.cancel()
                context.endOutcome = context.ready ? "normal" : "before ready"
                if !context.ready { noteFailure(LauncherError.io("The game ended before a window appeared"), stage: .watch, context: context) }
                note(context, "process exit verified")
                finishRecording(context)
                context.continuation?.yield(.ended(normal: context.ready))
                await stopProxy(context)
                await persistVerifiedExit(context)
                _ = await restore(context)
                if let failure = context.deferredFailure {
                    context.continuation?.yield(.stage(.report)); context.continuation?.yield(.failed(failure)); context.continuation?.finish()
                } else if !context.ready {
                    let cause = await endCause(context)
                    await report(LauncherError.io("The game ended before a window appeared"), stage: .watch, context: context,
                        unverified: context.unverifiedBuild, cause: cause)
                } else { context.continuation?.yield(.stage(.report)); context.continuation?.finish() }
                return
            } catch SessionWatchError.startup {
                context.hasEnded = true
                context.fpsWorker?.cancel()
                context.endOutcome = "startup failure"
                noteFailure(LauncherError.io("The game did not start"), stage: .watch, context: context)
                finishRecording(context)
                context.continuation?.yield(.ended(normal: false)); await stopProxy(context)
                _ = await restore(context)
                if let failure = context.deferredFailure {
                    context.continuation?.yield(.stage(.report)); context.continuation?.yield(.failed(failure)); context.continuation?.finish()
                } else {
                    let cause = await endCause(context)
                    await report(LauncherError.io("The game did not start"), stage: .watch, context: context,
                        unverified: context.unverifiedBuild, cause: cause)
                }
                return
            } catch {
                // A failed write or incomplete scan cannot authorize restoration or
                // disconnect a potentially live game from its session proxy.
                note(context, "watch retry: process state unknown")
                await pending(context, reason: "Process state could not be confirmed")
                // Ownership is independent of observer cancellation. Even if an
                // internal task is cancelled, retry pacing must not busy-loop.
                await pauseBeforeSupervisionRetry()
            }
        }
    }

    private func persistVerifiedExit(_ context: Context) async {
        while true {
            context.session.state = .ending
            do {
                try await persist(context.session)
                return
            } catch {
                // Process verification is complete. Retry the durable snapshot
                // without inspecting processes again or keeping the recorder open.
                await pending(context, reason: "Launch recovery could not finish")
                await pauseBeforeSupervisionRetry()
            }
        }
    }

    private func pauseBeforeSupervisionRetry() async {
        let clock = clock
        _ = try? await Task.detached { try await clock.sleep(for: .seconds(1)) }.value
    }

    private func observed(game: String, processes: [ProcessIdentity]) async throws {
        guard let context = contexts[game] else { return }
        context.watchPhase = .running
        context.session.startupPending = false
        context.session.state = .running
        if processes.isEmpty {
            context.runningTimer = nil; context.lastConfirmedElapsed = .zero
        } else if let timer = context.runningTimer {
            context.session.reachedRunning = true
            let elapsed = timer()
            let interval = (elapsed - context.lastConfirmedElapsed).components
            let seconds = max(0, Double(interval.seconds) + Double(interval.attoseconds) / 1e18)
            context.session.confirmedRunningSeconds = min(31_536_000, (context.session.confirmedRunningSeconds ?? 0) + seconds)
            context.lastConfirmedElapsed = elapsed
        } else {
            context.session.reachedRunning = true
            let timerClock = clock
            let timer = AnyLaunchClock(timerClock)
            context.runningTimer = { timer.now }
        }
        if !processes.isEmpty { await checkpointPlayTimeLife(context) }
        context.session.processes = Array(Set(context.session.processes + processes)).sorted { $0.pid < $1.pid }
        try await persist(context.session)
        if !processes.isEmpty {
            enableRecoveredLog(context)
            await startQualificationMonitor(context)
        }
        if !context.runningAnnounced, let process = processes.sorted(by: { $0.pid < $1.pid }).first {
            context.runningAnnounced = true
            note(context, "game process detected: pid \(process.pid)")
            event("Game running", game: game, metadata: ["pid": String(process.pid), "playID": PlayTimeStore.playID(for: context.session.sessionID)])
            context.continuation?.yield(.running)
        }
        if !processes.isEmpty { try await startFpsInjector(context) }
    }

    private func checkpointPlayTimeLife(_ context: Context) async {
        context.observedGameInProcess = true
        guard context.session.verifiedEndedAt == nil else { return }
        context.lifeObservationRevision &+= 1
        let revision = context.lifeObservationRevision, date = now(), readInstant = playTimeInstant
        let instant = try? await BlockingIO.run { try readInstant() }
        guard contexts[context.session.game] === context, !context.hasEnded,
            context.session.verifiedEndedAt == nil, context.lifeObservationRevision == revision else { return }
        let monotonic = instant.flatMap { value in
            value.bootSessionUUID == context.session.bootSessionUUID && value.seconds.isFinite && value.seconds >= 0 ? value.seconds : nil
        }
        if let monotonic, let previous = context.session.lastLifeMonotonicSeconds, monotonic < previous { return }
        if context.session.runningSince == nil {
            context.session.runningSince = date
            context.session.runningMonotonicSeconds = monotonic
        }
        context.session.lastLifeAt = date
        context.session.lastLifeMonotonicSeconds = monotonic
    }

    private func checkpointPlayTimeEnd(_ context: Context) async {
        guard context.session.verifiedEndedAt == nil else { return }
        let session = context.session, readInstant = playTimeInstant
        let observed = context.observedGameInProcess
        let end = now()
        let seconds: Double?
        if observed {
            let instant = try? await BlockingIO.run { try readInstant() }
            if let start = session.runningMonotonicSeconds, let instant,
                instant.bootSessionUUID == session.bootSessionUUID,
                instant.seconds.isFinite, instant.seconds >= start {
                seconds = instant.seconds - start
            } else { seconds = nil }
        } else {
            var evidence = max(session.supervisedPlaySeconds ?? 0, session.confirmedRunningSeconds ?? 0)
            if let start = session.runningMonotonicSeconds, let last = session.lastLifeMonotonicSeconds, last >= start {
                evidence = max(evidence, last - start)
            } else if let start = session.runningSince, let last = session.lastLifeAt, last <= end {
                evidence = max(evidence, last.timeIntervalSince(start))
            }
            if let start = session.runningSince, let modified = session.sessionLogEvidenceAt, modified <= end {
                evidence = max(evidence, modified.timeIntervalSince(start))
            }
            seconds = min(evidence, PlayTimeStore.recoveryWindowSeconds)
        }
        context.session.verifiedEndedAt = end
        context.session.playTimeEndRecovered = !observed
        context.session.supervisedPlaySeconds = seconds
    }

    private func prepareRecoveredLog(_ context: Context) async throws {
        guard context.lifecycleLog == nil, !context.recoveredLogEvidenceReady,
            context.session.sessionLogURL != nil || (context.session.recording != nil && context.recordingAttempt == nil) else { return }
        var snapshot = context.session
        if snapshot.sessionLogEvidenceCaptured != true {
            let paths = paths, evidence = snapshot, discoveredAt = now()
            let modified = try await BlockingIO.run {
                let ordinary = evidence.sessionLogURL.flatMap {
                    try? SessionLog.lastModificationDate(paths: paths, game: evidence.game, url: $0)
                }
                let recording = evidence.recording.flatMap {
                    try? RecordingStore(paths: paths).lastModificationDate(name: $0, game: evidence.game,
                        boot: evidence.bootSessionUUID, since: evidence.runningSince, through: discoveredAt)
                }
                return [ordinary, recording].compactMap { $0 }.filter { $0 <= discoveredAt }.max()
            }
            snapshot.sessionLogEvidenceAt = modified
            snapshot.sessionLogEvidenceCaptured = true
            // Retain the first read through failed or uncertain publication.
            // Readiness remains false until the checkpoint is durably saved.
            context.session.sessionLogEvidenceAt = snapshot.sessionLogEvidenceAt
            context.session.sessionLogEvidenceCaptured = true
        }
        // Re-publish even an existing marker before either recovered writer can
        // change file dates. Maintenance independently honors the live journal.
        try await persist(snapshot)
        context.session = snapshot
        context.recoveredLogEvidenceReady = true
        enableRecoveredLog(context)
        if let name = snapshot.recording, context.recordingAttempt == nil {
            context.recordingAttempt = resumeRecording(name: name, game: snapshot.game)
            context.recordingAttempt?.append(LaunchRecorder.reattachmentGap)
        }
    }

    private func enableRecoveredLog(_ context: Context) {
        guard context.recoveredLogEvidenceReady, context.lifecycleLog == nil, let url = context.session.sessionLogURL,
            url.deletingLastPathComponent().standardizedFileURL == paths.logs.standardizedFileURL,
            LaunchLogFiles.parseName(url.lastPathComponent)?.game == context.session.game else { return }
        let log = SessionLifecycleLog(recovering: url, ticker: ClockSessionLogTicker(clock: clock))
        context.lifecycleLog = log
        sessionLogWriter.post(.cap(log), bytes: 0)
    }

    private enum Sampling { case qualification, recording }

    private func startQualificationMonitor(_ context: Context) async {
        guard context.qualificationTask == nil, !context.hasEnded,
            (context.session.confirmedRunningSeconds ?? 0) < 120 || context.session.recording != nil else { return }
        let session = context.session
        let sampleClock = clock
        context.qualificationTask = Task { [weak self] in
            var mode = Sampling.qualification
            while !Task.isCancelled {
                do { try await sampleClock.sleep(for: mode == .qualification ? .seconds(5) : .seconds(15)) }
                catch { return }
                guard let next = await self?.sampleProcesses(game: session.game, sessionID: session.sessionID,
                    mode: mode) else { return }
                mode = next
            }
        }
    }

    private func sampleProcesses(game: String, sessionID: UUID, mode: Sampling) async -> Sampling? {
        guard let context = contexts[game], context.session.sessionID == sessionID, !context.hasEnded,
            context.session.state == .running, let executable = Self.executable(context.session) else { return nil }
        let qualifying = mode == .qualification && (context.session.confirmedRunningSeconds ?? 0) < 120
        let recording = context.session.recording != nil && context.recordingAttempt?.activeRecorder?.isCapturing == true
        guard qualifying || recording else { return nil }
        let session = context.session, inspector = inspector, root = paths.runtimes
        let name = executable.replacingOccurrences(of: "\\", with: "/").split(separator: "/").last.map { $0.lowercased() } ?? ""
        do {
            let observedAt = now()
            let processes = try await BlockingIO.run {
                let matches = try inspector.processes(environmentContains: "WINEPREFIX", value: session.prefix.path,
                    scope: session.inspectionScope(runtimesRoot: root))
                return session.recording == nil ? matches : RecordingEvents.eligible(matches, session: session, runtimes: root)
            }
            guard contexts[game] === context, !context.hasEnded, !Task.isCancelled else { return nil }
            let games = processes.filter { SessionWatcher.isGame($0, name: name) }.map(\.identity)
            context.recordingAttempt?.observeProcesses(processes, games: games, at: observedAt, source: recordingEvents)
            // Keep recording while wineserver -w is blocked. These later
            // observations do not publish game identities or add play time.
            guard qualifying else { return .recording }
            guard !games.isEmpty else {
                context.runningTimer = nil; context.lastConfirmedElapsed = .zero
                return recording ? .recording : nil
            }
            try await observed(game: game, processes: games)
            return .qualification
        } catch {
            if qualifying { context.runningTimer = nil; context.lastConfirmedElapsed = .zero }
            return recording ? .recording : nil
        }
    }


    private func startFpsInjector(_ context: Context) async throws {
        guard let command = context.fpsInjector, !context.fpsAttempted, !context.hasEnded else { return }
        context.fpsAttempted = true
        let spawner = spawner, output = childOutput(context)
        let identity: ProcessIdentity
        do {
            identity = try await BlockingIO.run {
                let fs = try ContainedFileSystem(root: command.currentDirectory).pinRoot()
                for path in [GenshinFps.injectorPath, GenshinFps.stubPath] {
                    guard try fs.itemType(at: path) == .regularFile else { throw LauncherError.io("FPS helper files unavailable") }
                }
                return try spawner.spawn(command.executable, arguments: command.arguments, environment: command.environment,
                    currentDirectory: command.currentDirectory, output: output)
            }
        } catch { fpsUnavailable(context, reason: "startupFailed"); return }
        let child = OwnedSessionChild(identity: identity, read: fpsInjectorStatus)
        context.fpsChild = child
        context.session.processes = Array(Set(context.session.processes + [identity])).sorted { $0.pid < $1.pid }
        context.session.processGroupIDs = (context.session.processGroupIDs ?? []).union([identity.pid])
        // The child is irrevocably ours even if this journal write fails.
        // Retain its reaper and let the normal watch/recovery retry own durability.
        do { try await persist(context.session) }
        catch { context.fpsWorker = Task { await self.watchFpsInjector(context, child: child) }; throw error }
        context.fpsWorker = Task { await self.watchFpsInjector(context, child: child) }
        event("FPS injector started", game: context.session.game)
    }

    private func fpsChildHasEnded(game: String) async throws -> Bool {
        guard let child = contexts[game]?.fpsChild else { return true }
        if case .exited = try await child.poll() { return true }
        return false
    }

    private func watchFpsInjector(_ context: Context, child: OwnedSessionChild) async {
        var reportedUncertainty = false
        while !Task.isCancelled && !context.hasEnded {
            do {
                if case .exited(let code) = try await child.poll() {
                    if code != 0 {
                        let inspector = inspector, session = context.session
                        let scope = session.inspectionScope(runtimesRoot: paths.runtimes)
                        let name = Self.executable(session)?.lowercased() ?? ""
                        let liveGame = try await BlockingIO.run {
                            try inspector.processes(environmentContains: "WINEPREFIX", value: session.prefix.path, scope: scope)
                                .contains { SessionWatcher.isGame($0, name: name) }
                        }
                        if liveGame, !context.hasEnded, contexts[session.game] === context {
                            fpsUnavailable(context, reason: code == nil ? "exitStatusUnavailable" : "injectorExit", code: code)
                        }
                    }
                    return
                }
            } catch {
                guard !Task.isCancelled && !context.hasEnded else { return }
                if !reportedUncertainty {
                    event("FPS injector observation deferred", game: context.session.game, metadata: ["reason": "inspectionUnavailable"])
                    reportedUncertainty = true
                }
            }
            do { try await clock.sleep(for: .seconds(1)) } catch { return }
        }
    }

    private func fpsUnavailable(_ context: Context, reason: String, code: Int32? = nil) {
        guard !context.hasEnded else { return }
        context.continuation?.yield(.note(.fpsUnlockUnavailable))
        var fields = ["reason": reason]
        if let code { fields["exitCode"] = String(code) }
        event("FPS unlock unavailable", game: context.session.game, level: .warning, metadata: fields)
        note(context, "FPS unlock unavailable: " + reason + (code.map { " exitCode=\($0)" } ?? ""))
    }

    private func finishRecording(_ context: Context) {
        let reason = context.endOutcome == "normal" ? "ended" : context.endOutcome
        context.recordingAttempt?.finish(reason: reason, at: context.session.verifiedEndedAt,
            playSeconds: context.session.supervisedPlaySeconds, estimatedExit: context.recordingExitEstimate)
        // The writer keeps its own claim through finalization. The journal
        // still protects this recording from maintenance and Storage removal.
        context.recordingPin = nil
    }

    private func restore(_ context: Context) async -> RestoreOutcome {
        do { try await verifiedEnd(context) }
        catch {
            await pending(context, reason: "Launch recovery could not finish")
            return .pending(reason: "Launch recovery could not finish")
        }
        context.restoreEntryCount = max(context.restoreEntryCount, context.session.hides.count)
        note(context, "stage restore")
        context.continuation?.yield(.stage(.restore))
        let paths = paths, journalFileOps = journalFileOps, beforeJournalRead = beforeJournalRead, hideHooks = hideHooks, keepsFileIdentity = keepsFileIdentity
        if context.finalization == nil {
            let original = context.session
            do {
                let (session, outcome) = try await BlockingIO.run {
                    var snapshot = original
                    let journal = LaunchJournal(paths: paths, fileOps: journalFileOps, sessionOwned: true, beforeRead: beforeJournalRead)
                    let outcome = try HiddenFiles(hooks: hideHooks, keepsFileIdentity: keepsFileIdentity).restore(session: &snapshot, journal: journal, retainResolvedJournal: true)
                    return (snapshot, outcome)
                }
                context.session = session
                if Self.resolved(outcome, session: session) {
                    context.finalization = (session, outcome)
                } else {
                    restored(context, outcome: outcome)
                    context.continuation?.yield(.restored(outcome))
                    // Recovery can produce more lifecycle lines on a later retry.
                    if let log = context.lifecycleLog { sessionLogWriter.post(.cap(log), bytes: 0) }
                    return outcome
                }
            } catch {
                let outcome = RestoreOutcome.pending(reason: "Launch recovery could not finish")
                restored(context, outcome: outcome)
                await pending(context, reason: "Launch recovery could not finish")
                return outcome
            }
        }
        guard let (session, outcome) = context.finalization else { preconditionFailure("Missing restore finalization") }
        do {
            try await recordPlayTime(session)
            try await BlockingIO.run {
                if case .conflict(let movedTo) = outcome {
                    try RecoveryNoticeStore(paths: paths).record(RecoveryNotice(id: session.sessionID, game: session.game,
                        movedTo: movedTo, recoveryRoot: session.recoveryLocation?.root))
                }
                // Publish notification first. Deletion always syncs the parent,
                // including a retry after unlink succeeded but its fsync failed.
                hideHooks.reach(.beforeJournalDelete)
                try LaunchJournal(paths: paths, fileOps: journalFileOps, sessionOwned: true, beforeRead: beforeJournalRead).delete(game: session.game)
                hideHooks.reach(.afterJournalDelete)
            }
        } catch {
            // Do not persist pending over a resolved journal, or discard our
            // completed snapshot when the journal has already been unlinked.
            context.session.state = .recoveryPending
            let outcome = RestoreOutcome.pending(reason: "Launch recovery could not finish")
            restored(context, outcome: outcome)
            context.continuation?.yield(.restored(outcome))
            return outcome
        }
        context.session = session
        context.finalization = nil
        restored(context, outcome: outcome)
        context.continuation?.yield(.restored(outcome))
        if let log = context.lifecycleLog { sessionLogWriter.post(.finish(log), bytes: 0) }
        if Self.resolved(outcome, session: session) {
            contexts[session.game] = nil
            if reservedGame == session.game && supervision[session.game] == nil { reservedGame = nil }
            if session.recording != nil { scheduleRecordingMaintenance() }
        }
        return outcome
    }

    public func recordingActivity(game: String) -> LaunchRecordingActivity? {
        guard let context = contexts[game], !context.hasEnded, let recorder = context.recordingAttempt?.activeRecorder,
            context.session.recording == recorder.name else { return nil }
        return recorder.activity
    }

    /// Bind the menu action to the recording visible when the user clicked.
    public func markRecording(game: String, name: String) -> Bool {
        guard let context = contexts[game], !context.hasEnded, context.session.recording == name,
            let recorder = context.recordingAttempt?.activeRecorder, recorder.name == name else { return false }
        return recorder.mark()
    }

    public func canCaptureFreeze(game: String) -> Bool {
        guard let context = contexts[game], !context.hasEnded, let recorder = context.recordingAttempt?.activeRecorder,
            context.session.recording == recorder.name else { return false }
        return recorder.canCaptureFreeze
    }

    public func captureFreeze(game: String) async throws -> FreezeCaptureResult {
        guard canCaptureFreeze(game: game), let context = contexts[game],
            let recorder = context.recordingAttempt?.activeRecorder, let executable = Self.executable(context.session) else {
            throw FreezeCapture.unavailable
        }
        let session = context.session, inspector = inspector, root = paths.runtimes
        let name = Self.executableLeaf(executable), now = now
        defer { if !recorder.isCapturing { scheduleRecordingMaintenance() } }
        return try await recorder.captureFreeze(using: FreezeCapture(runner: freezeRunner), scan: {
            let observedAt = now()
            let matches = try inspector.processes(environmentContains: "WINEPREFIX", value: session.prefix.path,
                scope: session.inspectionScope(runtimesRoot: root))
            let processes = RecordingEvents.eligible(matches, session: session, runtimes: root)
            let game = processes.filter { SessionWatcher.isGame($0, name: name) }.map(\.identity)
            recorder.observeProcesses(processes, games: game, at: observedAt)
            return (processes.map(\.identity), Set(game))
        }, isAlive: inspector.isAlive)
    }

    private func childOutput(_ context: Context) -> ProcessOutput {
        if let recorder = context.spawnRecorder { return recorder.isCapturing ? recorder.output : .discard }
        return context.log?.processOutput ?? .discard
    }

    private func startRecording(game: String, settings: DebugModeSettings,
        events: AsyncStream<LaunchEvent>.Continuation) -> LaunchRecordingAttempt {
        let paths = paths, clock = clock, now = now, disk = recordingDisk, instant = playTimeInstant
        let didPrepare = didPrepareRecording
        let notice = LaunchRecordingAttempt.Notice(log: eventLog, game: game)
        let attempt = beginRecordingWork(notice, game: game)
        Task.detached(priority: .utility) { [weak self] in
            let recorder: LaunchRecorder?
            do {
                recorder = try await BlockingIO.run {
                    let time = now(), monotonic = try instant()
                    let milliseconds = (monotonic.seconds * 1000).rounded(.down)
                    let wineTick = milliseconds.truncatingRemainder(dividingBy: Double(UInt64(1) << 32))
                    return try LaunchRecorder.start(paths: paths, game: game, settings: settings,
                        startedAt: time, bootSessionUUID: monotonic.bootSessionUUID,
                        uptimeOffset: time.timeIntervalSince1970 - wineTick / 1000, disk: disk, clock: clock,
                        now: now, failure: { reason in
                            notice.post(reason)
                            events.yield(.recordingChanged)
                        })
                }
            } catch {
                notice.post("startFailed")
                recorder = nil
            }
            attempt.opened(recorder)
            didPrepare(recorder)
            await recorder?.waitUntilFinished()
            await self?.recordingSettled(attempt.id, game: game, name: recorder?.name)
        }
        return attempt
    }

    private func resumeRecording(name: String, game: String) -> LaunchRecordingAttempt {
        let paths = paths, clock = clock, now = now, disk = recordingDisk, didPrepare = didPrepareRecording
        let notice = LaunchRecordingAttempt.Notice(log: eventLog, game: game)
        let attempt = beginRecordingWork(notice, game: game)
        pendingRecordingResumes.insert(name)
        Task.detached(priority: .utility) { [weak self] in
            let recorder: LaunchRecorder?
            do {
                recorder = try await BlockingIO.run {
                    try LaunchRecorder.resume(store: RecordingStore(paths: paths), name: name, game: game, clock: clock,
                        disk: disk, now: now, failure: { notice.post($0) })
                }
            } catch {
                notice.post("resumeFailed")
                recorder = nil
            }
            attempt.opened(recorder)
            didPrepare(recorder)
            await self?.recordingResumeSettled(name)
            await recorder?.waitUntilFinished()
            await self?.recordingSettled(attempt.id, game: game, name: recorder?.name)
        }
        return attempt
    }

    private func beginRecordingWork(_ notice: LaunchRecordingAttempt.Notice, game: String) -> LaunchRecordingAttempt {
        let attempt = LaunchRecordingAttempt(notice: notice, now: now)
        recordingWork[attempt.id] = game
        latestRecordingAttempt[game] = attempt.id
        completedRecordingAttempts[game] = nil
        publishRecordingUpdate()
        return attempt
    }

    private func recordingSettled(_ attempt: UUID, game: String, name: String?) {
        recordingWork[attempt] = nil
        if let name, latestRecordingAttempt[game] == attempt {
            completedRecordingAttempts[game] = .init(attemptID: attempt, name: name)
        }
        publishRecordingUpdate(inventoryChanged: true)
        scheduleRecordingMaintenance()
    }

    public func recordingUpdates() -> AsyncStream<LaunchRecordingUpdate> {
        let id = UUID()
        let pair = AsyncStream.makeStream(of: LaunchRecordingUpdate.self, bufferingPolicy: .bufferingNewest(1))
        recordingObservers[id] = pair.continuation
        pair.continuation.onTermination = { [weak self] _ in
            Task { await self?.removeRecordingObserver(id) }
        }
        pair.continuation.yield(recordingUpdate)
        return pair.stream
    }

    private var recordingUpdate: LaunchRecordingUpdate {
        .init(pending: Set(recordingWork.values), completed: completedRecordingAttempts, revision: recordingRevision)
    }

    private func removeRecordingObserver(_ id: UUID) { recordingObservers[id] = nil }

    private func publishRecordingUpdate(inventoryChanged: Bool = false) {
        if inventoryChanged { recordingRevision &+= 1 }
        let update = recordingUpdate
        for observer in recordingObservers.values { observer.yield(update) }
    }

    private func recordingResumeSettled(_ name: String) {
        pendingRecordingResumes.remove(name)
        scheduleRecordingMaintenance()
    }

    private func scheduleRecordingMaintenance() {
        let paths = paths, log = eventLog, unresolved = unresolvedStartup, now = now, collectors = recordingCollectors
        let owned = Set(contexts.values.compactMap { $0.session.recording }).union(pendingRecordingResumes)
        Task.detached(priority: .background) { [weak self] in
            do {
                try await BlockingIO.$quality.withValue(.background) {
                    try await BlockingIO.run {
                        let fs = try ContainedFileSystem(root: paths.root)
                        guard try fs.itemType(at: RecordingStore.root, allowingLeafSymlink: true) == .directory else { return }
                        let store = RecordingStore(paths: paths)
                        let journal = LaunchJournal(paths: paths)
                        var running = owned, exclusions = unresolved
                        for game in Recipes.games {
                            do {
                                if let name = try journal.read(game: game)?.recording { running.insert(name) }
                            } catch { exclusions.insert(game) }
                        }
                        try await store.maintain(finalize: true, running: running, excludingGames: exclusions,
                            now: now(), collectors: collectors)
                    }
                }
            } catch {
                log.post(.warning, "recording", "Recording maintenance unavailable", metadata: ["reason": "maintenanceFailed"])
            }
            await self?.publishRecordingUpdate(inventoryChanged: true)
        }
    }

    private func event(_ message: String, game: String, level: EventLog.Level = .info, metadata: [String: String] = [:]) {
        var metadata = metadata
        metadata["game"] = Recipes.recipe(for: game) == nil ? "unknown" : game
        eventLog.post(level, "launch", message, metadata: metadata)
    }

    private func verifiedEnd(_ context: Context) async throws {
        guard context.hasEnded else { return }
        if let qualification = context.qualificationTask {
            qualification.cancel(); await qualification.value; context.qualificationTask = nil
        }
        let normal = ["normal", "while MacGacha was closed"].contains(context.endOutcome) && context.deferredFailure == nil
        if context.session.verifiedEndedAt == nil {
            await checkpointPlayTimeEnd(context)
            try await persist(context.session)
        }
        var frozen = true
        do {
            let paths = paths, session = context.session, log = eventLog
            frozen = try await BlockingIO.run { try LaunchHistoryStore(paths: paths, log: log).recordAndCheckFreeze(session, normal: normal) }
        } catch { event("Launch history recording unavailable", game: context.session.game, level: .warning) }
        if !frozen, context.session.qualifiesSuccessfulLaunch(normal: normal) {
            let paths = paths, session = context.session
            do {
                try await BlockingIO.run {
                    try RuntimeAutomaticUpdateStore(paths: paths).recordVerifiedSession(bundleID: session.bundleID,
                        componentIDs: session.componentIDs, confirmedRunningSeconds: session.confirmedRunningSeconds ?? 0, sessionID: session.sessionID)
                    // The user may have reported a freeze since the check above.
                    if try LaunchHistoryStore(paths: paths).isFrozen(game: session.game, sessionID: session.sessionID) {
                        try RuntimeAutomaticUpdateStore(paths: paths).revokeQualification(sessionID: session.sessionID)
                    }
                }
            } catch {
                // Cleanup proof is optional. Failure keeps the previous runtime,
                // never the user's game files or launch recovery ownership.
                event("Automatic cleanup proof unavailable", game: session.game, level: .warning)
            }
        }
        // This checkpoint remains in the journal until accounting and file recovery
        // both finish. A crash cannot replace the interval with a later detection.
        do { try await recordPlayTime(context.session) }
        catch { event("Play time recording deferred", game: context.session.game, level: .warning) }
        if context.session.endLogged == true {
            enableRecoveredLog(context)
            return
        }
        var snapshot = context.session
        snapshot.endLogged = true
        snapshot.startupPending = false
        // Durable before enqueue: a crash may lose a best-effort line, but must
        // never produce another end notification on the next recovery attempt.
        try await persist(snapshot)
        context.session.endLogged = true
        enableRecoveredLog(context)
        let outcome = context.endOutcome
        note(context, outcome == "while MacGacha was closed"
            ? "Session ended while MacGacha was closed" : "session ended: \(outcome)")
        let seconds = PlayTimeStore.creditedSeconds(runningSince: context.session.runningSince,
            endedAt: context.session.verifiedEndedAt ?? now(), recovered: context.session.playTimeEndRecovered ?? true,
            supervisedSeconds: context.session.supervisedPlaySeconds) ?? 0
        event("Session ended", game: context.session.game, metadata: ["outcome": outcome,
            "playID": PlayTimeStore.playID(for: context.session.sessionID), "playSeconds": String(seconds)])
    }

    private func recordPlayTime(_ session: LaunchSession) async throws {
        guard let end = session.verifiedEndedAt, session.runningSince != nil else { return }
        let paths = paths
        try await BlockingIO.run {
            try PlayTimeStore(paths: paths).record(sessionID: session.sessionID, game: session.game,
                runningSince: session.runningSince, endedAt: end, recovered: session.playTimeEndRecovered ?? true,
                supervisedSeconds: session.supervisedPlaySeconds)
        }
    }

    private func restored(_ context: Context, outcome: RestoreOutcome) {
        let name: String, conflicts: Int
        switch outcome {
        case .clean: name = "clean"; conflicts = 0
        case .pending: name = "pending"; conflicts = 0
        case .conflict(let movedTo): name = "conflict"; conflicts = movedTo.count
        }
        let remaining = context.session.hides.count
        let resolved = max(0, context.restoreEntryCount - remaining)
        note(context, "restore outcome: \(name) resolved=\(resolved) pending=\(remaining) conflicts=\(conflicts)")
        event("Restore outcome", game: context.session.game, metadata: ["outcome": name,
            "resolved": String(resolved), "pending": String(remaining), "conflicts": String(conflicts)])
    }

    private func note(_ context: Context, _ line: String) {
        context.recordingAttempt?.append(line)
        guard let log = context.lifecycleLog else { return }
        sessionLogWriter.post(.line(log, line), bytes: line.utf8.count)
    }
    private func pending(_ context: Context, reason: String) async {
        // Never replace durable hide ownership with an older caller snapshot.
        // If reading fails, retain the journal byte-for-byte and only update our
        // in-memory status; the next supervision/guard attempt reads it again.
        do {
            if var persisted = try await read(game: context.session.game), persisted.sessionID == context.session.sessionID {
                // Spawned children stay ours even when their first journal write failed.
                for owned in [context.ownedWrapper, context.fpsChild?.identity].compactMap({ $0 }) {
                    if !persisted.processes.contains(owned) { persisted.processes.append(owned) }
                    persisted.processGroupIDs = (persisted.processGroupIDs ?? []).union([owned.pid])
                }
                // Durable hide ownership wins, but a failed first checkpoint must
                // not discard the running/end observations already made here.
                if persisted.sessionLogEvidenceCaptured != true, context.session.sessionLogEvidenceCaptured == true {
                    persisted.sessionLogEvidenceCaptured = true
                    persisted.sessionLogEvidenceAt = context.session.sessionLogEvidenceAt
                }
                persisted.runningSince = persisted.runningSince ?? context.session.runningSince
                persisted.runningMonotonicSeconds = persisted.runningMonotonicSeconds ?? context.session.runningMonotonicSeconds
                if let last = context.session.lastLifeAt {
                    persisted.lastLifeAt = last
                    persisted.lastLifeMonotonicSeconds = context.session.lastLifeMonotonicSeconds
                }
                persisted.reachedRunning = context.session.reachedRunning ?? persisted.reachedRunning
                persisted.reachedReady = context.session.reachedReady ?? persisted.reachedReady
                if persisted.verifiedEndedAt == nil {
                    persisted.verifiedEndedAt = context.session.verifiedEndedAt
                    persisted.playTimeEndRecovered = context.session.playTimeEndRecovered
                    persisted.supervisedPlaySeconds = context.session.supervisedPlaySeconds
                }
                persisted.state = .recoveryPending
                persisted.startupPending = !context.hasEnded && context.watchPhase == .spawning
                try await persist(persisted)
                context.session = persisted
            }
        } catch {}
        context.session.state = .recoveryPending
        context.continuation?.yield(.restored(.pending(reason: reason)))
    }
    private func stopProxy(_ context: Context) async { await context.proxy?.stop(); context.proxy = nil }
    private func persist(_ session: LaunchSession) async throws {
        let paths = paths, journalFileOps = journalFileOps, beforeJournalRead = beforeJournalRead
        try await BlockingIO.run {
            let journal = LaunchJournal(paths: paths, fileOps: journalFileOps, sessionOwned: true, beforeRead: beforeJournalRead)
            if let prior = try journal.read(game: session.game), prior.sessionID == session.sessionID {
                guard prior.hides.allSatisfy({ durable in session.hides.contains { $0.path == durable.path } }) else {
                    throw LauncherError.io("Refusing to replace newer launch recovery ownership")
                }
            }
            try journal.write(session)
        }
    }
    private func read(game: String) async throws -> LaunchSession? {
        try await beforeRecoveryRead()
        let paths = paths, journalFileOps = journalFileOps, beforeJournalRead = beforeJournalRead
        return try await BlockingIO.run { try LaunchJournal(paths: paths, fileOps: journalFileOps, beforeRead: beforeJournalRead).read(game: game) }
    }
    private func report(_ error: any Error, stage: LaunchStage, context: Context, unverified: Bool, cause: LaunchFailureCause? = nil, diagnosis: LaunchDiagnosis? = nil) async {
        let diagnosis = if let diagnosis { diagnosis } else {
            await diagnose(game: context.session.game, gameBuild: context.session.configuration?.gameBuild ?? "unknown",
                gameBuildID: context.session.configuration?.gameBuildID, reason: cause?.diagnosisReason ?? .classify(error), attempted: context.session.configuration,
                allowRetry: context.session.historyRetry != true)
        }
        if stage == .watch {
            var metadata = Self.failureMetadata(error, stage: stage)
            metadata["cause"] = cause?.rawValue
            event("Launch failed", game: context.session.game, level: .error, metadata: metadata)
        }
        context.continuation?.yield(.stage(.report))
        context.continuation?.yield(.failed(Self.failure(error, stage: stage, log: context.displayLogURL,
            unverified: unverified, cause: cause, diagnosis: diagnosis, hostsFileRedirects: context.hostsFileRedirects,
            sessionID: context.session.sessionID, recordingAttemptID: context.recordingAttempt?.id)))
        context.continuation?.finish(); context.continuation = nil
    }
    /// Preflight redirects can explain a startup network failure once the driver log confirms it.
    private func endCause(_ context: Context) async -> LaunchFailureCause? {
        let session = context.session
        let found = (try? await BlockingIO.run {
            AntiCheatDriverError.occurred(installRoot: session.installRoot, identity: session.installIdentity, since: session.createdAt)
        }) ?? false
        guard found else { return nil }
        note(context, "anti-cheat driver failed at startup")
        guard let game = GameDefinition.find(session.game),
              context.hostsFileRedirects?.hasMatch(for: game.family) == true else { return .antiCheatOffline }
        return .hostsFileRedirect
    }
    private static func failureMetadata(_ error: any Error, stage: LaunchStage) -> [String: String] {
        let failure = error as? LauncherError ?? (error is CancellationError ? .cancelled : .io(""))
        var fields = ["stage": stage.rawValue, "case": failure.logCase]
        fields["reason"] = failure.logReason
        return fields
    }
    private func noteFailure(_ error: any Error, stage: LaunchStage, context: Context) {
        let fields = Self.failureMetadata(error, stage: stage)
        note(context, "failed \(stage.rawValue) case=\(fields["case", default: "io"])" + (fields["reason"].map { " reason=\($0)" } ?? ""))
    }
    private static func failure(_ error: any Error, stage: LaunchStage, log: URL?, unverified: Bool, cause: LaunchFailureCause? = nil, diagnosis: LaunchDiagnosis? = nil,
        hostsFileRedirects: HostsFileRedirects? = nil, sessionID: UUID? = nil, recordingAttemptID: UUID? = nil) -> LaunchFailure {
        LaunchFailure(stage: stage, message: String(localized: "Launch failed during \(stage.rawValue)."), logURL: log,
            unverifiedBuild: unverified, cause: cause, diagnosis: diagnosis, hostsFileRedirects: hostsFileRedirects, sessionID: sessionID, recordingAttemptID: recordingAttemptID)
    }
    private static func name(_ game: String) -> String {
        guard let definition = GameDefinition.find(game) else { return "A game" }
        return switch definition.family {
        case .honkaiImpact:
            definition.region == .global
                ? String(localized: "Honkai Impact 3rd", comment: "Official name of the Honkai Impact 3rd Global edition")
                : definition.gameApplicationName
        case .petitPlanet:
            definition.gameApplicationName
        case .genshin, .starrail, .zzz:
            definition.defaultInstallDirectoryName
        }
    }

    /// Startup recovery reads only durable snapshots. No proxy is recreated:
    /// surviving games keep the old, unavailable proxy endpoint (Option A).
    public func reattachAll() async -> [String: LaunchSession] {
        await reattachAll(recoveryGame: nil)
    }

    public func reattachStartup() async -> LaunchStartupResult {
        let sessions = await reattachAll()
        scheduleRecordingMaintenance()
        return LaunchStartupResult(sessions: sessions, unresolved: unresolvedStartup)
    }

    private func reattachAll(recoveryGame: String?) async -> [String: LaunchSession] {
        guard !recovering else { return contexts.mapValues(\.session) }
        recovering = true
        defer { recovering = false }
        for game in Recipes.games where contexts[game] == nil && (!guardRecoveries.contains(game) || recoveryGame == game) {
            do {
                guard try await read(game: game) != nil else { unresolvedStartup.remove(game); continue }
                let paths = paths, journalFileOps = journalFileOps, beforeJournalRead = beforeJournalRead
                let owned = try await BlockingIO.run { () throws -> (LaunchSession, SessionLock, RuntimePin)? in
                    let lock = try SessionLock.acquire(paths: paths, game: game)
                    // Discovery precedes exclusion. Another launcher may have
                    // finalized or replaced that journal while we awaited it.
                    let journal = LaunchJournal(paths: paths, fileOps: journalFileOps, beforeRead: beforeJournalRead)
                    guard let current = try journal.read(game: game) else { return nil }
                    let pin = try RuntimePin.pin(paths: paths, componentIDs: current.componentIDs)
                    return (current, lock, pin)
                }
                guard let (snapshot, lock, pin) = owned else { unresolvedStartup.remove(game); continue }
                let context = Context(session: snapshot, lock: lock, pin: pin)
                contexts[game] = context
                unresolvedStartup.remove(game)
                // Capture once before capping every recovered log, including
                // helper-only and uncertain process states.
                do {
                    try await prepareRecoveredLog(context)
                    // Spawning without identities may precede a delayed Wine
                    // wrapper. Only startup's complete absence grace can end it.
                    let attempt = context.recordingAttempt, source = recordingEvents
                    let present = try await presence(snapshot) {
                        attempt?.observeProcesses($0, games: $1, at: $2, source: source)
                    }
                    if present.gameRunning {
                        await checkpointPlayTimeLife(context)
                        try await persist(context.session)
                        enableRecoveredLog(context)
                    }
                    let starting = snapshot.state == .spawning || snapshot.startupPending == true || present.alive
                    if starting {
                        guard let executable = Self.executable(snapshot) else {
                            await pending(context, reason: "The snapshot's executable could not be confirmed"); continue
                        }
                        let task = Task {
                            await self.watch(game: game, executable: executable)
                            self.finishedSupervision(game: game)
                        }
                        context.worker = task; supervision[game] = task
                    } else {
                        context.hasEnded = true
                        await checkpointPlayTimeEnd(context)
                        finishRecording(context)
                        _ = await restore(context)
                    }
                } catch {
                    await pending(context, reason: "Process state could not be confirmed")
                    if let executable = Self.executable(snapshot) {
                        let task = Task {
                            await self.watch(game: game, executable: executable)
                            self.finishedSupervision(game: game)
                        }
                        context.worker = task; supervision[game] = task
                    }
                }
            } catch { unresolvedStartup.insert(game) }
        }
        return contexts.mapValues(\.session)
    }

    private func finishedSupervision(game: String) {
        supervision[game] = nil
        if contexts[game] == nil, reservedGame == game { reservedGame = nil }
    }

    private func alive(_ session: LaunchSession) async throws -> Bool {
        try await presence(session).alive
    }

    private func presence(_ session: LaunchSession,
        observed: (@Sendable ([InspectedProcess], [ProcessIdentity], Date) -> Void)? = nil) async throws
        -> (alive: Bool, gameRunning: Bool) {
        let inspector = inspector, runtimes = paths.runtimes
        let scope = session.inspectionScope(runtimesRoot: runtimes)
        let name = Self.executable(session).map(Self.executableLeaf), now = now
        return try await BlockingIO.run {
            let observedAt = now()
            let processes = try inspector.processes(environmentContains: "WINEPREFIX", value: session.prefix.path, scope: scope)
            // A helper or reused recovery watcher does not prove a live game.
            // Only positive executable observations authorize an unbounded end.
            let eligible = observed == nil || session.recording == nil ? processes :
                RecordingEvents.eligible(processes, session: session, runtimes: runtimes)
            let games = name.map { name in eligible.filter { SessionWatcher.isGame($0, name: name) }.map(\.identity) } ?? []
            observed?(eligible, games, observedAt)
            let gameRunning = !games.isEmpty
            let present = session.processes.contains(where: { inspector.isAlive($0) }) || !processes.isEmpty
            return (present, gameRunning)
        }
    }

    private static func resolved(_ outcome: RestoreOutcome, session: LaunchSession) -> Bool {
        guard session.hides.isEmpty else { return false }
        switch outcome {
        case .clean: return true
        case .conflict: return session.state == .recoveryConflict
        case .pending: return false
        }
    }

    private static func executable(_ session: LaunchSession) -> String? {
        if let path = session.gameExecutable { return path.components.last }
        // Compatibility with journals written before the additive field: only
        // the exact, still-known recipe revision may supply a fallback.
        guard let recipe = Recipes.recipe(for: session.game), recipe.recipeVersion == session.recipeVersion else { return nil }
        return recipe.executable.components.last
    }
    private static func executableLeaf(_ path: String) -> String {
        path.replacingOccurrences(of: "\\", with: "/").split(separator: "/").last.map(String.init)?.lowercased() ?? ""
    }

    /// Recovery has one owner per game. Retain the guard reservation across all
    /// awaits; a reattach may transfer ownership to a watcher, which wins.
    public func recoverIfNeeded(game: String) async throws {
        guard !recovering else { throw LauncherError.busy("Launch recovery is in progress") }
        guard guardRecoveries.insert(game).inserted else { throw LauncherError.busy("Launch recovery is in progress") }
        defer { guardRecoveries.remove(game) }
        try requireGuardOwnership(game: game)
        if contexts[game] == nil {
            let snapshot = try await read(game: game)
            try requireGuardOwnership(game: game)
            if snapshot != nil {
                _ = await reattachAll(recoveryGame: game)
                scheduleRecordingMaintenance()
                try requireGuardOwnership(game: game)
            }
        }
        guard let context = contexts[game] else {
            let snapshot = try await read(game: game)
            try requireGuardOwnership(game: game)
            guard contexts[game] == nil, snapshot == nil else { throw LauncherError.busy("Launch recovery is required") }
            unresolvedStartup.remove(game)
            return
        }
        guard context.session.state == .recoveryPending || context.session.state == .recoveryConflict else {
            throw LauncherError.busy("\(Self.name(game)) is running")
        }
        if context.finalization == nil, !context.hasEnded {
            let stillAlive: Bool
            do { stillAlive = try await alive(context.session) }
            catch { throw LauncherError.busy("The session's process state cannot be confirmed") }
            try requireGuardOwnership(game: game, context: context)
            guard !stillAlive else { throw LauncherError.busy("\(Self.name(game)) is running") }
            context.hasEnded = true
            await checkpointPlayTimeEnd(context)
            finishRecording(context)
        }
        let outcome = await restore(context)
        try requireGuardOwnership(game: game)
        guard contexts[game] == nil, Self.resolved(outcome, session: context.session) else { throw LauncherError.busy("Launch recovery is required") }
    }

    private func requireGuardOwnership(game: String, context: Context? = nil) throws {
        guard supervision[game] == nil else { throw LauncherError.busy("Launch supervision is in progress") }
        guard !(reservedGame == game && contexts[game] == nil) else { throw LauncherError.busy("Launch preparation is in progress") }
        if let context, contexts[game] !== context { throw LauncherError.busy("Launch recovery ownership changed") }
    }

}

public struct LaunchManagerOperationGuard: GameOperationGuard {
    private let manager: LaunchManager
    public init(manager: LaunchManager) { self.manager = manager }
    public func willOperate(on game: String) async throws { try await manager.recoverIfNeeded(game: game) }
}
