// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import Observation
import Synchronization
import Launch
import LauncherCore
import DownloadEngine
import GameLibrary
import Testing
@testable import MacGacha

@Suite struct UpdateQueueTests {
    @Test func discoveryDeadlinesRoundTripAndIgnoreLegacyBatchTimestamp() throws {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        var queue = UpdateQueue()
        queue.automaticGames = ["genshin", "zzz"]
        let data = try JSONEncoder().encode(queue)
        var legacy = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacy["lastDiscovery"] = date.timeIntervalSinceReferenceDate
        let migrated = try JSONDecoder().decode(UpdateQueue.self, from: JSONSerialization.data(withJSONObject: legacy))
        #expect(migrated.discoveryDeadline(for: "genshin") == nil)
        #expect(migrated.automaticGames == queue.automaticGames)

        queue.setDiscoveryDeadline(date, for: "genshin")
        let reloaded = try JSONDecoder().decode(UpdateQueue.self, from: JSONEncoder().encode(queue))
        #expect(reloaded.discoveryDeadline(for: "genshin") == date)
        #expect(reloaded.discoveryDeadline(for: "zzz") == nil)
    }

    @Test func dailyWindowIncludesStartExcludesEndAndWrapsMidnight() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let base = calendar.date(from: DateComponents(year: 2026, month: 11, day: 25))!
        var queue = UpdateQueue()
        queue.scheduled = true; queue.startMinute = 22 * 60; queue.endMinute = 6 * 60
        #expect(queue.permits(at: base.addingTimeInterval(22 * 3600), calendar: calendar, onAC: true))
        #expect(queue.permits(at: base.addingTimeInterval(5 * 3600), calendar: calendar, onAC: true))
        #expect(!queue.permits(at: base.addingTimeInterval(6 * 3600), calendar: calendar, onAC: true))
        #expect(!queue.permits(at: base.addingTimeInterval(12 * 3600), calendar: calendar, onAC: true))
        queue.startMinute = 8 * 60; queue.endMinute = 10 * 60
        #expect(queue.permits(at: base.addingTimeInterval(8 * 3600), calendar: calendar, onAC: true))
        #expect(!queue.permits(at: base.addingTimeInterval(10 * 3600), calendar: calendar, onAC: true))
    }

    @Test func defaultsAreImmediateAndACUnknownFailsClosed() {
        var queue = UpdateQueue()
        #expect(queue.permits(at: Date(), onAC: nil))
        queue.requiresAC = true
        #expect(!queue.permits(at: Date(), onAC: nil))
        #expect(!queue.permits(at: Date(), onAC: false))
        #expect(queue.permits(at: Date(), onAC: true))
        queue.enabled = false
        #expect(!queue.permits(at: Date(), onAC: true))
    }

    @Test func roundTripKeepsOrderPausesAndOwnedPlan() throws {
        var queue = UpdateQueue()
        queue.entries = [.init(id: "zzz"), .init(id: "genshin-cn", paused: true, planID: "owned")]
        let restored = try JSONDecoder().decode(UpdateQueue.self, from: JSONEncoder().encode(queue))
        #expect(restored == queue)
        #expect(restored.entries.map(\.id) == ["zzz", "genshin-cn"])
    }
}

@Suite(.timeLimit(.minutes(1))) @MainActor struct UpdateQueueModelTests {
    @Test func editingPersistsOrderAndDoesNotDuplicate() async throws {
        let defaults = UserDefaults(suiteName: "UpdateQueueTests.\(UUID())")!
        let fake = QueueGameServices()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = UpdateQueueStore(root: root)
        let model = fixture(fake, defaults: defaults, store: store)
        await model.loadUpdateQueue()
        for id in ["genshin", "zzz", "starrail"] { model.setGameRecord(id, try await fake.record(id)); model.enqueueUpdate(id) }
        model.enqueueUpdate("genshin")
        model.moveQueuedUpdate("starrail", by: -1)
        model.removeQueuedUpdate("zzz")
        await model.updateQueueWriteTask?.value
        let restored = fixture(fake, defaults: defaults, store: store)
        await restored.loadUpdateQueue()
        #expect(restored.updateQueue.entries.map(\.id) == ["genshin", "starrail"])
    }

    @Test func defaultsMigrateOnceAndTheContainedFileWins() async throws {
        let defaults = try #require(UserDefaults(suiteName: "UpdateQueueMigration.\(UUID())"))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = UpdateQueueStore(root: root)
        var legacy = UpdateQueue()
        legacy.entries = [.init(id: "hi3-jp", paused: true)]
        let bytes = try JSONEncoder().encode(legacy)
        defaults.set(bytes, forKey: UpdateQueueStore.legacyKey)
        let model = fixture(QueueGameServices(), defaults: defaults, store: store)
        await model.loadUpdateQueue()
        #expect(model.updateQueue == legacy)
        #expect(defaults.data(forKey: UpdateQueueStore.legacyKey) == nil)
        model.removeQueuedUpdate("hi3-jp")
        await model.updateQueueWriteTask?.value
        defaults.set(bytes, forKey: UpdateQueueStore.legacyKey)
        let restored = fixture(QueueGameServices(), defaults: defaults, store: store)
        await restored.loadUpdateQueue()
        #expect(restored.updateQueue.entries.isEmpty)
        #expect(defaults.data(forKey: UpdateQueueStore.legacyKey) == nil)
    }

    @Test func pauseOfAManualOperationDoesNotHoldTheQueueEntry() {
        let model = fixture(QueueGameServices())
        model.updateQueue.entries = [.init(id: "genshin")]
        model.gameOperation = GameOperationToken(id: "genshin", generation: UUID(), isDownload: true)
        model.pauseGame("genshin")
        #expect(model.updateQueue.entries.first?.paused == false)
    }

    @Test func heldEntriesDoNotKeepTheLauncherOpen() {
        let model = fixture(QueueGameServices())
        model.updateQueue.entries = [.init(id: "genshin", paused: true)]
        #expect(!model.keepsUpdateQueueRunning)
        model.updateQueue.entries.append(.init(id: "zzz"))
        #expect(model.keepsUpdateQueueRunning)
        model.updateQueue.entries.removeLast()
        model.updateQueue.automatic = true
        model.updateQueue.automaticGames = ["hi3-jp"]
        #expect(model.keepsUpdateQueueRunning)
    }

    @Test func automaticPickerGroupsDistinctHonkaiServers() throws {
        let model = fixture(QueueGameServices())
        let group = try #require(model.automaticCheckGameGroups.first {
            $0.editions.contains { $0.id == "hi3-jp" }
        })
        #expect(group.editions.map(\.id) == HonkaiImpactServer.allCases.map(\.rawValue))
        #expect(Set(group.editions.map(\.displayName)).count == 5)
        #expect(group.editions.allSatisfy { $0.region == .global && !$0.isInstalled })
    }

    @Test func automaticPickerKeepsMainlandHonkaiStandalone() throws {
        let model = fixture(QueueGameServices())
        let group = try #require(model.automaticCheckGameGroups.first { $0.id == "hi3-cn" })
        #expect(group.region == .mainlandChina && group.displayName == "崩坏3")
        #expect(group.editions.map(\.id) == ["hi3-cn"])
        #expect(group.editions.map(\.displayName) == ["崩坏3"])
        #expect(!model.automaticCheckGameGroups.contains { $0.id == "honkai-nexus-anima-cn" })
    }

    @Test func idleAndWindowOnlyGateTheStart() async throws {
        let signals = QueueSignals(), fake = QueueGameServices(), model = fixture(fake, signals: signals)
        model.updateQueue.requiresIdle = true
        try await enqueue("genshin", model: model, fake: fake)
        await model.start()
        await observeUntil { model.updateQueue.entries.first?.pending != nil }
        let running = try #require(model.gameTask)
        signals.idle = 0
        model.saveUpdateQueue { $0.scheduled = true; $0.startMinute = $0.endMinute }
        #expect(!running.isCancelled)
        await fake.finish("genshin")
        await running.value
        #expect(model.updateQueue.entries.isEmpty)
    }

    @Test func unattendedOperationFailureNeverPresentsAnAlert() async throws {
        let fake = QueueGameServices(), model = fixture(fake)
        try await enqueue("genshin", model: model, fake: fake)
        await model.start()
        await observeUntil { model.updateQueue.entries.first?.pending != nil }
        await fake.fail("genshin", error: .transport("private URL"))
        await model.gameTask?.value
        #expect(model.lastError == nil)
        #expect(model.queueFailure(for: "genshin") == .operation(.transport("private URL")))
        #expect(model.updateQueue.entries.first?.paused == true)
    }

    @Test func scheduledInstallSurvivesRestartAndStartsOnlyAfterTimeAndIdle() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = UpdateQueueStore(root: root)
        let signals = QueueSignals(), fake = QueueGameServices()
        await fake.makeUninstalled("hi3-jp")
        let model = fixture(fake, store: store, signals: signals)
        await model.loadUpdateQueue()
        let start = signals.clock.date.withLock { $0.addingTimeInterval(3600) }
        let location = URL(fileURLWithPath: "/inert/install-later")
        try await model.scheduleInstall("hi3-jp", voices: [], at: location, approved: true, startDate: start)
        #expect(model.scheduledInstall(for: "hi3-jp")?.request.startDate == start)

        signals.idle = 0
        let restarted = fixture(fake, store: store, signals: signals)
        await restarted.start()
        #expect(restarted.keepsUpdateQueueRunning)
        #expect(restarted.updateQueueTask == nil)
        #expect(await fake.calls.isEmpty)
        signals.clock.date.withLock { $0 = start.addingTimeInterval(1) }
        restarted.refreshUpdateQueueEnvironment()
        #expect(restarted.updateQueueWaiting == .idle)
        #expect(restarted.updateQueueTask == nil)

        signals.idle = 3600
        restarted.refreshUpdateQueueEnvironment()
        await observeUntil { restarted.updateQueue.entries.first?.pending != nil }
        #expect(await fake.installRequests == [.init(id: "hi3-jp", location: location, voices: [], approved: true)])
        #expect(restarted.gameOperation?.deliveryProfile == .quiet)
        let transfer = try #require(restarted.gameTask)
        signals.idle = 0
        restarted.refreshUpdateQueueEnvironment()
        #expect(!transfer.isCancelled)
        await fake.finish("hi3-jp")
        await transfer.value
        await restarted.updateQueueWriteTask?.value
        #expect(restarted.scheduledInstall(for: "hi3-jp") == nil)
    }

    @Test func restartRecoversPublicationBeforeTheQueueSawThePlan() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = UpdateQueueStore(root: root)
        let fake = QueueGameServices(), signals = QueueSignals()
        let model = fixture(fake, store: store, signals: signals)
        await model.loadUpdateQueue()
        let start = signals.clock.date.withLock { $0 }
        let location = URL(fileURLWithPath: "/inert/claimed")
        try await model.scheduleInstall("hi3-jp", voices: [], at: location, approved: false, startDate: start)
        let entry = try #require(model.updateQueue.entries.first)
        #expect(entry.pending == nil)
        let owner = try #require(entry.ownershipID)
        await fake.publishInstallPlan("hi3-jp", location: location, owner: owner)

        let restarted = fixture(fake, store: store, signals: signals)
        await restarted.start()
        await fake.waitForResumeApproval()
        #expect(await fake.calls == ["resume:hi3-jp"])
        #expect(restarted.gameOperation?.isQueuedUpdate == true)
        let task = try #require(restarted.gameTask)
        restarted.cancelScheduledInstall("hi3-jp")
        await task.value
        await restarted.flushUpdateQueueWrites()
    }

    @Test func languageRestartLeavesQueueOwnedPlanForTheScheduler() async throws {
        let defaults = try #require(UserDefaults(suiteName: "QueueLanguageRestart.\(UUID())"))
        let fake = QueueGameServices(), model = fixture(fake, defaults: defaults)
        try await enqueue("genshin", model: model, fake: fake)
        await model.start()
        await observeUntil { model.updateQueue.entries.first?.pending != nil }
        await model.restartForLanguage()
        #expect(defaults.data(forKey: LanguageRestartContinuation.defaultsKey) == nil)
        #expect(model.gameOperation == nil)
        #expect(model.updateQueue.entries.first?.pending != nil)
        #expect(model.updateQueue.entries.first?.paused == false)
    }

    @Test func scheduledInstallApprovalIsHeldWithoutAnAlert() async throws {
        let signals = QueueSignals(), fake = QueueGameServices(), model = fixture(fake, signals: signals)
        await fake.makeUninstalled("genshin")
        let start = signals.clock.date.withLock { $0 }
        try await model.scheduleInstall("genshin", voices: ["en-us"], at: URL(fileURLWithPath: "/inert/scheduled"),
            approved: false, startDate: start)
        await model.start()
        await observeUntil { model.updateQueue.entries.first?.pending != nil }
        let transfer = try #require(model.gameTask)
        await fake.requireApproval("genshin", required: 10, available: 5)
        await transfer.value
        #expect(model.queueFailure(for: "genshin") == .approvalRequired(required: 10, available: 5))
        #expect(model.lastError == nil)
        #expect(!model.keepsUpdateQueueRunning)

        model.retryQueuedUpdate("genshin", approved: true)
        await observeUntil { model.gameOperation?.id == "genshin" }
        await fake.waitForResumeApproval()
        #expect(await fake.resumeApproval == true)
        model.cancelScheduledInstall("genshin")
        await model.gameTask?.value
        #expect(model.scheduledInstall(for: "genshin") == nil)
    }

    @Test func scheduledWorkKeepsTheMacAwakeOnlyOnACAndReleasesOnQuit() async throws {
        let signals = QueueSignals(), fake = QueueGameServices(), power = QueuePowerAssertion()
        signals.idle = 0
        let model = fixture(fake, signals: signals, power: power)
        let start = signals.clock.date.withLock { $0.addingTimeInterval(3600) }
        try await model.scheduleInstall("hi3-jp", voices: [], at: URL(fileURLWithPath: "/inert/scheduled"),
            approved: false, startDate: start)
        await model.start()
        #expect(model.isKeepingMacAwakeForQueue)
        #expect(power.reasons.last?.contains("JP Server") == true)
        signals.onAC = false
        model.refreshUpdateQueueEnvironment()
        #expect(model.updateQueueSleepHint == .onBattery)
        #expect(!model.isKeepingMacAwakeForQueue)
        #expect(power.releases == 1)
        signals.onAC = true
        model.refreshUpdateQueueEnvironment()
        #expect(power.reasons.count == 2)
        model.setKeepMacAwakeForScheduledDownloads(false)
        #expect(model.updateQueueSleepHint == .disabled)
        #expect(power.releases == 2)
        model.setKeepMacAwakeForScheduledDownloads(true)
        #expect(power.reasons.count == 3)
        let stopped = model.stopUpdateQueueForQuit()
        await stopped?.value
        #expect(power.releases == 3)
        #expect(!model.isKeepingMacAwakeForQueue)
    }

    @Test func dailyWindowKeepsARunningTransferAwakeUntilItFinishes() async throws {
        let signals = QueueSignals(), fake = QueueGameServices(), power = QueuePowerAssertion()
        let day = Calendar.current.startOfDay(for: signals.clock.date.withLock { $0 })
        let start = try #require(Calendar.current.date(bySettingHour: 22, minute: 0, second: 0, of: day))
        let tomorrow = try #require(Calendar.current.date(byAdding: .day, value: 1, to: day))
        let end = try #require(Calendar.current.date(bySettingHour: 6, minute: 0, second: 0, of: tomorrow))
        signals.clock.date.withLock { $0 = start }
        let model = fixture(fake, signals: signals, power: power)
        model.saveUpdateQueue { $0.scheduled = true }
        try await enqueue("genshin", model: model, fake: fake)
        await model.start()
        await observeUntil { model.updateQueue.entries.first?.pending != nil }
        let transfer = try #require(model.gameTask)
        #expect(model.isKeepingMacAwakeForQueue)
        signals.clock.date.withLock { $0 = end }
        model.refreshUpdateQueueEnvironment()
        #expect(!transfer.isCancelled)
        #expect(model.isKeepingMacAwakeForQueue)
        #expect(power.releases == 0)
        await fake.finish("genshin")
        await transfer.value
        await observeUntil { !model.isKeepingMacAwakeForQueue }
        #expect(power.releases == 1)
    }

    @Test func futureInstallLetsReadyUpdatesRunAndRejectsADuplicate() async throws {
        let signals = QueueSignals(), fake = QueueGameServices(), model = fixture(fake, signals: signals)
        let date = signals.clock.date.withLock { $0.addingTimeInterval(3600) }
        let location = URL(fileURLWithPath: "/inert/scheduled")
        try await model.scheduleInstall("hi3-jp", voices: [], at: location, approved: false, startDate: date)
        await #expect(throws: LauncherError.busy("This edition already has an installation or queued work")) {
            try await model.scheduleInstall("hi3-jp", voices: [], at: location, approved: true, startDate: date)
        }
        try await enqueue("genshin", model: model, fake: fake)
        await model.start()
        await observeUntil { model.updateQueue.entries.last?.pending != nil }
        #expect(await fake.calls == ["update:genshin"])
        await fake.finish("genshin")
        await model.gameTask?.value
        #expect(model.updateQueue.entries.map(\.id) == ["hi3-jp"])
        model.cancelScheduledInstall("hi3-jp")
        #expect(!model.keepsUpdateQueueRunning)
    }

    @Test func queueStartsActualUpdateAndCompletesInOrder() async throws {
        let fake = QueueGameServices(), model = fixture(fake)
        try await enqueue("genshin", model: model, fake: fake)
        try await enqueue("zzz", model: model, fake: fake)
        await model.start(); model.evaluateUpdateQueue()
        try await eventually { await fake.calls == ["update:genshin"] }
        try await eventually { model.updateQueue.entries.first?.pending != nil }
        await fake.finish("genshin")
        try await eventually { await fake.calls == ["update:genshin", "update:zzz"] }
        #expect(model.updateQueue.entries.map(\.id) == ["zzz"])
        model.pauseGame("zzz"); await model.gameTask?.value
    }

    @Test func manualPauseDoesNotAutomaticallyResumeAndRetryUsesExactPlan() async throws {
        let fake = QueueGameServices(), model = fixture(fake)
        try await enqueue("genshin", model: model, fake: fake)
        await model.start(); model.evaluateUpdateQueue()
        try await eventually { model.updateQueue.entries.first?.pending != nil }
        model.pauseGame("genshin"); await model.gameTask?.value
        model.evaluateUpdateQueue(); await model.updateQueueTask?.value
        #expect(await fake.calls == ["update:genshin"])
        #expect(model.updateQueue.entries.first?.paused == true)
        model.retryQueuedUpdate("genshin")
        try await eventually { await fake.calls == ["update:genshin", "resume:genshin"] }
        model.pauseGame("genshin"); await model.gameTask?.value
    }

    @Test func quietProfileAndCapOnlyApplyToQueueOwnedTransfers() async throws {
        let fake = QueueGameServices(), model = fixture(fake)
        await model.start()
        #expect(model.quietDownloads && model.quietDownloadSpeedLimit == nil)
        try model.setDownloadSpeedLimit(4_000_000)
        try model.setQuietDownloadSpeedLimit(2_000_000)
        try await enqueue("genshin", model: model, fake: fake)
        await observeUntil { model.updateQueue.entries.first?.pending != nil }
        #expect(model.gameOperation?.deliveryProfile == .quiet)
        #expect(model.effectiveDownloadSpeedLimit == 2_000_000)
        await fake.finish("genshin")
        await model.gameTask?.value
        #expect(model.effectiveDownloadSpeedLimit == 4_000_000)
        model.updateGame("genshin")
        #expect(model.gameOperation?.deliveryProfile == .standard)
        #expect(model.effectiveDownloadSpeedLimit == 4_000_000)
        model.pauseGame("genshin")
        await model.gameTask?.value
    }

    @Test func constrainedPathCancelsAndResumesOnlyQueueOwnedPlan() async throws {
        let signals = QueueSignals(), fake = QueueGameServices(), model = fixture(fake, signals: signals)
        try await enqueue("genshin", model: model, fake: fake)
        await model.start(); model.evaluateUpdateQueue()
        try await eventually { model.updateQueue.entries.first?.pending != nil }
        signals.network = false; model.evaluateUpdateQueue(); await model.gameTask?.value
        #expect(model.updateQueue.entries.first?.paused == false)
        model.evaluateUpdateQueue(); await model.updateQueueTask?.value
        #expect(await fake.calls == ["update:genshin"])
        signals.network = true; model.evaluateUpdateQueue()
        try await eventually { await fake.calls.last == "resume:genshin" }
        model.pauseGame("genshin"); await model.gameTask?.value
    }

    @Test func queueNeverResumesForeignPendingPlan() async throws {
        let fake = QueueGameServices(), model = fixture(fake)
        try await enqueue("genshin", model: model, fake: fake)
        await fake.makePending("genshin")
        await model.start(); model.evaluateUpdateQueue(); await model.updateQueueTask?.value
        #expect(await fake.calls.isEmpty)
        #expect(model.updateQueue.entries.first?.paused == true)
    }

    @Test func automaticDiscoveryUsesChosenInstalledEditionsAndOfficialCheck() async throws {
        let fake = QueueGameServices(), signals = QueueSignals(), model = fixture(fake, signals: signals)
        model.updateQueue.automatic = true
        model.updateQueue.automaticGames = ["genshin-cn", "zzz"]
        await model.start(); model.evaluateUpdateQueue()
        await model.updateQueueTask?.value
        try await eventually { !(await fake.calls).isEmpty }
        #expect(Set(await fake.checks) == ["genshin-cn", "zzz"])
        #expect(model.updateQueue.entries.allSatisfy { $0.automatic })
        #expect(!(await fake.checks).contains("starrail"))
        model.saveUpdateQueue { $0.automatic = false }
        await model.gameTask?.value
        #expect(model.gameOperation == nil)
        #expect(model.updateQueue.entries.allSatisfy { !$0.automatic })
    }

    @Test func automaticDiscoveryWaitsForIdleNoGameAndNetwork() async throws {
        let fake = QueueGameServices(), signals = QueueSignals(), model = fixture(fake, signals: signals)
        model.updateQueue.automatic = true; model.updateQueue.automaticGames = ["genshin"]
        await model.start()
        signals.network = false; model.evaluateUpdateQueue()
        #expect(model.updateQueueTask == nil)
        signals.network = true; signals.idle = 0; model.evaluateUpdateQueue()
        #expect(model.updateQueueTask == nil)
        signals.idle = 3600; model.launchSlotOwner = "zzz"; model.evaluateUpdateQueue()
        #expect(model.updateQueueTask == nil)
        #expect(await fake.checks.isEmpty)
    }

    @Test func failedDiscoveryRetriesItsEditionWithoutResettingCompletedChecks() async throws {
        let fake = QueueGameServices(), signals = QueueSignals(), model = fixture(fake, signals: signals)
        let date = signals.clock.date.withLock { $0 }
        for id in ["genshin", "zzz"] { await fake.setUpdateCheck(.installed(tag: "1.0"), for: id) }
        let failingCheck = await fake.blockNextUpdateCheck("zzz", failure: .transport("temporary test failure"))
        failingCheck.finish()
        model.saveUpdateQueue {
            $0.automatic = true
            $0.automaticGames = ["genshin", "zzz"]
        }
        await model.start()
        try await eventually { model.updateQueue.discoveryDeadline(for: "zzz") != nil }
        #expect(model.updateQueue.discoveryDeadline(for: "genshin") == date.addingTimeInterval(6 * 3600))
        #expect(model.updateQueue.discoveryDeadline(for: "zzz") == date.addingTimeInterval(3600))
        #expect(await fake.checks == ["genshin", "zzz"])

        signals.clock.date.withLock { $0 = date.addingTimeInterval(3600) }
        model.refreshUpdateQueueEnvironment()
        try await eventually { model.updateQueue.discoveryDeadline(for: "zzz") == date.addingTimeInterval(7 * 3600) }
        #expect(await fake.checks == ["genshin", "zzz", "zzz"])
        #expect(model.queueFailure(for: "zzz") == nil)
    }

    @Test func heldEntryDoesNotBlockLaterUpdate() async throws {
        let fake = QueueGameServices(), model = fixture(fake)
        try await enqueue("genshin", model: model, fake: fake)
        try await enqueue("zzz", model: model, fake: fake)
        model.updateQueue.entries[0].paused = true
        await model.start(); model.evaluateUpdateQueue()
        try await eventually { await fake.calls == ["update:zzz"] }
        model.pauseGame("zzz"); await model.gameTask?.value
        #expect(model.updateQueue.entries[0].paused)
    }

    @Test func disablingQueueDrainsCurrentTransferAndStopsBackgroundResidence() async throws {
        let fake = QueueGameServices(), model = fixture(fake)
        try await enqueue("genshin", model: model, fake: fake)
        await model.start(); model.evaluateUpdateQueue()
        try await eventually { model.updateQueue.entries.first?.pending != nil }
        model.saveUpdateQueue { $0.enabled = false }
        await model.gameTask?.value
        #expect(model.gameOperation == nil)
        #expect(!model.keepsUpdateQueueRunning)
        #expect(model.updateQueueTimer == nil)
        #expect(model.updateQueue.entries.first?.paused == false)
    }

    @Test func playContinuationCannotBypassConnectionGate() async throws {
        let signals = QueueSignals(), fake = QueueGameServices(), model = fixture(fake, signals: signals)
        try await enqueue("genshin", model: model, fake: fake)
        await model.start(); model.evaluateUpdateQueue()
        try await eventually { model.updateQueue.entries.first?.pending != nil }
        let token = try #require(model.gameOperation)
        model.launchSlotOwner = "zzz"
        try await model.pauseDownloadForPlay(token)
        #expect(model.pausedDownloadForPlay?.token.isQueuedUpdate == true)
        signals.network = false; model.launchSlotOwner = nil
        model.resumeDownloadAfterPlayIfPossible()
        await Task.yield()
        #expect(await fake.calls == ["update:genshin"])
        signals.network = true; model.evaluateUpdateQueue()
        try await eventually { await fake.calls.last == "resume:genshin" }
        #expect(model.gameOperation?.isQueuedUpdate == true)
        model.pauseGame("genshin"); await model.gameTask?.value
    }

    @Test func ACTransitionPausesAndResumesOwnedPlan() async throws {
        let signals = QueueSignals(), fake = QueueGameServices(), model = fixture(fake, signals: signals)
        model.updateQueue.requiresAC = true
        try await enqueue("genshin", model: model, fake: fake)
        await model.start(); model.evaluateUpdateQueue()
        try await eventually { model.updateQueue.entries.first?.pending != nil }
        signals.onAC = false; model.evaluateUpdateQueue(); await model.gameTask?.value
        #expect(model.gameOperation == nil)
        signals.onAC = true; model.evaluateUpdateQueue()
        try await eventually { await fake.calls.last == "resume:genshin" }
        model.pauseGame("genshin"); await model.gameTask?.value
    }

    @Test func automaticDiscoveryRearmsAndFiresTimerAfterActiveUpdate() async throws {
        let fake = QueueGameServices(), signals = QueueSignals(), sleeper = QueueTestSleeper()
        let model = fixture(fake, signals: signals, sleep: { try await sleeper.sleep($0) })
        await fake.setUpdateCheck(.installed(tag: "1.0"), for: "zzz")
        model.updateQueue.automatic = true
        model.updateQueue.automaticGames = ["genshin", "zzz"]
        await model.start()
        try await eventually { model.gameOperation?.isQueuedUpdate == true }
        try await eventually { await sleeper.scheduled(.seconds(30), after: 0) }
        let activeTimer = try #require(model.updateQueueTimer)
        let armedCount = await sleeper.count()
        let transfer = try #require(model.gameTask)
        model.pauseGame("genshin")
        await transfer.value

        let interval = 6 * 3600
        try await eventually { await sleeper.scheduled(.seconds(interval), after: armedCount) }
        #expect(activeTimer.isCancelled)
        #expect(model.updateQueueTimer != nil)
        #expect(await fake.checks == ["genshin", "zzz", "genshin"])

        signals.clock.date.withLock { $0 = $0.addingTimeInterval(Double(interval)) }
        try #require(await sleeper.wake(.seconds(interval), after: armedCount))
        try await eventually { await fake.checks == ["genshin", "zzz", "genshin", "zzz"] }
        await model.updateQueueTask?.value
        await model.stopUpdateQueueForQuit()?.value
    }

    @Test func heldPlayContinuationDoesNotBlockNextQueuedGame() async throws {
        let fake = QueueGameServices(), model = fixture(fake)
        try await enqueue("genshin", model: model, fake: fake)
        try await enqueue("zzz", model: model, fake: fake)
        model.updateQueue.entries[0].paused = true
        await fake.makePending("genshin")
        let record = try #require(try await fake.record("genshin"))
        let pending = try #require(record.pending)
        model.updateQueue.entries[0].pending = pending
        let token = GameOperationToken(id: "genshin", generation: UUID(), isDownload: true, isQueuedUpdate: true)
        model.pausedDownloadForPlay = PlayPausedDownload(token: token, plan: .game(pending))
        await model.start(); model.evaluateUpdateQueue()
        try await eventually { await fake.calls == ["update:zzz"] }
        #expect(model.pausedDownloadForPlay == nil)
        #expect(model.updateQueue.entries[0].pending == pending)
        model.pauseGame("zzz"); await model.gameTask?.value
    }

    @Test func explicitManualUpdateDetachesQueueOwnership() async throws {
        let fake = QueueGameServices(), model = fixture(fake)
        try await enqueue("genshin", model: model, fake: fake)
        model.updateQueue.entries[0].paused = true
        await model.start()
        model.updateGame("genshin")
        try await eventually { await fake.calls == ["update:genshin"] }
        #expect(model.updateQueue.entries.isEmpty)
        #expect(model.gameOperation?.isQueuedUpdate == false)
        model.pauseGame("genshin"); await model.gameTask?.value
    }

    func fixture(_ fake: QueueGameServices, defaults: UserDefaults? = nil, store: (any UpdateQueuePersisting)? = nil,
        signals: QueueSignals = QueueSignals(), power: (any UpdateQueuePowerAsserting)? = nil,
        notifications: any GameNotificationCenter = EmptyGameNotificationCenter(),
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) -> AppModel {
        let clock = signals.clock
        return AppModel(paths: AppPaths(root: URL(fileURLWithPath: "/inert/Queue")),
            services: PreviewRuntimeServices(), defaults: defaults, gameServices: fake,
            launchPreferences: QueueLaunchPreferences(), notifications: notifications, notificationIsFrontmost: { false },
            eventsNow: { clock.date.withLock { $0 } }, eventsSleep: sleep, updateQueueStore: store,
            updateQueuePowerAssertion: power, updateQueueSignals: { (signals.network && !signals.constrained, signals.onAC, signals.idle, signals.network) })
    }

    private func enqueue(_ id: String, model: AppModel, fake: QueueGameServices) async throws {
        model.setGameRecord(id, try await fake.record(id)); model.enqueueUpdate(id)
    }

    private func observeUntil(_ condition: () -> Bool) async {
        while !Task.isCancelled {
            let (changes, sender) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            if withObservationTracking(condition, onChange: { sender.yield(()) }) { return }
            var iterator = changes.makeAsyncIterator()
            guard await iterator.next() != nil else { return }
        }
    }

    func eventually(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !(await condition()) {
            guard ContinuousClock.now < deadline else { Issue.record("Queue condition timed out"); return }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

private actor QueueTestSleeper {
    private var requests: [(delay: Duration, wake: AsyncStream<Void>.Continuation)] = []

    func sleep(_ delay: Duration) async throws {
        let signal = AsyncStream<Void>.makeStream()
        requests.append((delay, signal.continuation))
        var iterator = signal.stream.makeAsyncIterator()
        _ = await iterator.next()
        try Task.checkCancellation()
    }

    func count() -> Int { requests.count }

    func scheduled(_ delay: Duration, after index: Int) -> Bool {
        requests.dropFirst(index).contains { $0.delay == delay }
    }

    func wake(_ delay: Duration, after index: Int) -> Bool {
        guard let request = requests.dropFirst(index).last(where: { $0.delay == delay }) else { return false }
        if case .enqueued = request.wake.yield(()) { return true }
        return false
    }
}

private struct QueueLaunchPreferences: LaunchPreferencesPersistence {
    func loadGames() throws -> [String: LaunchSettings] { [:] }
    func loadGlobal() throws -> GlobalLaunchSettings { GlobalLaunchSettings() }
    func save(_ settings: LaunchSettings, game: String) throws {}
    func saveGlobal(_ settings: GlobalLaunchSettings) throws {}
}

@MainActor private final class QueuePowerAssertion: UpdateQueuePowerAsserting {
    private(set) var reasons: [String] = []
    private(set) var releases = 0
    func acquire(reason: String) -> Bool { reasons.append(reason); return true }
    func release() { releases += 1 }
}

final class QueueWallClock: Sendable {
    let date = Mutex(Date(timeIntervalSince1970: 1_800_000_000))
}

@MainActor final class QueueSignals {
    let clock = QueueWallClock()
    var network = true
    var constrained = false
    var onAC: Bool? = true
    var idle: TimeInterval = 3600
}

actor QueueGameServices: GameServices {
    var calls: [String] = []
    var checks: [String] = []
    private(set) var deliveredProfiles: [String: DeliveryProfile] = [:]
    private var deferredPlans: Set<String> = []
    private var gatedRecords: [String: AsyncStream<Void>] = [:]
    private(set) var enteredRecordGates: Set<String> = []
    private var updateChecks: [String: GameStatus] = [:]
    private var gatedChecks: [String: (AsyncStream<Void>, LauncherError?)] = [:]
    private var preDownloadDeleteGate: AsyncStream<Void>?
    private(set) var preDownloadDeletions: [String] = []
    struct InstallCall: Sendable, Equatable {
        let id: String
        let location: URL
        let voices: Set<String>
        let approved: Bool
    }
    private(set) var installRequests: [InstallCall] = []
    private(set) var resumeApproval: Bool?
    private(set) var resumeExpectation: GameDeliveryExpectation?
    private let resumed = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private var uninstalled: Set<String> = []
    private var records: [String: GameRecord] = [:]
    private var streams: [String: GameEventStream.Continuation] = [:]
    private let backend = PreviewGameServices()
    func start() async {}
    func waitUntilIdle(_ id: String) async throws {}
    func status(_ id: String) async -> GameStatus {
        if let pending = records[id]?.pending { return .paused(pending.kind) }
        if uninstalled.contains(id), records[id]?.installed == nil { return .notInstalled }
        return .installed(tag: records[id]?.installed?.tag ?? "1.0")
    }
    func checkForUpdate(_ id: String) async throws -> GameStatus {
        checks.append(id)
        if let (gate, failure) = gatedChecks.removeValue(forKey: id) {
            var iterator = gate.makeAsyncIterator()
            _ = await iterator.next()
            try Task.checkCancellation()
            if let failure { throw failure }
        }
        return updateChecks[id] ?? .updateAvailable(from: "1.0", to: "2.0")
    }
    func blockNextUpdateCheck(_ id: String, failure: LauncherError? = nil) -> AsyncStream<Void>.Continuation {
        let gate = AsyncStream<Void>.makeStream()
        gatedChecks[id] = (gate.stream, failure)
        return gate.continuation
    }
    func blockPreDownloadDeletion() -> AsyncStream<Void>.Continuation {
        let gate = AsyncStream<Void>.makeStream()
        preDownloadDeleteGate = gate.stream
        return gate.continuation
    }

    func deletePreDownload(_ id: String) async throws {
        preDownloadDeletions.append(id)
        if let gate = preDownloadDeleteGate {
            preDownloadDeleteGate = nil
            var iterator = gate.makeAsyncIterator()
            _ = await iterator.next()
            try Task.checkCancellation()
        }
    }

    func blockNextRecord(_ id: String) -> AsyncStream<Void>.Continuation {
        let gate = AsyncStream<Void>.makeStream()
        gatedRecords[id] = gate.stream
        return gate.continuation
    }

    func record(_ id: String) async throws -> GameRecord? {
        if let gate = gatedRecords.removeValue(forKey: id) {
            enteredRecordGates.insert(id)
            var iterator = gate.makeAsyncIterator()
            _ = await iterator.next()
            try Task.checkCancellation()
        }
        return try recordLocally(id)
    }

    private func recordLocally(_ id: String) throws -> GameRecord? {
        if let record = records[id] { return record }
        if uninstalled.contains(id) { return nil }
        let record = GameRecord(installPath: URL(fileURLWithPath: "/inert/\(id)"), ownership: .created,
            executable: try SafeRelativePath("Game.exe"), installed: InstalledBuild(tag: "1.0", buildID: "1", categories: [], voices: []),
            installIdentity: FileSystemIdentity(volumeUUID: nil, device: 1, inode: UInt64(records.count + 1)))
        records[id] = record; return record
    }
    func setUpdateCheck(_ status: GameStatus, for id: String) { updateChecks[id] = status }

    func makeInstalled(_ id: String) throws {
        uninstalled.remove(id)
        _ = try recordLocally(id)
    }

    func makeUninstalled(_ id: String) {
        uninstalled.insert(id)
        records[id] = nil
    }

    func requireApproval(_ id: String, required: Int64, available: Int64) {
        streams[id]?.yield(.needsBatchApproval(required: required, available: available))
        fail(id, error: .insufficientSpace(required: required, available: available))
    }

    func makePending(_ id: String, kind: PendingOperation.Kind = .update) async {
        _ = try? await record(id)
        records[id]?.pending = try! PendingOperation(kind: kind, planID: SafeIdentifier("owned-\(id)"),
            planDigest: Digest(algorithm: .sha256, hex: String(repeating: "a", count: 64)),
            target: InstalledBuild(tag: "2.0", buildID: "2", categories: [], voices: []))
    }
    func fail(_ id: String, error: LauncherError) {
        streams.removeValue(forKey: id)?.finish(throwing: error)
    }

    func finish(_ id: String) {
        let target = records[id]?.pending?.target
        records[id]?.installed = target
        records[id]?.pending = nil
        streams[id]?.yield(.phase(.completed)); streams[id]?.finish(); streams[id] = nil
    }
    func deferNextUpdatePlan(_ id: String) { deferredPlans.insert(id) }

    func update(_ id: String, approved: Bool) async -> GameEventStream {
        await update(id, approved: approved, profile: .standard, expectation: nil)
    }
    func update(_ id: String, approved: Bool, profile: DeliveryProfile,
        expectation: GameDeliveryExpectation?) async -> GameEventStream {
        calls.append("update:\(id)")
        deliveredProfiles[id] = profile
        if deferredPlans.remove(id) != nil {
            let pair = GameEventStream.makeStream()
            streams[id] = pair.continuation
            return pair.stream
        }
        await makePending(id)
        records[id]?.deliveryQueueOwner = expectation?.queueOwner
        return stream(id)
    }
    func resume(_ id: String, approved: Bool) async -> GameEventStream {
        await resume(id, approved: approved, profile: .standard, expectation: nil)
    }
    func resume(_ id: String, approved: Bool, profile: DeliveryProfile,
        expectation: GameDeliveryExpectation?) async -> GameEventStream {
        calls.append("resume:\(id)")
        deliveredProfiles[id] = profile
        resumeApproval = approved
        resumeExpectation = expectation
        let result = stream(id)
        resumed.continuation.yield(())
        return result
    }
    func waitForResumeApproval() async {
        var iterator = resumed.stream.makeAsyncIterator()
        _ = await iterator.next()
    }
    private func stream(_ id: String) -> GameEventStream {
        let pair = GameEventStream.makeStream()
        streams[id] = pair.continuation
        pair.continuation.yield(.phase(.staging))
        return pair.stream
    }
    func estimate(_ id: String, voices: Set<String>, at location: URL) async throws -> GameEstimate { try await backend.estimate(id, voices: voices, at: location) }
    func install(_ id: String, voices: Set<String>, at location: URL, approved: Bool) async -> GameEventStream {
        await install(id, voices: voices, at: location, approved: approved, profile: .standard, expectation: nil)
    }
    func install(_ id: String, voices: Set<String>, at location: URL, approved: Bool,
        profile: DeliveryProfile, expectation: GameDeliveryExpectation?) async -> GameEventStream {
        calls.append("install:\(id)")
        deliveredProfiles[id] = profile
        installRequests.append(.init(id: id, location: location, voices: voices, approved: approved))
        await publishInstallPlan(id, location: location, owner: expectation?.queueOwner)
        return stream(id)
    }
    func publishInstallPlan(_ id: String, location: URL, owner: UUID?) async {
        records[id] = GameRecord(installPath: location, ownership: .created,
            executable: try! SafeRelativePath("Game.exe"), deliveryQueueOwner: owner,
            installIdentity: FileSystemIdentity(volumeUUID: nil, device: 1, inode: UInt64(records.count + 1)))
        await makePending(id, kind: .install)
    }
    func adopt(_ id: String, folder: URL, voices: Set<String>) async -> GameEventStream { await backend.adopt(id, folder: folder, voices: voices) }
    func verify(_ id: String, mode: Verifier.Mode) async -> GameEventStream { await backend.verify(id, mode: mode) }
    func setVoices(_ id: String, _ voices: Set<String>) async -> GameEventStream { await backend.setVoices(id, voices) }
    func uninstall(_ id: String) async throws { try await backend.uninstall(id) }
}
