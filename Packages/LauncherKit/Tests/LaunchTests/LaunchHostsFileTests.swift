// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import Synchronization
import Testing
import LauncherCore
@testable import Launch

@Suite(.timeLimit(.minutes(1))) struct LaunchHostsFileTests {
    @Test(arguments: [false, true]) func earlyExitWithoutDriverEvidenceKeepsRedirectsAndRetry(processAppeared: Bool) async throws {
        let f = try await ManagerFixture.make(initialGame: processAppeared), events = ManagerEvents()
        // A prior successful session with different settings makes a retry eligible.
        try await BlockingIO.run {
            let game = f.game.id
            let recipe = try #require(Recipes.recipe(for: game))
            var settings = LaunchSettings.defaults(for: game)
            settings.metalHUD = true
            let config = LaunchConfiguration(gameBuild: "4.6.0", selection: f.runtime.selected,
                recipeVersion: recipe.recipeVersion, settings: settings)
            var prior = LaunchSession(sessionID: UUID(), game: game, installRoot: f.installRoot,
                installIdentity: try ContainedFileSystem(root: f.installRoot).rootIdentity(), prefix: f.prefix,
                bundleID: config.bundleID, runtimeDigest: config.runtimeDigest, wineBinary: f.bundle.wineBinary,
                wineserver: f.bundle.root.appendingPathComponent("bin/wineserver"), componentIDs: config.componentIDs,
                recipeVersion: recipe.recipeVersion, settings: settings, reachedRunning: true, reachedReady: true,
                confirmedRunningSeconds: 120, verifiedEndedAt: Date(timeIntervalSince1970: 500))
            prior.configuration = config
            try LaunchHistoryStore(paths: f.paths).recordVerifiedSession(prior, normal: true)
        }
        let calls = Mutex(0)
        let manager = f.manager(inspectHostsFile: { family in
            calls.withLock { $0 += 1 }
            return HostsFileInspector.inspect(contents: Data("""
                0.0.0.0 globaldp-prod-os01.starrails.com.
                2001:db8::1 globaldp-prod-cn01.juequling.com
                :: log-upload.mihoyo.com
                """.utf8), prioritizing: family)
        })
        let consumer = await f.consume(manager, events: events)
        if processAppeared {
            await events.waitForRunning()
            try await f.end(manager)
        } else {
            for second in 1...60 {
                await f.clock.waitForSleep(second, duration: .seconds(1))
                f.clock.advance(by: .seconds(1))
            }
        }
        await consumer.value
        #expect(calls.withLock { $0 } == 1)
        let result = await events.values
        let notes = result.compactMap { if case .note(.hostsFileRedirects(let matches)) = $0 { matches } else { nil } }
        let failure = try #require(result.compactMap { if case .failed(let failure) = $0 { failure } else { nil } }.first)
        let matches = try #require(notes.first)
        #expect(notes.count == 1)
        #expect(matches.entries.map(\.host) == ["globaldp-prod-os01.starrails.com", "log-upload.mihoyo.com", "globaldp-prod-cn01.juequling.com"])
        #expect(matches.totalCount == 3)
        #expect(failure.stage == .watch)
        #expect(failure.cause == nil)
        #expect(failure.diagnosis?.reason == .unknown)
        #expect(failure.diagnosis?.retryID != nil)
        #expect(failure.hostsFileRedirects == matches)

        await manager.flushLogs()
        let records = try await BlockingIO.run {
            let data = try ContainedFileSystem(root: f.paths.logs).readFile(at: SafeRelativePath("macgacha.log"), maxBytes: 64 << 10)
            let decoder = JSONDecoder()
            return try data.split(separator: 10).map { try decoder.decode(EventLog.Record.self, from: Data($0)) }
        }
        let notices = records.filter { $0.message == "Hosts file redirects detected" }
        #expect(notices.count == 1)
        #expect(notices.first?.category == "launch")
        #expect(notices.first?.metadata == ["count": "3"])
        let failed = try #require(records.first { $0.message == "Launch failed" })
        #expect(failed.metadata["cause"] == nil)
    }

    @Test(arguments: [false, true]) func emptyOrUnknownInspectionEmitsNoNote(unknown: Bool) async throws {
        let f = try await ManagerFixture.make(), events = ManagerEvents()
        let manager = f.manager(inspectHostsFile: { family in
            if unknown { return nil }
            return HostsFileInspector.inspect(contents: Data(":: localhost".utf8), prioritizing: family)
        })
        let consumer = await f.consume(manager, events: events)
        await events.waitForRunning()
        try await f.end(manager)
        await consumer.value
        let result = await events.values
        #expect(!result.contains { if case .note(.hostsFileRedirects) = $0 { true } else { false } })
        let failure = try #require(result.compactMap { if case .failed(let failure) = $0 { failure } else { nil } }.first)
        #expect(failure.cause == nil)
        #expect(failure.hostsFileRedirects == nil)
    }

    @Test func redirectsDoNotTurnAnExitAfterReadyIntoFailure() async throws {
        let f = try await ManagerFixture.make(), events = ManagerEvents()
        let manager = f.manager(inspectHostsFile: { family in
            HostsFileInspector.inspect(contents: Data(":: log-upload.mihoyo.com".utf8), prioritizing: family)
        })
        let consumer = await f.consume(manager, events: events)
        await events.waitForRunning()
        await manager.markReady(game: f.game.id)
        await events.waitForReady()
        try await f.end(manager)
        await consumer.value
        let result = await events.values
        #expect(result.contains { if case .ended(normal: true) = $0 { true } else { false } })
        #expect(!result.contains { if case .failed = $0 { true } else { false } })
    }

    @Test(arguments: [false, true]) func reattachAndRecoverySkipInspection(reattach: Bool) async throws {
        let f = try await ManagerFixture.make(initialGame: reattach)
        let calls = Mutex(0)
        let manager = f.manager(inspectHostsFile: { _ in
            calls.withLock { $0 += 1 }
            return nil
        })
        let snapshot = try await f.saveSnapshot(state: .running, processes: reattach ? [f.gameProcess.identity] : [])
        if reattach {
            #expect(await manager.reattachAll()[f.game.id]?.sessionID == snapshot.sessionID)
            try await f.end(manager)
            await f.waitForRestore(manager)
        } else {
            try await manager.recoverIfNeeded(game: f.game.id)
            #expect(try await f.journal() == nil)
        }
        #expect(calls.withLock { $0 } == 0)
    }
}
