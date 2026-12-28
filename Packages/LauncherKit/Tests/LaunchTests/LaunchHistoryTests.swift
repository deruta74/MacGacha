// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Darwin
import Foundation
import Testing
import Synchronization
import LauncherCore
import RuntimeManager
import GameLibrary
@testable import Launch

@Suite struct LaunchHistoryTests {
    enum Corruption: CaseIterable {
        case garbage, wrongSchema, oversized, invalidEditionEntry
    }

    @Test(arguments: Corruption.allCases)
    func corruptHistoryIsEmptyAndReplacedByTheNextQualifiedSession(corruption: Corruption) async throws {
        let fixture = try await ManagerFixture.make(initialGame: false)
        var session = try await fixture.saveSnapshot(state: .running, processes: [])
        session.reachedRunning = true
        session.reachedReady = true
        session.confirmedRunningSeconds = 120
        session.configuration = try configuration()
        session.verifiedEndedAt = Date(timeIntervalSince1970: 500)
        let qualified = session
        let log = EventLog(directory: fixture.paths.logs)
        try await BlockingIO.run {
            let store = LaunchHistoryStore(paths: fixture.paths, log: log)
            let fs = try ContainedFileSystem(root: fixture.paths.root)
            let file = try SafeRelativePath("LaunchHistory/last-successful.json")
            try store.recordVerifiedSession(qualified, normal: true)
            let bytes: Data
            switch corruption {
            case .garbage:
                bytes = Data([0xff, 0x00])
            case .wrongSchema:
                bytes = Data(#"{"schemaVersion":2,"games":{}}"#.utf8)
            case .oversized:
                bytes = Data(repeating: 0x20, count: (1 << 20) + 1)
            case .invalidEditionEntry:
                let valid = try fs.readFile(at: file, maxBytes: 1 << 20)
                var state = try #require(JSONSerialization.jsonObject(with: valid) as? [String: Any])
                var games = try #require(state["games"] as? [String: Any])
                var invalid = try #require(games[qualified.game] as? [String: Any])
                var config = try #require(invalid["configuration"] as? [String: Any])
                config["recipeVersion"] = 0
                invalid["configuration"] = config
                games["hi3-jp"] = invalid
                state["games"] = games
                bytes = try JSONSerialization.data(withJSONObject: state)
            }
            try fs.writeAtomically(bytes, to: file)

            #expect(try store.load().isEmpty)
            #expect(try store.load().isEmpty)
            try store.recordVerifiedSession(qualified, normal: true)
            try store.recordVerifiedSession(qualified, normal: true)
            let repaired = try LaunchHistoryStore(paths: fixture.paths).load()
            #expect(Set(repaired.keys) == [qualified.game])
            #expect(repaired[qualified.game]?.configuration == qualified.configuration)
        }
        await log.flush()
        try await BlockingIO.run {
            let fs = try ContainedFileSystem(root: fixture.paths.logs)
            let bytes = try fs.readFile(at: SafeRelativePath("macgacha.log"), maxBytes: 4096)
            let lines = String(decoding: bytes, as: UTF8.self).split(separator: "\n")
            let line = try #require(lines.first)
            #expect(lines.count == 1)
            #expect(line.contains("Invalid launch history replaced"))
            #expect(line.contains("warning"))
            #expect(!line.contains("last-successful.json"))
        }
    }

    @Test func honkaiImpactServersKeepSeparateBaselinesAndRetryCapabilities() async throws {
        let fixture = try await ManagerFixture.make(initialGame: false)
        let manager = fixture.manager()
        let servers = HonkaiImpactServer.allCases.map(\.rawValue)
        let sessionIDs = try await BlockingIO.run {
            let store = LaunchHistoryStore(paths: fixture.paths)
            var sessionIDs: [String: UUID] = [:]
            for id in servers {
                let recipe = try #require(Recipes.recipe(for: id))
                let settings = LaunchSettings.defaults(for: id)
                let configuration = LaunchConfiguration(gameBuild: "9.1.0", gameBuildID: "\(id)-build",
                    selection: fixture.runtime.selected, recipeVersion: recipe.recipeVersion, settings: settings)
                let sessionID = UUID()
                var session = LaunchSession(sessionID: sessionID, game: id, installRoot: fixture.installRoot,
                    installIdentity: try ContainedFileSystem(root: fixture.installRoot).rootIdentity(), prefix: fixture.prefix,
                    bundleID: configuration.bundleID, runtimeDigest: configuration.runtimeDigest, wineBinary: fixture.bundle.wineBinary,
                    wineserver: fixture.bundle.root.appendingPathComponent("bin/wineserver"), componentIDs: configuration.componentIDs,
                    recipeVersion: recipe.recipeVersion, settings: settings, reachedRunning: true, reachedReady: true,
                    confirmedRunningSeconds: 120, verifiedEndedAt: Date(timeIntervalSince1970: 500))
                session.configuration = configuration
                try store.recordVerifiedSession(session, normal: true)
                sessionIDs[id] = sessionID
            }
            return sessionIDs
        }
        let history = try await manager.successfulLaunches()
        #expect(history.mapValues(\.sessionID) == sessionIDs)
        for id in servers {
            let wrongID = try #require(servers.first { $0 != id })
            let wrongGame = try #require(GameDefinition.find(wrongID))
            let diagnosis = await manager.diagnose(game: id, gameBuild: "9.1.0", gameBuildID: "\(id)-build", reason: .runtime)
            #expect(diagnosis.previous?.sessionID == sessionIDs[id])
            let token = try #require(diagnosis.retryID)
            let otherDiagnosis = await manager.diagnose(game: wrongGame.id, gameBuild: "9.1.0", gameBuildID: "\(id)-build", reason: .runtime)
            #expect(otherDiagnosis.retryID == nil)
            await #expect(throws: LaunchConfigurationError.self) {
                try await manager.retryLastSuccessful(game: wrongGame, installRoot: fixture.installRoot,
                    gameBuild: "9.1.0", gameBuildID: "\(id)-build", retryID: token)
            }
        }
        #expect(fixture.spawner.calls.isEmpty)
    }

    @Test(.enabled(if: geteuid() != 0))
    func unreadableHistoryIsPreservedOnWrite() async throws {
        let fixture = try await ManagerFixture.make(initialGame: false)
        var session = try await fixture.saveSnapshot(state: .running, processes: [])
        session.reachedRunning = true
        session.reachedReady = true
        session.confirmedRunningSeconds = 120
        session.configuration = try configuration()
        session.verifiedEndedAt = Date(timeIntervalSince1970: 500)
        let original = session
        session.verifiedEndedAt = Date(timeIntervalSince1970: 600)
        let later = session
        try await BlockingIO.run {
            let store = LaunchHistoryStore(paths: fixture.paths)
            try store.recordVerifiedSession(original, normal: true)
            let fs = try ContainedFileSystem(root: fixture.paths.root)
            let file = try fs.openForWriting(at: SafeRelativePath("LaunchHistory/last-successful.json"), truncate: false)
            defer { try? file.close() }
            try #require(fchmod(file.fileDescriptor, 0) == 0)
            #expect(try store.load().isEmpty)
            #expect(throws: LauncherError.self) { try store.recordVerifiedSession(later, normal: true) }
            try #require(fchmod(file.fileDescriptor, 0o600) == 0)
            #expect(try store.load()[original.game]?.endedAt == original.verifiedEndedAt)
        }
    }

    @Test(arguments: [false, true], [119.0, 120.0])
    func historyRequiresReadyAndQualifiedNormalEnd(ready: Bool, seconds: Double) async throws {
        let f = try await ManagerFixture.make(initialGame: false)
        var session = try await f.saveSnapshot(state: .running, processes: [])
        session.reachedRunning = true; session.reachedReady = ready; session.confirmedRunningSeconds = seconds
        session.configuration = try configuration()
        session.verifiedEndedAt = Date(timeIntervalSince1970: 500)
        let saved = session
        let history = try await BlockingIO.run {
            let store = LaunchHistoryStore(paths: f.paths)
            try store.recordVerifiedSession(saved, normal: true)
            return try store.load()[saved.game]
        }
        #expect((history != nil) == (ready && seconds >= 120))
    }
    @Test func unknownErrorsNeverAcquireAnInventedCause() {
        #expect(LaunchFailureReason.classify(LauncherError.io("secret path and stderr")) == .unknown)
        #expect(LaunchFailureReason.classify(LauncherError.processSpawnFailed(errno: 1)) == .process)
    }
    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func automaticLaunchRequiresTheOriginallySelectedProfileOnDisk(changed: Bool) async throws {
        let f = try await ManagerFixture.make(logsEnabled: false)
        let manager = f.manager()
        let requested = try await BlockingIO.run {
            let store = LaunchSettingsStore(paths: f.paths)
            var settings = try store.load(f.game.id)
            settings.profileSlot = AccountProfile.second.rawValue
            try store.save(settings, for: f.game.id)
            let requested = try store.load(f.game.id).requireProfile()
            if changed {
                settings.profileSlot = AccountProfile.third.rawValue
                try store.save(settings, for: f.game.id)
            }
            return requested
        }
        let stream = await manager.launch(game: f.game, installRoot: f.installRoot, gameBuild: "4.6.0", profile: .afterUpdate(requested))
        var observed: AccountProfile?
        for await event in stream {
            if case .running = event {
                observed = await manager.liveSession(for: f.game.id)?.settings.accountProfile
                await manager.markReady(game: f.game.id)
                try await f.end(manager)
            }
            if case .failed = event { Issue.record("A cancelled automatic launch must not report a game failure") }
        }
        #expect(f.spawner.calls.isEmpty == changed)
        #expect(observed == (changed ? nil : .second))
        #expect(try await f.journal() == nil)
        let saved = try await BlockingIO.run { try LaunchSettingsStore(paths: f.paths).load(f.game.id) }
        #expect(saved.accountProfile == (changed ? .third : .second))
    }

    @Test func shortcutProfileAppliesOnceWithoutChangingTheSavedSlot() async throws {
        let f = try await ManagerFixture.make(logsEnabled: false)
        let manager = f.manager(), events = ManagerEvents()
        let stream = await manager.launch(game: f.game, installRoot: f.installRoot, gameBuild: "4.6.0", profile: .shortcut(.second))
        let consumer = Task { for await event in stream { await events.append(event) } }
        await events.waitForRunning()
        let snapshot = await manager.liveSession(for: f.game.id)
        #expect(snapshot?.configuration?.settings.accountProfile == .second)
        try await f.end(manager)
        await consumer.value
        let saved = try await BlockingIO.run { try LaunchSettingsStore(paths: f.paths).load(f.game.id) }
        #expect(saved.accountProfile == .primary)
    }

    @Test func comparisonIgnoresProfileButKeepsRetryableSettings() throws {
        let old = try configuration()
        var settings = old.settings
        settings.profileSlot = 2
        let switched = try configuration(settings: settings)
        #expect(LaunchComparison(previous: old, current: switched).changes.isEmpty)
        settings.retina.toggle()
        let changed = try configuration(settings: settings)
        #expect(LaunchComparison(previous: old, current: changed).changes == [.settings])
    }

    @Test func comparisonSeparatesBackendRuntimeAndGameChanges() throws {
        let old = try configuration()
        var settings = old.settings; settings.backend = .dxmt
        let current = try configuration(settings: settings, bundle: "different", build: "new")
        #expect(LaunchComparison(previous: old, current: current).changes == [.backend, .runtime, .game])
        #expect(LaunchComparison(previous: old, current: old).changes.isEmpty)
        let hotfix = LaunchConfiguration(gameBuild: old.gameBuild, gameBuildID: "hotfix", bundleID: old.bundleID,
            runtimeProfileID: old.runtimeProfileID, runtimeDigest: old.runtimeDigest, componentIDs: old.componentIDs,
            compatibilityComponentIDs: old.compatibilityComponentIDs, recipeVersion: old.recipeVersion, settings: old.settings)
        #expect(LaunchComparison(previous: old, current: hotfix).changes == [.game])
    }
    @Test func qualifiedBaselineSurvivesRestartAndRetryIsSingleUseWithoutPreferenceWrites() async throws {
        let f = try await ManagerFixture.make(logsEnabled: false), manager = f.manager(), events = ManagerEvents()
        let consumer = await f.consume(manager, events: events)
        await events.waitForRunning(); await manager.markReady(game: f.game.id); await events.waitForReady()
        await f.clock.waitForSleep(1, duration: .seconds(3)); f.clock.advance(by: .seconds(120))
        await f.clock.waitForSleep(2, duration: .seconds(3))
        try await f.end(manager); await consumer.value
        let baseline = try #require(try await manager.successfulLaunches()[f.game.id])
        #expect(baseline.configuration.bundleID == f.bundle.id.rawValue)
        #expect(baseline.configuration.runtimeDigest == f.bundle.digest)
        #expect(baseline.configuration.gameBuild == "4.6.0")
        let restarted = f.manager()
        #expect(try await restarted.successfulLaunches()[f.game.id] == baseline)
        let prior = baseline.configuration
        var switchedProfile = prior.settings
        switchedProfile.profileSlot = 2
        let earlyAttempt = LaunchConfiguration(gameBuild: prior.gameBuild, gameBuildID: prior.gameBuildID, bundleID: prior.bundleID,
            runtimeProfileID: prior.runtimeProfileID, runtimeDigest: prior.runtimeDigest, componentIDs: prior.componentIDs,
            compatibilityComponentIDs: prior.compatibilityComponentIDs, recipeVersion: prior.recipeVersion, settings: switchedProfile)
        let earlyFailure = await restarted.diagnose(game: f.game.id, gameBuild: prior.gameBuild, gameBuildID: prior.gameBuildID,
            reason: .unknown, attempted: earlyAttempt)
        #expect(earlyFailure.comparison?.changes.isEmpty == true)
        #expect(earlyFailure.retryID == nil)
        var changed = baseline.configuration.settings; changed.metalHUD = true
        let saved = changed
        try await BlockingIO.run { try LaunchSettingsStore(paths: f.paths).save(saved, for: f.game.id) }
        let globalBefore = try await BlockingIO.run { try GlobalLaunchSettingsStore(paths: f.paths).load() }
        f.spawner.fail(.processSpawnFailed(errno: 1))
        let failed = ManagerEvents(), attempt = await f.consume(restarted, events: failed)
        await attempt.value
        let failure = try #require(await failed.values.compactMap { if case .failed(let value) = $0 { value } else { nil } }.last)
        #expect(failure.logURL == nil)
        #expect(failure.diagnosis?.reason == .process)
        #expect(failure.diagnosis?.comparison?.changes == [.settings])
        let token = try #require(failure.diagnosis?.retryID)
        var retried: LaunchFailure?
        for await event in try await restarted.retryLastSuccessful(game: f.game, installRoot: f.installRoot, gameBuild: "4.6.0", retryID: token) {
            if case .failed(let value) = event { retried = value }
        }
        #expect(retried?.diagnosis?.retryID == nil)
        #expect(retried?.diagnosis?.attempted?.settings == baseline.configuration.settings)
        #expect(try await BlockingIO.run { try LaunchSettingsStore(paths: f.paths).load(f.game.id) } == saved)
        #expect(try await BlockingIO.run { try GlobalLaunchSettingsStore(paths: f.paths).load() } == globalBefore)
        #expect(retried?.diagnosis?.attempted?.gameModeEnabled == baseline.configuration.gameModeEnabled)
        await #expect(throws: LaunchConfigurationError.self) {
            try await restarted.retryLastSuccessful(game: f.game, installRoot: f.installRoot, gameBuild: "4.6.0", retryID: token)
        }
        #expect(try await restarted.successfulLaunches()[f.game.id] == baseline)
        #expect(await restarted.diagnose(game: f.game.id, gameBuild: "new-build", reason: .runtime).retryID == nil)
        #expect(await restarted.diagnose(game: f.game.id, gameBuild: "4.6.0", gameBuildID: "changed-hotfix", reason: .runtime).retryID == nil)
    }

    @Test func earlyMissingRuntimeOffersPriorInstalledSelectionAndRevalidatesBeforeRetry() async throws {
        let f = try await ManagerFixture.make(logsEnabled: false), manager = f.manager(), events = ManagerEvents()
        let consumer = await f.consume(manager, events: events)
        await events.waitForRunning(); await manager.markReady(game: f.game.id); await events.waitForReady()
        await f.clock.waitForSleep(1, duration: .seconds(3)); f.clock.advance(by: .seconds(120))
        await f.clock.waitForSleep(2, duration: .seconds(3))
        try await f.end(manager); await consumer.value
        let provider = MissingCurrentRuntime(previous: f.runtime.selected), restarted = f.manager(runtimes: provider)
        let failed = ManagerEvents(), attempt = await f.consume(restarted, events: failed)
        await attempt.value
        let failure = try #require(await failed.values.compactMap { if case .failed(let value) = $0 { value } else { nil } }.last)
        #expect(failure.stage == .preflight && failure.logURL == nil)
        #expect(failure.diagnosis?.reason == .runtime)
        #expect(failure.diagnosis?.attempted == nil)
        let token = try #require(failure.diagnosis?.retryID)
        provider.removePrevious()
        var retried: LaunchFailure?
        for await event in try await restarted.retryLastSuccessful(game: f.game, installRoot: f.installRoot, gameBuild: "4.6.0", retryID: token) {
            if case .failed(let value) = event { retried = value }
        }
        #expect(retried?.diagnosis?.reason == .runtime)
        #expect(retried?.diagnosis?.retryID == nil)
        #expect(f.spawner.calls.count == 1)
    }

    @Test func previousSnapshotPairsUnusedPinnedHelpersWithoutPublishingSelection() async throws {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        let manifestURL = root.appendingPathComponent("App/Resources/runtime-manifest.json")
        let manifest = try await BlockingIO.run { try RuntimeManifest.load(from: manifestURL) }
        let service = RuntimeCatalogService(baseline: manifest)
        let current = try await service.snapshot()
        var pinned = current.selections
        let surround = try #require(pinned.helpers[.surroundAudio])
        pinned.helpers[.surroundAudio] = RuntimeCatalogSelection(id: surround.id, pinned: true)
        let captured = try current.replacingSelections(pinned)
        let oldBundle = try #require(manifest.bundles.first { $0.id.rawValue == "d3dmetal-wine11.20mg1.0-gptk4.0b3" })
        let configuration = LaunchConfiguration(gameBuild: "1", bundleID: oldBundle.id.rawValue,
            runtimeProfileID: try #require(captured.profile(for: oldBundle.id)).rawValue,
            runtimeDigest: try Digest(algorithm: .sha256, hex: String(repeating: "a", count: 64)),
            componentIDs: oldBundle.components.map(\.rawValue), compatibilityComponentIDs: [:], recipeVersion: 1,
            settings: .defaults(for: "genshin"))
        let retry = try configuration.selectingPrevious(in: captured)
        #expect(retry.selectedBundle(for: .d3dmetal)?.id == oldBundle.id)
        #expect(retry.helper(kind: .surroundAudio, for: oldBundle.id) != nil)
        #expect(retry.selectedHelper(for: .surroundAudio)?.id != surround.id)
        #expect(captured.selections.helpers[.surroundAudio]?.pinned == true)
        #expect(try await service.snapshot().selections == current.selections)
    }

    @Test func previousSnapshotRestoresTheD3DMetalVersionBorrowedByDXMT() async throws {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        let repository = root
        let (manifest, metadata) = try await BlockingIO.run {
            (try RuntimeManifest.load(from: repository.appendingPathComponent("App/Resources/runtime-manifest.json")),
             try Data(contentsOf: repository.appendingPathComponent("RuntimeCatalog/runtime-catalog.json")))
        }
        let service = RuntimeCatalogService(baseline: manifest)
        _ = try await service.accept(metadata: metadata)
        let captured = try await service.snapshot()
        let dxmt = try #require(captured.selectedBundle(for: .dxmt))
        let versions = captured.catalog.manifest.components.filter { $0.kind == .d3dmetal }
        #expect(versions.count > 1)
        for graphics in versions {
            var settings = LaunchSettings.defaults(for: "petit-planet"); settings.backend = .dxmt
            let configuration = LaunchConfiguration(gameBuild: "1", bundleID: dxmt.id.rawValue,
                runtimeProfileID: try #require(captured.profile(for: dxmt.id)).rawValue,
                runtimeDigest: try Digest(algorithm: .sha256, hex: String(repeating: "a", count: 64)),
                componentIDs: dxmt.components.map(\.rawValue), compatibilityComponentIDs: [.d3dmetal: graphics.id.rawValue],
                recipeVersion: 1, settings: settings)
            let retry = try configuration.selectingPrevious(in: captured)
            #expect(retry.selections.helpers[.d3dmetal] == nil)
            #expect(retry.selectedBundle(for: .dxmt)?.id == dxmt.id)
            #expect(retry.selectedBundle(for: .d3dmetal)?.components.contains(graphics.id) == true)
        }
    }

    @Test func staleCapturedBuildIDIsRejectedUnderSessionExclusionBeforeSpawn() async throws {
        let f = try await ManagerFixture.make(logsEnabled: false)
        let identity = try await BlockingIO.run { try ContainedFileSystem(root: f.installRoot).rootIdentity() }
        let record = GameRecord(installPath: f.installRoot, ownership: .created, executable: Recipes.recipe(for: f.game.id)!.executable,
            installed: InstalledBuild(tag: "4.6.0", buildID: "new-hotfix", categories: [], voices: []), installIdentity: identity)
        try await GameRecordStore(directory: f.paths.games).save(record, for: f.game.id)
        let manager = f.manager()
        var failure: LaunchFailure?
        for await event in await manager.launch(game: f.game, installRoot: f.installRoot, gameBuild: "4.6.0", gameBuildID: "old-hotfix") {
            if case .failed(let value) = event { failure = value }
        }
        #expect(failure?.stage == .lock)
        #expect(failure?.diagnosis?.reason == .busy)
        #expect(f.spawner.calls.isEmpty)
        #expect(try await manager.successfulLaunches().isEmpty)
    }

    @Test func abnormalAndLegacySessionsCannotReplaceBaseline() async throws {
        let f = try await ManagerFixture.make(initialGame: false)
        var session = try await f.saveSnapshot(state: .running, processes: [])
        session.reachedRunning = true; session.reachedReady = true; session.confirmedRunningSeconds = 120
        session.configuration = try configuration(); session.verifiedEndedAt = Date(timeIntervalSince1970: 500)
        let normal = session
        try await BlockingIO.run { try LaunchHistoryStore(paths: f.paths).recordVerifiedSession(normal, normal: true) }
        session.verifiedEndedAt = Date(timeIntervalSince1970: 600)
        let abnormal = session
        session.configuration = nil
        let legacy = session
        let loaded = try await BlockingIO.run {
            let store = LaunchHistoryStore(paths: f.paths)
            try store.recordVerifiedSession(abnormal, normal: false)
            try store.recordVerifiedSession(legacy, normal: true)
            return try store.load()[normal.game]
        }
        #expect(loaded?.sessionID == normal.sessionID)
        #expect(loaded?.endedAt == normal.verifiedEndedAt)
    }

    private func configuration(settings: LaunchSettings = .defaults(for: "starrail"), bundle: String = "test-runtime", build: String = "1.0") throws -> LaunchConfiguration {
        LaunchConfiguration(gameBuild: build, bundleID: bundle, runtimeProfileID: "wine-d3dmetal",
            runtimeDigest: try Digest(algorithm: .sha256, hex: String(repeating: "a", count: 64)),
            componentIDs: ["wine-test"], compatibilityComponentIDs: [:], recipeVersion: 1, settings: settings)
    }
}

private final class MissingCurrentRuntime: LaunchRuntimeProviding, Sendable {
    let previous: LaunchRuntimeSelection
    private let available = Mutex(true)
    init(previous: LaunchRuntimeSelection) { self.previous = previous }
    func removePrevious() { available.withLock { $0 = false } }
    func selection(for settings: LaunchSettings) async throws -> LaunchRuntimeSelection { throw LaunchConfigurationError.runtimeUnavailable }
    func selection(for configuration: LaunchConfiguration) async throws -> LaunchRuntimeSelection {
        guard available.withLock({ $0 }), configuration.matches(previous) else { throw LaunchConfigurationError.previousUnavailable }
        return previous
    }
}
