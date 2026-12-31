// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore
import RuntimeManager
import Synchronization
import TestSupport
import Testing
@testable import Launch

@Suite(.timeLimit(.minutes(1))) struct LaunchOptionPlayTests {
    @Test func runtimeCapabilitiesComeFromThePinnedSelection() async throws {
        let f = try await ManagerFixture.make(logsEnabled: false, initialGame: false)
        try GlobalLaunchSettingsStore(paths: f.paths).save(.init(debugMode: .init(enabled: true)))
        try LaunchOptionsStore(paths: f.paths).save(.init(d3dmetal: ["metalFX": "off"]), for: f.game.id)
        let root = f.bundle.root
        let fs = try ContainedFileSystem(root: root)
        try fs.createDirectory(at: SafeRelativePath("share/macgacha"))
        let selected = LaunchRuntimeSelection(bundle: f.bundle, componentIDs: f.runtime.selected.componentIDs,
            componentRoots: [.jadeite: f.paths.runtimes.appendingPathComponent("jadeite"), .d3dmetal: root],
            compatibilityComponentIDs: [.jadeite: "jadeite-a"])
        let runtime = ChangingGraphicsCapabilities(selected: selected, root: root)
        f.spawner.fail(.processSpawnFailed(errno: 1))
        await (await f.consume(f.manager(runtimes: runtime), events: ManagerEvents())).value
        #expect(LaunchOptions.runtimeVariables(at: root) == ["D3DM_ENABLE_METALFX"])
        #expect(f.spawner.calls.first?.environment["D3DM_ENABLE_METALFX"] == "0")
    }

    private actor ChangingGraphicsCapabilities: LaunchRuntimeProviding {
        let selected: LaunchRuntimeSelection
        let root: URL
        var reads = 0
        init(selected: LaunchRuntimeSelection, root: URL) {
            self.selected = selected; self.root = root
        }
        func selection(for settings: LaunchSettings) async throws -> LaunchRuntimeSelection {
            reads += 1
            if reads == 2 {
                try await BlockingIO.run { [root] in
                    let data = Data(#"{"schema":1,"variables":["D3DM_ENABLE_METALFX"]}"#.utf8)
                    try ContainedFileSystem(root: root).writeAtomically(data, to: D3DMetalGraphics.launchOptionsPath)
                }
            }
            return selected
        }
    }

    @Test func debugOffPreservesCommandAndEveryFileWithoutOpeningOptions() async throws {
        let f = try await ManagerFixture.make(logsEnabled: false, initialGame: false)
        let fs = try ContainedFileSystem(root: f.temp.url)
        let optionsFile = try SafeRelativePath("store/LaunchOptions/starrail.json")
        try fs.createDirectory(at: SafeRelativePath("store/LaunchOptions"))
        let reads = Mutex(0)
        let store = LaunchOptionsStore(paths: f.paths, beforeRead: { reads.withLock { $0 += 1 } })
        // Both launches use the same synthetic spawn failure, with volatile log timestamps suppressed.
        let log = EventLog(directory: f.paths.logs, pendingRecords: 128, beforeWrite: { throw LauncherError.cancelled })
        f.spawner.fail(.processSpawnFailed(errno: 1))
        let baseline = f.manager(log: log, launchOptionsStore: store)
        await (await f.consume(baseline, events: ManagerEvents())).value
        let expected = try snapshot(fs)
        let options = LaunchOptions(d3dmetal: ["avx": "on"], arguments: "-label Debug", variables: "d3dm_max_fps=144")
        try store.save(options, for: f.game.id)
        let input = try fs.readFile(at: optionsFile, maxBytes: 65_536)

        let manager = f.manager(log: log, launchOptionsStore: store)
        await (await f.consume(manager, events: ManagerEvents())).value
        let calls = f.spawner.calls
        try #require(calls.count == 2)
        #expect(calls[0].arguments == calls[1].arguments)
        #expect(calls[0].environment == calls[1].environment)
        #expect(calls[0].executable == calls[1].executable)
        #expect(calls[0].outputDiscarded == calls[1].outputDiscarded)
        #expect(reads.withLock { $0 } == 0)
        #expect(try fs.readFile(at: optionsFile, maxBytes: 65_536) == input)
        var actual = try snapshot(fs)
        actual[optionsFile.description] = nil
        #expect(actual == expected)

        let resolved = try LaunchResolver.resolve(recipe: #require(Recipes.recipe(for: f.game.id)),
            settings: LaunchSettings.defaults(for: f.game.id), installRoot: f.installRoot, prefix: f.prefix,
            wineBinary: f.bundle.wineBinary, proxyPort: f.proxy.port,
            componentRoots: [.jadeite: f.paths.runtimes.appendingPathComponent("jadeite")], baseEnvironment: [:])
        #expect(calls[1].arguments == resolved.arguments)
        #expect(calls[1].environment == resolved.environment)
        #expect(resolved.launchOptionChanges.isEmpty)
    }

    @Test(arguments: [false, true])
    func optionsApplyRegardlessOfRecorderAdmissionAndExcludeSuccessfulProof(acceptRecording: Bool) async throws {
        let f = try await ManagerFixture.make(logsEnabled: false)
        try GlobalLaunchSettingsStore(paths: f.paths).save(GlobalLaunchSettings(sessionLogsEnabled: false,
            debugMode: DebugModeSettings(enabled: true, profile: .graphics)))
        var settings = LaunchSettings.defaults(for: f.game.id)
        settings.backend = .dxmt
        try LaunchSettingsStore(paths: f.paths).save(settings, for: f.game.id)
        let reads = Mutex(0)
        let store = LaunchOptionsStore(paths: f.paths, beforeRead: { reads.withLock { $0 += 1 } })
        try store.save(LaunchOptions(dxmt: ["sync": "off"], arguments: #"-label "two words""#,
            variables: "DXMT_SHADER_CACHE=private-value\nWINE_TEST=ok"), for: f.game.id)
        try RuntimeAutomaticUpdateStore(paths: f.paths).retain(familyID: "bundle-dxmt", previousID: "previous-runtime",
            replacementID: f.bundle.id.rawValue)
        let ready = TestEvent(), capture = Mutex<LaunchRecorder?>(nil)
        let manager = f.manager(inspectHostsFile: { _ in try? await ready.wait(); return nil },
            recordingDisk: OptionsTestDisk(bytes: acceptRecording ? 10 << 30 : 0), didPrepareRecording: { recorder in
                capture.withLock { $0 = recorder }
                ready.signal()
            }, launchOptionsStore: store)
        let events = ManagerEvents(), consumer = await f.consume(manager, events: events)
        await events.waitForRunning()
        let spawn = try #require(f.spawner.calls.first)
        #expect(spawn.environment["WINEMSYNC"] == "0")
        #expect(spawn.environment["WINE_TEST"] == "ok")
        #expect(spawn.environment["DXMT_SHADER_CACHE"] == nil)
        #expect(Array(spawn.arguments.dropFirst(2)) == ["--", "-label", "two words"])
        #expect((spawn.environment["DXMT_LOG_LEVEL"] == "debug") == acceptRecording)
        #expect(reads.withLock { $0 } == 1)
        let session = try #require(await f.journal())
        #expect(session.launchOptionsApplied == true)
        #expect((session.recording != nil) == acceptRecording)
        #expect(await !manager.markRecording(game: f.game.id, name: "another-session"))
        if let name = session.recording { #expect(await manager.markRecording(game: f.game.id, name: name)) }
        await manager.markReady(game: f.game.id)
        await events.waitForReady()
        await f.clock.waitForSleep(1, duration: .seconds(3))
        f.clock.advance(by: .seconds(120))
        await f.clock.waitForSleep(2, duration: .seconds(3))
        try await f.end(manager)
        await consumer.value
        #expect(try await manager.successfulLaunches().isEmpty)
        #expect(try RuntimeAutomaticUpdateStore(paths: f.paths).load().replacements.first?.verified == false)
        await manager.flushLogs()
        let logFS = try ContainedFileSystem(root: f.paths.logs)
        let log = String(decoding: try logFS.readFile(at: SafeRelativePath("macgacha.log"), maxBytes: 65_536), as: UTF8.self)
        let warnings = log.split(separator: "\n").filter { $0.contains("Launch option lines skipped") }
        let warning = try #require(warnings.first)
        #expect(warnings.count == 1)
        #expect(warning.contains(#""count":"1""#))
        #expect(!warning.contains("DXMT_SHADER_CACHE") && !warning.contains("private-value"))
        if acceptRecording {
            let recorder = try #require(capture.withLock { $0 })
            await recorder.waitUntilFinished()
            let fs = try ContainedFileSystem(root: recorder.directory)
            let manifest = try RecordingStore.read(fs)
            #expect(manifest.launchOptionChanges?.contains(LaunchOptionChange(name: "WINEMSYNC", value: "0", replaced: "1")) == true)
            let summary = try RecordingSummary.render(in: fs, manifest: manifest)
            #expect(summary.contains("user marker"))
            #expect(await !manager.markRecording(game: f.game.id, name: recorder.name))
            #expect(summary.contains("Changed launch options\n    WINEMSYNC = 0 (was 1)"))
            #expect(summary.contains("arguments = -label \"two words\""))
            #expect(summary.contains("Skipped launch options\n    DXMT_SHADER_CACHE: owned by a row"))
            #expect(!summary.contains("private-value"))
        }
    }

    @Test func corruptOptionsProduceOnePathFreeWarningAndLaunchContinues() async throws {
        let f = try await ManagerFixture.make(logsEnabled: false, initialGame: false)
        let fs = try ContainedFileSystem(root: f.paths.root)
        try GlobalLaunchSettingsStore(paths: f.paths).save(GlobalLaunchSettings(sessionLogsEnabled: false,
            debugMode: DebugModeSettings(enabled: true)))
        try fs.writeAtomically(Data("private-invalid-options".utf8), to: SafeRelativePath("LaunchOptions/starrail.json"))
        f.spawner.fail(.processSpawnFailed(errno: 1))
        let manager = f.manager(recordingDisk: OptionsTestDisk(bytes: 0))
        await (await f.consume(manager, events: ManagerEvents())).value
        await manager.flushLogs()
        #expect(f.spawner.calls.count == 1)
        let data = try fs.readFile(at: SafeRelativePath("Logs/macgacha.log"), maxBytes: 65_536)
        let warnings = String(decoding: data, as: UTF8.self).split(separator: "\n").filter { $0.contains("Launch options ignored") }
        #expect(warnings.count == 1)
        #expect(warnings.allSatisfy { !$0.contains("private-invalid-options") && !$0.contains(f.paths.root.path) })
    }

    @Test func reattachmentAndPreviousConfigurationRetryNeverOpenOptions() async throws {
        let f = try await ManagerFixture.make(logsEnabled: false)
        let first = f.manager(), events = ManagerEvents(), consumer = await f.consume(first, events: events)
        await events.waitForRunning()
        await first.markReady(game: f.game.id)
        await events.waitForReady()
        await f.clock.waitForSleep(1, duration: .seconds(3))
        f.clock.advance(by: .seconds(120))
        await f.clock.waitForSleep(2, duration: .seconds(3))
        try await f.end(first)
        await consumer.value
        let baseline = try #require(try await first.successfulLaunches()[f.game.id])

        let reads = Mutex(0)
        let store = LaunchOptionsStore(paths: f.paths, beforeRead: { reads.withLock { $0 += 1 } })
        try store.save(LaunchOptions(d3dmetal: ["avx": "on"]), for: f.game.id)
        try GlobalLaunchSettingsStore(paths: f.paths).save(GlobalLaunchSettings(sessionLogsEnabled: false,
            debugMode: DebugModeSettings(enabled: true)))
        var settings = baseline.configuration.settings
        settings.metalHUD = true
        try LaunchSettingsStore(paths: f.paths).save(settings, for: f.game.id)
        f.spawner.fail(.processSpawnFailed(errno: 1))
        let manager = f.manager(recordingDisk: OptionsTestDisk(bytes: 0), launchOptionsStore: store)
        let process = f.gameProcess
        f.inspector.update { $0.processes = [process]; $0.alive = [process.identity] }
        let snapshot = try await f.saveSnapshot(state: .running, processes: [process.identity])
        let startup = await manager.reattachStartup()
        #expect(startup.sessions[f.game.id]?.sessionID == snapshot.sessionID)
        #expect(await manager.liveSession(for: f.game.id)?.sessionID == snapshot.sessionID)
        #expect(reads.withLock { $0 } == 0)
        // The first launch already used two grace periods on this clock.
        // Wait for the reattached watcher before advancing its deadline.
        await f.clock.waitForSleep(3, duration: .seconds(3))
        try await f.end(manager)
        await f.waitForRestore(manager)
        #expect(try await f.journal() == nil)
        let attempt = ManagerEvents()
        await (await f.consume(manager, events: attempt)).value
        #expect(f.spawner.calls.last?.environment["ROSETTA_ADVERTISE_AVX"] == "1")
        let retryID = try #require(await attempt.values.compactMap { event in
            if case .failed(let failure) = event { failure.diagnosis?.retryID } else { nil }
        }.last)
        for await _ in try await manager.retryLastSuccessful(game: f.game, installRoot: f.installRoot, gameBuild: "4.6.0", retryID: retryID) {}
        #expect(reads.withLock { $0 } == 1)
        #expect(f.spawner.calls.count == 3)
        #expect(f.spawner.calls.last?.environment["ROSETTA_ADVERTISE_AVX"] == nil)
        #expect(try await manager.successfulLaunches()[f.game.id] == baseline)
    }

    @Test func installedGraphicsAdvertisesOptionsForAnOlderAssembledBundle() async throws {
        let f = try await ManagerFixture.make(logsEnabled: false, initialGame: false)
        let graphics = f.paths.runtimes.appendingPathComponent("graphics")
        let fs = try ContainedFileSystem(root: f.paths.root)
        try fs.writeAtomically(Data(#"{"schema":1,"variables":["WINEMSYNC"]}"#.utf8),
            to: SafeRelativePath("Runtimes/graphics/share/macgacha/launch-options.json"))
        try GlobalLaunchSettingsStore(paths: f.paths).save(GlobalLaunchSettings(sessionLogsEnabled: false,
            debugMode: DebugModeSettings(enabled: true)))
        try LaunchOptionsStore(paths: f.paths).save(LaunchOptions(d3dmetal: ["sync": "off"]), for: f.game.id)
        let selection = try await f.runtime.selection(for: LaunchSettings.defaults(for: f.game.id))
        var roots = selection.componentRoots
        roots[.d3dmetal] = graphics
        let provider = ManagerRuntimeProvider(selected: LaunchRuntimeSelection(bundle: selection.bundle,
            componentIDs: selection.componentIDs, componentRoots: roots, compatibilityComponentIDs: selection.compatibilityComponentIDs))
        f.spawner.fail(.processSpawnFailed(errno: 1))
        let manager = f.manager(runtimes: provider, recordingDisk: OptionsTestDisk(bytes: 0))
        await (await f.consume(manager, events: ManagerEvents())).value
        #expect(f.spawner.calls.first?.environment["WINEMSYNC"] == "0")
    }

    private func snapshot(_ fs: ContainedFileSystem) throws -> [String: Data] {
        try Dictionary(uniqueKeysWithValues: fs.inspectTree().map { entry in
            let bytes = if entry.type == .regularFile { try fs.readFile(at: entry.path, maxBytes: 1 << 20) }
                else { Data((entry.linkTarget ?? "").utf8) }
            return (entry.path.description, bytes)
        })
    }
}

private struct OptionsTestDisk: DiskSpaceProbe {
    let bytes: Int64
    func availableBytes(at _: URL) -> Int64 { bytes }
}
