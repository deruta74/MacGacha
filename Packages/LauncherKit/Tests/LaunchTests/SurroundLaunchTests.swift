// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import Synchronization
import Testing
import LauncherCore
import RuntimeManager
import TestSupport
@testable import Launch

private final class SurroundHelper: GameModeProviding, Sendable {
    let paths: AppPaths
    let failure: String
    let requests = Mutex<[GameModeOptions]>([])
    init(paths: AppPaths, failure: String) { self.paths = paths; self.failure = failure }
    func prepare(bundle: InstalledRuntimeBundle, game: GameDefinition, componentIDs: [String], options: GameModeOptions) async throws -> GameModeRuntime {
        requests.withLock { $0.append(options) }
        if failure == "prepare" { throw LauncherError.io("Synthetic private helper path") }
        let root = paths.runtimes.appendingPathComponent("GameMode/audio/genshin/genshin.app/Contents")
        return GameModeRuntime(game: game, root: root, wineBinary: root.appendingPathComponent("MacOS/wine-wrapper"),
            wineserver: root.appendingPathComponent("bin/wineserver"), gameModeEnabled: options.gameModeEnabled,
            surroundModule: failure == "overlay" ? nil : options.surroundModule)
    }
    func validate(_ helper: GameModeRuntime, bundle: InstalledRuntimeBundle) async throws {
        if failure == "validate" { throw LauncherError.io("Synthetic private validation path") }
    }
}

@Suite(.timeLimit(.minutes(1))) struct SurroundLaunchTests {
    @Test(arguments: ["disabled", "missing", "notSelected", "selected", "damaged"])
    func trialIsPerLaunchAndPinsOnlyVerifiedAudio(_ scenario: String) async throws {
        let f = try await ManagerFixture.make(), game = GameDefinition.find("genshin")!
        let enabled = scenario != "disabled", selected = scenario != "notSelected"
        let archive = ProcessInfo.processInfo.environment["MACGACHA_SURROUND_AUDIO_1122_REV3_BUILD"]
        if scenario != "missing", let archive {
            let source = URL(fileURLWithPath: archive).appendingPathComponent("surround-audio-wine-11.22-3.zip")
            let http = MockCDN()
            http.serve(try #require(SurroundPreview.component.url).path, data: try Data(contentsOf: source))
            for try await event in installSurroundFixture(paths: f.paths, http: http) {
                if case .failed(let error) = event { throw error }
            }
            if scenario == "damaged" {
                let root = RuntimeStore(paths: f.paths).installURL(for: SurroundPreview.component)
                try ContainedFileSystem(root: root).writeLaunchAtomically(Data([0]), to: SurroundAudio.modulePath)
            }
        }
        try await BlockingIO.run {
            var settings = LaunchSettings.defaults(for: game.id)
            settings.compatibilityPatches = false
            settings.surroundSound = true
            settings.surroundSystemSpatial = true
            try LaunchSettingsStore(paths: f.paths).save(settings, for: game.id)
            try GlobalLaunchSettingsStore(paths: f.paths).save(.init(debugMode: .init(enabled: enabled)))
            try LaunchOptionsStore(paths: f.paths).save(.init(surroundPreview: selected), for: game.id)
        }
        let bundle = InstalledRuntimeBundle(id: try SafeIdentifier(SurroundAudio.wine1122BundleID),
            root: f.bundle.root, wineBinary: f.bundle.wineBinary, digest: f.bundle.digest, source: .download)
        let stable = SurroundAudio.wine1122Revision2ComponentID
        let original = LaunchRuntimeSelection(bundle: bundle, componentIDs: ["wine-a"],
            componentRoots: [.surroundAudio: f.paths.runtimes.appendingPathComponent("surroundAudio/wine-11.22-2")],
            compatibilityComponentIDs: [.surroundAudio: stable])
        let runtime = ManagerRuntimeProvider(selected: original)
        let recipe = LaunchRecipe(game: game.id, recipeVersion: 1, verifiedBuilds: [], executable: try SafeRelativePath("StarRail.exe"),
            wrapper: .none, blockedHosts: [], hidden: [], copyIfPresent: [], timeoutFix: false, supportsDirectX12: false)
        let provider = SurroundHelper(paths: f.paths, failure: "none")
        let manager = LaunchManager(paths: f.paths, runtimes: runtime, prefixes: f.prefixes, preparation: f.preparation,
            spawner: f.spawner, inspector: f.inspector, runner: f.runner, clock: f.clock, log: EventLog(directory: f.paths.logs),
            gameMode: provider, proxyFactory: { [proxy = f.proxy] _, action in proxy.start(log: action); return proxy },
            recipeOverrides: [game.id: recipe], sessionProvenance: { (ManagerFixture.bootSessionUUID, ManagerFixture.sessionStartTime) },
            operatingSystemVersion: OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0))
        let stream = await manager.launch(game: game, installRoot: f.installRoot, gameBuild: "probe"), events = ManagerEvents()
        let consumer = Task { for await event in stream { await events.append(event) } }
        await events.wait { if case .running = $0 { return true }; if case .failed = $0 { return true }; return false }
        let trial = scenario == "selected" && archive != nil
        let notices = await events.values.filter { if case .note(.surroundPreviewUnavailable) = $0 { return true }; return false }
        #expect(notices.count == (enabled && selected && !trial ? 1 : 0))
        #expect(f.spawner.calls.first?.environment["MACGACHA_SURROUND"] == (trial ? "system" : "1"))
        let snapshot = try #require(await manager.liveSession(for: game.id))
        #expect(snapshot.componentIDs.contains(SurroundPreview.id) == trial)
        #expect(snapshot.componentIDs.contains(stable) != trial)
        #expect((snapshot.launchOptionsApplied == true) == trial)
        #expect(throws: (any Error).self) {
            _ = try RuntimeStore.componentLocks(paths: f.paths, componentIDs: [trial ? SurroundPreview.id : stable], mode: .exclusive)
        }
        try await f.end(manager)
        await consumer.value
        await manager.waitForSupervision(game: game.id)
        #expect(try LaunchOptionsStore(paths: f.paths).load(game.id).surroundPreview == selected)
        #expect(try await runtime.selection(for: .defaults(for: game.id)).compatibilityComponentIDs[.surroundAudio] == stable)
    }

    @Test(arguments: [SurroundAudio.bundleID, SurroundAudio.wine1122BundleID])
    func reattachmentKeepsCapturedAudioHelperAndRebuildsPins(bundleID: String) async throws {
        let f = try await ManagerFixture.make(), game = GameDefinition.find("genshin")!
        let componentID = try #require(SurroundAudio.recommendedComponentID(for: bundleID))
        let helper = f.paths.runtimes.appendingPathComponent("GameMode/audio/genshin/genshin.app/Contents")
        try await BlockingIO.run {
            var settings = LaunchSettings.defaults(for: game.id); settings.surroundSound = true
            settings.surroundSystemSpatial = true
            let session = LaunchSession(sessionID: UUID(), game: game.id, installRoot: f.installRoot,
                installIdentity: try ContainedFileSystem(root: f.installRoot).rootIdentity(), prefix: f.prefix,
                bundleID: bundleID, runtimeDigest: f.bundle.digest, wineBinary: helper.appendingPathComponent("MacOS/wine-wrapper"),
                wineserver: helper.appendingPathComponent("bin/wineserver"), componentIDs: ["wine-a", componentID],
                recipeVersion: 1, settings: settings, state: .running, processes: [f.gameProcess.identity], gameExecutable: try SafeRelativePath("StarRail.exe"),
                bootSessionUUID: ManagerFixture.bootSessionUUID, sessionStartTime: ManagerFixture.sessionStartTime)
            try LaunchJournal(paths: f.paths).write(session)
            try LaunchSettingsStore(paths: f.paths).save(.defaults(for: game.id), for: game.id)
            try GlobalLaunchSettingsStore(paths: f.paths).save(GlobalLaunchSettings(gameModeEnabled: false))
        }
        let provider = SurroundHelper(paths: f.paths, failure: "prepare"), manager = f.manager(gameMode: provider)
        #expect(await manager.reattachAll().count == 1)
        #expect(provider.requests.withLock { $0.isEmpty })
        #expect(throws: (any Error).self) { _ = try RuntimeStore.componentLocks(paths: f.paths, componentIDs: [componentID], mode: .exclusive) }
        let journal = try #require(try await BlockingIO.run { try LaunchJournal(paths: f.paths).read(game: game.id) })
        #expect(journal.wineBinary == helper.appendingPathComponent("MacOS/wine-wrapper"))
        #expect(journal.settings.surroundSound && journal.settings.surroundSystemSpatial)
        try await f.end(manager)
        await manager.waitForSupervision(game: game.id)
        _ = try RuntimeStore.componentLocks(paths: f.paths, componentIDs: [componentID], mode: .exclusive)
    }

    @Test(arguments: [false, true], ["none", "system", "prepare", "validate", "overlay", "missingComponent", "unsupportedOS"])
    func managerUsesAudioHelperOrReportsOneFallback(gameMode: Bool, failure: String) async throws {
        let f = try await ManagerFixture.make(), game = GameDefinition.find("genshin")!
        var settings = LaunchSettings.defaults(for: game.id); settings.compatibilityPatches = false; settings.surroundSound = true
        settings.surroundSystemSpatial = true
        let system = failure == "system"
        let saved = settings
        try await BlockingIO.run {
            try LaunchSettingsStore(paths: f.paths).save(saved, for: game.id)
            try GlobalLaunchSettingsStore(paths: f.paths).save(GlobalLaunchSettings(gameModeEnabled: gameMode))
        }
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let manifest = try RuntimeManifest.load(from: root.appendingPathComponent("App/Resources/runtime-manifest.json"))
        let id = system ? SurroundAudio.wine1122Revision3ComponentID : SurroundAudio.componentID
        let descriptor: RuntimeComponent
        if system {
            let bytes = try ContainedFileSystem(root: root).readFile(
                at: SafeRelativePath("compat/surround-audio/wine-11.22-rev3/test-component.json"), maxBytes: 4096)
            descriptor = try JSONDecoder().decode(RuntimeComponent.self, from: bytes)
            #expect(descriptor.id.rawValue == id)
        } else {
            descriptor = try #require(manifest.component(id: SafeIdentifier(id)))
        }
        let bundle = InstalledRuntimeBundle(id: try SafeIdentifier(system ? SurroundAudio.wine1122BundleID : SurroundAudio.bundleID), root: f.bundle.root,
            wineBinary: f.bundle.wineBinary, digest: f.bundle.digest, source: .download)
        let component = f.paths.runtimes.appendingPathComponent("surroundAudio").appendingPathComponent(descriptor.version.rawValue)
        let unsupported = failure == "unsupportedOS"
        let missingComponent = failure == "missingComponent" || unsupported
        let runtime = ManagerRuntimeProvider(selected: LaunchRuntimeSelection(bundle: bundle, componentIDs: ["wine-a"],
            componentRoots: missingComponent ? [:] : [.surroundAudio: component],
            compatibilityComponentIDs: missingComponent ? [:] : [.surroundAudio: id], surroundComponent: missingComponent ? nil : descriptor))
        let recipe = LaunchRecipe(game: game.id, recipeVersion: 1, verifiedBuilds: [], executable: try SafeRelativePath("StarRail.exe"),
            wrapper: .none, blockedHosts: [], hidden: [], copyIfPresent: [], timeoutFix: false, supportsDirectX12: false)
        let provider = SurroundHelper(paths: f.paths, failure: failure), log = EventLog(directory: f.paths.logs)
        let manager = LaunchManager(paths: f.paths, runtimes: runtime, prefixes: f.prefixes, preparation: f.preparation, spawner: f.spawner,
            inspector: f.inspector, runner: f.runner, clock: f.clock, log: log, gameMode: provider,
            proxyFactory: { [proxy = f.proxy] _, action in proxy.start(log: action); return proxy }, recipeOverrides: [game.id: recipe],
            sessionProvenance: { (ManagerFixture.bootSessionUUID, ManagerFixture.sessionStartTime) },
            operatingSystemVersion: OperatingSystemVersion(majorVersion: unsupported ? 15 : 26, minorVersion: 4, patchVersion: 0))
        let stream = await manager.launch(game: game, installRoot: f.installRoot, gameBuild: "probe"), events = ManagerEvents()
        let consumer = Task { for await event in stream { await events.append(event) } }
        await events.wait { if case .running = $0 { return true }; if case .failed = $0 { return true }; return false }
        if failure == "missingComponent" {
            #expect(f.spawner.calls.isEmpty)
            #expect(provider.requests.withLock { $0.isEmpty })
            await consumer.value
            return
        }
        let active = failure == "none" || system, spawn = try #require(f.spawner.calls.first)
        #expect(spawn.environment["MACGACHA_SURROUND"] == (active ? (system ? "system" : "1") : nil))
        #expect(provider.requests.withLock { $0.first?.gameModeEnabled } == (unsupported && !gameMode ? nil : gameMode))
        let snapshot = try #require(try await BlockingIO.run { try LaunchJournal(paths: f.paths).read(game: game.id) })
        #expect(snapshot.componentIDs.contains(id) == !unsupported)
        #expect(snapshot.wineBinary == spawn.executable)
        #expect(snapshot.settings.surroundSound)
        if unsupported {
            #expect(provider.requests.withLock { $0.allSatisfy { $0.surroundModule == nil } })
            if !gameMode { #expect(spawn.executable == bundle.wineBinary) }
            let persisted = try await BlockingIO.run { try LaunchSettingsStore(paths: f.paths).load(game.id) }
            #expect(persisted == saved)
        }
        let notes = await events.values.filter { if case .note(.surroundUnavailable) = $0 { return true }; return false }
        #expect(notes.count == (active ? 0 : 1))
        if !unsupported {
            #expect(throws: (any Error).self) { _ = try RuntimeStore.componentLocks(paths: f.paths, componentIDs: [id], mode: .exclusive) }
        }
        try await f.end(manager); await consumer.value
        await manager.waitForSupervision(game: game.id)
        _ = try RuntimeStore.componentLocks(paths: f.paths, componentIDs: [id], mode: .exclusive)
        await manager.flushLogs()
        let text = try String(decoding: ContainedFileSystem(root: f.paths.root).readFile(at: SafeRelativePath("Logs/macgacha.log"), maxBytes: 1 << 20), as: UTF8.self)
        #expect(!text.contains("Synthetic private"))
        if !active { #expect(text.contains("Surround audio skipped")) }
        if unsupported { #expect(text.contains("unsupportedMacOS") && !text.contains(f.paths.root.path)) }
    }
}
