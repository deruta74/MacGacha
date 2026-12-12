// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import Synchronization
import LauncherCore
import DownloadEngine
import Sophon
import GameLibrary
import RuntimeManager

extension SandboxArchiveExtractor: @retroactive SandboxPackageExtracting {}

typealias GameEventStream = AsyncThrowingStream<OperationEvent, any Error>

protocol GameServices: Sendable {
    func setGameplayDeliveryMode(_ active: Bool)
    func setDownloadSpeedLimit(_ bytesPerSecond: Int64?)
    func start() async
    func recoverPendingMoves() async -> [String]
    func waitUntilIdle(_ id: String) async throws
    func waitForPreDownloadDrain(_ id: String) async throws
    func requireGameLocationAvailable(_ id: String) async throws
    func locationStatus(_ id: String) async throws -> GameStatus
    func cachedStatus(_ id: String, record: GameRecord) async -> GameStatus
    func status(_ id: String) async -> GameStatus
    func checkForUpdate(_ id: String) async throws -> GameStatus
    func sandboxState(_ id: String) async throws -> SandboxState?
    func installSandbox(_ id: String) async -> GameEventStream
    func updateSandbox(_ id: String) async -> GameEventStream
    func automaticallyUpdateSandbox(_ id: String, expectedVersion: String) async -> GameEventStream
    func waitForSandboxDrain(_ id: String) async throws
    func removeSandbox(_ id: String) async -> GameEventStream
    func preDownloadInfo(_ id: String, refresh: Bool) async throws -> PreDownloadInfo
    func preDownload(_ id: String) async -> GameEventStream
    func resumePreDownload(_ id: String, expectedPlanID: String?) async -> GameEventStream
    func deletePreDownload(_ id: String) async throws
    func record(_ id: String) async throws -> GameRecord?
    func scanInstallations(in folder: URL?) async throws -> InstallationScanResult
    func estimate(_ id: String, voices: Set<String>, at location: URL) async throws -> GameEstimate
    func install(_ id: String, voices: Set<String>, at location: URL, approved: Bool) async -> GameEventStream
    func adopt(_ id: String, folder: URL, voices: Set<String>) async -> GameEventStream
    func update(_ id: String, approved: Bool) async -> GameEventStream
    func resume(_ id: String, approved: Bool) async -> GameEventStream
    func install(_ id: String, voices: Set<String>, at location: URL, approved: Bool,
        profile: DeliveryProfile, expectation: GameDeliveryExpectation?) async -> GameEventStream
    func update(_ id: String, approved: Bool, profile: DeliveryProfile, expectation: GameDeliveryExpectation?) async -> GameEventStream
    func resume(_ id: String, approved: Bool, profile: DeliveryProfile, expectation: GameDeliveryExpectation?) async -> GameEventStream
    func verify(_ id: String, mode: Verifier.Mode) async -> GameEventStream
    func setVoices(_ id: String, _ voices: Set<String>) async -> GameEventStream
    func uninstall(_ id: String) async throws
    func move(_ id: String, to folder: URL) async -> GameEventStream
}

/// Existing fakes and previews opt out without touching delivery or disk.
extension GameServices {
    func scanInstallations(in folder: URL?) async throws -> InstallationScanResult { .init(candidates: [], truncated: false) }
    func install(_ id: String, voices: Set<String>, at location: URL, approved: Bool,
        profile: DeliveryProfile, expectation: GameDeliveryExpectation?) async -> GameEventStream {
        await install(id, voices: voices, at: location, approved: approved)
    }
    func update(_ id: String, approved: Bool, profile: DeliveryProfile, expectation: GameDeliveryExpectation?) async -> GameEventStream {
        await update(id, approved: approved)
    }
    func resume(_ id: String, approved: Bool, profile: DeliveryProfile, expectation: GameDeliveryExpectation?) async -> GameEventStream {
        await resume(id, approved: approved)
    }
    func sandboxState(_ id: String) async throws -> SandboxState? { nil }
    func installSandbox(_ id: String) async -> GameEventStream { unavailableSandbox() }
    func updateSandbox(_ id: String) async -> GameEventStream { unavailableSandbox() }
    func automaticallyUpdateSandbox(_ id: String, expectedVersion: String) async -> GameEventStream { unavailableSandbox() }
    func waitForSandboxDrain(_ id: String) async throws { try await waitUntilIdle(id) }
    func removeSandbox(_ id: String) async -> GameEventStream { unavailableSandbox() }
    private func unavailableSandbox() -> GameEventStream {
        GameEventStream { $0.finish(throwing: LauncherError.busy("Sandbox is unavailable")) }
    }
    func setGameplayDeliveryMode(_ active: Bool) {}
    func setDownloadSpeedLimit(_ bytesPerSecond: Int64?) {}
    func recoverPendingMoves() async -> [String] { [] }
    func move(_ id: String, to folder: URL) async -> GameEventStream {
        GameEventStream { $0.finish(throwing: LauncherError.busy("Moving is unavailable")) }
    }
    func requireGameLocationAvailable(_ id: String) async throws {
        if case .locationUnavailable = await status(id) { throw LauncherError.installVolumeUnavailable }
    }
    func locationStatus(_ id: String) async throws -> GameStatus { await status(id) }
    func cachedStatus(_ id: String, record: GameRecord) async -> GameStatus {
        record.installed.map { .installed(tag: $0.tag) } ?? .unknown
    }
    func waitForPreDownloadDrain(_ id: String) async throws { try await waitUntilIdle(id) }
    func preDownloadInfo(_ id: String, refresh: Bool) async throws -> PreDownloadInfo { .unavailable }
    func preDownload(_ id: String) async -> GameEventStream { GameEventStream { $0.finish() } }
    func resumePreDownload(_ id: String, expectedPlanID: String?) async -> GameEventStream { GameEventStream { $0.finish() } }
    func deletePreDownload(_ id: String) async throws {}
}

/// Construction does no filesystem work. All core work runs on service/core
/// executors, and API requests and chunk transfers share one host-policy client per region.
final class LiveGameServices: GameServices, Sendable {
    private let deliveryWorkController: DeliveryWorkController
    private let downloadRateLimiter: DownloadRateLimiter
    private let libraries: [Region: GameLibrary]
    private let store: GameRecordStore
    private let log: EventLog
    private let sessions: [Region: DeliveryHTTPSession]

    init(paths: AppPaths = .standard(), http: (any HTTPClient)? = nil,
        downloadRateLimiter: DownloadRateLimiter = DownloadRateLimiter(),
        deliveryWorkController: DeliveryWorkController = DeliveryWorkController(),
        disk: any DiskSpaceProbe = SystemDiskSpaceProbe(), retry: RetryPolicy = RetryPolicy(),
        sleeper: any Sleeper = ContinuousSleeper(), log: EventLog? = nil,
        guard operationGuard: (any GameOperationGuard)? = nil, locationProbe: any GameLocationProbing = SystemGameLocationProbe()) {
        let store = GameRecordStore(directory: paths.games), eventLog = log ?? EventLog(directory: paths.logs)
        self.store = store; self.log = eventLog; self.downloadRateLimiter = downloadRateLimiter
        self.deliveryWorkController = deliveryWorkController
        var libraries: [Region: GameLibrary] = [:], sessions: [Region: DeliveryHTTPSession] = [:]
        for region in Region.allCases {
            let client: any HTTPClient
            if let http { client = http }
            else { let owned = DeliveryHTTPSession(region: region, rateLimiter: downloadRateLimiter); sessions[region] = owned; client = owned.client }
            let fetcher = ChunkFetcher(http: client, retry: retry, sleeper: sleeper)
            libraries[region] = GameLibrary(paths: paths, api: DeliveryAPI(http: client, region: region),
                runner: OperationRunner(store: store, fetcher: fetcher, disk: disk, log: eventLog, locationProbe: locationProbe, deliveryWorkController: deliveryWorkController),
                store: store, disk: disk, log: eventLog, guard: operationGuard, locationProbe: locationProbe,
                sandboxExtractor: SandboxArchiveExtractor())
        }
        self.libraries = libraries; self.sessions = sessions
    }
    func setGameplayDeliveryMode(_ active: Bool) { deliveryWorkController.setGameplayActive(active) }
    func setDownloadSpeedLimit(_ bytesPerSecond: Int64?) { downloadRateLimiter.setBytesPerSecond(bytesPerSecond) }
    private func library(for game: GameDefinition) -> GameLibrary { libraries[game.region]! }

    func start() async { await libraries[.global]!.start() }
    func recoverPendingMoves() async -> [String] { await libraries[.global]!.recoverPendingMoves() }
    func waitUntilIdle(_ id: String) async throws {
        let game = try Self.requireGame(id)
        try await library(for: game).waitUntilIdle(id)
    }
    func waitForPreDownloadDrain(_ id: String) async throws {
        let game = try Self.requireGame(id)
        try await library(for: game).waitForPreDownloadDrain(id)
    }
    func status(_ id: String) async -> GameStatus {
        guard let game = Self.game(id) else { return .unknown }
        return await library(for: game).status(game)
    }
    func requireGameLocationAvailable(_ id: String) async throws {
        let game = try Self.requireGame(id)
        try await library(for: game).requireGameLocationAvailable(game)
    }
    func locationStatus(_ id: String) async throws -> GameStatus {
        let game = try Self.requireGame(id)
        return try await library(for: game).locationStatus(game)
    }
    func cachedStatus(_ id: String, record: GameRecord) async -> GameStatus {
        guard let game = Self.game(id) else { return .unknown }
        return await library(for: game).cachedStatus(game, record: record)
    }
    func checkForUpdate(_ id: String) async throws -> GameStatus {
        let game = try Self.requireGame(id)
        log.post(.info, "game", "Game update check started", metadata: ["game": game.id])
        do {
            let status = try await library(for: game).checkForUpdate(game)
            let result: String
            switch status {
            case .installed: result = "upToDate"
            case .updateAvailable: result = "updateAvailable"
            default: result = "unavailable"
            }
            log.post(.info, "game", "Game update check finished", metadata: ["game": game.id, "result": result])
            return status
        } catch {
            let error = launcherError(error)
            // Error payloads can contain paths; log only the stable case name.
            var fields = RuntimeErrorLog(error).metadata
            fields["game"] = game.id; fields["result"] = "failed"
            log.post(.warning, "game", "Game update check finished", metadata: fields)
            throw error
        }
    }
    func preDownloadInfo(_ id: String, refresh: Bool) async throws -> PreDownloadInfo {
        do { let game = try Self.requireGame(id); return try await library(for: game).preDownloadInfo(game, refresh: refresh) }
        catch { throw await failure(error, id: id) }
    }
    func sandboxState(_ id: String) async throws -> SandboxState? {
        let game = try Self.requireGame(id)
        return try await library(for: game).sandboxState(game)
    }
    func installSandbox(_ id: String) async -> GameEventStream {
        guard let game = Self.game(id) else { return logged(invalidGame(), id: id) }
        return logged(await library(for: game).installSandbox(game), id: id)
    }
    func updateSandbox(_ id: String) async -> GameEventStream {
        guard let game = Self.game(id) else { return logged(invalidGame(), id: id) }
        return logged(await library(for: game).updateSandbox(game), id: id)
    }
    func automaticallyUpdateSandbox(_ id: String, expectedVersion: String) async -> GameEventStream {
        guard let game = Self.game(id) else { return invalidGame() }
        let source = await library(for: game).automaticallyUpdateSandbox(game, expectedVersion: expectedVersion)
        return logged(source, id: id, logFailures: false)
    }
    func waitForSandboxDrain(_ id: String) async throws {
        let game = try Self.requireGame(id)
        try await library(for: game).waitForSandboxDrain(id)
    }
    func removeSandbox(_ id: String) async -> GameEventStream {
        guard let game = Self.game(id) else { return logged(invalidGame(), id: id) }
        return logged(await library(for: game).removeSandbox(game), id: id)
    }
    func preDownload(_ id: String) async -> GameEventStream {
        guard let game = Self.game(id) else { return logged(invalidGame(), id: id) }
        return logged(await library(for: game).preDownload(game), id: id)
    }
    func resumePreDownload(_ id: String, expectedPlanID: String?) async -> GameEventStream {
        guard let game = Self.game(id) else { return logged(invalidGame(), id: id) }
        do {
            let planID = try expectedPlanID.map { try SafeIdentifier($0) }
            return logged(await library(for: game).resumePreDownload(game, expectedPlanID: planID), id: id)
        } catch { return logged(GameEventStream { $0.finish(throwing: error) }, id: id) }
    }
    func deletePreDownload(_ id: String) async throws {
        do { let game = try Self.requireGame(id); try await library(for: game).deletePreDownload(game) }
        catch { throw await failure(error, id: id) }
    }
    func record(_ id: String) async throws -> GameRecord? {
        do { _ = try Self.requireGame(id); return try await store.load(id) }
        catch { throw await failure(error, id: id) }
    }
    func scanInstallations(in folder: URL?) async throws -> InstallationScanResult {
        var recorded: [URL] = []
        for game in GameDefinition.all {
            if let record = try await store.load(game.id) { recorded.append(record.installPath) }
        }
        let roots: [InstallationScanner.ScanRoot] = try await BlockingIO.run {
            if let folder { return [.init(selectedFolder: folder)] }
            let fm = FileManager.default
            return InstallationScanner.defaultRoots(home: fm.homeDirectoryForCurrentUser,
                volumes: fm.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: []) ?? [])
        }
        return try await InstallationScanner(roots: roots, recordedInstallURLs: recorded, log: log).scan()
    }
    @concurrent func estimate(_ id: String, voices: Set<String>, at location: URL) async throws -> GameEstimate {
        do { let game = try Self.requireGame(id)
            return try await library(for: game).estimate(game, voices: voices, at: location) }
        catch { throw await failure(error, id: id) }
    }
    func install(_ id: String, voices: Set<String>, at location: URL, approved: Bool) async -> GameEventStream {
        await install(id, voices: voices, at: location, approved: approved, profile: .standard, expectation: nil)
    }
    func install(_ id: String, voices: Set<String>, at location: URL, approved: Bool, profile: DeliveryProfile, expectation: GameDeliveryExpectation?) async -> GameEventStream {
        guard let game = Self.game(id) else { return logged(invalidGame(), id: id) }
        return logged(await library(for: game).install(game, voices: voices, at: location, approved: approved, profile: profile, expectation: expectation), id: id)
    }
    func adopt(_ id: String, folder: URL, voices: Set<String>) async -> GameEventStream {
        guard let game = Self.game(id) else { return logged(invalidGame(), id: id) }
        return logged(await library(for: game).adopt(game, folder: folder, voices: voices), id: id)
    }
    func update(_ id: String, approved: Bool) async -> GameEventStream {
        await update(id, approved: approved, profile: .standard, expectation: nil)
    }
    func update(_ id: String, approved: Bool, profile: DeliveryProfile, expectation: GameDeliveryExpectation?) async -> GameEventStream {
        guard let game = Self.game(id) else { return logged(invalidGame(), id: id) }
        return logged(await library(for: game).update(game, approved: approved, profile: profile, expectation: expectation), id: id)
    }
    func resume(_ id: String, approved: Bool) async -> GameEventStream {
        await resume(id, approved: approved, profile: .standard, expectation: nil)
    }
    func resume(_ id: String, approved: Bool, profile: DeliveryProfile, expectation: GameDeliveryExpectation?) async -> GameEventStream {
        guard let game = Self.game(id) else { return logged(invalidGame(), id: id) }
        return logged(await library(for: game).resume(game, approved: approved, profile: profile, expectation: expectation), id: id)
    }
    func verify(_ id: String, mode: Verifier.Mode) async -> GameEventStream {
        guard let game = Self.game(id) else { return logged(invalidGame(), id: id) }
        return logged(await library(for: game).verify(game, mode: mode), id: id)
    }
    func setVoices(_ id: String, _ voices: Set<String>) async -> GameEventStream {
        guard let game = Self.game(id) else { return logged(invalidGame(), id: id) }
        return logged(await library(for: game).setVoices(game, voices), id: id)
    }
    func move(_ id: String, to folder: URL) async -> GameEventStream {
        guard let game = Self.game(id) else { return logged(invalidGame(), id: id) }
        return logged(await library(for: game).move(game, to: folder), id: id)
    }
    func uninstall(_ id: String) async throws {
        do { let game = try Self.requireGame(id); try await library(for: game).uninstall(game) }
        catch { throw await failure(error, id: id) }
    }
    private static func game(_ id: String) -> GameDefinition? { GameDefinition.all.first { $0.id == id } }
    private static func requireGame(_ id: String) throws -> GameDefinition {
        guard let game = game(id) else { throw LauncherError.io("Unknown game") }
        return game
    }
    private func invalidGame() -> GameEventStream { GameEventStream { $0.finish(throwing: LauncherError.io("Unknown game")) } }
    private func logged(_ source: GameEventStream, id: String, logFailures: Bool = true) -> GameEventStream {
        let pull = LoggedGameOperation(source: source, id: Self.game(id)?.id ?? "unknown", log: log,
            session: Self.game(id).flatMap { sessions[$0.region] }, logFailures: logFailures)
        return GameEventStream(unfolding: { try await pull.next() })
    }
    private func failure(_ error: any Error, id: String) async -> LauncherError {
        let error = launcherError(error)
        await logGameFailure(error, id: Self.game(id)?.id ?? "unknown", log: log)
        return error
    }
}

private final class DeliveryHTTPSession: Sendable {
    let client: URLSessionHTTPClient
    init(region: Region, rateLimiter: DownloadRateLimiter) {
        client = DeliveryHostPolicy.makeHTTPClient(region: region, rateLimiter: rateLimiter)
    }
    deinit { client.invalidate() }
}
private func logGameFailure(_ error: LauncherError, id: String, log: EventLog) async {
    var fields = RuntimeErrorLog(error).metadata
    fields["game"] = id
    await log.log(error == .cancelled ? .info : .error, "game", error == .cancelled ? "Game operation paused" : "Game operation failed", metadata: fields)
}
private actor LoggedGameOperation {
    private var iterator: GameEventStream.Iterator?
    private let id: String, log: EventLog
    private let session: DeliveryHTTPSession?
    private let logFailures: Bool
    private var pulling = false, approval = false
    init(source: GameEventStream, id: String, log: EventLog, session: DeliveryHTTPSession?, logFailures: Bool) {
        iterator = source.makeAsyncIterator(); self.id = id; self.log = log; self.session = session
        self.logFailures = logFailures
    }
    func next() async throws -> OperationEvent? {
        guard !pulling else { throw LauncherError.busy("Game stream already in use") }
        pulling = true; defer { pulling = false }
        guard var active = iterator else { return nil }
        iterator = nil
        do {
            let event = try await active.next(isolation: self)
            iterator = active
            switch event {
            case .needsBatchApproval: approval = true
            case .failed(let error): throw error
            case .phase(.cancelled): throw LauncherError.cancelled
            case .phase(.failed): throw LauncherError.io("Game operation failed")
            case .phase(.completed), nil: iterator = nil
            default: break
            }
            return event
        } catch {
            iterator = nil
            let error = launcherError(error)
            if logFailures, !(approval && { if case .insufficientSpace = error { true } else { false } }()) {
                await logGameFailure(error, id: id, log: log)
            }
            throw error
        }
    }
}

/// A value-only preview backend: no HTTP client, store, paths on disk or processes.
final class PreviewGameServices: GameServices, Sendable {
    private struct State { var statuses: [String: GameStatus]; var voices: [String: Set<String>] = [:] }
    private let state: Mutex<State>
    private let installationScan: @Sendable (URL?) async throws -> InstallationScanResult
    init(states: [String: GameState] = [:],
        installationScan: @escaping @Sendable (URL?) async throws -> InstallationScanResult = { _ in
            .init(candidates: [], truncated: false)
        }) {
        state = Mutex(State(statuses: states.mapValues(\.status)))
        self.installationScan = installationScan
    }
    func start() async {}
    func waitUntilIdle(_ id: String) async throws {}
    func status(_ id: String) async -> GameStatus { state.withLock { $0.statuses[id] ?? .notInstalled } }
    func checkForUpdate(_ id: String) async throws -> GameStatus { await status(id) }
    func record(_ id: String) async throws -> GameRecord? { try previewRecord(id) }
    func scanInstallations(in folder: URL?) async throws -> InstallationScanResult { try await installationScan(folder) }
    func previewRecord(_ id: String) throws -> GameRecord? {
        let value = state.withLock { ($0.statuses[id] ?? .notInstalled, $0.voices[id] ?? ["en-us"]) }
        if value.0 == .notInstalled || value.0 == .unknown { return nil }
        let tag: String
        switch value.0 { case .installed(let t), .updateAvailable(let t, _): tag = t; default: tag = "1.0" }
        let build = InstalledBuild(tag: tag, buildID: "preview", categories: [], voices: value.1)
        let pending: PendingOperation?
        if case .paused(let kind) = value.0 {
            pending = PendingOperation(kind: kind, planID: try SafeIdentifier("preview-plan"),
                planDigest: try Digest(algorithm: .sha256, hex: String(repeating: "0", count: 64)), target: build)
        } else { pending = nil }
        return GameRecord(installPath: URL(fileURLWithPath: "/preview/Games/\(id)"), ownership: .created,
            executable: try SafeRelativePath("Game.exe"), installed: pending?.kind == .install ? nil : build,
            pending: pending, uninstalling: value.0 == .uninstallPaused,
            installIdentity: FileSystemIdentity(volumeUUID: nil, device: 1, inode: 1))
    }
    func estimate(_ id: String, voices: Set<String>, at location: URL) async throws -> GameEstimate {
        GameEstimate(download: 20 << 30, diskWhole: 50 << 30, diskMinimum: 5 << 30, available: 80 << 30)
    }
    func install(_ id: String, voices: Set<String>, at location: URL, approved: Bool) async -> GameEventStream { complete(id, voices: voices) }
    func adopt(_ id: String, folder: URL, voices: Set<String>) async -> GameEventStream { complete(id, voices: voices) }
    func update(_ id: String, approved: Bool) async -> GameEventStream { complete(id) }
    func resume(_ id: String, approved: Bool) async -> GameEventStream { complete(id) }
    func verify(_ id: String, mode: Verifier.Mode) async -> GameEventStream { complete(id) }
    func setVoices(_ id: String, _ voices: Set<String>) async -> GameEventStream { complete(id, voices: voices) }
    func uninstall(_ id: String) async throws { state.withLock { $0.statuses[id] = .notInstalled; $0.voices[id] = nil } }
    private func complete(_ id: String, voices: Set<String>? = nil) -> GameEventStream {
        state.withLock {
            let tag: String
            switch $0.statuses[id] { case .updateAvailable(_, let to): tag = to; case .installed(let t): tag = t; default: tag = "1.0" }
            $0.statuses[id] = .installed(tag: tag)
            if let voices { $0.voices[id] = voices }
        }
        return GameEventStream { $0.yield(.phase(.completed)); $0.finish() }
    }
}
