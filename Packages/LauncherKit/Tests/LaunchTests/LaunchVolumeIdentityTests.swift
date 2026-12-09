// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import Synchronization
import Testing
import LauncherCore
@testable import Launch

@Suite(.timeLimit(.minutes(1))) struct LaunchVolumeIdentityTests {
    @Test func launchPassesTheVolumeCheckToHiddenFiles() async throws {
        let f = try await ManagerFixture.make(), events = ManagerEvents()
        let probed = Mutex<[URL]>([])
        let manager = f.manager(keepsFileIdentity: { url in probed.withLock { $0.append(url) }; return false })
        let consumer = await f.consume(manager, events: events)
        await events.waitForRunning()
        #expect(probed.withLock { $0 }.contains(f.installRoot))
        try await f.end(manager)
        await consumer.value
        try await f.assertOriginalRestored()
        #expect(try await f.journal() == nil)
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
