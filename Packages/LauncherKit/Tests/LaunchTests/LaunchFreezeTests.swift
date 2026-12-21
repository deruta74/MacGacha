// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore
import RuntimeManager
import Testing
@testable import Launch

@Suite struct LaunchFreezeTests {
    @Test func liveReportSurvivesVerificationAndRelaunchWithoutBecomingSuccessful() async throws {
        let f = try await ManagerFixture.make(logsEnabled: false)
        let events = ManagerEvents(), manager = f.manager()
        let consumer = await f.consume(manager, events: events)
        await events.waitForRunning()
        let session = try #require(try await manager.launchHistory().recent[f.game.id])
        #expect(session.endedAt == nil)
        #expect(session.freezeStage == nil)
        await #expect(throws: LauncherError.self) {
            try await manager.markFreeze(game: f.game.id, sessionID: UUID(), stage: .login)
        }
        try await manager.markFreeze(game: f.game.id, sessionID: session.sessionID, stage: .worldLoading)
        #expect(try await manager.launchHistory().recent[f.game.id]?.freezeStage == .worldLoading)
        await manager.markReady(game: f.game.id)
        await events.waitForReady()
        await f.clock.waitForSleep(1, duration: .seconds(3))
        f.clock.advance(by: .seconds(120))
        await f.clock.waitForSleep(2, duration: .seconds(3))
        try await f.end(manager)
        await consumer.value
        let snapshot = try await f.manager().launchHistory()
        #expect(snapshot.successful.isEmpty)
        #expect(snapshot.recent[f.game.id]?.freezeStage == .worldLoading)
        #expect(snapshot.recent[f.game.id]?.endedAt != nil)
        try await f.assertOriginalRestored()
    }

    @Test func lateReportRestoresExactlyOneBaselineAndIsIdempotent() async throws {
        let f = try await ManagerFixture.make(initialGame: false)
        let first = try session(f, at: 500, build: "1.0")
        let next = try session(f, at: 600, build: "1.1")
        try await BlockingIO.run {
            let store = LaunchHistoryStore(paths: f.paths)
            try store.recordVerifiedSession(first, normal: true)
            try store.recordVerifiedSession(next, normal: true)
            try store.recordVerifiedSession(next, normal: true)
            #expect(try store.load()[next.game]?.sessionID == next.sessionID)
            #expect(throws: LauncherError.self) {
                try store.markFreeze(game: next.game, sessionID: first.sessionID, stage: .playing)
            }
            try store.markFreeze(game: next.game, sessionID: next.sessionID, stage: .exit)
            try store.recordVerifiedSession(next, normal: true)
            try store.markFreeze(game: next.game, sessionID: next.sessionID, stage: .playing)
            try store.recordVerifiedSession(first, normal: true)
            let history = try LaunchHistoryStore(paths: f.paths).snapshot()
            #expect(history.successful[next.game]?.sessionID == first.sessionID)
            #expect(history.recent[next.game]?.sessionID == next.sessionID)
            #expect(history.recent[next.game]?.freezeStage == .playing)
            #expect(history.recent[next.game]?.configuration.environment?.macOSBuild == "26C62")
            #expect(throws: LauncherError.self) {
                try store.markFreeze(game: "genshin", sessionID: next.sessionID, stage: .playing)
            }
        }
    }

    @Test(arguments: [true, false])
    func shortOrAbnormalLaunchRemainsReportableWithoutChangingBaseline(normal: Bool) async throws {
        let f = try await ManagerFixture.make(initialGame: false)
        let first = try session(f, at: 500)
        let next = try session(f, at: 600, seconds: normal ? 5 : 120)
        try await BlockingIO.run {
            let store = LaunchHistoryStore(paths: f.paths)
            try store.recordVerifiedSession(first, normal: true)
            try store.recordVerifiedSession(next, normal: normal)
            let history = try store.snapshot()
            #expect(history.recent[next.game]?.sessionID == next.sessionID)
            #expect(history.successful[next.game]?.sessionID == first.sessionID)
            try store.markFreeze(game: next.game, sessionID: next.sessionID, stage: .login)
            #expect(try store.snapshot().recent[next.game]?.freezeStage == .login)
            #expect(try store.load()[next.game]?.sessionID == first.sessionID)
        }
    }

    @Test func legacyHistoryHasNoInventedSessionOrEnvironment() async throws {
        let f = try await ManagerFixture.make(initialGame: false)
        let first = try session(f, at: 500)
        try await BlockingIO.run {
            let store = LaunchHistoryStore(paths: f.paths)
            try store.recordVerifiedSession(first, normal: true)
            let fs = try ContainedFileSystem(root: f.paths.root)
            let file = try SafeRelativePath("LaunchHistory/last-successful.json")
            let data = try fs.readFile(at: file, maxBytes: 1 << 20)
            var root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            root["latest"] = nil
            var games = try #require(root["games"] as? [String: Any])
            var baseline = try #require(games[first.game] as? [String: Any])
            var config = try #require(baseline["configuration"] as? [String: Any])
            config["environment"] = nil
            baseline["configuration"] = config
            games[first.game] = baseline
            root["games"] = games
            try fs.writeAtomically(JSONSerialization.data(withJSONObject: root), to: file)
            let history = try store.snapshot()
            #expect(history.successful[first.game]?.sessionID == first.sessionID)
            #expect(history.successful[first.game]?.configuration.environment == nil)
            #expect(history.recent.isEmpty)
            #expect(throws: LauncherError.self) {
                try store.markFreeze(game: first.game, sessionID: first.sessionID, stage: .exit)
            }
            let next = try session(f, at: 700)
            try store.recordVerifiedSession(next, normal: true)
            try store.markFreeze(game: next.game, sessionID: next.sessionID, stage: .exit)
            #expect(try store.load()[next.game]?.sessionID == first.sessionID)
        }
    }

    @Test func humanReportRevokesOnlyTheFrozenBaseline() async throws {
        let f = try await ManagerFixture.make(initialGame: false)
        let first = try session(f, at: 500)
        try await BlockingIO.run { try LaunchHistoryStore(paths: f.paths).recordVerifiedSession(first, normal: true) }
        let manager = f.manager()
        let diagnosis = await manager.diagnose(game: f.game.id, gameBuild: "4.6.0", reason: .runtime)
        let id = try #require(diagnosis.retryID)
        try await manager.markFreeze(game: f.game.id, sessionID: first.sessionID, stage: .login)
        #expect(try await manager.successfulLaunches().isEmpty)
        await #expect(throws: LaunchConfigurationError.self) {
            try await manager.retryLastSuccessful(game: f.game, installRoot: f.installRoot, gameBuild: "4.6.0", retryID: id)
        }
        #expect(f.spawner.calls.isEmpty)
    }

    @Test func reportAfterAVerifiedEndWithdrawsTheCleanupProof() async throws {
        let f = try await ManagerFixture.make(initialGame: false)
        let last = try session(f, at: 500)
        let store = RuntimeAutomaticUpdateStore(paths: f.paths)
        try await BlockingIO.run {
            try LaunchHistoryStore(paths: f.paths).recordVerifiedSession(last, normal: true)
            try store.retain(familyID: "bundle-dxmt", previousID: "old-wine", replacementID: last.bundleID)
            try store.recordVerifiedSession(bundleID: last.bundleID, componentIDs: [], confirmedRunningSeconds: 120, sessionID: last.sessionID)
            #expect(try store.load().replacements.first?.verified == true)
        }
        try await f.manager().markFreeze(game: f.game.id, sessionID: last.sessionID, stage: .exit)
        let kept = try await BlockingIO.run { try store.load().replacements }
        #expect(kept.map(\.previousID) == ["old-wine"])
        #expect(kept.first?.verified == false)
    }

    private func session(_ f: ManagerFixture, at time: TimeInterval, build: String = "4.6.0", seconds: Double = 120) throws -> LaunchSession {
        let recipe = try #require(Recipes.recipe(for: f.game.id))
        let config = LaunchConfiguration(gameBuild: build, selection: f.runtime.selected,
            recipeVersion: recipe.recipeVersion, settings: .defaults(for: f.game.id),
            environment: LaunchEnvironment(macOSVersion: "27.3.0", macOSBuild: "26C62", appVersion: "0.5.1", legacy: false))
        var session = LaunchSession(sessionID: UUID(), game: f.game.id, installRoot: f.installRoot,
            installIdentity: FileSystemIdentity(volumeUUID: nil, device: 1, inode: 2), prefix: f.prefix,
            bundleID: config.bundleID, runtimeDigest: config.runtimeDigest, wineBinary: f.bundle.wineBinary,
            wineserver: f.bundle.root.appendingPathComponent("bin/wineserver"), componentIDs: config.componentIDs,
            recipeVersion: config.recipeVersion, settings: config.settings, reachedRunning: true, reachedReady: true,
            confirmedRunningSeconds: seconds, verifiedEndedAt: Date(timeIntervalSince1970: time))
        session.configuration = config
        return session
    }
}
