// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import Testing
import LauncherCore
import RuntimeManager
@testable import Launch

@Suite(.timeLimit(.minutes(1))) struct BatteryFrameLimitLaunchTests {
    private static let model = "GraphicsSettings_Model_h123"
    private static let registry = try! SafeRelativePath("user.reg")

    @Test(arguments: [("starrail", 30), ("starrail-cn", 60)], [false, true])
    func capWinsOver120AndRestoresOnlyIfUnchanged(edition: (String, Int), userChanged: Bool) async throws {
        let (gameID, cap) = edition
        let f = try await ManagerFixture.make(logsEnabled: false, initialGame: false, gameID: gameID)
        try await configure(f, cap: cap, unlock: true)
        try await writeRegistry(f, fps: 120)
        let log = EventLog(directory: f.paths.logs), power = ManagerPowerSource(true)
        let manager = f.manager(log: log, powerSourceProbe: power), events = ManagerEvents()
        f.spawner.afterSpawn {
            let disk = try #require(try LaunchJournal(paths: f.paths).read(game: gameID))
            #expect(disk.starRailBatteryOverride?.previousFPS == [Self.model: 120])
            #expect(disk.starRailBatteryOverride?.cap == cap)
            f.inspector.update { $0.processes = [f.gameProcess]; $0.alive = [f.gameProcess.identity] }
        }
        let consumer = await f.consume(manager, events: events)
        await events.waitForRunning()
        #expect(try await readRegistry(f) == registryText(f.game.region, fps: cap))
        #expect(f.preparation.calls.first?.starRailFrameRate == nil)
        #expect((await events.values).contains { if case .note(.batteryFrameLimit(cap, true)) = $0 { true } else { false } })
        #expect(power.reads.withLock { $0 } == 1)
        power.battery.withLock { $0 = false }
        if userChanged { try await writeRegistry(f, fps: 90) }
        await manager.markReady(game: gameID)
        try await f.end(manager)
        await consumer.value
        #expect(try await readRegistry(f) == registryText(f.game.region, fps: userChanged ? 90 : 120))
        #expect(try await f.journal() == nil)
        #expect(power.reads.withLock { $0 } == 1)
        await log.flush()
        let records = try await BlockingIO.run {
            try ContainedFileSystem(root: f.paths.root).readFile(at: SafeRelativePath("Logs/macgacha.log"), maxBytes: 1 << 20)
                .split(separator: 10).map { try JSONDecoder().decode(EventLog.Record.self, from: Data($0)) }
        }
        #expect(records.filter { $0.message == "battery" }.map(\.metadata) == [["cap": String(cap), "applied": "true"]])
    }

    @Test(arguments: [false, true])
    func missingOrUnreadableValueIsUntouchedAndLaunches(badValue: Bool) async throws {
        let f = try await ManagerFixture.make(logsEnabled: false, initialGame: false)
        try await configure(f, cap: 30, unlock: true)
        let original = registryText(.global, fps: nil, malformed: badValue)
        try await writeRegistry(f, bytes: original)
        let manager = f.manager(powerSourceProbe: ManagerPowerSource(true)), events = ManagerEvents()
        f.spawner.afterSpawn { f.inspector.update { $0.processes = [f.gameProcess]; $0.alive = [f.gameProcess.identity] } }
        let consumer = await f.consume(manager, events: events)
        await events.waitForRunning()
        #expect(try await f.journal()?.starRailBatteryOverride == nil)
        let observed = await events.values
        #expect(observed.contains { if case .note(.batteryFrameLimit(cap: 30, applied: false)) = $0 { true } else { false } })
        #expect(observed.contains { if case .note(.starRailSettingsMissing) = $0 { true } else { false } })
        #expect(try await readRegistry(f) == original)
        try await f.end(manager)
        await consumer.value
        #expect(try await readRegistry(f) == original)
    }

    @Test(arguments: [Bool?.some(false), nil])
    func acOrUnknownLeavesNormal120Preparation(onBattery: Bool?) async throws {
        let f = try await ManagerFixture.make(logsEnabled: false, initialGame: false)
        try await configure(f, cap: 30, unlock: true)
        try await writeRegistry(f, fps: 60)
        let power = ManagerPowerSource(onBattery), manager = f.manager(powerSourceProbe: power), events = ManagerEvents()
        f.spawner.fail()
        let consumer = await f.consume(manager, events: events)
        await consumer.value
        #expect(f.preparation.calls.first?.starRailFrameRate == .unlock120)
        #expect(!(await events.values).contains { if case .note(.batteryFrameLimit) = $0 { true } else { false } })
        #expect(try await readRegistry(f) == registryText(.global, fps: 60))
        #expect(power.reads.withLock { $0 } == 1)
    }

    @Test func failedRecoveryCheckpointNeverWritesTheCap() async throws {
        let f = try await ManagerFixture.make(logsEnabled: false, initialGame: false)
        try await configure(f, cap: 30, unlock: true)
        try await writeRegistry(f, fps: 120)
        // The initial snapshot and log URL checkpoint precede the battery journal.
        f.journalOps.arm(afterPublications: 2)
        let manager = f.manager(powerSourceProbe: ManagerPowerSource(true)), events = ManagerEvents()
        let consumer = await f.consume(manager, events: events)
        await consumer.value
        #expect(try await readRegistry(f) == registryText(.global, fps: 120))
        #expect(f.spawner.calls.isEmpty)
        #expect(try await f.journal() == nil)
        #expect((await events.values).contains { if case .failed(let failure) = $0 { failure.stage == .prepare } else { false } })
    }

    @Test func unsupportedEditionReportsUnappliedWithoutChangingPreparation() async throws {
        let f = try await ManagerFixture.make(logsEnabled: false, initialGame: false, gameID: "zzz")
        try await configure(f, cap: 60, unlock: false)
        let manager = f.manager(powerSourceProbe: ManagerPowerSource(true)), events = ManagerEvents()
        f.spawner.fail()
        let consumer = await f.consume(manager, events: events)
        await consumer.value
        #expect((await events.values).contains { if case .note(.batteryFrameLimit(cap: 60, applied: false)) = $0 { true } else { false } })
        #expect(f.spawner.calls.count == 1)
    }

    @Test(arguments: [false, true])
    func recoveryNeverProbesOrReappliesButRestoresJournaledCap(live: Bool) async throws {
        let f = try await ManagerFixture.make(logsEnabled: false, initialGame: live)
        try await configure(f, cap: 60, unlock: true)
        try await writeRegistry(f, fps: 30)
        let saved = try await f.saveSnapshot(state: .running, processes: live ? [f.gameProcess.identity] : [])
        #expect(saved.starRailBatteryOverride == nil)
        try await BlockingIO.run {
            let journal = LaunchJournal(paths: f.paths)
            let legacy = try JSONEncoder().encode(saved)
            #expect(try JSONDecoder().decode(LaunchSession.self, from: legacy).starRailBatteryOverride == nil)
            var snapshot = saved
            snapshot.starRailBatteryOverride = StarRailBatteryOverride(cap: 30,
                prefixIdentity: try ContainedFileSystem(root: f.prefix).rootIdentity(), previousFPS: [Self.model: 120])
            try journal.write(snapshot)
            #expect(try journal.read(game: f.game.id) == snapshot)
        }
        let power = ManagerPowerSource(true), manager = f.manager(powerSourceProbe: power)
        let reattached = await manager.reattachAll()
        if live {
            #expect(reattached[f.game.id]?.starRailBatteryOverride?.cap == 30)
            #expect(try await readRegistry(f) == registryText(.global, fps: 30))
            try await f.end(manager)
            await f.waitForRestore(manager)
        }
        #expect(try await readRegistry(f) == registryText(.global, fps: 120))
        #expect(try await f.journal() == nil)
        #expect(power.reads.withLock { $0 } == 0 && f.preparation.calls.isEmpty && f.spawner.calls.isEmpty)
    }

    private func configure(_ f: ManagerFixture, cap: Int, unlock: Bool) async throws {
        try await BlockingIO.run {
            try GlobalLaunchSettingsStore(paths: f.paths).save(.init(sessionLogsEnabled: false, gameModeEnabled: false, batteryFrameLimit: cap))
            var settings = LaunchSettings.defaults(for: f.game.id)
            settings.unlockFPS = unlock; settings.compatibilityPatches = false
            try LaunchSettingsStore(paths: f.paths).save(settings, for: f.game.id)
        }
    }

    private func writeRegistry(_ f: ManagerFixture, fps: Int) async throws {
        try await writeRegistry(f, bytes: registryText(f.game.region, fps: fps))
    }

    private func writeRegistry(_ f: ManagerFixture, bytes: Data) async throws {
        try await BlockingIO.run { try ContainedFileSystem(root: f.prefix).writeAtomically(bytes, to: Self.registry) }
    }

    private func readRegistry(_ f: ManagerFixture) async throws -> Data {
        try await BlockingIO.run { try ContainedFileSystem(root: f.prefix).readFile(at: Self.registry, maxBytes: 4096) }
    }

    private func registryText(_ region: Region, fps: Int?, malformed: Bool = false) -> Data {
        let key = region == .global ? #"Software\\Cognosphere\\Star Rail"# : #"Software\\miHoYo\\崩坏：星穹铁道"#
        let value = if let fps {
            "\"\(Self.model)\"=hex:" + "{\"FPS\":\(fps)}".utf8.map { String(format: "%02x", $0) }.joined(separator: ",") + ",00\n"
        } else { malformed ? "\"\(Self.model)\"=hex:00\n" : "" }
        return Data(("WINE REGISTRY Version 2\n\n[\(key)] 100\n#time=1234\n" + value + "\"Other\"=dword:00000012\n").utf8)
    }
}
