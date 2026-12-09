// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import Synchronization
import Testing
import LauncherCore
@testable import Launch

@Suite(.timeLimit(.minutes(1))) struct LaunchVolumeIdentityTests {
    @Test func volumeThatChangesInodesOnRenameRefusesBeforeHidingAnything() async throws {
        let f = try await ManagerFixture.make(), events = ManagerEvents()
        let probed = Mutex<[URL]>([])
        let manager = f.manager(keepsFileIdentity: { url in probed.withLock { $0.append(url) }; return false })
        let consumer = await f.consume(manager, events: events)
        await consumer.value
        let result = await events.values
        let failure = try #require(result.compactMap { if case .failed(let failure) = $0 { failure } else { nil } }.first)
        #expect(failure.cause == .unsupportedVolume)
        #expect(probed.withLock { $0 } == [f.installRoot])
        #expect(!result.contains { if case .running = $0 { true } else { false } })
        #expect(try await BlockingIO.run { try LaunchJournal(paths: f.paths).read(game: f.game.id) } == nil)
        let hidden = try FileManager.default.subpathsOfDirectory(atPath: f.installRoot.path).filter { $0.contains(".macgacha-hidden") }
        #expect(hidden.isEmpty)
        await manager.flushLogs()
        let records = try await BlockingIO.run {
            let data = try ContainedFileSystem(root: f.paths.logs).readFile(at: SafeRelativePath("macgacha.log"), maxBytes: 64 << 10)
            return try data.split(separator: 10).map { try JSONDecoder().decode(EventLog.Record.self, from: Data($0)) }
        }
        #expect(records.first { $0.message == "Launch failed" }?.metadata["case"] == "launchVolumeUnsupported")
    }

    @Test func launchWithoutCompatibilityPatchesHidesNothingAndSkipsTheVolumeCheck() async throws {
        let f = try await ManagerFixture.make(), events = ManagerEvents()
        try await BlockingIO.run {
            var settings = LaunchSettings.defaults(for: "starrail"); settings.compatibilityPatches = false
            try LaunchSettingsStore(paths: f.paths).save(settings, for: "starrail")
        }
        let probed = Mutex(0)
        let manager = f.manager(keepsFileIdentity: { _ in probed.withLock { $0 += 1 }; return false })
        let consumer = await f.consume(manager, events: events)
        await events.wait { switch $0 { case .running, .failed: true; default: false } }
        let running = await events.values.contains { if case .running = $0 { true } else { false } }
        #expect(running)
        #expect(probed.withLock { $0 } == 0)
        try await f.assertOriginalRestored()
        if running { try await f.end(manager) }
        await consumer.value
    }

    @Test func localVolumeKeepsFileIdentity() throws {
        #expect(try VolumeCapabilities.keepsFileIdentityAcrossRenames(at: FileManager.default.temporaryDirectory))
    }

    /// Opt-in: `MACGACHA_SMB_ROOT=/Volumes/Share/folder` on an SMB share without persistent object IDs.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MACGACHA_SMB_ROOT"] != nil))
    func smbShareDoesNotKeepFileIdentity() throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["MACGACHA_SMB_ROOT"]!)
        #expect(try VolumeCapabilities.keepsFileIdentityAcrossRenames(at: root) == false)
    }
}
