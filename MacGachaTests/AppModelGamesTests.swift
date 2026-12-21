// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import AppKit
import Darwin
import Foundation
import Observation
import Synchronization
import Testing
import LauncherCore
import DownloadEngine
import RuntimeManager
import GameLibrary
import Sophon
import Launch
@testable import MacGacha

@Suite(.serialized) @MainActor
struct AppModelGamesTests {
    @Test(.timeLimit(.minutes(1)), arguments: ["success", "off", "cancelPlay", "pause", "quiet", "failure", "changed",
        "differentBuild", "differentFolder", "setup", "queue", "otherPlay"])
    func playAfterUpdateIsBoundToOneExplicitSuccessfulUpdate(scenario: String) async throws {
        let id = "genshin", launches = LocationLaunchSpy()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let drain = GameReadGate()
        drain.release()
        let (model, fake, _) = try gameFixture(fake: FakeGameServices(idleDrain: drain), launches: launches,
            foreground: { true }, home: root)
        defer { fake.finish(); try? FileManager.default.removeItem(at: root) }
        fake.setStatus(.updateAvailable(from: "1.0", to: "2.0"), for: id)
        fake.setStatus(.installed(tag: "1.0"), for: "zzz")
        model.debugLaunchRuntimesReady = true
        await model.start()
        if scenario != "off" {
            model.setPlayAfterUpdate(true, for: id)
            #expect(model.updatePlay?.gameID == id)
        }
        if scenario == "queue" {
            model.updateQueue.entries = [.init(id: id, source: model.gameRecord(id), automatic: true)]
            model.beginQueuedGame(id)
        } else { model.updateGame(id) }
        let update = try #require(model.gameTask)
        var opened = fake.opened.stream.makeAsyncIterator()
        _ = await opened.next()
        if scenario == "cancelPlay" {
            model.setPlayAfterUpdate(false, for: id)
            #expect(model.gameOperation?.id == id && !update.isCancelled)
        } else if scenario == "changed" {
            // Changing away and back also revokes the one-shot request.
            var settings = model.launchSettings(for: id)
            settings.profileSlot = 2
            try model.saveLaunchSettings(settings, for: id)
            #expect(model.updatePlay == nil)
            settings.profileSlot = 1
            try model.saveLaunchSettings(settings, for: id)
            await model.settingsWriteTask?.value
        } else if scenario == "otherPlay" {
            model.play("zzz")
            #expect(model.updatePlay == nil)
            await model.launchTasks["zzz"]?.value
        } else if scenario == "differentFolder" {
            fake.setLocation(URL(fileURLWithPath: "/inert/another"), for: id)
        } else if scenario == "setup" { model.debugLaunchRuntimesReady = false }
        fake.setStatus(.installed(tag: scenario == "differentBuild" ? "3.0" : "2.0"), for: id)
        switch scenario {
        case "pause": model.pauseGame(id)
        case "quiet": break
        case "failure": fake.fail(.transport("injected"))
        default: fake.emit(.phase(.completed))
        }
        fake.finish()
        await update.value
        await model.launchTasks[id]?.value
        #expect(model.updatePlay == nil)
        #expect(launches.count == (["success", "otherPlay"].contains(scenario) ? 1 : 0))
        if scenario == "success" {
            #expect(launches.lastRecord?.installed?.tag == "2.0")
            #expect(drain.entered)
            #expect(launches.lastProfile == .afterUpdate(.primary))
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["background", "locked", "denied", "stale", "cancelled", "revoked", "region", "anotherUpdate", "newRelease"])
    func backgroundUpdateRequiresOneCurrentAuthenticatedPlayAction(scenario: String) async throws {
        let id = "genshin", launches = LocationLaunchSpy(), center = TestGameNotificationCenter()
        let session = UpdatePlaySession()
        let (model, fake, _) = try gameFixture(launches: launches, notifications: center,
            foreground: { session.foreground }, unlocked: { session.unlocked })
        defer { fake.finish() }
        fake.setStatus(.updateAvailable(from: "1.0", to: "2.0"), for: id)
        model.debugLaunchRuntimesReady = true
        center.authorization = scenario == "denied" ? .denied : .allowed
        fake.setStatus(.updateAvailable(from: "1.0", to: "3.0"), for: "zzz")
        await model.start()
        model.setPlayAfterUpdate(true, for: id)
        model.updateGame(id)
        let update = try #require(model.gameTask)
        var opened = fake.opened.stream.makeAsyncIterator()
        _ = await opened.next()
        session.foreground = scenario == "locked"; session.unlocked = scenario != "locked"
        if scenario == "region" {
            model.regionLoadingEnabled = false
            model.region = .mainlandChina
        }
        fake.setStatus(.installed(tag: "2.0"), for: id)
        fake.emit(.phase(.completed)); fake.finish()
        await update.value
        await model.notificationTask?.value
        #expect(launches.count == 0 && model.launchSlotOwner == nil)
        #expect(model.updatePlay?.isReady == true)
        if scenario == "denied" {
            #expect(center.delivered.isEmpty)
            return
        }
        let alert = try #require(center.delivered.last)
        #expect(alert.kind == .updateFinished && alert.offersPlay)
        #expect(!alert.body.contains("Profile"))
        session.foreground = true; session.unlocked = true
        if scenario == "newRelease" {
            model.setGameState(id, GameState(status: .updateAvailable(from: "2.0", to: "3.0")))
            #expect(model.updatePlay == nil)
            #expect(model.canOfferPlayAfterUpdate(id))
            center.onPlay?(id, alert.id)
            #expect(launches.count == 0)
            return
        }
        if scenario == "anotherUpdate" {
            #expect(model.canOfferPlayAfterUpdate("zzz"))
            model.setPlayAfterUpdate(true, for: "zzz")
            center.onPlay?(id, alert.id)
            #expect(model.updatePlay?.gameID == "zzz")
            #expect(model.updatePlay?.phase == .armed)
            #expect(launches.count == 0)
            return
        }
        if scenario == "region" {
            #expect(model.region == .mainlandChina)
            let ready = try #require(model.updatePlay)
            model.revealUpdatedGame(ready)
            #expect(model.region == .global)
            #expect(model.updatePlay == ready && launches.count == 0)
            model.region = .mainlandChina
            center.onPlay?(id, alert.id)
            await model.launchTasks[id]?.value
            #expect(model.region == .global)
            #expect(launches.count == 1)
            return
        }
        if scenario == "revoked" {
            model.markGameRecordUnread(id)
            #expect(model.updatePlay == nil)
            return
        }
        center.onResponse?(id)
        #expect(model.launchSlotOwner == nil)
        center.onPlay?(id, UUID().uuidString)
        #expect(model.launchSlotOwner == nil)
        if scenario == "cancelled" { model.setPlayAfterUpdate(false, for: id) }
        if scenario == "stale" { fake.setStatus(.installed(tag: "3.0"), for: id) }
        center.onPlay?(id, alert.id)
        await model.launchTasks[id]?.value
        center.onPlay?(id, alert.id)
        await model.launchTasks[id]?.value
        #expect(launches.count == (["stale", "cancelled"].contains(scenario) ? 0 : 1))
        #expect(model.updatePlay == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func leavingDuringUpdatePlayPreflightKeepsTheReadyGame() async throws {
        let id = "genshin", launches = LocationLaunchSpy(), center = TestGameNotificationCenter()
        let session = UpdatePlaySession(), reserved = LaunchReservationProbe()
        let (model, fake, _) = try gameFixture(launches: launches, notifications: center,
            foreground: {
                // The player leaves once Play has reserved the launch.
                if reserved.model?.launchSlotOwner != nil { session.foreground = false }
                return session.foreground
            }, unlocked: { session.unlocked })
        defer { fake.finish() }
        reserved.model = model
        fake.setStatus(.updateAvailable(from: "1.0", to: "2.0"), for: id)
        model.debugLaunchRuntimesReady = true
        center.authorization = .allowed
        await model.start()
        model.setPlayAfterUpdate(true, for: id)
        model.updateGame(id)
        let update = try #require(model.gameTask)
        var opened = fake.opened.stream.makeAsyncIterator()
        _ = await opened.next()
        fake.setStatus(.installed(tag: "2.0"), for: id)
        fake.emit(.phase(.completed)); fake.finish()
        await update.value
        await model.launchTasks[id]?.value
        await model.notificationTask?.value
        #expect(launches.count == 0 && model.launchSlotOwner == nil)
        let ready = try #require(model.updatePlay)
        #expect(ready.isReady)
        let alert = try #require(center.delivered.last)
        #expect(alert.offersPlay && alert.id == ready.id.uuidString)
        reserved.model = nil
        session.foreground = true
        center.onPlay?(id, alert.id)
        await model.launchTasks[id]?.value
        #expect(launches.count == 1)
        #expect(model.updatePlay == nil)
    }

    @Test(arguments: [false, true])
    func unreadableInstalledRecordDoesNotOfferPlayOrLaunchDetails(failDuringRefresh: Bool) async throws {
        let id = "genshin", launches = LocationLaunchSpy()
        let (model, fake, _) = try gameFixture(launches: launches)
        fake.setStatus(.installed(tag: "1.0"), for: id)
        model.debugLaunchRuntimesReady = true
        await model.start()
        #expect(model.canPlayFromDock(id))
        fake.setStatus(.unknown, for: id)
        fake.failRecordReads(10, for: id)
        if failDuringRefresh {
            model.gameLastRefresh = [:]
            await model.refreshGames()
            #expect(model.primaryGameAction(id) == .preparing)
            #expect(!model.canPlayFromDock(id))
        }
        model.play(id)
        await model.launchTasks[id]?.value
        #expect(model.primaryGameAction(id) == .preparing)
        #expect(model.launchState(for: id) == nil && model.launchFailures[id] == nil)
        #expect(launches.count == 0)
        fake.failRecordReads(0, for: id)
        fake.setStatus(.installed(tag: "1.0"), for: id)
        await model.refreshGames() // Retry the local read even inside the remote throttle.
        #expect(model.canPlayFromDock(id))
    }

    @Test(.timeLimit(.minutes(1))) func crossRegionShortcutWaitsForDestinationUpdate() async throws {
        let gate = GameReadGate(), id = "genshin-cn", launches = LocationLaunchSpy()
        let fake = FakeGameServices(statusGates: [id: gate])
        let (model, _, _) = try gameFixture(fake: fake, launches: launches, hidden: true)
        fake.setStatus(.updateAvailable(from: "1.0", to: "2.0"), for: id)
        model.debugLaunchRuntimesReady = true
        await model.start()
        #expect(model.region == .global)
        let shortcut = Task { await model.playFromShortcut(id) }
        defer { gate.release() }
        await gate.waitUntilEntered()
        #expect(model.launchSlotOwner == nil && launches.count == 0)
        gate.release(); await shortcut.value
        await model.launchTasks[id]?.value
        #expect(launches.count == 0)
        #expect(model.notificationSelection?.gameID == id)
        #expect(model.primaryGameAction(id) == .update(to: "2.0"))
    }

    @Test(.timeLimit(.minutes(1))) func matchingOtherRegionRecordDoesNotDiscardUpdateOffer() async throws {
        let gate = GameReadGate(), id = "genshin"
        let fake = FakeGameServices(sandboxGates: [id: gate])
        let (model, _, _) = try gameFixture(fake: fake)
        fake.setStatus(.paused(.update), for: id)
        model.applyLocalGameRecord(try await fake.record(id), id: id, status: .paused(.update))
        fake.setStatus(.updateAvailable(from: "2.0", to: "3.0"), for: id)
        let global = Task { await model.refreshGames(in: .global) }
        defer { gate.release() }
        await gate.waitUntilEntered()
        await model.refreshGames(in: .mainlandChina)
        #expect(model.gameRecord(id)?.installed?.tag == "2.0")
        gate.release(); await global.value
        #expect(model.primaryGameAction(id) == .update(to: "3.0"))
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func recheckUsesNewerLaunchableRecord(duringFailure: Bool) async throws {
        let id = "genshin", gate = GameReadGate(), fake = FakeGameServices()
        let launches = LocationLaunchSpy {
            guard duringFailure else { return [] }
            fake.gateNextCapturedRecordRead(gate)
            return [.failed(LaunchFailure(stage: .spawn, message: "Injected launch failure", logURL: nil, unverifiedBuild: false))]
        }
        let (model, _, _) = try gameFixture(fake: fake, launches: launches)
        fake.setStatus(.installed(tag: "1.0"), for: id)
        await model.start()
        if !duringFailure { fake.gateNextCapturedRecordRead(gate) }
        model.play(id)
        let launch = try #require(model.launchTasks[id])
        defer { gate.release() }
        await gate.waitUntilEntered()
        fake.setStatus(.installed(tag: "2.0"), for: id)
        let newer = try #require(try await fake.record(id))
        model.gameRevisions[id] = UUID()
        model.applyLocalGameRecord(newer, id: id, status: .installed(tag: "2.0"))
        gate.release(); await launch.value
        #expect(launches.count == 1)
        #expect(launches.lastRecord?.installed?.tag == (duringFailure ? "1.0" : "2.0"))
        #expect(model.gameRecord(id) == newer)
        #expect((model.launchFailures[id] != nil) == duringFailure)
    }

    @Test func startupErrorBlocksLocalAndMountPublication() async throws {
        let source = TestVolumeEventSource(), id = "genshin"
        let launches = LocationLaunchSpy(startupError: .io("Injected reattachment failure"))
        let (model, fake, _) = try gameFixture(volumeEvents: source, launches: launches)
        fake.setStatus(.installed(tag: "1.0"), for: id)
        model.debugLaunchRuntimesReady = true
        await model.start()
        #expect(model.launchStartupError != nil)
        #expect(model.gameRecord(id) == nil)
        #expect(model.primaryGameAction(id) == .preparing)
        source.send(.mounted(nil))
        await model.volumeEventTask?.value
        #expect(fake.startCount == 0 && fake.moveRecoveryCount == 0)
        #expect(model.localGameRecordsRead.isEmpty)
        #expect(model.gameRecord(id) == nil)
        model.play(id)
        await model.launchTasks[id]?.value
        #expect(model.launchFailures[id] == nil)
    }

    @Test(arguments: [false, true])
    func inactiveRegionRecoveryPublishesCachedLocationOrUpdate(update: Bool) async throws {
        let id = "genshin-cn"
        let (model, fake, _) = try gameFixture()
        fake.setStatus(.installed(tag: "1.0"), for: id)
        let cached: GameStatus = update ? .updateAvailable(from: "1.0", to: "2.0") : .locationUnavailable(gameLocation)
        fake.setCachedStatus(cached, for: id)
        fake.failRecordReads(4, for: id) // Exhaust both initial attempts and both retry attempts.
        model.debugLaunchRuntimesReady = true
        await model.start()
        #expect(model.gameRecord(id)?.installed != nil)
        #expect(model.games[id]?.status == cached)
        #expect(model.primaryGameAction(id) == (update ? .update(to: "2.0") : .locationUnavailable))
    }

    @Test(.timeLimit(.minutes(1))) func failedStartupRecordReadStaysPreparingUntilLocalRetry() async throws {
        let retry = GameReadGate(), remote = GameReadGate(), id = "genshin"
        let fake = FakeGameServices(statusGates: [id: remote], cachedStatusGates: [id: retry])
        let (model, _, _) = try gameFixture(fake: fake)
        fake.setStatus(.installed(tag: "1.0"), for: id)
        fake.failRecordReads(onceFor: id)
        model.debugLaunchRuntimesReady = true
        let startup = Task { await model.start() }
        defer { retry.release(); remote.release() }
        try await gamesEventually { retry.entered || remote.entered }
        #expect(retry.entered)
        #expect(!model.localGameRecordsRead.contains(id))
        #expect(model.games[id]?.status == .unknown)
        #expect(model.primaryGameAction(id) == .preparing)
        retry.release()
        await remote.waitUntilEntered()
        #expect(model.primaryGameAction(id) == .play)
        remote.release(); await startup.value
    }

    @Test(.timeLimit(.minutes(1))) func mountBeforeStartupPublishesTheReconciledRecord() async throws {
        let remote = GameReadGate(), source = TestVolumeEventSource(), id = "genshin"
        let fake = FakeGameServices(statusGates: [id: remote])
        let (model, _, _) = try gameFixture(fake: fake, volumeEvents: source)
        fake.setLocation(URL(fileURLWithPath: "/Volumes/Games/Genshin"), for: id)
        fake.setStatus(.paused(.update), for: id)
        var record = try #require(try await fake.record(id))
        let installed = try #require(record.installed)
        record.pending = PendingOperation(kind: .update, planID: try SafeIdentifier("recovered-update"),
            planDigest: try Digest(algorithm: .sha256, hex: String(repeating: "a", count: 64)), target: installed)
        fake.setRecord(record, for: id)
        record.pending = nil
        fake.setRecordOnStart(record, for: id)
        model.debugLaunchRuntimesReady = true
        source.send(.mounted(URL(fileURLWithPath: "/Volumes/Games")))
        await model.volumeEventTask?.value
        let startup = Task { await model.start() }
        defer { remote.release() }
        await remote.waitUntilEntered()
        #expect(model.gameRecord(id)?.pending == nil)
        #expect(model.games[id]?.status == .installed(tag: installed.tag))
        #expect(model.primaryGameAction(id) == .play)
        remote.release(); await startup.value
    }

    @Test(.timeLimit(.minutes(1))) func stalledRegionRefreshCannotRestoreAnInstallationRemovedInAnotherRegion() async throws {
        let sandbox = GameReadGate(), chinaRemote = GameReadGate(), id = "genshin"
        let fake = FakeGameServices(statusGates: ["genshin-cn": chinaRemote], sandboxGates: [id: sandbox])
        let (model, _, _) = try gameFixture(fake: fake)
        fake.setStatus(.installed(tag: "1.0"), for: id)
        let global = Task { await model.refreshGames(in: .global) }
        defer { sandbox.release(); chinaRemote.release() }
        await sandbox.waitUntilEntered()
        fake.setStatus(.notInstalled, for: id)
        let china = Task { await model.refreshGames(in: .mainlandChina) }
        await chinaRemote.waitUntilEntered()
        try await gamesEventually { model.games[id]?.status == .notInstalled }
        sandbox.release(); await global.value
        #expect(model.gameRecord(id) == nil)
        #expect(model.primaryGameAction(id) == .install)
        chinaRemote.release(); await china.value
    }

    @Test(arguments: [false, true])
    func completedRecordRetiresCachedResumeOrFinishUninstall(uninstalling: Bool) async throws {
        let (model, fake, _) = try gameFixture()
        let id = "genshin"
        fake.setStatus(.installed(tag: "1.0"), for: id)
        let installed = try #require(try await fake.record(id))
        var busy = installed
        if uninstalling { busy.uninstalling = true }
        else {
            busy.pending = PendingOperation(kind: .update, planID: try SafeIdentifier("external-update"),
                planDigest: try Digest(algorithm: .sha256, hex: String(repeating: "a", count: 64)), target: try #require(installed.installed))
        }
        fake.setRecord(busy, for: id)
        model.debugLaunchRuntimesReady = true
        await model.refreshGames(in: .global)
        #expect(model.primaryGameAction(id) == (uninstalling ? .finishUninstall : .resume))
        fake.setRecord(installed, for: id)
        await model.refreshGames(in: .mainlandChina)
        #expect(model.games[id]?.status == .installed(tag: "1.0"))
        #expect(model.primaryGameAction(id) == .play)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func localRecordsSurviveMountAndColdShortcutDecidesBeforeOtherMetadata(cachedUpdate: Bool) async throws {
        let local = GameReadGate(), remote = GameReadGate(), ownRemote = GameReadGate()
        let volumes = TestVolumeEventSource(), launches = LocationLaunchSpy()
        let fake = FakeGameServices(statusGates: ["genshin": remote, "starrail": ownRemote], cachedStatusGates: ["starrail": local])
        let (model, _, _) = try gameFixture(fake: fake, volumeEvents: volumes, launches: launches)
        fake.setStatus(.installed(tag: "1.0"), for: "genshin")
        fake.setStatus(.installed(tag: "1.0"), for: "starrail")
        if cachedUpdate { fake.setCachedStatus(.updateAvailable(from: "1.0", to: "2.0"), for: "starrail") }
        model.debugLaunchRuntimesReady = true
        #expect(model.primaryGameAction("starrail") == .preparing)
        model.play("starrail"); model.playFromDock("starrail")
        #expect(model.launchTasks.isEmpty && model.launchFailures.isEmpty)
        let startup = Task { await model.start() }
        defer { local.release(); remote.release(); ownRemote.release() }
        await local.waitUntilEntered()
        let entered = AsyncStream<Void>.makeStream()
        let shortcut = Task {
            entered.continuation.yield(())
            await model.playFromShortcut("starrail")
        }
        for await _ in entered.stream { break }
        #expect(model.notificationSelection == nil && model.launchSlotOwner == nil)
        volumes.send(.mounted(URL(fileURLWithPath: "/Volumes/Unrelated")))
        await model.volumeEventTask?.value
        #expect(model.gameRevisions["starrail"] != nil)
        local.release()
        await remote.waitUntilEntered()
        await ownRemote.waitUntilEntered()
        #expect(model.isStarting)
        #expect(model.localGameRecordsRead == Set(GameDefinition.all.map(\.id)))
        #expect(model.gameRefreshInFlight.contains(.global))
        #expect(model.primaryGameAction("hi3-sea") == .install)
        #expect(model.primaryGameAction("genshin-cn") == .install)
        let action = model.primaryGameAction("starrail")
        #expect(cachedUpdate ? action == .update(to: "2.0") : action == .play || action == .launching)
        await shortcut.value
        await model.launchTasks["starrail"]?.value
        #expect(launches.count == (cachedUpdate ? 0 : 1))
        #expect(model.notificationSelection?.gameID == (cachedUpdate ? "starrail" : nil))
        remote.release(); ownRemote.release(); await startup.value
    }

    @Test(arguments: [false, true], [false, true])
    func disappearingInstallationRefusesPlayWithoutFailure(removedDuringLaunch: Bool, shortcut: Bool) async throws {
        let fake = FakeGameServices()
        let launches = LocationLaunchSpy {
            fake.setStatus(.notInstalled, for: "genshin")
            return [.failed(LaunchFailure(stage: .lock, message: "Installation changed", logURL: nil, unverifiedBuild: false))]
        }
        let (model, _, _) = try gameFixture(fake: fake, launches: launches, hidden: shortcut)
        var quits = 0
        model.terminateAfterShortcut = { quits += 1 }
        model.debugLaunchRuntimesReady = true
        fake.setStatus(.installed(tag: "1.0"), for: "genshin")
        await model.start()
        if !removedDuringLaunch { fake.setStatus(.notInstalled, for: "genshin") }
        if shortcut { await model.playFromShortcut("genshin") }
        else { model.play("genshin") }
        await model.launchTasks["genshin"]?.value
        #expect(launches.count == (removedDuringLaunch ? 1 : 0))
        #expect(model.gameRecord("genshin") == nil)
        #expect(model.games["genshin"]?.status == .notInstalled)
        #expect(model.primaryGameAction("genshin") == .install)
        #expect(model.launchState(for: "genshin") == nil && model.launchFailures["genshin"] == nil)
        #expect(model.lastError == nil)
        if shortcut {
            // The hidden watcher must decide between opening and quitting.
            try await gamesEventually { !model.launchedHidden || quits > 0 }
            #expect(!model.launchedHidden)
            #expect(model.notificationSelection?.gameID == "genshin")
            #expect(quits == 0)
        }
    }

    @Test func remoteInstalledStatusCannotOverrideAnAbsentRecord() async throws {
        let gate = GameReadGate(), fake = FakeGameServices(statusGates: ["genshin": gate])
        let (model, _, _) = try gameFixture(fake: fake)
        fake.setStatus(.installed(tag: "1.0"), for: "genshin")
        let refresh = Task { await model.refreshGames() }
        defer { gate.release() }
        await gate.waitUntilEntered()
        fake.setStatus(.notInstalled, for: "genshin")
        gate.release(); await refresh.value
        #expect(model.games["genshin"]?.status == .notInstalled)
        #expect(model.gameRecord("genshin") == nil)
        #expect(model.primaryGameAction("genshin") == .install)
    }

    @Test func installedRecordStaysPlayableWhenRemoteStatusIsUnknown() async throws {
        let (model, fake, _) = try gameFixture()
        let id = "genshin"
        fake.setStatus(.installed(tag: "1.0"), for: id)
        fake.setRecord(try #require(try await fake.record(id)), for: id)
        fake.setStatus(.unknown, for: id)
        model.debugLaunchRuntimesReady = true
        await model.start()
        #expect(model.games[id]?.status == .installed(tag: "1.0"))
        #expect(model.primaryGameAction(id) == .play)
        #expect(model.canPlayFromDock(id))
        model.setRosetta(.missing)
        #expect(model.primaryGameAction(id) == .needsRosetta)
        #expect(!model.canPlayFromDock(id))
    }

    @Test func pendingRecordRefusesPlayAndPreviousConfiguration() async throws {
        let launches = LocationLaunchSpy()
        let (model, fake, _) = try gameFixture(launches: launches)
        let id = "genshin"
        fake.setStatus(.installed(tag: "1.0"), for: id)
        model.debugLaunchRuntimesReady = true
        await model.start()
        #expect(model.canPlayFromDock(id))
        #expect(model.installedRecordForPlay(id) != nil)
        var record = try #require(try await fake.record(id))
        record.pending = PendingOperation(kind: .update, planID: try SafeIdentifier("pending-update"),
            planDigest: try Digest(algorithm: .sha256, hex: String(repeating: "a", count: 64)), target: try #require(record.installed))
        fake.setRecord(record, for: id)
        model.gameLastRefresh = [:]
        await model.refreshGames()
        #expect(!model.canPlayFromDock(id))
        #expect(model.installedRecordForPlay(id) == nil)
        #expect(model.primaryGameAction(id) == .resume)
        let failure = LaunchFailure(stage: .preflight, message: "Earlier failure", logURL: nil, unverifiedBuild: false,
            diagnosis: LaunchDiagnosis(reason: .runtime, previous: nil, attempted: nil, retryID: UUID()))
        await model.handleLaunch(.failed(failure), id: id)
        let previous = try #require(model.launchFailures[id])
        #expect(!model.canRetrySuccessfulLaunch(id))
        model.retrySuccessfulLaunch(id); model.playFromDock(id); model.play(id)
        #expect(model.launchTasks[id] == nil && model.launchSlotOwner == nil)
        #expect(model.launchFailures[id] == previous && launches.count == 0)
    }

    @Test(.timeLimit(.minutes(1))) func installationCandidateStartsOrdinaryAdoptWithDefaultVoice() async throws {
        let (model, fake, _) = try gameFixture()
        defer { fake.finish() }
        await model.start()
        let folder = URL(fileURLWithPath: "/inert/Discovered/Genshin")
        let candidate = InstallationCandidate(gameID: "genshin", folder: folder,
            source: .whisky, version: "7.2.0")
        var opened = fake.opened.stream.makeAsyncIterator()

        model.adoptGame(candidate)
        let worker = try #require(model.gameTask)
        _ = await opened.next()

        let call = try #require(fake.calls.last)
        #expect(call.action == "adopt")
        #expect(call.id == "genshin")
        #expect(call.folder == folder)
        #expect(call.voices == ["en-us"])
        worker.cancel()
        await worker.value
    }

    @Test(arguments: ["update", "resume", "verify", "uninstall", "move", "adopt", "voices"])
    func maintenanceClearsLaunchFailure(action: String) async throws {
        let (model, fake, _) = try gameFixture(); defer { fake.finish() }
        let id = "genshin"
        if action != "adopt" { fake.setStatus(.installed(tag: "1.0"), for: id) }
        await model.start()
        let failure = LaunchFailure(stage: .preflight, message: "Earlier failure", logURL: nil, unverifiedBuild: false,
            diagnosis: LaunchDiagnosis(reason: .unknown, previous: nil, attempted: nil))
        await model.handleLaunch(.failed(failure), id: id)
        #expect(model.launchFailures[id] != nil)
        switch action {
        case "update": model.updateGame(id)
        case "resume": model.resumeGame(id)
        case "verify": model.verifyGame(id)
        case "uninstall": await model.uninstallGame(id)
        case "move": model.moveGame(id, to: gameLocation.deletingLastPathComponent())
        case "adopt": model.adoptGame(id, folder: gameLocation, voices: [])
        default: model.setVoices(id, ["ja-jp"])
        }
        #expect(model.launchState(for: id) == nil && model.launchFailures[id] == nil)
        if action == "uninstall" { #expect(fake.calls.last?.action == action) }
        else {
            let task = try #require(model.gameTask)
            task.cancel(); await task.value
        }
    }

    @Test(arguments: [false, true])
    func playWithoutInstalledBuildIsRefusedQuietly(hasUnfinishedRecord: Bool) async throws {
        let launches = LocationLaunchSpy()
        let (model, fake, _) = try gameFixture(launches: launches)
        let id = "genshin"
        if hasUnfinishedRecord {
            fake.setStatus(.paused(.install), for: id)
            var record = try #require(try await fake.record(id))
            record.pending = PendingOperation(kind: .install, planID: try SafeIdentifier("pending-install"),
                planDigest: try Digest(algorithm: .sha256, hex: String(repeating: "a", count: 64)), target: try #require(record.installed))
            record.installed = nil
            fake.setRecord(record, for: id)
        }
        await model.refreshGames()
        #expect((model.gameRecord(id) != nil) == hasUnfinishedRecord)
        model.play(id)
        #expect(model.launchTasks[id] == nil)
        await model.launchTasks[id]?.value
        #expect(model.launchState(for: id) == nil)
        #expect(model.launchFailures[id] == nil)
        #expect(model.launchSlotOwner == nil)
        #expect(model.lastError == nil)
        #expect(launches.count == 0)
    }

    @Test func installClearsOnlyThatEditionsLaunchFailureAtStart() async throws {
        let (model, fake, _) = try gameFixture(); defer { fake.finish() }
        await model.refreshGames()
        let diagnosis = LaunchDiagnosis(reason: .unknown, previous: nil, attempted: nil)
        let failure = LaunchFailure(stage: .preflight, message: "Test failure", logURL: nil,
            unverifiedBuild: false, diagnosis: diagnosis)
        await model.handleLaunch(.failed(failure), id: "genshin")
        await model.handleLaunch(.failed(failure), id: "starrail")
        #expect(model.hasLaunchDetails("genshin"))
        #expect(model.launchFailures["genshin"] != nil)

        model.installGame("genshin", voices: [], at: gameLocation, approved: false)
        let operation = try #require(model.gameTask)
        #expect(model.launchState(for: "genshin") == nil)
        #expect(model.launchFailures["genshin"] == nil)
        #expect(!model.hasLaunchDetails("genshin"))
        #expect(model.hasLaunchDetails("starrail"))
        model.pauseGame("genshin")
        await operation.value
    }

    @Test func installedFailureSurvivesRefreshUntilTheRecordDisappears() async throws {
        let (model, fake, _) = try gameFixture()
        let id = "genshin"
        fake.setStatus(.installed(tag: "1.0"), for: id)
        await model.refreshGames()
        let failure = LaunchFailure(stage: .preflight, message: "Test failure", logURL: nil,
            unverifiedBuild: false, diagnosis: LaunchDiagnosis(reason: .unknown, previous: nil, attempted: nil))
        await model.handleLaunch(.failed(failure), id: id)
        let failedState = try #require(model.launchState(for: id))

        model.gameLastRefresh = [:]
        await model.refreshGames()
        #expect(model.launchState(for: id) == failedState)
        #expect(model.hasLaunchDetails(id))

        fake.setStatus(.notInstalled, for: id)
        model.gameLastRefresh = [:]
        await model.refreshGames()
        #expect(model.gameRecord(id) == nil)
        #expect(model.launchState(for: id) == nil)
        #expect(model.launchFailures[id] == nil)
        #expect(!model.hasLaunchDetails(id))
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["install", "update"], [false, true])
    func playDuringInitialResolutionPreservesExactUserRequest(action: String, changedSource: Bool) async throws {
        let gate = GameReadGate(), fake = FakeGameServices(startGate: gate)
        let (model, _, _) = try gameFixture(fake: fake)
        defer { gate.release(); fake.finish() }
        if action == "update" {
            fake.setStatus(.installed(tag: "1.0"), for: "genshin")
            model.setGameRecord("genshin", try await fake.record("genshin"))
        }
        let destination = URL(fileURLWithPath: "/tmp/early-play-original-destination")
        if action == "install" { model.installGame("genshin", voices: ["ja-jp"], at: destination, approved: true) }
        else { model.updateGame("genshin") }
        await gate.waitUntilEntered()
        let token = try #require(model.gameOperation)
        model.launchSlotOwner = "starrail"; model.liveLaunchGames.insert("starrail")
        let pause = Task { try await model.pauseDownloadForPlay(token) }
        await Task.yield()
        gate.release(); try await pause.value
        #expect(fake.calls.isEmpty)
        #expect(model.pausedDownloadForPlay != nil)
        if changedSource {
            fake.setStatus(.installed(tag: "2.0"), for: "genshin")
            var changed = try #require(try await fake.record("genshin"))
            changed.installed = InstalledBuild(tag: "2.0", buildID: "changed", categories: [], voices: [])
            fake.setRecord(changed, for: "genshin")
        }
        model.launchSlotOwner = nil; model.liveLaunchGames.remove("starrail")
        model.resumeDownloadAfterPlayIfPossible()
        if changedSource {
            try await gamesEventually { !model.isResumingPlayDownload }
            #expect(fake.calls.isEmpty && model.pausedDownloadForPlay == nil)
            return
        }
        var opened = fake.opened.stream.makeAsyncIterator(); _ = await opened.next()
        #expect(fake.calls.last?.action == action)
        if action == "install" {
            #expect(fake.calls.last?.voices == ["ja-jp"] && fake.calls.last?.approved == true)
            #expect(model.gameOperation?.installPath == destination)
        }
        model.pauseGame("genshin"); await model.gameTask?.value
    }

    @Test(.timeLimit(.minutes(1))) func unrelatedPausePreservesAutomaticResumeWatch() async throws {
        let (model, fake, _) = try gameFixture(); defer { fake.finish() }
        await model.reattachOnStart()
        fake.setStatus(.installed(tag: "1.0"), for: "genshin")
        var record = try #require(try await fake.record("genshin"))
        let pending = PendingOperation(kind: .update, planID: try SafeIdentifier("saved-plan"),
            planDigest: try Digest(algorithm: .sha256, hex: String(repeating: "a", count: 64)), target: try #require(record.installed))
        record.pending = pending; fake.setRecord(record, for: "genshin"); model.setGameRecord("genshin", record)
        let token = GameOperationToken(id: "genshin", generation: UUID(), isDownload: true)
        model.pausedDownloadForPlay = PlayPausedDownload(token: token, plan: .game(pending))
        model.runtimeCatalogMutationID = "blocked"
        model.resumeDownloadAfterPlayIfPossible()
        model.pauseGame("zzz")
        model.runtimeCatalogMutationID = nil
        try await gamesEventually { fake.calls.last?.action == "resume" }
        #expect(fake.calls.last?.action == "resume")
        model.pauseGame("genshin"); await model.gameTask?.value
    }

    @Test(.timeLimit(.minutes(1))) func staleResumeReadFailureCannotClearReplacementContinuation() async throws {
        let (model, fake, _) = try gameFixture()
        await model.reattachOnStart()
        fake.setStatus(.installed(tag: "1.0"), for: "genshin")
        let record = try #require(try await fake.record("genshin"))
        let pending = PendingOperation(kind: .update, planID: try SafeIdentifier("saved-plan"),
            planDigest: try Digest(algorithm: .sha256, hex: String(repeating: "a", count: 64)), target: try #require(record.installed))
        let old = GameOperationToken(id: "genshin", generation: UUID(), isDownload: true)
        let replacement = GameOperationToken(id: "genshin", generation: UUID(), isDownload: true)
        model.pausedDownloadForPlay = PlayPausedDownload(token: old, plan: .game(pending))
        let gate = GameReadGate()
        fake.failNextRecordRead(gate: gate)
        model.resumeDownloadAfterPlayIfPossible(); await gate.waitUntilEntered()
        model.launchSlotOwner = "starrail"; model.liveLaunchGames.insert("starrail")
        model.pausedDownloadForPlay = PlayPausedDownload(token: replacement, plan: .game(pending))
        model.resumeDownloadAfterPlayIfPossible()
        gate.release()
        try await gamesEventually { !model.isResumingPlayDownload }
        #expect(model.pausedDownloadForPlay?.token == replacement)
        #expect(model.lastError == nil)
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["install", "update", "resume"])
    func differentEditionDeliveryStartsDuringOptInSession(action: String) async throws {
        let (model, fake, _) = try gameFixture(); defer { fake.finish() }
        await model.reattachOnStart()
        fake.setStatus(.installed(tag: "1.0"), for: "genshin")
        var record = try #require(try await fake.record("genshin"))
        record.pending = PendingOperation(kind: .update, planID: try SafeIdentifier("delivery-plan"),
            planDigest: try Digest(algorithm: .sha256, hex: String(repeating: "a", count: 64)), target: try #require(record.installed))
        fake.setRecord(record, for: "genshin"); model.setGameRecord("genshin", record)
        model.globalLaunchSettings.downloadWhilePlaying = true
        model.launchSlotOwner = "starrail"; model.liveLaunchGames.insert("starrail"); model.launchStates["starrail"] = .running
        switch action {
        case "install": model.installGame("genshin", voices: [], at: gameLocation, approved: false)
        case "update": model.updateGame("genshin")
        default: model.resumeGame("genshin")
        }
        let worker = try #require(model.gameTask)
        var opened = fake.opened.stream.makeAsyncIterator(); _ = await opened.next()
        #expect(model.gameOperation?.permitsOtherGamePlay == true)
        #expect(fake.calls.last?.action == action)
        model.pauseGame("genshin"); await worker.value
        model.updateGame("starrail")
        #expect(model.gameOperation == nil)
        model.verifyGame("genshin")
        #expect(model.gameOperation == nil)
    }

    @Test(.timeLimit(.minutes(1))) func switchingHonkaiServersKeepsTheOtherServersPlayAndUpdate() async throws {
        let (model, fake, _) = try gameFixture()
        defer { fake.finish() }
        await model.reattachOnStart()
        let playing = "hi3-jp", updating = "hi3-kr"
        fake.setStatus(.installed(tag: "9.0.0"), for: updating)
        model.setGameRecord(updating, try await fake.record(updating))
        model.globalLaunchSettings.downloadWhilePlaying = true
        model.launchSlotOwner = playing
        model.liveLaunchGames.insert(playing)
        model.launchStates[playing] = .ready
        model.updateGame(updating)
        let worker = try #require(model.gameTask)
        var opened = fake.opened.stream.makeAsyncIterator()
        _ = await opened.next()
        model.selectHonkaiServer(.traditionalChinese)
        #expect(model.launcherGame(for: playing).id == "hi3-tw")
        #expect(model.honkaiServers.first { $0.id == playing }?.isRunning == true)
        #expect(model.honkaiServers.first { $0.id == updating }?.isOperating == true)
        #expect(model.honkaiServers.first { $0.id == updating }?.isInstalled == true)
        #expect(model.launchSlotOwner == playing && model.gameOperation?.id == updating)
        #expect(fake.calls.last?.action == "update" && fake.calls.last?.id == updating && !worker.isCancelled)
        model.pauseGame(updating)
        await worker.value
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func automaticResumeRequiresUnchangedPendingPlan(changed: Bool) async throws {
        let (model, fake, _) = try gameFixture(); defer { fake.finish() }
        await model.reattachOnStart()
        fake.setStatus(.installed(tag: "1.0"), for: "genshin")
        var record = try #require(try await fake.record("genshin"))
        let pending = PendingOperation(kind: .update, planID: try SafeIdentifier("delivery-plan"),
            planDigest: try Digest(algorithm: .sha256, hex: String(repeating: "a", count: 64)), target: try #require(record.installed))
        record.pending = pending; fake.setRecord(record, for: "genshin"); model.setGameRecord("genshin", record)
        model.updateGame("genshin")
        var opened = fake.opened.stream.makeAsyncIterator(); _ = await opened.next()
        let token = try #require(model.gameOperation)
        model.launchSlotOwner = "starrail"; model.liveLaunchGames.insert("starrail")
        try await model.pauseDownloadForPlay(token)
        #expect(model.pausedDownloadForPlay != nil)
        if changed {
            record.pending = PendingOperation(kind: .update, planID: pending.planID,
                planDigest: try Digest(algorithm: .sha256, hex: String(repeating: "b", count: 64)), target: pending.target)
            fake.setRecord(record, for: "genshin")
        }
        model.launchSlotOwner = nil; model.liveLaunchGames.remove("starrail")
        model.resumeDownloadAfterPlayIfPossible()
        try await gamesEventually { !model.isResumingPlayDownload }
        #expect((model.gameOperation?.id == "genshin") == !changed)
        if !changed {
            _ = await opened.next()
            #expect(fake.calls.last?.action == "resume")
            model.pauseGame("genshin"); await model.gameTask?.value
        } else { #expect(fake.calls.count == 1) }
        #expect(model.pausedDownloadForPlay == nil)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [PendingOperation.Kind.install, .update, .repair])
    func resumedActivePlanNotifiesItsActualKind(kind: PendingOperation.Kind) async throws {
        let center = TestGameNotificationCenter(), fake = FakeGameServices()
        defer { fake.finish() }
        let (model, _, _) = try gameFixture(fake: fake, notifications: center)
        fake.setStatus(.paused(kind), for: "genshin")
        var record = try #require(try await fake.record("genshin"))
        record.pending = PendingOperation(kind: kind, planID: try SafeIdentifier("active-plan"),
            planDigest: try Digest(algorithm: .sha256, hex: String(repeating: "a", count: 64)),
            target: try #require(record.installed))
        fake.setRecord(record, for: "genshin"); model.setGameRecord("genshin", record)
        model.resumeGame("genshin")
        let worker = try #require(model.gameTask)
        var opened = fake.opened.stream.makeAsyncIterator(); _ = await opened.next()
        fake.emit(.phase(.completed)); fake.finish()
        await worker.value; await model.notificationTask?.value
        let expected: GameNotificationKind = switch kind {
        case .install: .installFinished
        case .update: .updateFinished
        default: .repairFinished
        }
        #expect(center.delivered.map(\.kind) == [expected])
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func finishedDurableResumeDoesNotNotifyFromStalePendingRecord(fails: Bool) async throws {
        let center = TestGameNotificationCenter(), fake = FakeGameServices()
        defer { fake.finish() }
        let (model, _, _) = try gameFixture(fake: fake, notifications: center)
        fake.setStatus(.installed(tag: "2.0"), for: "genshin")
        var stale = try #require(try await fake.record("genshin"))
        stale.pending = PendingOperation(kind: .update, planID: try SafeIdentifier("already-finished"),
            planDigest: try Digest(algorithm: .sha256, hex: String(repeating: "a", count: 64)),
            target: try #require(stale.installed))
        model.setGameRecord("genshin", stale)
        model.resumeGame("genshin")
        let worker = try #require(model.gameTask)
        var opened = fake.opened.stream.makeAsyncIterator(); _ = await opened.next()
        if fails { fake.fail(.io("No pending operation")) }
        else { fake.emit(.phase(.completed)); fake.finish() }
        await worker.value
        await model.notificationTask?.value
        #expect(center.delivered.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["install", "update", "repair", "failure", "space", "cancel", "resumeFinished", "adopt"])
    func notificationsFollowExplicitOperationOutcomes(action: String) async throws {
        let center = TestGameNotificationCenter(), fake = FakeGameServices()
        defer { fake.finish() }
        let (model, _, _) = try gameFixture(fake: fake, notifications: center)
        fake.setStatus(.installed(tag: "1.0"), for: "genshin")
        switch action {
        case "install": model.installGame("genshin", voices: [], at: gameLocation, approved: true)
        case "repair": model.verifyGame("genshin")
        case "resumeFinished": model.resumeGame("genshin")
        case "adopt": model.adoptGame("genshin", folder: gameLocation, voices: [])
        default: model.updateGame("genshin")
        }
        let worker = try #require(model.gameTask)
        var opened = fake.opened.stream.makeAsyncIterator(); _ = await opened.next()
        switch action {
        case "failure": fake.fail(.io("Private /sensitive/path"))
        case "space": fake.emit(.needsBatchApproval(required: 200, available: 10)); fake.finish()
        case "cancel": model.pauseGame("genshin")
        case "resumeFinished": fake.setStatus(.installed(tag: "2.0"), for: "genshin"); fake.finish()
        default: fake.emit(.phase(.completed)); fake.finish()
        }
        await worker.value
        await model.notificationTask?.value
        let expected: GameNotificationKind? = switch action {
        case "install": .installFinished
        case "update": .updateFinished
        case "repair": .repairFinished
        case "failure": .operationFailed
        case "space": .pausedForSpace
        default: nil
        }
        #expect(center.delivered.map(\.kind) == (expected.map { [$0] } ?? []))
    }

    @Test(.timeLimit(.minutes(1))) func refreshNotifiesAvailabilityOnceWithoutReplayingCompletions() async throws {
        let root = URL(fileURLWithPath: "/tmp/macgacha-notification-refresh-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let center = TestGameNotificationCenter(), fake = FakeGameServices()
        fake.setStatus(.updateAvailable(from: "1.0", to: "2.0"), for: "genshin")
        let model = AppModel(paths: AppPaths(root: root), manifest: try RuntimeManifest(components: []),
            services: PreviewRuntimeServices(), defaults: nil, gameServices: fake,
            notifications: center, notificationIsFrontmost: { false })
        await model.refreshGames()
        await model.notificationTask?.value
        #expect(center.delivered.map(\.kind) == [.updateAvailable])
        model.gameLastRefresh = [:]
        await model.refreshGames()
        await model.notificationTask?.value
        #expect(center.delivered.count == 1)
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["snapshot", "cacheInfo"], [false, true])
    func remountDuringEjectFinalizationRestoresAvailableState(read: String, notifiedEject: Bool) async throws {
        let gate = GameReadGate(), source = TestVolumeEventSource(), fake = FakeGameServices()
        defer { gate.release(); fake.finish() }
        let (model, _, _) = try gameFixture(fake: fake, volumeEvents: source)
        let path = URL(fileURLWithPath: "/Volumes/Games SSD/Game")
        let volume = URL(fileURLWithPath: "/Volumes/Games SSD")
        fake.setLocation(path, for: "genshin")
        fake.setStatus(.installed(tag: "1.0"), for: "genshin")
        model.setGameRecord("genshin", try await fake.record("genshin"))
        model.updateGame("genshin")
        let operation = try #require(model.gameTask)
        var opened = fake.opened.stream.makeAsyncIterator(); _ = await opened.next()
        if read == "snapshot" { fake.gateNextRecordRead(gate) }
        else { fake.gateNextCacheInfoRead(gate) }
        fake.setStatus(.locationUnavailable(path), for: "genshin")
        if notifiedEject { source.send(.unmounted(volume)) }
        else { fake.fail(.installVolumeUnavailable) }
        await gate.waitUntilEntered()
        fake.setStatus(.paused(.update), for: "genshin")
        source.send(.mounted(volume))
        if !notifiedEject {
            // This refresh completes before the consumer. A preserved revision
            // alone cannot prevent the older final snapshot from overwriting it.
            await model.volumeEventTask?.value
            #expect(model.games["genshin"]?.status == .paused(.update))
        }
        gate.release()
        await operation.value; await model.volumeEventTask?.value
        #expect(model.games["genshin"]?.status == .paused(.update))
        #expect(model.gameLocationURL(for: "genshin") == path)
        #expect(model.unavailableVolumeName(for: "genshin") == nil)
        #expect(model.gameLocationPauseReason(for: "genshin") == .installVolumeUnavailable)
        #expect(fake.calls.count == 1)
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["snapshot", "cacheInfo"])
    func lateEjectDuringFinalizationRetainsReservationUntilDrain(read: String) async throws {
        let milestones = AsyncStream<Bool>.makeStream()
        let snapshot = GameReadGate()
        let drain = GameReadGate(onEntry: { milestones.continuation.yield(true) })
        let source = TestVolumeEventSource(), fake = FakeGameServices(idleDrain: drain)
        defer { snapshot.release(); drain.release(); fake.finish() }
        let (model, _, _) = try gameFixture(fake: fake, volumeEvents: source)
        let path = URL(fileURLWithPath: "/Volumes/Games SSD/Game")
        fake.setLocation(path, for: "genshin")
        fake.setStatus(.installed(tag: "1.0"), for: "genshin")
        model.setGameRecord("genshin", try await fake.record("genshin"))
        model.updateGame("genshin")
        let operation = try #require(model.gameTask)
        var opened = fake.opened.stream.makeAsyncIterator(); _ = await opened.next()
        if read == "snapshot" { fake.gateNextRecordRead(snapshot) }
        else { fake.gateNextCacheInfoRead(snapshot) }
        model.pauseGame("genshin")
        await snapshot.waitUntilEntered()
        let finished = Task { await operation.value; milestones.continuation.yield(false) }
        defer { finished.cancel() }
        fake.setStatus(.locationUnavailable(path), for: "genshin")
        source.send(.unmounted(URL(fileURLWithPath: "/Volumes/Games SSD")))
        snapshot.release()
        var events = milestones.stream.makeAsyncIterator()
        #expect(await events.next() == true)
        #expect(model.gameOperation != nil)
        #expect(model.games["genshin"]?.status == .locationUnavailable(path))
        drain.release()
        await operation.value; await model.volumeEventTask?.value
        #expect(model.gameOperation == nil)
        #expect(model.games["genshin"]?.status == .locationUnavailable(path))
    }

    @Test(.timeLimit(.minutes(1))) func completedUpdateRejectsEarlierVolumeSnapshot() async throws {
        let read = GameReadGate(), source = TestVolumeEventSource()
        let fake = FakeGameServices(locationRead: read)
        defer { read.release(); fake.finish() }
        let (model, _, _) = try gameFixture(fake: fake, volumeEvents: source)
        let path = URL(fileURLWithPath: "/Volumes/Games SSD/Game")
        fake.setLocation(path, for: "genshin")
        fake.setStatus(.installed(tag: "1.0"), for: "genshin")
        model.setGameRecord("genshin", try await fake.record("genshin"))
        model.updateGame("genshin")
        let operation = try #require(model.gameTask)
        var opened = fake.opened.stream.makeAsyncIterator(); _ = await opened.next()
        let target = InstalledBuild(tag: "2.0", buildID: "updated", categories: [], voices: ["en-us"])
        var pending = try #require(try await fake.record("genshin"))
        pending.pending = PendingOperation(kind: .update, planID: try SafeIdentifier("gated-update"),
            planDigest: try Digest(algorithm: .sha256, hex: String(repeating: "a", count: 64)), target: target)
        fake.setRecord(pending, for: "genshin")
        model.setGameRecord("genshin", pending)
        source.send(.mounted(URL(fileURLWithPath: "/Volumes/Games SSD")))
        await read.waitUntilEntered()
        var completed = pending; completed.pending = nil; completed.installed = target
        fake.setRecord(completed, for: "genshin")
        fake.setStatus(.installed(tag: "2.0"), for: "genshin")
        fake.emit(.phase(.completed)); fake.finish()
        await operation.value
        #expect(model.gameRecord("genshin") == completed)
        #expect(model.games["genshin"]?.status == .installed(tag: "2.0"))
        read.release(); await model.volumeEventTask?.value
        #expect(model.gameRecord("genshin") == completed)
        #expect(model.games["genshin"]?.status == .installed(tag: "2.0"))
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["/Volumes/Games SSD/Image", "/Volumes/Games SSD/Game 2",
        "/System/Volumes/Data/Volumes/Games SSD/Image"])
    func nestedOrSiblingMountDoesNotCancelTransfer(mount: String) async throws {
        let source = TestVolumeEventSource(), fake = FakeGameServices()
        defer { fake.finish() }
        let (model, _, _) = try gameFixture(fake: fake, volumeEvents: source)
        let path = URL(fileURLWithPath: "/Volumes/Games SSD/Game")
        fake.setLocation(path, for: "genshin")
        fake.setStatus(.installed(tag: "1.0"), for: "genshin")
        model.setGameRecord("genshin", try await fake.record("genshin"))
        model.updateGame("genshin")
        let operation = try #require(model.gameTask)
        var opened = fake.opened.stream.makeAsyncIterator(); _ = await opened.next()
        source.send(.unmounted(URL(fileURLWithPath: mount)))
        await model.volumeEventTask?.value
        #expect(!operation.isCancelled)
        #expect(model.gameLocationPauseReason(for: "genshin") == nil)
        #expect(!fake.locationReads.contains("genshin"))
        fake.setStatus(.installed(tag: "2.0"), for: "genshin")
        fake.emit(.phase(.completed)); fake.finish(); await operation.value
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func nestedMountEjectMatchesContainedGameAcrossDataAlias(aliasInstall: Bool) async throws {
        let source = TestVolumeEventSource(), fake = FakeGameServices()
        defer { fake.finish() }
        let (model, _, _) = try gameFixture(fake: fake, volumeEvents: source)
        let path = URL(fileURLWithPath: aliasInstall ? "/System/Volumes/Data/Volumes/Games SSD/Image/Game" : "/Volumes/Games SSD/Image/Game")
        let mount = URL(fileURLWithPath: aliasInstall ? "/Volumes/Games SSD/Image" : "/System/Volumes/Data/Volumes/Games SSD/Image")
        fake.setLocation(path, for: "genshin")
        fake.setStatus(.installed(tag: "1.0"), for: "genshin")
        model.setGameRecord("genshin", try await fake.record("genshin"))
        model.updateGame("genshin")
        let operation = try #require(model.gameTask)
        var opened = fake.opened.stream.makeAsyncIterator(); _ = await opened.next()
        fake.setStatus(.locationUnavailable(path), for: "genshin")
        source.send(.unmounted(mount))
        #expect(operation.isCancelled)
        await operation.value; await model.volumeEventTask?.value
        #expect(model.gameLocationPauseReason(for: "genshin") == .installVolumeUnavailable)
        #expect(model.games["genshin"]?.status == .locationUnavailable(path))
    }

    @Test func destinationOnlyRemountRetriesMoveRecoveryAndRefreshesSource() async throws {
        let gate = GameReadGate(), source = TestVolumeEventSource(), fake = FakeGameServices(moveRecoveryRead: gate)
        let (model, _, _) = try gameFixture(fake: fake, volumeEvents: source)
        fake.setStatus(.installed(tag: "1.0"), for: "genshin")
        await model.start()
        fake.recoveryResult = ["genshin"]
        source.send(.mounted(URL(fileURLWithPath: "/Volumes/Destination")))
        await gate.waitUntilEntered()
        #expect(model.isBusyForUpdates)
        #expect(model.languageRestartBlocker != nil)
        #expect(!model.canMoveGame("genshin"))
        gate.release()
        await model.volumeEventTask?.value
        #expect(!model.isBusyForUpdates)
        #expect(fake.moveRecoveryCount == 1)
        #expect(fake.locationReads.contains("genshin"))
        #expect(model.gameRecord("genshin")?.installPath == gameLocation)
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["source", "destination", "reported"])
    func ejectedMoveShowsRollbackMessageAndCanStartAgainAfterReconnect(drive: String) async throws {
        let events = TestVolumeEventSource(), fake = FakeGameServices()
        let (model, _, _) = try gameFixture(fake: fake, volumeEvents: events)
        let source = URL(fileURLWithPath: "/Volumes/Source/Game")
        let destination = URL(fileURLWithPath: "/Volumes/Destination")
        fake.setLocation(source, for: "genshin")
        fake.setStatus(.installed(tag: "1.0"), for: "genshin")
        await model.start()
        model.moveGame("genshin", to: destination)
        let task = try #require(model.gameTask)
        var opened = fake.opened.stream.makeAsyncIterator(); _ = await opened.next()
        fake.emit(.phase(.staging))
        for await phase in Observations({ model.gameMovePhase(for: "genshin") }) {
            if phase == .copying { break }
        }
        let ejected = drive == "source" ? source.deletingLastPathComponent() : destination
        if drive == "reported" { fake.emit(.failed(.installVolumeUnavailable)) }
        else {
            if drive == "source" { fake.setStatus(.locationUnavailable(source), for: "genshin") }
            events.send(.unmounted(ejected))
            #expect(task.isCancelled)
        }
        await task.value; await model.volumeEventTask?.value
        #expect(model.lastError == String(localized: "A drive was disconnected, so the move stopped. The game stays in its original folder. Reconnect the drive and move it again."))
        #expect(model.gameLocationPauseReason(for: "genshin") == nil)
        #expect(model.gameOperation == nil)
        #expect(model.gameRecord("genshin")?.installPath == source)
        #expect(model.gameRecord("genshin")?.pending == nil)
        fake.setStatus(.installed(tag: "1.0"), for: "genshin")
        fake.recoveryResult = ["genshin"]
        events.send(.mounted(ejected))
        await model.volumeEventTask?.value
        #expect(model.games["genshin"]?.status == .installed(tag: "1.0"))
        let state = try #require(model.games["genshin"])
        #expect(PrimaryAction.resolve(state, runtimesReady: true, rosetta: .installed) == .play)
        #expect(model.gameLocationPauseReason(for: "genshin") == nil)
        #expect(model.canMoveGame("genshin"))
        model.moveGame("genshin", to: destination)
        let retry = try #require(model.gameTask)
        _ = await opened.next()
        fake.emit(.phase(.completed)); fake.finish()
        await retry.value
        #expect(fake.calls.filter { $0.action == "move" }.count == 2)
    }

    @Test func ejectAfterMoveSwitchAsksForCleanupWithoutClaimingOriginalLocation() async throws {
        let (model, fake, _) = try gameFixture()
        fake.setStatus(.installed(tag: "1.0"), for: "genshin")
        await model.start()
        let folder = URL(fileURLWithPath: "/Volumes/Destination")
        model.moveGame("genshin", to: folder)
        let task = try #require(model.gameTask)
        var opened = fake.opened.stream.makeAsyncIterator(); _ = await opened.next()
        let moved = folder.appendingPathComponent(GameDefinition.all[0].defaultInstallDirectoryName)
        fake.setLocation(moved, for: "genshin")
        fake.emit(.failed(.installVolumeUnavailable))
        await task.value
        #expect(model.lastError == String(localized: "A drive was disconnected before the move finished cleaning up. Reconnect the drive to finish cleanup."))
        #expect(model.gameRecord("genshin")?.installPath == moved)
        #expect(model.gameLocationPauseReason(for: "genshin") == nil)
        #expect(model.moveCompletion == nil)
    }

    @Test(arguments: [false, true]) func completedMoveIsConfirmedOnceWithItsNewFolder(retained: Bool) async throws {
        let (model, fake, _) = try gameFixture()
        fake.setStatus(.installed(tag: "1.0"), for: "genshin")
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let old = temp.appendingPathComponent("old")
        if retained { try ContainedFileSystem(root: temp).createDirectory(at: SafeRelativePath("old")) }
        fake.setLocation(old, for: "genshin")
        await model.start()
        let folder = URL(fileURLWithPath: "/Volumes/Destination")
        model.moveGame("genshin", to: folder)
        let task = try #require(model.gameTask)
        var opened = fake.opened.stream.makeAsyncIterator(); _ = await opened.next()
        #expect(model.moveCompletion == nil)
        let moved = folder.appendingPathComponent(GameDefinition.all[0].defaultInstallDirectoryName)
        fake.setLocation(moved, for: "genshin")
        fake.emit(.phase(.completed)); fake.finish()
        await task.value
        #expect(model.moveCompletion?.gameID == "genshin")
        #expect(model.moveCompletion?.folder == moved)
        #expect(model.moveCompletion?.originalFolder == (retained ? old : nil))
    }

    @Test func moveUsesGameReservationAndRefusesLanguageRestart() async throws {
        let (model, fake, _) = try gameFixture()
        fake.setStatus(.installed(tag: "1.0"), for: "genshin")
        await model.start()
        model.setGameRecord("genshin", try await fake.record("genshin"))
        model.setGameState("genshin", GameState(status: .installed(tag: "1.0")))
        #expect(model.canMoveGame("genshin"))
        model.moveGame("genshin", to: URL(fileURLWithPath: "/tmp/move-model-test"))
        let task = try #require(model.gameTask)
        var opened = fake.opened.stream.makeAsyncIterator(); _ = await opened.next()
        #expect(model.isBusyForUpdates)
        #expect(model.gameOperation?.isMoving == true)
        #expect(model.languageRestartBlocker == .unresumableOperation("genshin"))
        #expect(!model.canMoveGame("genshin"))
        fake.emit(.phase(.staging))
        for await phase in Observations({ model.gameMovePhase(for: "genshin") }) {
            if phase == .copying { break }
        }
        fake.emit(.progress(downloaded: 0, totalNetwork: 0, staged: 5, totalStaged: 10))
        for await state in Observations({ model.games["genshin"] }) {
            if case .working(_, let fraction, _, _, _) = state?.activity, fraction == 0.5 { break }
        }
        for (phase, expected) in [(OperationPhase.verifying, GameMovePhase.verifying), (.committing, .finishing)] {
            fake.emit(.phase(phase))
            for await current in Observations({ model.gameMovePhase(for: "genshin") }) {
                if current == expected { break }
            }
        }
        fake.emit(.phase(.completed)); fake.finish()
        await task.value
        #expect(model.gameOperation == nil)
        #expect(model.gameMovePhase(for: "genshin") == nil)
        #expect(fake.calls.contains { $0.action == "move" })
    }

    @Test(arguments: [GameStatus.paused(.update), .uninstallPaused, .notInstalled, .locationUnavailable(gameLocation)])
    func moveMenuRejectsUnavailableOrPausedGames(status: GameStatus) async throws {
        let (model, fake, _) = try gameFixture()
        fake.setStatus(status, for: "genshin")
        model.setGameRecord("genshin", try await fake.record("genshin"))
        model.setGameState("genshin", GameState(status: status))
        #expect(!model.canMoveGame("genshin"))
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["install", "adopt"])
    func unrelatedEjectDoesNotCancelFreshOperationBeforeRecordPublication(action: String) async throws {
        let source = TestVolumeEventSource(), fake = FakeGameServices()
        let (model, _, _) = try gameFixture(fake: fake, volumeEvents: source)
        if action == "install" { model.installGame("genshin", voices: [], at: gameLocation, approved: true) }
        else { model.adoptGame("genshin", folder: gameLocation, voices: []) }
        let operation = try #require(model.gameTask)
        var opened = fake.opened.stream.makeAsyncIterator(); _ = await opened.next()
        #expect(model.gameRecord("genshin") == nil)
        source.send(.unmounted(URL(fileURLWithPath: "/Volumes/Unrelated USB")))
        await model.volumeEventTask?.value
        #expect(!operation.isCancelled)
        #expect(model.gameLocationPauseReason(for: "genshin") == nil)
        fake.emit(.phase(.completed)); fake.finish()
        await operation.value
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["install", "adopt"])
    func matchingEjectCancelsFreshExternalOperationBeforeRecordPublication(action: String) async throws {
        let source = TestVolumeEventSource(), fake = FakeGameServices()
        let (model, _, _) = try gameFixture(fake: fake, volumeEvents: source)
        let path = URL(fileURLWithPath: "/Volumes/Games SSD/New Game")
        fake.setLocation(path, for: "genshin")
        if action == "install" { model.installGame("genshin", voices: [], at: path, approved: true) }
        else { model.adoptGame("genshin", folder: path, voices: []) }
        let operation = try #require(model.gameTask)
        var opened = fake.opened.stream.makeAsyncIterator(); _ = await opened.next()
        #expect(model.gameRecord("genshin") == nil)
        fake.setStatus(.locationUnavailable(path), for: "genshin")
        source.send(.unmounted(URL(fileURLWithPath: "/Volumes/Games SSD")))
        #expect(operation.isCancelled)
        await operation.value; await model.volumeEventTask?.value
        #expect(model.gameLocationPauseReason(for: "genshin") == .installVolumeUnavailable)
        #expect(model.games["genshin"]?.status == .locationUnavailable(path))
        #expect(model.lastError == LauncherError.installVolumeUnavailable.userMessage)
    }

    @Test func playRechecksUnavailableLocationBeforeCallingLaunchService() async throws {
        let launches = LocationLaunchSpy()
        let (model, fake, _) = try gameFixture(launches: launches)
        fake.setStatus(.installed(tag: "1.0"), for: "genshin")
        model.setGameRecord("genshin", try await fake.record("genshin"))
        model.setGameState("genshin", GameState(status: .installed(tag: "1.0")))
        fake.setStatus(.locationUnavailable(gameLocation), for: "genshin")
        model.play("genshin")
        await model.launchTasks["genshin"]?.value
        #expect(launches.count == 0)
        #expect(model.games["genshin"]?.status == .locationUnavailable(gameLocation))
        #expect(model.launchState(for: "genshin") == nil)
        #expect(model.launchSlotOwner == nil)
        #expect(!model.liveLaunchGames.contains("genshin"))
    }

    @Test func dockSpinsFromStartUntilTheGameWindowAppears() throws {
        let indicator = RecordingDockIndicator()
        let (model, _, _) = try gameFixture()
        model.dockStartingIndicator = indicator
        model.launchStates["genshin"] = .starting(.preflight)
        #expect(indicator.states.last == true)
        model.launchStates["genshin"] = .running
        #expect(indicator.states.last == true)
        model.launchStates["genshin"] = .ready
        #expect(indicator.states.last == false)
        // Any game still starting keeps it spinning.
        model.launchStates["zzz"] = .starting(.preflight)
        model.launchStates["genshin"] = .failed(LaunchFailureInfo(stage: .preflight, message: "x", hasLog: false, unverifiedBuild: false))
        #expect(indicator.states.last == true)
        model.launchStates["zzz"] = nil
        #expect(indicator.states.last == false)
    }

    @Test func startedGameBecomesTheOneTheLauncherOpensOn() async throws {
        let suite = "macgacha-selected-game-\(UUID())", defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fake = FakeGameServices()
        let model = AppModel(paths: AppPaths(root: URL(fileURLWithPath: "/inert/AppSupport")),
            manifest: try RuntimeManifest(components: []), services: PreviewRuntimeServices(), defaults: defaults,
            gameServices: fake, launchServices: LocationLaunchSpy(), notifications: EmptyGameNotificationCenter(), notificationIsFrontmost: { false })
        defaults.set("starrail", forKey: AppModel.selectedGameKey)
        fake.setStatus(.installed(tag: "1.0"), for: "zzz")
        model.setGameRecord("zzz", try await fake.record("zzz"))
        model.setGameState("zzz", GameState(status: .installed(tag: "1.0")))
        model.play("zzz")
        #expect(defaults.string(forKey: AppModel.selectedGameKey) == "zzz")
        await model.launchTasks["zzz"]?.value
        // A play refused before it starts leaves the choice alone.
        fake.setStatus(.installed(tag: "1.0"), for: "genshin")
        model.setGameRecord("genshin", try await fake.record("genshin"))
        model.launchSlotOwner = "zzz"
        model.play("genshin")
        #expect(defaults.string(forKey: AppModel.selectedGameKey) == "zzz")
        model.launchSlotOwner = nil
    }

    @Test func workspaceSourceDeliversInjectedMountAndUnmountNotifications() async throws {
        let center = NotificationCenter(), source = WorkspaceVolumeEventSource(center: center)
        let events = AsyncStream<VolumeEvent>.makeStream()
        let observation = source.observe { events.continuation.yield($0) }
        var iterator = events.stream.makeAsyncIterator()
        let drive = URL(fileURLWithPath: "/Volumes/Games SSD")
        center.post(name: NSWorkspace.didUnmountNotification, object: nil, userInfo: [NSWorkspace.volumeURLUserInfoKey: drive])
        guard case .unmounted(let removed) = await iterator.next() else { Issue.record("Missing unmount event"); return }
        #expect(removed == drive)
        center.post(name: NSWorkspace.didMountNotification, object: nil)
        guard case .mounted(let mounted) = await iterator.next() else { Issue.record("Missing mount event"); return }
        #expect(mounted == nil)
        withExtendedLifetime(observation) {}
    }

    @Test func volumeEventsRefreshBothRegionsWithoutRefreshingOtherDrives() async throws {
        let source = TestVolumeEventSource(), fake = FakeGameServices()
        let (model, _, _) = try gameFixture(fake: fake, volumeEvents: source)
        let drive = URL(fileURLWithPath: "/Volumes/Games SSD")
        for id in ["genshin", "genshin-cn", "zzz"] {
            let path = URL(fileURLWithPath: id == "zzz" ? "/Volumes/Other/Game" : "/Volumes/Games SSD/\(id)")
            fake.setLocation(path, for: id)
            fake.setStatus(.installed(tag: "1.0"), for: id)
            model.setGameRecord(id, try await fake.record(id))
            model.setGameState(id, GameState(status: .installed(tag: "1.0")))
        }
        for id in ["genshin", "genshin-cn"] {
            fake.setStatus(.locationUnavailable(try #require(model.gameRecord(id)).installPath), for: id)
        }
        source.send(.unmounted(drive))
        await model.volumeEventTask?.value
        #expect(Set(fake.locationReads) == ["genshin", "genshin-cn"])
        #expect(model.unavailableVolumeName(for: "genshin-cn") == "Games SSD")
        #expect(model.gameLocationHint(for: "genshin")?.contains("Games SSD") == true)
        #expect(model.gameLocationURL(for: "genshin") == nil)
        #expect(model.games["zzz"]?.status == .installed(tag: "1.0"))
        fake.setStatus(.paused(.update), for: "genshin")
        fake.setStatus(.installed(tag: "1.0"), for: "genshin-cn")
        source.send(.mounted(drive))
        await model.volumeEventTask?.value
        #expect(model.games["genshin"]?.status == .paused(.update))
        #expect(model.games["genshin-cn"]?.status == .installed(tag: "1.0"))
        #expect(model.unavailableVolumeName(for: "genshin") == nil)
        #expect(model.gameLocationURL(for: "genshin") == model.gameRecord("genshin")?.installPath)
        #expect(fake.statusCount == 0)
    }

    @Test func unknownVolumeEventRechecksAllKnownLocations() async throws {
        let source = TestVolumeEventSource(), fake = FakeGameServices()
        let (model, _, _) = try gameFixture(fake: fake, volumeEvents: source)
        for id in ["genshin", "zzz-cn"] {
            fake.setStatus(.installed(tag: "1.0"), for: id)
            model.setGameRecord(id, try await fake.record(id))
        }
        source.send(.mounted(nil))
        await model.volumeEventTask?.value
        #expect(Set(fake.locationReads) == ["genshin", "zzz-cn"])
    }

    @Test(arguments: ["update", "verify", "uninstall", "resume", "voices"])
    func unavailableLocationIsRecheckedBeforeOperation(action: String) async throws {
        let (model, fake, _) = try gameFixture(); defer { fake.finish() }
        fake.setStatus(.installed(tag: "1.0"), for: "genshin")
        model.setGameRecord("genshin", try await fake.record("genshin"))
        model.setGameState("genshin", GameState(status: .installed(tag: "1.0")))
        fake.setStatus(.locationUnavailable(gameLocation), for: "genshin")
        switch action {
        case "update": model.updateGame("genshin")
        case "verify": model.verifyGame("genshin")
        case "resume": model.resumeGame("genshin")
        case "voices": model.setVoices("genshin", ["en-us"])
        default: await model.uninstallGame("genshin")
        }
        await model.gameTask?.value
        #expect(fake.calls.isEmpty)
        #expect(model.games["genshin"]?.status == .locationUnavailable(gameLocation))
        #expect(!model.isGameOperationRunning)
    }

    @Test(.timeLimit(.minutes(1))) func ejectCancelsOnlyAffectedOperationAndKeepsPauseReasonAfterReconnect() async throws {
        let drain = GameReadGate()
        defer { drain.release() }
        let source = TestVolumeEventSource(), fake = FakeGameServices(idleDrain: drain)
        let (model, _, _) = try gameFixture(fake: fake, volumeEvents: source)
        let path = URL(fileURLWithPath: "/Volumes/Games SSD/Game")
        fake.setLocation(path, for: "genshin")
        fake.setStatus(.installed(tag: "1.0"), for: "genshin")
        model.setGameRecord("genshin", try await fake.record("genshin"))
        model.updateGame("genshin")
        let operation = try #require(model.gameTask)
        var opened = fake.opened.stream.makeAsyncIterator(); _ = await opened.next()
        source.send(.unmounted(URL(fileURLWithPath: "/Volumes/Other")))
        await model.volumeEventTask?.value
        #expect(!operation.isCancelled)
        fake.setStatus(.locationUnavailable(path), for: "genshin")
        source.send(.unmounted(URL(fileURLWithPath: "/Volumes/Games SSD")))
        await drain.waitUntilEntered()
        #expect(model.gameOperation != nil)
        #expect(model.games["genshin"]?.status == .locationUnavailable(path))
        drain.release()
        await operation.value; await model.volumeEventTask?.value
        #expect(operation.isCancelled)
        #expect(model.gameLocationPauseReason(for: "genshin") == .installVolumeUnavailable)
        #expect(model.games["genshin"]?.status == .locationUnavailable(path))
        fake.setStatus(.paused(.update), for: "genshin")
        source.send(.mounted(URL(fileURLWithPath: "/Volumes/Games SSD")))
        await model.volumeEventTask?.value
        #expect(model.games["genshin"]?.status == .paused(.update))
        #expect(model.gameLocationPauseReason(for: "genshin") == .installVolumeUnavailable)
        #expect(fake.calls.count == 1)
    }

    @Test func verifyByteProgressReachesGameTimingAndPauseClearsIt() async throws {
        let (model, fake, clock) = try gameFixture(); defer { fake.finish() }
        fake.setStatus(.installed(tag: "1.0"), for: "genshin")
        model.verifyGame("genshin")
        let worker = try #require(model.gameTask)
        for await _ in fake.opened.stream { break }
        fake.emit(.phase(.verifying))
        fake.emit(.progress(downloaded: 0, totalNetwork: 0, staged: 0, totalStaged: 2000))
        try await timingEventually { model.games["genshin"]?.timing?.hasFraction == true }
        #expect(model.games["genshin"]?.timing?.remaining == nil)
        clock.advance(.seconds(10))
        fake.emit(.progress(downloaded: 0, totalNetwork: 0, staged: 1000, totalStaged: 2000))
        try await timingEventually { model.games["genshin"]?.timing?.remaining != nil }
        let state = try #require(model.games["genshin"])
        #expect(state.activity == .working(.verifying, fraction: 0.5, bytesPerSecond: nil))
        #expect(state.timing?.remaining == .seconds(10))
        fake.finish(); await worker.value
        #expect(model.games["genshin"]?.timing == nil)
    }

    @Test func editionRegistryAndInstallFoldersAreEditionSpecific() throws {
        #expect(LauncherGame.all.map(\.id) == GameDefinition.all.map(\.id))
        #expect(LauncherGame.all.count == 14)
        let style = try #require(LauncherGame.all.first)
        for definition in GameDefinition.inRegion(.mainlandChina) {
            let game = LauncherGame(id: definition.id, name: "Unrelated interface name", tint: style.tint, deepTint: style.deepTint)
            #expect(game.defaultInstallDirectoryName == definition.defaultInstallDirectoryName)
        }
        for game in LauncherGame.all { #expect(game.defaultInstallDirectoryName == GameDefinition.find(game.id)?.defaultInstallDirectoryName) }
        let localizedGlobal = LauncherGame(id: "genshin", name: "原神", tint: style.tint, deepTint: style.deepTint)
        #expect(localizedGlobal.defaultInstallDirectoryName == "Genshin Impact")
    }

    @Test(arguments: GameDefinition.all.map(\.id))
    func liveGameServicesSelectEditionEndpoints(id: String) async throws {
        let game = try #require(GameDefinition.find(id))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("CN2-Services-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let http = GameFailingHTTP(error: .transport("injected metadata failure"))
        let services = LiveGameServices(paths: AppPaths(root: root.appendingPathComponent("app")), http: http)
        await #expect(throws: LauncherError.transport("delivery request failed")) {
            _ = try await services.estimate(id, voices: ["zh-cn"], at: root.appendingPathComponent("install"))
        }
        let request = try #require(http.requests.first)
        #expect(request.host == game.region.hypAPIHost)
        #expect(URLComponents(url: request, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "launcher_id" }?.value == game.region.launcherID)
    }

    @Test func adoptionErrorsHaveSpecificSafeMessages() {
        let messages = [LauncherError.gameEditionMismatch.userMessage, LauncherError.gameEditionUnknown.userMessage,
            LauncherError.gameDistributionUnsupported.userMessage]
        #expect(Set(messages).count == 3)
        #expect(messages.allSatisfy { !$0.isEmpty && !$0.contains("/Users/") })
    }

    @Test func cachedUpdateKeepsProgressAcrossBatchPhases() async throws {
        let (model, fake, clock) = try gameFixture(); defer { fake.finish() }
        model.installGame("genshin", voices: [], at: gameLocation, approved: true)
        try await gamesEventually { fake.calls.count == 1 }
        fake.emit(.phase(.staging))
        fake.emit(.progress(downloaded: 100, totalNetwork: 100, staged: 100, totalStaged: 900))
        let expected = GameActivity.working(.staging, fraction: 0.2, bytesPerSecond: nil)
        try await gamesEventually { model.games["genshin"]?.activity == expected }
        // Exercise each synchronous presentation transition so a later progress
        // event cannot hide a transient spinner or loss of fraction.
        let phaseStarted = model.games["genshin"]?.timing?.phaseStarted
        for phase in [OperationPhase.committing, .checkingSpace, .staging] {
            clock.advance(.seconds(1))
            model.setGameOperationPhase("genshin", phase: phase)
            #expect(model.games["genshin"]?.activity == .working(phase, fraction: 0.2, bytesPerSecond: nil))
            #expect(model.games["genshin"]?.timing?.phaseStarted == phaseStarted)
        }
        fake.emit(.phase(.committing))
        fake.emit(.phase(.checkingSpace))
        fake.emit(.phase(.staging))
        clock.advance(.seconds(1))
        fake.emit(.progress(downloaded: 100, totalNetwork: 100, staged: 200, totalStaged: 900))
        try await gamesEventually {
            model.games["genshin"]?.activity == .working(.staging, fraction: 0.3, bytesPerSecond: nil)
        }
        #expect(model.games["genshin"]?.timing?.phaseStarted != clock.time)
    }

    @Test func installEmitsWorkingThenInstalled() async throws {
        let (model, fake, _) = try gameFixture(); defer { fake.finish() }
        model.installGame("genshin", voices: ["en-us"], at: gameLocation, approved: false)
        #expect(model.games["genshin"]?.activity == .resolving)
        try await gamesEventually { fake.calls.count == 1 }
        fake.emit(.phase(.staging))
        fake.emit(.progress(downloaded: 25, totalNetwork: 100, staged: 0, totalStaged: 100))
        try await gamesEventually {
            model.games["genshin"]?.activity == .working(.staging, fraction: 0.125, bytesPerSecond: nil, downloaded: 25, total: 100)
        }
        fake.setStatus(.installed(tag: "1.0"), for: "genshin")
        fake.emit(.phase(.completed)); fake.emit(.phase(.completed)); fake.finish()
        try await gamesEventually { model.games["genshin"] == GameState(status: .installed(tag: "1.0")) }
        #expect(model.installedVoices("genshin") == ["en-us"])
        #expect(model.lastError == nil)
        #expect(fake.calls.first == GameCall(action: "install", id: "genshin", approved: false, voices: ["en-us"]))
    }

    @Test func pauseCancelsAndShowsPaused() async throws {
        let (model, fake, _) = try gameFixture(); defer { fake.finish() }
        model.installGame("genshin", voices: ["en-us"], at: gameLocation, approved: false)
        try await gamesEventually { fake.calls.count == 1 }
        fake.emit(.phase(.staging)); model.pauseGame("genshin")
        try await gamesEventually { model.games["genshin"] == GameState(status: .paused(.install)) }
        #expect(model.lastError == nil)
        #expect(fake.terminated > 0)
    }

    @Test(arguments: [true, false]) func approvalPairSurfacesAndApproveResumes(throwsAfterApproval: Bool) async throws {
        let (model, fake, _) = try gameFixture(); defer { fake.finish() }
        model.installGame("genshin", voices: [], at: gameLocation, approved: false)
        try await gamesEventually { fake.calls.count == 1 }
        fake.emit(.needsBatchApproval(required: 200, available: 100))
        if throwsAfterApproval { fake.fail(.insufficientSpace(required: 200, available: 100)) } else { fake.finish() }
        try await gamesEventually {
            model.games["genshin"] == GameState(status: .paused(.install), activity: .needsApproval(required: 200, available: 100),
                spaceShortage: GameSpaceShortage(required: 200, available: 100))
        }
        #expect(model.lastError == nil)
        model.approveBatches("genshin")
        try await gamesEventually { fake.calls.count == 2 }
        #expect(fake.calls.last?.action == "resume" && fake.calls.last?.approved == true)
        fake.setStatus(.installed(tag: "1.0"), for: "genshin"); fake.emit(.phase(.completed)); fake.finish()
        try await gamesEventually { model.games["genshin"] == GameState(status: .installed(tag: "1.0")) }
    }

    @Test func approvalWaitsForStreamDrainAndSnapshotBeforeBecomingActionable() async throws {
        let terminal = GameReadGate(), snapshot = GameReadGate()
        let fake = FakeGameServices(approvalTerminalRead: terminal, snapshotRead: snapshot)
        let (model, _, _) = try gameFixture(fake: fake)
        defer { terminal.release(); snapshot.release(); fake.finish() }
        model.installGame("genshin", voices: [], at: gameLocation, approved: false)

        try await gamesEventually { terminal.entered }
        #expect(model.games["genshin"]?.activity == .resolving)
        model.approveBatches("genshin")
        #expect(model.lastError == nil && fake.calls.count == 1)

        terminal.release()
        try await gamesEventually { snapshot.entered }
        #expect(model.games["genshin"]?.activity == .resolving)
        model.approveBatches("genshin")
        #expect(model.lastError == nil && fake.calls.count == 1)

        snapshot.release()
        try await gamesEventually {
            model.games["genshin"] == GameState(status: .paused(.install), activity: .needsApproval(required: 200, available: 100),
                spaceShortage: GameSpaceShortage(required: 200, available: 100))
        }
        model.approveBatches("genshin")
        try await gamesEventually { fake.calls.count == 2 }
        #expect(fake.calls.last?.action == "resume" && fake.calls.last?.approved == true)
        #expect(model.lastError == nil)
        fake.setStatus(.installed(tag: "1.0"), for: "genshin")
        fake.emit(.phase(.completed)); fake.finish()
        try await gamesEventually { model.games["genshin"] == GameState(status: .installed(tag: "1.0")) }
    }

    @Test func failureShowsMessageAndKeepsPaused() async throws {
        let (model, fake, _) = try gameFixture(); defer { fake.finish() }
        model.installGame("genshin", voices: [], at: gameLocation, approved: true)
        try await gamesEventually { fake.calls.count == 1 }
        fake.fail(.transport("https://cdn.hoyoverse.com/file?password=secret"))
        try await gamesEventually { model.games["genshin"] == GameState(status: .paused(.install)) && model.lastError != nil }
        #expect(model.lastError == LauncherError.transport("").userMessage)
        #expect(model.lastError?.contains("secret") == false)
    }

    @Test func onlyOneGameOperationAtATime() async throws {
        let (model, fake, _) = try gameFixture(); defer { fake.finish() }
        model.installGame("genshin", voices: [], at: gameLocation, approved: true)
        model.installGame("starrail", voices: [], at: gameLocation, approved: true)
        try await gamesEventually { fake.calls.count == 1 }
        #expect(fake.calls.first?.id == "genshin")
        #expect(model.lastError == LauncherError.busy("").userMessage)
        #expect(model.games["starrail"]?.activity == nil)
        model.pauseGame("genshin")
        try await gamesEventually { model.games["genshin"]?.activity == nil }
        model.installGame("starrail", voices: [], at: gameLocation, approved: true)
        try await gamesEventually { fake.calls.count == 2 }
        #expect(fake.calls.last?.id == "starrail")
    }

    @Test func refreshMapsStatuses() async throws {
        let (model, fake, _) = try gameFixture()
        fake.setStatus(.updateAvailable(from: "1", to: "2"), for: "genshin")
        fake.setStatus(.paused(.repair), for: "starrail")
        fake.setStatus(.locationUnavailable(gameLocation), for: "zzz")
        await model.refreshGames()
        #expect(model.games["genshin"] == GameState(status: .updateAvailable(from: "1", to: "2")))
        #expect(model.games["starrail"] == GameState(status: .paused(.repair)))
        #expect(model.games["zzz"] == GameState(status: .locationUnavailable(gameLocation)))
        #expect(fake.startCount == 1)
        #expect(model.installedVoices("genshin") == ["en-us"])
        #expect(model.installedVoices("missing").isEmpty)
    }

    @Test func startAndActivationRefreshAreThrottledForTenMinutes() async throws {
        let (model, fake, clock) = try gameFixture()
        let editions = model.visibleGames.count
        await model.start()
        #expect(fake.startCount == 1 && fake.statusCount == editions)
        await model.start(); await model.refreshGames()
        #expect(fake.startCount == 1 && fake.statusCount == editions)
        clock.advance(.seconds(599)); await model.refreshGames(); #expect(fake.statusCount == editions)
        clock.advance(.seconds(1))
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        try await gamesEventually { fake.statusCount == 2 * editions }
    }

    @Test func progressKeepsPhaseThrottlesAndUsesFiveSecondSpeed() async throws {
        let (model, fake, clock) = try gameFixture(); defer { fake.finish() }
        model.installGame("genshin", voices: [], at: gameLocation, approved: true)
        try await gamesEventually { fake.calls.count == 1 }
        fake.emit(.phase(.verifying)); fake.progress(0)
        try await gamesEventually { model.games["genshin"]?.activity == .working(.verifying, fraction: 0, bytesPerSecond: nil) }
        clock.advance(.milliseconds(100)); fake.progress(100)
        // A later phase event acts as a barrier after the throttled progress.
        fake.emit(.phase(.verifying))
        try await gamesEventually { model.games["genshin"]?.activity == .working(.verifying, fraction: nil, bytesPerSecond: nil) }
        clock.advance(.milliseconds(3900)); fake.progress(400)
        try await gamesEventually { model.games["genshin"]?.activity == .working(.verifying, fraction: 0.4, bytesPerSecond: 100) }
        clock.advance(.seconds(2)); fake.progress(600)
        try await gamesEventually { model.games["genshin"]?.activity == .working(.verifying, fraction: 0.6, bytesPerSecond: 100) }
        clock.advance(.seconds(4)); fake.progress(700)
        try await gamesEventually { model.games["genshin"]?.activity == .working(.verifying, fraction: 0.7, bytesPerSecond: 40) }
    }

    @Test func operationEntryPointsUseTheirCoreOperations() async throws {
        let (model, fake, _) = try gameFixture(); defer { fake.finish() }
        let actions: [(String, () -> Void)] = [
            ("adopt", { model.adoptGame("genshin", folder: gameLocation, voices: ["en-us"]) }),
            ("update", { model.updateGame("genshin") }), ("resume", { model.resumeGame("genshin") }),
            ("verify", { model.verifyGame("genshin") }), ("voices", { model.setVoices("genshin", ["ja-jp"]) }),
        ]
        for (index, item) in actions.enumerated() {
            item.1(); try await gamesEventually { fake.calls.count == index + 1 }
            #expect(fake.calls.last?.action == item.0)
            if item.0 == "update" || item.0 == "resume" { #expect(fake.calls.last?.approved == false) }
            fake.setStatus(.installed(tag: "1.0"), for: "genshin"); fake.emit(.phase(.completed)); fake.finish()
            try await gamesEventually { model.games["genshin"]?.activity == nil }
        }
        await model.uninstallGame("genshin")
        #expect(fake.calls.last?.action == "uninstall")
        #expect(model.games["genshin"] == GameState(status: .notInstalled))
    }

    @Test func estimateForwardsSelectionAndThrowsWithoutAlerting() async throws {
        let (model, fake, _) = try gameFixture()
        let estimate = try await model.estimate("genshin", voices: ["ja-jp"], at: gameLocation)
        #expect(estimate == GameEstimate(download: 50, diskWhole: 200, diskMinimum: 100, available: 150))
        #expect(model.games["genshin"]?.activity == nil)
        #expect(fake.estimateCalls.last == GameCall(action: "estimate", id: "genshin", voices: ["ja-jp"]))
        fake.estimateError = .unsafePath("/other-user/private?password=secret")
        await #expect(throws: LauncherError.unsafePath("/other-user/private?password=secret")) {
            _ = try await model.estimate("genshin", voices: [], at: gameLocation)
        }
        #expect(model.lastError == nil)
    }

    @Test func overlappingEstimatesAreIndependentAndDoNotReserveGame() async throws {
        let english = GameReadGate(), japanese = GameReadGate()
        let fake = FakeGameServices(estimateReads: [["en-us"]: english, ["ja-jp"]: japanese])
        let (model, _, _) = try gameFixture(fake: fake)
        defer { english.release(); japanese.release() }
        let first = Task { try await model.estimate("genshin", voices: ["en-us"], at: gameLocation) }
        let second = Task { try await model.estimate("genshin", voices: ["ja-jp"], at: gameLocation) }
        defer { first.cancel(); second.cancel() }
        try await gamesEventually { english.entered && japanese.entered }
        #expect(!model.isGameOperationRunning)
        #expect(model.games["genshin"]?.activity == nil && model.lastError == nil)
        japanese.release()
        let secondValue = try await second.value
        #expect(secondValue == GameEstimate(download: 50, diskWhole: 200, diskMinimum: 100, available: 150))
        english.release()
        let firstValue = try await first.value
        #expect(firstValue == secondValue)
        #expect(fake.startCount == 1)
    }

    @Test func estimateReturnsDuringAnotherGamesOperation() async throws {
        let (model, fake, _) = try gameFixture(); defer { fake.finish() }
        model.installGame("starrail", voices: [], at: gameLocation, approved: true)
        try await gamesEventually { fake.calls.count == 1 }
        let value = try await model.estimate("genshin", voices: ["en-us"], at: gameLocation)
        #expect(value == GameEstimate(download: 50, diskWhole: 200, diskMinimum: 100, available: 150))
        #expect(model.isGameOperationRunning && model.lastError == nil)
        #expect(model.games["starrail"]?.activity == .resolving)
        #expect(model.games["genshin"]?.activity == nil)
    }

    @Test func gameOperationRunningIsObservableUntilReservationReleased() async throws {
        let snapshot = GameReadGate(), fake = FakeGameServices(snapshotRead: snapshot)
        let (model, _, _) = try gameFixture(fake: fake)
        defer { snapshot.release(); fake.finish() }
        let started = Mutex(false), finished = Mutex(false)
        withObservationTracking { #expect(!model.isGameOperationRunning) }
            onChange: { started.withLock { $0 = true } }
        model.installGame("genshin", voices: [], at: gameLocation, approved: true)
        #expect(model.isGameOperationRunning && started.withLock { $0 })
        try await gamesEventually { fake.calls.count == 1 }
        fake.emit(.phase(.completed)); fake.finish()
        try await gamesEventually { snapshot.entered }
        withObservationTracking { #expect(model.isGameOperationRunning) }
            onChange: { finished.withLock { $0 = true } }
        snapshot.release()
        try await gamesEventually { !model.isGameOperationRunning }
        #expect(finished.withLock { $0 })
    }

    @Test func progressBytesAreKnownOnlyWhileDownloadingInStaging() async throws {
        let (model, fake, clock) = try gameFixture(); defer { fake.finish() }
        model.installGame("genshin", voices: [], at: gameLocation, approved: true)
        try await gamesEventually { fake.calls.count == 1 }
        fake.emit(.phase(.staging)); fake.progress(250)
        try await gamesEventually {
            model.games["genshin"]?.activity == .working(.staging, fraction: 0.125, bytesPerSecond: nil, downloaded: 250, total: 1000)
        }
        clock.advance(.seconds(1))
        fake.emit(.progress(downloaded: 0, totalNetwork: 0, staged: 500, totalStaged: 1000))
        try await gamesEventually {
            model.games["genshin"]?.activity == .working(.staging, fraction: 0.5, bytesPerSecond: nil, downloaded: nil, total: nil)
        }
        clock.advance(.seconds(1))
        fake.emit(.phase(.verifying)); fake.progress(750)
        try await gamesEventually {
            model.games["genshin"]?.activity == .working(.verifying, fraction: 0.75, bytesPerSecond: nil, downloaded: nil, total: nil)
        }
    }

    @Test func droppingModelCancelsActiveGameStream() async throws {
        let fake = FakeGameServices()
        let root = URL(fileURLWithPath: "/tmp/macgacha-game-lifetime-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var model: AppModel? = AppModel(paths: AppPaths(root: root), manifest: try RuntimeManifest(components: []), services: PreviewRuntimeServices(),
            defaults: nil, gameServices: fake)
        weak let reference = model
        model?.installGame("genshin", voices: [], at: gameLocation, approved: true)
        try await gamesEventually { fake.calls.count == 1 }
        model = nil
        try await gamesEventually { reference == nil && fake.terminated > 0 }
    }

    @Test func progressObservesCounterResetInsideThrottleWindow() {
        var progress = GameProgress()
        let start = ContinuousClock.now
        _ = progress.update(at: start, downloaded: 100, network: 100, staged: 0, totalStaged: 0)
        #expect(progress.update(at: start.advanced(by: .milliseconds(100)), downloaded: 0, network: 1000, staged: 0, totalStaged: 0) == nil)
        let next = progress.update(at: start.advanced(by: .milliseconds(300)), downloaded: 200, network: 1000, staged: 0, totalStaged: 0)
        #expect(next?.fraction == 0.2 && next?.speed == nil)
        let steady = progress.update(at: start.advanced(by: .milliseconds(600)), downloaded: 500, network: 1000, staged: 0, totalStaged: 0)
        #expect(steady?.speed == 1000)
    }

    @Test func progressBoundaryAndCounterResetsAreSafe() {
        var progress = GameProgress()
        let start = ContinuousClock.now
        #expect(progress.update(at: start, downloaded: 0, network: 100, staged: 0, totalStaged: 0)?.fraction == 0)
        #expect(progress.update(at: start.advanced(by: .milliseconds(249)), downloaded: 50, network: 100, staged: 0, totalStaged: 0) == nil)
        let accepted = progress.update(at: start.advanced(by: .milliseconds(250)), downloaded: 50, network: 100, staged: 0, totalStaged: 0)
        #expect(accepted?.fraction == 0.5 && accepted?.speed == 200)
        let reset = progress.update(at: start.advanced(by: .seconds(1)), downloaded: 10, network: 100, staged: 0, totalStaged: 0)
        #expect(reset?.fraction == 0.1 && reset?.speed == nil)
        let local = progress.update(at: start.advanced(by: .seconds(2)), downloaded: 0, network: 0, staged: 20, totalStaged: 10)
        #expect(local?.fraction == 1 && local?.speed == nil)
        _ = progress.update(at: start.advanced(by: .seconds(3)), downloaded: 0, network: Int64.max, staged: 0, totalStaged: 0)
        let huge = progress.update(at: start.advanced(by: .milliseconds(3250)), downloaded: Int64.max, network: Int64.max, staged: 0, totalStaged: 0)
        #expect(huge?.speed == Int64.max && huge?.fraction == 1)
    }

    @Test(arguments: [LauncherError.transport("https://cdn.hoyoverse.com/private?password=planted-secret"),
        .io("https://cdn.hoyoverse.com/private?password=planted-secret")])
    func liveServicesLogSafeFieldsWithInjectedHTTP(error: LauncherError) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MacGachaGameServices-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = AppPaths(root: root.appendingPathComponent("AppSupport")), http = GameFailingHTTP(error: error)
        let live = LiveGameServices(paths: paths, http: http)
        #expect(!FileManager.default.fileExists(atPath: root.path))
        await live.start()
        #expect(await live.status("genshin") == .notInstalled)
        #expect(http.requests.isEmpty)
        // DeliveryAPI normalizes foreign transport errors before they reach the adapter.
        await #expect(throws: LauncherError.transport("delivery request failed")) { _ = try await live.estimate("genshin", voices: ["en-us"], at: root.appendingPathComponent("Game")) }
        #expect(!http.requests.isEmpty && http.requests.allSatisfy(DeliveryHostPolicy.allows))
        let log = try String(contentsOf: paths.logs.appendingPathComponent("macgacha.log"), encoding: .utf8)
        #expect(log.contains("Game operation failed") && log.contains("genshin"))
        for forbidden in ["planted-secret", "/private", "password=", "https://"] { #expect(!log.contains(forbidden)) }
    }

    @Test func partsApprovalShowsHeldSpaceWithoutLosingApproval() async throws {
        let probe = GamePurgeableProbe(bytes: 300)
        let (model, fake, _) = try gameFixture(purgeable: probe); defer { fake.finish() }
        model.installGame("genshin", voices: ["en-us"], at: gameLocation, approved: false)
        try await gamesEventually { fake.calls.count == 1 }
        fake.emit(.needsBatchApproval(required: 200, available: 100))
        fake.fail(.insufficientSpace(required: 200, available: 100))
        try await gamesEventually { !model.isGameOperationRunning }
        try await gamesEventually { model.games["genshin"]?.spaceShortage?.heldByMacOS == 200 }
        #expect(probe.calls == 1)
        let state = try #require(model.games["genshin"])
        #expect(PrimaryAction.resolve(state, runtimesReady: false) == .continueInParts)
        #expect(model.lastError == nil)
    }

    @Test(arguments: [EDQUOT, ENOSPC]) func allocationFailureDoesNotDiagnoseSpaceHeldByMacOS(code: Int32) async throws {
        // Exercise the real FileOps normalization: both errors lose their errno
        // and reach the app with an unmeasured (1, 0) placeholder.
        let failure = try await BlockingIO.run {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let fs = try ContainedFileSystem(root: root, fileOps: GameAllocationFailureOps(code: code))
            do { try fs.writeAtomically(Data("partial output".utf8), to: SafeRelativePath("output")) }
            catch { return try #require(error as? LauncherError) }
            throw LauncherError.io("Expected an allocation failure")
        }
        #expect(failure == .insufficientSpace(required: 1, available: 0))
        let probe = GamePurgeableProbe(bytes: 300)
        let (model, fake, _) = try gameFixture(purgeable: probe); defer { fake.finish() }
        model.installGame("genshin", voices: ["en-us"], at: gameLocation, approved: false)
        let worker = try #require(model.gameTask)
        try await gamesEventually { fake.calls.count == 1 }
        fake.fail(failure)
        await worker.value // Includes any advisory query and its main-actor publication.
        #expect(!model.isGameOperationRunning)
        #expect(model.games["genshin"]?.status == .paused(.install))
        let shortage = try #require(model.games["genshin"]?.spaceShortage)
        #expect(shortage.heldByMacOS == nil)
        #expect(probe.calls == 0)
        #expect(model.lastError == failure.userMessage)
    }

    @Test func insufficientSpaceQueriesPurgeableOnlyAfterPause() async throws {
        let probe = GamePurgeableProbe(bytes: 300)
        let (model, fake, _) = try gameFixture(purgeable: probe); defer { fake.finish() }
        model.installGame("genshin", voices: ["en-us"], at: gameLocation, approved: false)
        try await gamesEventually { fake.calls.count == 1 }
        fake.emit(.phase(.staging))
        for _ in 0..<10 { fake.progress(1) }
        #expect(probe.calls == 0)
        fake.fail(.insufficientSpace(required: 200, available: 80))
        try await gamesEventually { model.games["genshin"]?.spaceShortage?.heldByMacOS == 220 }
        #expect(!model.isGameOperationRunning)
        #expect(probe.calls == 1)
        #expect(model.games["genshin"]?.status == .paused(.install))
        await model.refreshGames()
        #expect(probe.calls == 1)
        model.resumeGame("genshin")
        #expect(model.games["genshin"]?.spaceShortage == nil)
        try await gamesEventually { fake.calls.count == 2 }
        fake.fail(.cancelled)
        try await gamesEventually { !model.isGameOperationRunning }
        #expect(probe.calls == 1)
    }

    @Test func hostedModelAndPreviewUseInertGameServices() async {
        let model = AppModel.forCurrentProcess()
        #expect(model.games.isEmpty)
        await model.start()
        #expect(model.games.isEmpty)
        let preview = AppModel.preview()
        #expect(Set(preview.games.keys) == Set(GameDefinition.all.map(\.id)))
        #expect(preview.gameArt.isEmpty)
    }
}

@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor
struct GameMoveSuggestionTests {
    private let id = "genshin"
    private let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    private let suite = "GameMoveSuggestionTests." + UUID().uuidString

    private func fixture(probe: any GameLocationProbing = SystemGameLocationProbe()) throws -> (AppModel, FakeGameServices) {
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.set(Region.global.rawValue, forKey: "region")
        let (model, fake, _) = try gameFixture(defaults: defaults, home: home, probe: probe)
        return (model, fake)
    }

    private func cleanUp() {
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: home)
    }

    private func record(inode: UInt64 = 1, folder: String = "CrossOver/Bottles/Test/Game") throws -> GameRecord {
        GameRecord(installPath: home.appendingPathComponent("Library/Application Support").appendingPathComponent(folder),
            ownership: .adopted, executable: try SafeRelativePath("Game.exe"),
            installed: InstalledBuild(tag: "1", buildID: "test", categories: [], voices: []),
            installIdentity: FileSystemIdentity(volumeUUID: nil, device: 1, inode: inode))
    }

    private func run(_ model: AppModel, _ fake: FakeGameServices, _ record: GameRecord, action: String = "adopt", id: String = "genshin") async throws {
        var opened = fake.opened.stream.makeAsyncIterator()
        if action == "install" { model.installGame(id, voices: [], at: record.installPath, approved: true) }
        else { model.adoptGame(id, folder: record.installPath, voices: []) }
        let task = try #require(model.gameTask)
        _ = await opened.next()
        fake.setRecord(record, for: id)
        fake.setStatus(.installed(tag: "1"), for: id)
        switch action {
        case "failed": fake.fail(.io("fixture"))
        case "cancelled": fake.fail(.cancelled)
        case "exhausted": fake.finish()
        default: fake.emit(.phase(.completed)); fake.finish()
        }
        await task.value
    }

    @Test func postponedKeysSkipOnlyTheSameEditionAndInstallation() async throws {
        defer { cleanUp() }
        let (model, fake) = try fixture()
        await model.start()
        try await run(model, fake, record())
        try await run(model, fake, record(inode: 2, folder: "Yaagl/StarRail"), id: "starrail")
        let first = try #require(model.presentableMoveSuggestion)
        #expect(first.gameID == id)
        let second = try #require(model.presentableMoveSuggestion(excluding: [first.key]))
        #expect(second.gameID == "starrail")
        #expect(model.presentableMoveSuggestion(excluding: [first.key, second.key]) == nil)
        try await run(model, fake, record(inode: 3))
        let replacement = try #require(model.presentableMoveSuggestion(excluding: [first.key]))
        #expect(replacement.gameID == id)
        #expect(replacement.key != first.key)
        #expect(await model.acceptMoveSuggestion(first) == .stale)
        #expect(model.moveSuggestion(for: id) == replacement)
        #expect(!fake.calls.contains { $0.action == "move" })
        // Declining the dialog's old offer must not decline the replacement.
        model.declineMoveSuggestion(first)
        #expect(model.moveSuggestion(for: id) == replacement)
        model.declineMoveSuggestion(replacement)
        #expect(model.moveSuggestion(for: id) == nil)
        #expect(await model.acceptMoveSuggestion(id) == .unavailable)
    }

    @Test(arguments: [false, true])
    func disconnectedDestinationDoesNotCreateFolders(leafLink: Bool) async throws {
        final class Disconnected: GameLocationProbing {
            let seen = Mutex<URL?>(nil)
            func requireAvailable(at root: URL) throws {
                seen.withLock { $0 = root }
                if root.path.hasSuffix("/Mount/Missing/Games") { throw LauncherError.installVolumeUnavailable }
            }
        }
        defer { cleanUp() }
        let probe = Disconnected()
        let (model, fake) = try fixture(probe: probe)
        await model.start()
        try await run(model, fake, record())
        let mount = home.appendingPathComponent("Mount")
        try ContainedFileSystem(root: home).createDirectory(at: SafeRelativePath("Mount"))
        let alias = home.appendingPathComponent("Alias")
        let target = mount.appendingPathComponent("Missing/Games")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: leafLink ? target : mount)
        model.setInstallRoot(leafLink ? alias : alias.appendingPathComponent("Missing/Games"))
        #expect(await model.acceptMoveSuggestion(id) == .unavailable)
        let seen = try #require(probe.seen.withLock { $0 })
        #expect(seen.path.hasSuffix("/Mount/Missing/Games"))
        #expect(try ContainedFileSystem(root: mount).itemType(at: SafeRelativePath("Missing")) == nil)
        #expect(model.moveSuggestion(for: id) != nil)
        #expect(fake.calls.map(\.action) == ["adopt"])
    }

    @Test func pendingSurvivesRestartAndDeclineBindsToIdentity() async throws {
        defer { cleanUp() }
        let (model, fake) = try fixture(), original = try record()
        await model.start()
        try await run(model, fake, original)
        let suggestion = try #require(model.presentableMoveSuggestion)
        #expect(suggestion.gameID == id && suggestion.host == .crossOver)
        #expect(suggestion.installPath == original.installPath)
        #expect(suggestion.destination == model.installRoot)
        let (restored, services) = try fixture()
        services.setRecord(original, for: id)
        services.setStatus(.installed(tag: "1"), for: id)
        await restored.start()
        #expect(restored.presentableMoveSuggestion == suggestion)
        restored.declineMoveSuggestion(id)
        #expect(restored.moveSuggestion(for: id) == nil)
        let (next, fresh) = try fixture()
        await next.start()
        try await run(next, fresh, original)
        #expect(next.moveSuggestion(for: id) == nil)
        try await run(next, fresh, record(inode: 2))
        #expect(next.moveSuggestion(for: id)?.host == .crossOver)
    }

    @Test(arguments: ["install", "failed", "cancelled", "exhausted", "startup", "outside"])
    func onlyCompletedAdoptionOffersMove(action: String) async throws {
        defer { cleanUp() }
        let (model, fake) = try fixture()
        var original = try record()
        if action == "startup" { fake.setRecord(original, for: id) }
        if action == "outside" { original.installPath = home.appendingPathComponent("Games/Game") }
        await model.start()
        if action != "startup" { try await run(model, fake, original, action: action) }
        #expect(model.moveSuggestion(for: id) == nil)
        #expect(UserDefaults(suiteName: suite)?.data(forKey: "gameMoveSuggestions.v1") == nil)
    }

    @Test func presentationFollowsRegionAndAcceptanceRechecksTheRecord() async throws {
        defer { cleanUp() }
        let (model, fake) = try fixture()
        await model.start()
        try await run(model, fake, record())
        model.regionLoadingEnabled = false
        model.region = .mainlandChina
        #expect(model.presentableMoveSuggestion == nil)
        model.region = .global
        try #require(model.presentableMoveSuggestion?.gameID == id)
        fake.setRecord(try record(inode: 2), for: id)
        #expect(await model.acceptMoveSuggestion(id) == .stale)
        #expect(model.moveSuggestion(for: id) == nil)
        #expect(fake.calls.map(\.action) == ["adopt"])
    }

    @Test(arguments: ["path", "identity", "gone", "uninstall"])
    func changedRecordDropsPendingSuggestion(change: String) async throws {
        defer { cleanUp() }
        let (model, fake) = try fixture(), original = try record()
        await model.start()
        try await run(model, fake, original)
        try #require(model.moveSuggestion(for: id) != nil)
        var changed = original
        if change == "path" { changed.installPath = try record(folder: "Yaagl/Game").installPath }
        if change == "identity" { changed.installIdentity = try record(inode: 2).installIdentity }
        if change == "uninstall" { changed.uninstalling = true }
        model.setGameRecord(id, change == "gone" ? nil : changed)
        #expect(model.moveSuggestion(for: id) == nil)
        let (next, services) = try fixture()
        services.setRecord(original, for: id)
        await next.start()
        #expect(next.moveSuggestion(for: id) == nil)
    }

    @Test func recheckDistinguishesUnreadableAndRetargetedAncestors() async throws {
        defer { cleanUp() }
        let (model, fake) = try fixture()
        let support = home.appendingPathComponent("Library/Application Support")
        let alias = home.appendingPathComponent("Bottle")
        let fm = FileManager.default
        func point(to target: URL) throws {
            try fm.removeItem(at: alias)
            try fm.createSymbolicLink(at: alias, withDestinationURL: target)
        }
        try ContainedFileSystem(root: support).createDirectory(at: SafeRelativePath("CrossOver/Bottles/Test"))
        try fm.createSymbolicLink(at: alias, withDestinationURL: support.appendingPathComponent("CrossOver/Bottles/Test"))
        var original = try record()
        original.installPath = alias.appendingPathComponent("Game")
        await model.start()
        try await run(model, fake, original)
        try #require(model.moveSuggestion(for: id)?.host == .crossOver)
        try point(to: alias)
        model.setGameRecord(id, original)
        await model.moveSuggestionChecks[id]?.value
        #expect(model.moveSuggestion(for: id) == nil)
        #expect(await model.acceptMoveSuggestion(id) == .unavailable)
        try point(to: support.appendingPathComponent("Yaagl"))
        let (next, services) = try fixture()
        services.setRecord(original, for: id)
        services.setStatus(.installed(tag: "1"), for: id)
        await next.start()
        try #require(next.moveSuggestion(for: id)?.host == .yaagl)
        try point(to: support.appendingPathComponent("CrossOver/Bottles/Test"))
        #expect(await next.acceptMoveSuggestion(id) == .stale)
        #expect(next.moveSuggestion(for: id) == nil)
        #expect(next.moveSuggestionHistory.pending[id] == nil)
        try await run(next, services, original)
        try #require(next.moveSuggestion(for: id)?.host == .crossOver)
        try point(to: home.appendingPathComponent("Games"))
        next.setGameRecord(id, original)
        await next.moveSuggestionChecks[id]?.value
        #expect(next.moveSuggestion(for: id) == nil)
        #expect(services.calls.map(\.action) == ["adopt"])
    }

    @Test func busyAndCollisionKeepOfferThenAcceptUsesOrdinaryMove() async throws {
        defer { cleanUp() }
        let (model, fake) = try fixture()
        await model.start()
        try await run(model, fake, record())
        model.gameMoveRecoveryReservation = true
        #expect(model.presentableMoveSuggestion == nil)
        #expect(await model.acceptMoveSuggestion(id) == .busy)
        model.gameMoveRecoveryReservation = false
        model.liveLaunchGames.insert(id)
        #expect(await model.acceptMoveSuggestion(id) == .playing)
        model.liveLaunchGames.remove(id)
        let name = try #require(GameDefinition.find(id)).defaultInstallDirectoryName
        try ContainedFileSystem(root: model.installRoot).createDirectory(at: SafeRelativePath(name))
        #expect(await model.acceptMoveSuggestion(id) == .destinationExists)
        #expect(model.presentableMoveSuggestion != nil)
        let link = home.appendingPathComponent("Alias")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: home.appendingPathComponent("Games"))
        model.setInstallRoot(link.appendingPathComponent("New Games", isDirectory: true))
        var opened = fake.opened.stream.makeAsyncIterator()
        #expect(await model.acceptMoveSuggestion(id) == .started)
        #expect(model.moveSuggestion(for: id) == nil)
        let task = try #require(model.gameTask)
        _ = await opened.next()
        let destination = try GameRecordRules.resolvedInstallLocation(model.installRoot)
        #expect(fake.calls.last?.action == "move")
        #expect(fake.calls.last?.id == id)
        #expect(fake.calls.last?.folder?.path == destination.path)
        #expect(destination.path.hasSuffix("/Games/New Games"))
        fake.emit(.phase(.completed)); fake.finish()
        await task.value
    }
}

private let gameLocation = URL(fileURLWithPath: "/inert/Games/Genshin")
@MainActor private final class UpdatePlaySession {
    var foreground = true
    var unlocked = true
}

@MainActor private func gameFixture(fake: FakeGameServices = FakeGameServices(), purgeable: any PurgeableSpaceProbe = GamePurgeableProbe(bytes: nil), volumeEvents: any VolumeEventSource = TestVolumeEventSource(), launches: any LaunchServices = PreviewLaunchServices(), notifications: any GameNotificationCenter = EmptyGameNotificationCenter(),
    foreground: @escaping @MainActor () -> Bool = { false }, unlocked: @escaping @MainActor () -> Bool = { true }, hidden: Bool = false, defaults: UserDefaults? = nil, home: URL? = nil, probe: any GameLocationProbing = SystemGameLocationProbe()) throws -> (AppModel, FakeGameServices, GameTestClock) {
    let clock = GameTestClock()
    let model = AppModel(paths: AppPaths(root: home?.appendingPathComponent("AppSupport") ?? URL(fileURLWithPath: "/inert/AppSupport")),
        manifest: try RuntimeManifest(components: []), services: PreviewRuntimeServices(), defaults: defaults, home: home ?? FileManager.default.homeDirectoryForCurrentUser, moveDestinationProbe: probe,
        gameServices: fake, volumeEvents: volumeEvents, purgeable: purgeable, launchServices: launches, notifications: notifications, notificationIsFrontmost: foreground, isUserSessionUnlocked: unlocked, now: { clock.time },
        launchArguments: hidden ? [GameShortcut.launchArgument] : [])
    return (model, fake, clock)
}
@MainActor private func gamesEventually(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while !condition() {
        guard ContinuousClock.now < deadline else { Issue.record("Game model condition did not become true"); return }
        try await Task.sleep(for: .milliseconds(10))
    }
}
private final class GameTestClock: Sendable {
    private let instant = Mutex(ContinuousClock.now)
    var time: ContinuousClock.Instant { instant.withLock { $0 } }
    func advance(_ amount: Duration) { instant.withLock { $0 = $0.advanced(by: amount) } }
}
private struct GameCall: Sendable, Equatable {
    let action: String, id: String
    var approved: Bool? = nil
    var voices: Set<String> = []
    var folder: URL? = nil
}
private final class FakeGameServices: GameServices, Sendable {
    let opened = AsyncStream<Void>.makeStream()
    private let startGate: GameReadGate?
    private let approvalTerminalRead: GameReadGate?
    private let snapshotRead: GameReadGate?
    private let idleDrain: GameReadGate?
    private let locationRead: GameReadGate?
    private let moveRecoveryRead: GameReadGate?
    private let estimateReads: [Set<String>: GameReadGate]
    private let statusGates: [String: GameReadGate], cachedStatusGates: [String: GameReadGate], sandboxGates: [String: GameReadGate]
    init(startGate: GameReadGate? = nil, approvalTerminalRead: GameReadGate? = nil, snapshotRead: GameReadGate? = nil, idleDrain: GameReadGate? = nil, locationRead: GameReadGate? = nil, moveRecoveryRead: GameReadGate? = nil, estimateReads: [Set<String>: GameReadGate] = [:], statusGates: [String: GameReadGate] = [:], cachedStatusGates: [String: GameReadGate] = [:], sandboxGates: [String: GameReadGate] = [:]) {
        self.startGate = startGate
        self.approvalTerminalRead = approvalTerminalRead; self.snapshotRead = snapshotRead
        self.estimateReads = estimateReads; self.idleDrain = idleDrain; self.locationRead = locationRead; self.moveRecoveryRead = moveRecoveryRead
        self.statusGates = statusGates; self.cachedStatusGates = cachedStatusGates
        self.sandboxGates = sandboxGates
    }
    private struct State: Sendable {
        var statuses: [String: GameStatus] = [:]
        var cachedStatuses: [String: GameStatus] = [:]
        var records: [String: GameRecord] = [:]
        var recordsOnStart: [String: GameRecord] = [:]
        var recordFailures: [String: Int] = [:]
        var nextCapturedRecordRead: GameReadGate?
        var nextRecordRead: GameReadGate?
        var nextRecordFailure = false
        var nextCacheInfoRead: GameReadGate?
        var locations: [String: URL] = [:]
        var locationReads: [String] = []
        var calls: [GameCall] = []
        var continuation: AsyncThrowingStream<OperationEvent, any Error>.Continuation?
        var active: String?
        var starts = 0, statusReads = 0, terminations = 0
        var recoveredMoves: [String] = []
        var moveRecoveries = 0
        var estimates: [GameCall] = []
        var estimateError: LauncherError?
    }
    private let state = Mutex(State())
    var estimateError: LauncherError? {
        get { state.withLock { $0.estimateError } }
        set { state.withLock { $0.estimateError = newValue } }
    }
    var recoveryResult: [String] {
        get { state.withLock { $0.recoveredMoves } }
        set { state.withLock { $0.recoveredMoves = newValue } }
    }
    var moveRecoveryCount: Int { state.withLock { $0.moveRecoveries } }
    func recoverPendingMoves() async -> [String] {
        await moveRecoveryRead?.wait()
        return state.withLock { $0.moveRecoveries += 1; return $0.recoveredMoves }
    }
    var locationReads: [String] { state.withLock { $0.locationReads } }
    func setLocation(_ path: URL, for id: String) { state.withLock { $0.locations[id] = path } }
    func locationStatus(_ id: String) async throws -> GameStatus {
        let captured = state.withLock { $0.locationReads.append(id); return $0.statuses[id] ?? .notInstalled }
        await locationRead?.wait()
        return captured
    }
    func failNextRecordRead(gate: GameReadGate) { state.withLock { $0.nextRecordRead = gate; $0.nextRecordFailure = true } }
    func gateNextRecordRead(_ gate: GameReadGate) { state.withLock { $0.nextRecordRead = gate } }
    func gateNextCacheInfoRead(_ gate: GameReadGate) { state.withLock { $0.nextCacheInfoRead = gate } }
    func setRecord(_ record: GameRecord, for id: String) { state.withLock { $0.records[id] = record } }
    func setRecordOnStart(_ record: GameRecord, for id: String) { state.withLock { $0.recordsOnStart[id] = record } }
    func failRecordReads(onceFor id: String) { failRecordReads(1, for: id) }
    func failRecordReads(_ count: Int, for id: String) { state.withLock { $0.recordFailures[id] = count } }
    func gateNextCapturedRecordRead(_ gate: GameReadGate) { state.withLock { $0.nextCapturedRecordRead = gate } }
    func preDownloadInfo(_ id: String, refresh: Bool) async throws -> PreDownloadInfo {
        let gate = state.withLock { let value = $0.nextCacheInfoRead; $0.nextCacheInfoRead = nil; return value }
        await gate?.wait()
        return .unavailable
    }
    func requireGameLocationAvailable(_ id: String) async throws {
        if case .locationUnavailable = state.withLock({ $0.statuses[id] }) { throw LauncherError.installVolumeUnavailable }
    }
    var estimateCalls: [GameCall] { state.withLock { $0.estimates } }
    var calls: [GameCall] { state.withLock { $0.calls } }
    var startCount: Int { state.withLock { $0.starts } }
    var statusCount: Int { state.withLock { $0.statusReads } }
    var terminated: Int { state.withLock { $0.terminations } }
    func start() async {
        await startGate?.wait()
        state.withLock {
            $0.starts += 1
            $0.records.merge($0.recordsOnStart) { _, recovered in recovered }
        }
    }
    func sandboxState(_ id: String) async throws -> SandboxState? { await sandboxGates[id]?.wait(); return nil }
    func waitUntilIdle(_ id: String) async throws { await idleDrain?.wait() }
    func checkForUpdate(_ id: String) async throws -> GameStatus { await status(id) }
    func status(_ id: String) async -> GameStatus {
        let status = state.withLock { $0.statusReads += 1; return $0.statuses[id] ?? .notInstalled }
        await statusGates[id]?.wait()
        return status
    }
    func cachedStatus(_ id: String, record: GameRecord) async -> GameStatus {
        await cachedStatusGates[id]?.wait()
        return state.withLock { $0.cachedStatuses[id] } ?? record.installed.map { .installed(tag: $0.tag) } ?? .unknown
    }
    func setCachedStatus(_ status: GameStatus, for id: String) { state.withLock { $0.cachedStatuses[id] = status } }
    func record(_ id: String) async throws -> GameRecord? {
        if state.withLock({
            guard let remaining = $0.recordFailures[id], remaining > 0 else { return false }
            $0.recordFailures[id] = remaining - 1
            return true
        }) { throw LauncherError.io("Injected record failure") }
        let (gate, fail) = state.withLock {
            let value = ($0.nextRecordRead, $0.nextRecordFailure)
            $0.nextRecordRead = nil; $0.nextRecordFailure = false
            return value
        }
        await gate?.wait()
        if fail { throw LauncherError.io("Stale read failed") }
        await snapshotRead?.wait()
        let captured = try currentRecord(id)
        let capturedGate = state.withLock { let gate = $0.nextCapturedRecordRead; $0.nextCapturedRecordRead = nil; return gate }
        await capturedGate?.wait()
        return captured
    }
    private func currentRecord(_ id: String) throws -> GameRecord? {
        if let record = state.withLock({ $0.records[id] }) { return record }
        let status = state.withLock { $0.statuses[id] ?? .notInstalled }
        if status == .notInstalled || status == .unknown { return nil }
        let tag: String
        switch status {
        case .installed(let installed), .updateAvailable(let installed, _): tag = installed
        default: tag = "1.0"
        }
        let build = InstalledBuild(tag: tag, buildID: "fixture", categories: [], voices: ["en-us"])
        let pending: PendingOperation?
        if case .paused(let kind) = status {
            pending = PendingOperation(kind: kind, planID: try SafeIdentifier("fixture-plan"),
                planDigest: try Digest(algorithm: .sha256, hex: String(repeating: "0", count: 64)), target: build)
        } else { pending = nil }
        return GameRecord(installPath: state.withLock { $0.locations[id] } ?? gameLocation, ownership: .created, executable: try SafeRelativePath("Game.exe"), installed: build,
            pending: pending, uninstalling: status == .uninstallPaused,
            installIdentity: FileSystemIdentity(volumeUUID: nil, device: 1, inode: 1))
    }
    func setStatus(_ status: GameStatus, for id: String) { state.withLock { $0.statuses[id] = status } }
    func estimate(_ id: String, voices: Set<String>, at location: URL) async throws -> GameEstimate {
        let error = state.withLock { $0.estimates.append(GameCall(action: "estimate", id: id, voices: voices)); return $0.estimateError }
        await estimateReads[voices]?.wait()
        if let error { throw error }
        return GameEstimate(download: 50, diskWhole: 200, diskMinimum: 100, available: 150)
    }
    func install(_ id: String, voices: Set<String>, at location: URL, approved: Bool) async -> AsyncThrowingStream<OperationEvent, any Error> {
        open(GameCall(action: "install", id: id, approved: approved, voices: voices), kind: .install)
    }
    func adopt(_ id: String, folder: URL, voices: Set<String>) async -> AsyncThrowingStream<OperationEvent, any Error> {
        open(GameCall(action: "adopt", id: id, voices: voices, folder: folder), kind: .adopt)
    }
    func update(_ id: String, approved: Bool) async -> AsyncThrowingStream<OperationEvent, any Error> {
        open(GameCall(action: "update", id: id, approved: approved), kind: .update)
    }
    func resume(_ id: String, approved: Bool) async -> AsyncThrowingStream<OperationEvent, any Error> {
        open(GameCall(action: "resume", id: id, approved: approved), kind: .install)
    }
    func verify(_ id: String, mode: Verifier.Mode) async -> AsyncThrowingStream<OperationEvent, any Error> {
        open(GameCall(action: "verify", id: id), kind: .repair)
    }
    func setVoices(_ id: String, _ voices: Set<String>) async -> AsyncThrowingStream<OperationEvent, any Error> {
        open(GameCall(action: "voices", id: id, voices: voices), kind: .voices)
    }
    func move(_ id: String, to folder: URL) async -> GameEventStream {
        open(GameCall(action: "move", id: id, folder: folder), kind: .repair)
    }
    func uninstall(_ id: String) async throws {
        state.withLock { $0.calls.append(GameCall(action: "uninstall", id: id)); $0.statuses[id] = .notInstalled }
    }
    private func open(_ call: GameCall, kind: PendingOperation.Kind) -> AsyncThrowingStream<OperationEvent, any Error> {
        let pair = AsyncThrowingStream<OperationEvent, any Error>.makeStream()
        pair.continuation.onTermination = { [weak self] _ in self?.state.withLock { $0.terminations += 1 } }
        state.withLock { $0.calls.append(call); $0.active = call.id; if call.action != "move" { $0.statuses[call.id] = .paused(kind) }; $0.continuation = pair.continuation }
        opened.continuation.yield(())
        if call.action == "install", let approvalTerminalRead {
            let source = SuspendedApprovalEvents(terminal: approvalTerminalRead)
            return GameEventStream(unfolding: { try await source.next() })
        }
        return pair.stream
    }
    func emit(_ event: OperationEvent) { state.withLock { $0.continuation }?.yield(event) }
    func progress(_ count: Int64) { emit(.progress(downloaded: count, totalNetwork: 1000, staged: 0, totalStaged: 1000)) }
    func fail(_ error: LauncherError) { state.withLock { $0.continuation }?.finish(throwing: error) }
    func finish() { let continuation = state.withLock { let c = $0.continuation; $0.continuation = nil; return c }; continuation?.finish() }
}

@MainActor private func timingEventually(_ condition: @escaping @MainActor () -> Bool) async throws {
    while !condition() {
        let events = AsyncStream<Void> { continuation in
            withObservationTracking { _ = condition() } onChange: { continuation.yield(()); continuation.finish() }
        }
        for await _ in events { break }
        try Task.checkCancellation()
    }
}

private final class GameReadGate: Sendable {
    private let onEntry: @Sendable () -> Void
    init(onEntry: @escaping @Sendable () -> Void = {}) { self.onEntry = onEntry }
    private let enteredEvents = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    func waitUntilEntered() async { var iterator = enteredEvents.stream.makeAsyncIterator(); _ = await iterator.next() }
    private struct State {
        var entered = false, released = false
        var continuation: CheckedContinuation<Void, Never>?
    }
    private let state = Mutex(State())
    var entered: Bool { state.withLock { $0.entered } }
    func wait() async {
        await withCheckedContinuation { continuation in
            let released = state.withLock {
                $0.entered = true
                onEntry()
                enteredEvents.continuation.yield(())
                if $0.released { return true }
                $0.continuation = continuation
                return false
            }
            if released { continuation.resume() }
        }
    }
    func release() {
        let continuation = state.withLock {
            $0.released = true
            let continuation = $0.continuation; $0.continuation = nil
            return continuation
        }
        continuation?.resume()
    }
}

private actor SuspendedApprovalEvents {
    let terminal: GameReadGate
    private var sentApproval = false
    init(terminal: GameReadGate) { self.terminal = terminal }
    func next() async throws -> OperationEvent? {
        if !sentApproval {
            sentApproval = true
            return .needsBatchApproval(required: 200, available: 100)
        }
        await terminal.wait()
        throw LauncherError.insufficientSpace(required: 200, available: 100)
    }
}

private final class GameFailingHTTP: HTTPClient, Sendable {
    func post(_ url: URL) async throws -> (HTTPResponseHead, HTTPBody) {
        throw LauncherError.io("Unexpected POST")
    }

    let error: LauncherError
    private let urls = Mutex<[URL]>([])
    init(error: LauncherError) { self.error = error }
    var requests: [URL] { urls.withLock { $0 } }
    func get(_ url: URL, byteRangeFrom offset: Int64?) async throws -> (HTTPResponseHead, HTTPBody) {
        urls.withLock { $0.append(url) }
        throw error
    }
}

private final class GamePurgeableProbe: PurgeableSpaceProbe, Sendable {
    private let count = Mutex(0)
    let bytes: Int64?
    init(bytes: Int64?) { self.bytes = bytes }
    var calls: Int { count.withLock { $0 } }
    func importantUsageBytes(at url: URL) -> Int64? { count.withLock { $0 += 1 }; return bytes }
}

private struct GameAllocationFailureOps: FileOps {
    let code: Int32
    func write(_ descriptor: Int32, bytes: UnsafeRawBufferPointer) throws -> Int {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
    }
    func synchronize(_ descriptor: Int32, durable: Bool) throws {
        try SystemFileOps().synchronize(descriptor, durable: durable)
    }
    func rename(from source: String, in sourceDirectory: Int32, to destination: String,
        in destinationDirectory: Int32, exclusive: Bool) throws {
        try SystemFileOps().rename(from: source, in: sourceDirectory, to: destination,
            in: destinationDirectory, exclusive: exclusive)
    }
    func unlink(_ name: String, in directory: Int32, isDirectory: Bool) throws {
        try SystemFileOps().unlink(name, in: directory, isDirectory: isDirectory)
    }
}

@MainActor private final class TestVolumeEventSource: VolumeEventSource {
    private var receive: (@MainActor @Sendable (VolumeEvent) -> Void)?
    func observe(_ receive: @escaping @MainActor @Sendable (VolumeEvent) -> Void) -> any Sendable {
        self.receive = receive
        return UUID()
    }
    func send(_ event: VolumeEvent) { receive?(event) }
}

private final class LocationLaunchSpy: LaunchServices, Sendable {
    private let launches = Mutex<[GameRecord]>([])
    private let selected = Mutex<LaunchProfileChoice?>(nil)
    var lastProfile: LaunchProfileChoice? { selected.withLock { $0 } }
    private let events: @Sendable () -> [LaunchEvent]
    private let startupError: LauncherError?
    init(startupError: LauncherError? = nil, events: @escaping @Sendable () -> [LaunchEvent] = { [] }) {
        self.startupError = startupError; self.events = events
    }
    var count: Int { launches.withLock { $0.count } }
    var lastRecord: GameRecord? { launches.withLock { $0.last } }
    func reattach() async throws -> [String: LaunchSession] {
        if let startupError { throw startupError }
        return [:]
    }
    func launch(game: GameDefinition, record: GameRecord, profile: LaunchProfileChoice = .current) async throws -> AsyncStream<LaunchEvent> {
        selected.withLock { $0 = profile }
        launches.withLock { $0.append(record) }
        let events = events()
        return AsyncStream { continuation in events.forEach { continuation.yield($0) }; continuation.finish() }
    }
    func observation(_ id: String) async throws -> LaunchObservation? { nil }
    func recover(_ id: String) async throws {}
    func session(_ id: String) async -> LaunchSession? { nil }
    func gameProcessIDs(_ id: String) async -> [Int32] { [] }
    func markReady(_ id: String) async {}
    func notices() async throws -> [RecoveryNotice] { [] }
    func acknowledge(_ id: UUID) async throws {}
}

@MainActor private final class RecordingDockIndicator: DockStartingIndicating {
    var states: [Bool] = []
    func setStarting(_ starting: Bool) { states.append(starting) }
}

@MainActor private final class LaunchReservationProbe {
    weak var model: AppModel?
}
