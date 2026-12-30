// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import DownloadEngine
import GameLibrary
import LauncherCore
import Synchronization
import Testing
@testable import MacGacha

@Suite(.timeLimit(.minutes(1))) @MainActor struct UpdateQueueAfterCurrentTests {
    private let helpers = UpdateQueueModelTests()
    private let location = URL(fileURLWithPath: "/inert/install-after-current")

    @Test func afterCurrentInstallStartsWhenSlotFreesIgnoringScheduleGates() async throws {
        let signals = QueueSignals(), fake = QueueGameServices()
        let model = helpers.fixture(fake, signals: signals)
        await fake.makeUninstalled("hi3-jp")
        await model.start()
        model.updateGame("genshin")
        try await helpers.eventually { await fake.calls == ["update:genshin"] }

        let date = signals.clock.date.withLock { $0 }
        let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
        let minute = 60 * (parts.hour ?? 0) + (parts.minute ?? 0)
        signals.idle = 0
        signals.onAC = false
        model.saveUpdateQueue {
            $0.scheduled = true
            $0.startMinute = (minute + 1) % 1440
            $0.endMinute = (minute + 2) % 1440
            $0.requiresAC = true
            $0.requiresIdle = true
        }

        try await model.queueInstallAfterCurrent("hi3-jp", voices: ["ja-jp"], at: location, approved: true)
        // Even a persisted future date has no authority over this policy.
        model.saveUpdateQueue {
            $0.entries[0].plannedInstall = .init(startDate: date.addingTimeInterval(3600),
                location: location, voices: ["ja-jp"], approved: true)
        }
        #expect(model.queueWaiting(for: "hi3-jp") == nil)
        #expect(model.scheduledInstall(for: "hi3-jp") == nil)
        #expect(await fake.calls == ["update:genshin"])

        await fake.finish("genshin")
        try await helpers.eventually { await fake.calls == ["update:genshin", "install:hi3-jp"] }
        #expect(await fake.installRequests == [.init(id: "hi3-jp", location: location, voices: ["ja-jp"], approved: true)])
        #expect(await fake.deliveredProfiles["hi3-jp"] == .standard)
        await complete("hi3-jp", model: model, fake: fake)
    }

    @Test func afterCurrentRunsOnConstrainedNetworkScheduledDoesNot() async throws {
        let signals = QueueSignals(), fake = QueueGameServices()
        let model = helpers.fixture(fake, signals: signals)
        signals.network = false
        await model.start()
        try await enqueueScheduled("zzz", model: model, fake: fake)
        try await enqueueAfter("genshin", model: model, fake: fake)
        #expect(model.queueWaiting(for: "genshin") == .networkUnavailable)
        #expect(await fake.calls.isEmpty)

        signals.network = true
        signals.constrained = true
        model.refreshUpdateQueueEnvironment()
        #expect(model.queueWaiting(for: "genshin") == nil)
        #expect(model.queueWaiting(for: "zzz") == .connection)
        try await helpers.eventually { await fake.calls == ["update:genshin"] }
        let transfer = try #require(model.gameTask)
        signals.constrained = false
        model.refreshUpdateQueueEnvironment()
        signals.constrained = true
        model.refreshUpdateQueueEnvironment()
        #expect(!transfer.isCancelled)
        #expect(model.gameOperation?.id == "genshin")
        await complete("genshin", model: model, fake: fake)
        model.evaluateUpdateQueue()
        #expect(model.updateQueueTask == nil)
        #expect(model.gameOperation == nil)
        #expect(await fake.calls == ["update:genshin"])
    }

    @Test func afterCurrentRunsAheadOfScheduledFIFO() async throws {
        let fake = QueueGameServices(), model = helpers.fixture(fake)
        try await enqueueScheduled("zzz", model: model, fake: fake)
        try await enqueueAfter("genshin", model: model, fake: fake)
        try await enqueueAfter("starrail", model: model, fake: fake)
        #expect(!model.moveQueuedUpdate("starrail", before: "genshin"))
        #expect(!model.moveQueuedUpdate("zzz", before: "genshin"))
        #expect(!model.canMoveQueuedUpdate("genshin", offset: 1))
        #expect(model.updateQueueEntriesInRunOrder.map(\.id) == ["genshin", "starrail", "zzz"])
        model.moveQueuedUpdate("zzz", by: 1)
        #expect(model.afterCurrentPosition(for: "genshin") == 1)
        #expect(model.afterCurrentPosition(for: "starrail") == 2)
        #expect(model.afterCurrentPosition(for: "zzz") == nil)

        await model.start()
        try await helpers.eventually { await fake.calls == ["update:genshin"] }
        #expect(model.afterCurrentPosition(for: "genshin") == nil)
        #expect(model.afterCurrentPosition(for: "starrail") == 1)
        await complete("genshin", model: model, fake: fake)
        try await helpers.eventually { await fake.calls == ["update:genshin", "update:starrail"] }
        await complete("starrail", model: model, fake: fake)
        try await helpers.eventually { await fake.calls == ["update:genshin", "update:starrail", "update:zzz"] }
        await complete("zzz", model: model, fake: fake)
    }

    @Test func afterCurrentRunsWhenScheduledQueueDisabled() async throws {
        let fake = QueueGameServices(), model = helpers.fixture(fake)
        try await enqueueScheduled("zzz", model: model, fake: fake)
        try await enqueueAfter("genshin", model: model, fake: fake)
        model.saveUpdateQueue { $0.enabled = false }
        #expect(model.keepsUpdateQueueRunning)

        await model.start()
        try await helpers.eventually { await fake.calls == ["update:genshin"] }
        let transfer = try #require(model.gameTask)
        model.refreshUpdateQueueEnvironment()
        #expect(!transfer.isCancelled)
        await complete("genshin", model: model, fake: fake)
        model.evaluateUpdateQueue()
        #expect(model.updateQueueTask == nil)
        #expect(model.gameOperation == nil)
        #expect(await fake.calls == ["update:genshin"])
        #expect(!model.keepsUpdateQueueRunning)
    }

    @Test func afterCurrentUsesOrdinaryDeliveryProfile() async throws {
        let signals = QueueSignals(), fake = QueueGameServices()
        let model = helpers.fixture(fake, signals: signals)
        signals.network = false
        await model.start()
        try model.setDownloadSpeedLimit(4_000_000)
        try model.setQuietDownloadSpeedLimit(2_000_000)
        try await enqueueScheduled("zzz", model: model, fake: fake)
        try await enqueueAfter("genshin", model: model, fake: fake)
        signals.network = true
        model.refreshUpdateQueueEnvironment()
        try await helpers.eventually { await fake.calls == ["update:genshin"] }
        #expect(model.gameOperation?.deliveryProfile == .standard)
        #expect(await fake.deliveredProfiles["genshin"] == .standard)
        #expect(model.effectiveDownloadSpeedLimit == 4_000_000)
        await complete("genshin", model: model, fake: fake)
        try await helpers.eventually { await fake.calls == ["update:genshin", "update:zzz"] }
        #expect(model.gameOperation?.deliveryProfile == .quiet)
        #expect(await fake.deliveredProfiles["zzz"] == .quiet)
        #expect(model.effectiveDownloadSpeedLimit == 2_000_000)
        await complete("zzz", model: model, fake: fake)
    }

    @Test func afterCurrentSurvivesRelaunch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = UpdateQueueStore(root: root), fake = QueueGameServices()
        await fake.makeUninstalled("hi3-jp")
        let first = helpers.fixture(fake, store: store)
        await first.loadUpdateQueue()
        try await enqueueScheduled("zzz", model: first, fake: fake)
        try await first.queueInstallAfterCurrent("hi3-jp", voices: [], at: location, approved: false)
        try await enqueueAfter("genshin", model: first, fake: fake)
        first.saveUpdateQueue { $0.enabled = false }
        await first.flushUpdateQueueWrites()

        let restarted = helpers.fixture(fake, store: store)
        await restarted.start()
        try await helpers.eventually { await fake.calls == ["install:hi3-jp"] }
        #expect(restarted.afterCurrentPosition(for: "genshin") == 1)
        await complete("hi3-jp", model: restarted, fake: fake)
        try await helpers.eventually { await fake.calls == ["install:hi3-jp", "update:genshin"] }
        await complete("genshin", model: restarted, fake: fake)
        await restarted.flushUpdateQueueWrites()
        #expect(restarted.updateQueue.entries.map(\.id) == ["zzz"])
    }

    @Test func legacyEntryDecodesWithoutAfterCurrent() throws {
        let data = Data(#"{"id":"genshin","paused":false,"automatic":false}"#.utf8)
        let legacy = try JSONDecoder().decode(UpdateQueue.Entry.self, from: data)
        #expect(!legacy.afterCurrent)
        let current = UpdateQueue.Entry(id: "genshin", afterCurrent: true)
        #expect(try JSONDecoder().decode(UpdateQueue.Entry.self, from: JSONEncoder().encode(current)) == current)
    }

    @Test func canQueueAfterCurrentMatrix() async throws {
        let fake = QueueGameServices(), model = helpers.fixture(fake)
        let installed = try await fake.record("genshin")
        model.setGameRecord("genshin", installed)
        model.setGameState("genshin", .init(status: .updateAvailable(from: "1.0", to: "2.0")))
        #expect(!model.canQueueAfterCurrent("hi3-jp"))
        #expect(!model.canQueueAfterCurrent("genshin"))

        model.gameOperation = .init(id: "zzz", generation: UUID())
        #expect(model.canQueueAfterCurrent("hi3-jp"))
        #expect(model.canQueueAfterCurrent("genshin"))
        #expect(!model.canQueueAfterCurrent("unknown"))
        #expect(!model.canQueueAfterCurrent("zzz"))
        try await model.queueUpdateAfterCurrent("genshin")
        #expect(!model.canQueueAfterCurrent("genshin"))
        model.gameOperation = nil
        #expect(!model.canQueueAfterCurrent("hi3-jp"))
        model.gameOperation = .init(id: "zzz", generation: UUID())
        await fake.makePending("starrail")
        try await setUpdateAvailable("starrail", model: model, fake: fake)
        #expect(!model.canQueueAfterCurrent("starrail"))
        model.gameOperation = nil
    }

    @Test func changedStateBeforeTurnFailsTyped() async throws {
        let fake = QueueGameServices(), model = helpers.fixture(fake)
        await fake.makeUninstalled("hi3-jp")
        try await enqueueScheduled("zzz", model: model, fake: fake)
        try await model.queueInstallAfterCurrent("hi3-jp", voices: [], at: location, approved: false)
        try await enqueueAfter("genshin", model: model, fake: fake)
        try await enqueueAfter("starrail", model: model, fake: fake)
        model.saveUpdateQueue { $0.enabled = false }
        try await fake.makeInstalled("hi3-jp")
        await fake.setUpdateCheck(.installed(tag: "1.0"), for: "genshin")
        await fake.setUpdateCheck(.locationUnavailable(location), for: "starrail")

        await model.start()
        try await helpers.eventually { model.queueFailure(for: "starrail") != nil }
        #expect(model.queueFailure(for: "hi3-jp") == .installationChanged)
        #expect(model.queueFailure(for: "genshin") == .installationChanged)
        #expect(model.queueFailure(for: "starrail") == .operation(.installVolumeUnavailable))
        #expect(model.updateQueue.entries.filter(\.paused).map(\.id) == ["hi3-jp", "genshin", "starrail"])
        #expect(await fake.calls.isEmpty)
        #expect(model.afterCurrentPosition(for: "hi3-jp") == nil)
        #expect(model.heldAfterCurrent(for: "hi3-jp"))
    }

    @Test func removingWaitingAndRunningEntriesOnlyCancelsTheRunningEntry() async throws {
        let fake = QueueGameServices(), model = helpers.fixture(fake)
        try await enqueueScheduled("zzz", model: model, fake: fake)
        try await enqueueAfter("genshin", model: model, fake: fake)
        try await enqueueAfter("starrail", model: model, fake: fake)
        model.saveUpdateQueue { $0.enabled = false }
        await model.start()
        try await helpers.eventually { await fake.calls == ["update:genshin"] }
        let transfer = try #require(model.gameTask)
        model.removeQueuedUpdate("starrail")
        #expect(!transfer.isCancelled)
        #expect(model.afterCurrentPosition(for: "starrail") == nil)
        model.removeQueuedUpdate("genshin")
        #expect(transfer.isCancelled)
        await transfer.value
        #expect(model.updateQueue.entries.map(\.id) == ["zzz"])
        #expect(await fake.calls == ["update:genshin"])
    }

    @Test(arguments: ["genshin", "starrail"])
    func afterCurrentPreemptionThrottlesOnlyCompletedDiscovery(interrupted: String) async throws {
        let signals = QueueSignals(), fake = QueueGameServices()
        let model = helpers.fixture(fake, signals: signals)
        for id in ["genshin", "starrail", "zzz"] { await fake.setUpdateCheck(.installed(tag: "1.0"), for: id) }
        let check = await fake.blockNextUpdateCheck(interrupted)
        defer { check.finish() }
        model.saveUpdateQueue {
            $0.automatic = true
            $0.automaticGames = ["genshin", "starrail", "zzz"]
        }
        await model.start()
        let firstPass = interrupted == "genshin" ? ["genshin"] : ["genshin", "starrail"]
        try await helpers.eventually { await fake.checks == firstPass }
        let discovery = try #require(model.updateQueueTask)

        try await enqueueAfter("hi3-jp", model: model, fake: fake)
        #expect(discovery.isCancelled)
        check.finish()
        try await helpers.eventually { await fake.calls == ["update:hi3-jp"] }
        #expect(model.gameTask?.isCancelled == false)
        let deadline = signals.clock.date.withLock { $0.addingTimeInterval(6 * 3600) }
        #expect(model.updateQueue.discoveryDeadline(for: interrupted) == nil)
        #expect(model.updateQueue.discoveryDeadline(for: "zzz") == nil)
        if interrupted == "starrail" {
            #expect(model.updateQueue.discoveryDeadline(for: "genshin") == deadline)
        }
        await complete("hi3-jp", model: model, fake: fake)
        let remaining = interrupted == "genshin" ? ["genshin", "starrail", "zzz"] : ["starrail", "zzz"]
        let checks = firstPass + ["hi3-jp"] + remaining
        try await helpers.eventually { await fake.checks == checks }
        await model.updateQueueTask?.value
        model.evaluateUpdateQueue()
        #expect(model.updateQueueTask == nil)
        #expect(model.nextUpdateQueueDelay() > 3600)
        for id in ["genshin", "starrail", "zzz"] {
            #expect(model.updateQueue.discoveryDeadline(for: id) == deadline)
        }
        #expect(await fake.checks == checks)
    }

    @Test(arguments: [false, true]) func playPausedDownloadResumesBeforeAfterCurrent(queued: Bool) async throws {
        let fake = QueueGameServices(), model = helpers.fixture(fake)
        if queued { try await enqueueScheduled("genshin", model: model, fake: fake) }
        await model.start()
        if !queued { model.updateGame("genshin") }
        try await helpers.eventually { model.gameRecords["genshin"]?.pending != nil }
        let token = try #require(model.gameOperation)
        model.launchSlotOwner = "starrail"
        try await model.pauseDownloadForPlay(token)
        try await enqueueAfter("zzz", model: model, fake: fake)
        #expect(await fake.calls == ["update:genshin"])
        #expect(model.pausedDownloadForPlay?.token == token)

        let recordGate = await fake.blockNextRecord("genshin")
        defer { recordGate.finish() }
        model.launchSlotOwner = nil
        model.refreshUpdateQueueEnvironment()
        try await helpers.eventually { await fake.enteredRecordGates.contains("genshin") }
        model.evaluateUpdateQueue()
        #expect(model.isResumingPlayDownload)
        #expect(model.updateQueueTask == nil)
        #expect(!model.canQueueAfterCurrent("hi3-jp"))
        #expect(await fake.calls == ["update:genshin"])
        recordGate.finish()
        try await helpers.eventually { await fake.calls == ["update:genshin", "resume:genshin"] }
        await complete("genshin", model: model, fake: fake)
        try await helpers.eventually { await fake.calls == ["update:genshin", "resume:genshin", "update:zzz"] }
        await complete("zzz", model: model, fake: fake)
    }

    @Test func headAfterCurrentOffersQueueingWhileItRechecksAfterPlay() async throws {
        let fake = QueueGameServices(), signals = QueueSignals()
        let model = helpers.fixture(fake, signals: signals)
        try await enqueueAfter("genshin", model: model, fake: fake)
        await fake.deferNextUpdatePlan("genshin")
        await model.start()
        try await helpers.eventually { await fake.calls == ["update:genshin"] }
        let token = try #require(model.gameOperation)
        model.launchSlotOwner = "zzz"
        try await model.pauseDownloadForPlay(token)
        try await setUpdateAvailable("starrail", model: model, fake: fake)
        #expect(!model.canQueueAfterCurrent("starrail"))

        let metadata = await fake.blockNextUpdateCheck("genshin")
        defer { metadata.finish() }
        model.launchSlotOwner = nil
        model.refreshUpdateQueueEnvironment()
        try await helpers.eventually { await fake.checks == ["genshin", "genshin"] }
        #expect(model.gameOperation == nil)
        #expect(model.isResumingPlayDownload)
        #expect(model.canQueueAfterCurrent("starrail"))

        signals.network = false
        model.refreshUpdateQueueEnvironment()
        #expect(!model.canQueueAfterCurrent("starrail"))
        signals.network = true
        model.refreshUpdateQueueEnvironment()
        try await model.queueUpdateAfterCurrent("starrail")
        #expect(model.afterCurrentPosition(for: "starrail") == 2)
        #expect(await fake.calls == ["update:genshin"])

        metadata.finish()
        try await helpers.eventually { await fake.calls == ["update:genshin", "update:genshin"] }
        #expect(model.afterCurrentPosition(for: "genshin") == nil)
        #expect(model.afterCurrentPosition(for: "starrail") == 1)
        await complete("genshin", model: model, fake: fake)
        try await helpers.eventually { await fake.calls == ["update:genshin", "update:genshin", "update:starrail"] }
        await complete("starrail", model: model, fake: fake)
    }

    @Test func deletingPreDownloadDoesNotChangeWaitingQueuePositions() async throws {
        let fake = QueueGameServices(), signals = QueueSignals()
        let model = helpers.fixture(fake, signals: signals)
        signals.network = false
        await model.start()
        try await enqueueAfter("genshin", model: model, fake: fake)
        try await enqueueAfter("starrail", model: model, fake: fake)
        model.preDownloads["genshin"] = PreDownloadOverlay(info: .init(state: .ready, version: "2.0", canDelete: true))
        #expect(model.afterCurrentPosition(for: "genshin") == 1)
        #expect(model.afterCurrentPosition(for: "starrail") == 2)

        let deleteGate = await fake.blockPreDownloadDeletion()
        defer { deleteGate.finish() }
        let deletion = Task { await model.deletePreDownload("genshin") }
        try await helpers.eventually { await fake.preDownloadDeletions == ["genshin"] }
        let operation = try #require(model.gameOperation)
        #expect(operation.id == "genshin")
        #expect(operation.isPreDownload && operation.isUninstall && !operation.isQueuedUpdate)
        #expect(model.afterCurrentPosition(for: "genshin") == 1)
        #expect(model.afterCurrentPosition(for: "starrail") == 2)
        #expect(await fake.calls.isEmpty)

        deleteGate.finish()
        await deletion.value
        #expect(model.gameOperation == nil)
        #expect(model.preDownloadState(for: "genshin").state == .unavailable)
        #expect(model.afterCurrentPosition(for: "genshin") == 1)
        #expect(model.afterCurrentPosition(for: "starrail") == 2)
    }

    @Test func onlyAnActiveOrRunnableQueueOffersAfterCurrent() async throws {
        let fake = QueueGameServices(), signals = QueueSignals()
        let model = helpers.fixture(fake, signals: signals)
        signals.network = false
        await fake.makeUninstalled("hi3-jp")
        await fake.makeUninstalled("hi3-kr")
        await model.start()
        try await setUpdateAvailable("starrail", model: model, fake: fake)
        try await enqueueScheduled("zzz", model: model, fake: fake)
        try await model.scheduleInstall("hi3-jp", voices: [], at: location, approved: false,
            startDate: signals.clock.date.withLock { $0.addingTimeInterval(3600) })
        #expect(!model.canQueueAfterCurrent("starrail"))
        #expect(!model.canQueueAfterCurrent("hi3-kr"))
        model.saveUpdateQueue {
            $0.automatic = true
            $0.automaticGames = ["genshin"]
        }
        model.saveUpdateQueue { $0.entries.append(.init(id: "genshin", automatic: true)) }
        #expect(!model.canQueueAfterCurrent("starrail"))
        model.removeQueuedUpdate("genshin")
        try await enqueueAfter("genshin", model: model, fake: fake)
        #expect(!model.canQueueAfterCurrent("starrail"))
        #expect(!model.canQueueAfterCurrent("hi3-kr"))

        let metadata = await fake.blockNextUpdateCheck("genshin")
        defer { metadata.finish() }
        signals.network = true
        signals.constrained = true
        model.refreshUpdateQueueEnvironment()
        try await helpers.eventually { await fake.checks == ["genshin"] }
        #expect(model.gameOperation == nil)
        #expect(model.canQueueAfterCurrent("starrail"))
        #expect(model.canQueueAfterCurrent("hi3-kr"))
        model.launchSlotOwner = "zzz"
        #expect(!model.canQueueAfterCurrent("starrail"))
        model.launchSlotOwner = nil

        metadata.finish()
        try await helpers.eventually { await fake.calls == ["update:genshin"] }
        #expect(model.canQueueAfterCurrent("starrail"))
        model.saveUpdateQueue { $0.enabled = false }
        await complete("genshin", model: model, fake: fake)
    }

    @Test func retryOfOlderAfterCurrentEntryPrecedesYoungerPlayContinuation() async throws {
        let fake = QueueGameServices(), model = helpers.fixture(fake)
        try await enqueueAfter("genshin", model: model, fake: fake)
        model.holdQueuedUpdate("genshin", failure: .approvalRequired(required: 10, available: 1))
        try await enqueueAfter("zzz", model: model, fake: fake)
        await model.start()
        try await helpers.eventually { model.gameRecords["zzz"]?.pending != nil }
        let token = try #require(model.gameOperation)
        model.launchSlotOwner = "starrail"
        try await model.pauseDownloadForPlay(token)
        model.retryQueuedUpdate("genshin", approved: true)
        #expect(model.afterCurrentPosition(for: "zzz") == 2)

        model.launchSlotOwner = nil
        model.refreshUpdateQueueEnvironment()
        try await helpers.eventually { await fake.calls == ["update:zzz", "update:genshin"] }
        await complete("genshin", model: model, fake: fake)
        try await helpers.eventually { await fake.calls == ["update:zzz", "update:genshin", "resume:zzz"] }
        await complete("zzz", model: model, fake: fake)
    }

    enum ScheduledGate: CaseIterable, Sendable { case disabled, constrained, acPower, idle, dailyWindow }

    @Test(arguments: ScheduledGate.allCases) func gatedScheduledContinuationDoesNotBlockAfterCurrent(gate: ScheduledGate) async throws {
        let fake = QueueGameServices(), signals = QueueSignals()
        let model = helpers.fixture(fake, signals: signals)
        try await enqueueScheduled("genshin", model: model, fake: fake)
        await model.start()
        try await helpers.eventually { model.gameRecords["genshin"]?.pending != nil }
        let token = try #require(model.gameOperation)
        model.launchSlotOwner = "starrail"
        try await model.pauseDownloadForPlay(token)
        try await enqueueAfter("zzz", model: model, fake: fake)
        switch gate {
        case .disabled: model.saveUpdateQueue { $0.enabled = false }
        case .constrained: signals.constrained = true
        case .acPower:
            signals.onAC = false
            model.saveUpdateQueue { $0.requiresAC = true }
        case .idle:
            signals.idle = 0
            model.saveUpdateQueue { $0.requiresIdle = true }
        case .dailyWindow:
            model.saveUpdateQueue { $0.scheduled = true; $0.endMinute = $0.startMinute }
        }

        model.launchSlotOwner = nil
        model.refreshUpdateQueueEnvironment()
        try await helpers.eventually { await fake.calls == ["update:genshin", "update:zzz"] }
        #expect(model.pausedDownloadForPlay?.token == token)
        try #require(model.gameOperation?.id == "zzz")
        await complete("zzz", model: model, fake: fake)

        signals.constrained = false
        signals.onAC = true
        signals.idle = 3600
        model.saveUpdateQueue { $0.enabled = true; $0.scheduled = false }
        try await helpers.eventually { await fake.calls == ["update:genshin", "update:zzz", "resume:genshin"] }
        await complete("genshin", model: model, fake: fake)
    }

    @Test(arguments: [false, true]) func transientPlayResumeCheckReturnsToNormalQueue(offline: Bool) async throws {
        let fake = QueueGameServices(), signals = QueueSignals()
        let model = helpers.fixture(fake, signals: signals)
        try await enqueueAfter("genshin", model: model, fake: fake)
        await fake.deferNextUpdatePlan("genshin")
        await model.start()
        try await helpers.eventually { await fake.calls == ["update:genshin"] }
        let token = try #require(model.gameOperation)
        model.launchSlotOwner = "starrail"
        try await model.pauseDownloadForPlay(token)
        let check = await fake.blockNextUpdateCheck("genshin", failure: .transport("interrupted test request"))
        defer { check.finish() }
        model.launchSlotOwner = nil
        model.refreshUpdateQueueEnvironment()
        try await helpers.eventually { await fake.checks == ["genshin", "genshin"] }
        if offline {
            signals.network = false
            model.refreshUpdateQueueEnvironment()
        }
        check.finish()
        try await helpers.eventually { model.pausedDownloadForPlay == nil }
        #expect(model.queueFailure(for: "genshin") == nil)
        #expect(!model.heldAfterCurrent(for: "genshin"))
        if offline {
            #expect(model.afterCurrentPosition(for: "genshin") == 1)
            #expect(model.queueWaiting(for: "genshin") == .networkUnavailable)
            #expect(await fake.calls == ["update:genshin"])
            signals.network = true
            model.refreshUpdateQueueEnvironment()
        }
        try await helpers.eventually { await fake.calls == ["update:genshin", "update:genshin"] }
        #expect(await fake.checks == ["genshin", "genshin", "genshin"])
        await complete("genshin", model: model, fake: fake)
    }

    @Test func withdrawnUnresolvedUpdateDoesNotRestartAfterPlay() async throws {
        let fake = QueueGameServices(), model = helpers.fixture(fake)
        try await enqueueAfter("genshin", model: model, fake: fake)
        await fake.deferNextUpdatePlan("genshin")
        await model.start()
        try await helpers.eventually { await fake.calls == ["update:genshin"] }
        let token = try #require(model.gameOperation)
        model.launchSlotOwner = "starrail"
        try await model.pauseDownloadForPlay(token)
        if case .unresolved = model.pausedDownloadForPlay?.plan {} else { Issue.record("Expected an unresolved continuation") }
        await fake.setUpdateCheck(.installed(tag: "1.0"), for: "genshin")
        model.launchSlotOwner = nil
        model.refreshUpdateQueueEnvironment()
        try await helpers.eventually { model.queueFailure(for: "genshin") != nil || model.gameOperation != nil }
        #expect(model.queueFailure(for: "genshin") == .installationChanged)
        #expect(model.heldAfterCurrent(for: "genshin"))
        #expect(model.pausedDownloadForPlay == nil)
        #expect(await fake.checks == ["genshin", "genshin"])
        #expect(await fake.calls == ["update:genshin"])
    }

    @Test func activeScheduledTransferPausesOnAvailableConstrainedPath() async throws {
        let fake = QueueGameServices(), signals = QueueSignals()
        let model = helpers.fixture(fake, signals: signals)
        try await enqueueScheduled("zzz", model: model, fake: fake)
        await model.start()
        try await helpers.eventually { model.gameRecords["zzz"]?.pending != nil }
        let transfer = try #require(model.gameTask)
        signals.constrained = true
        model.refreshUpdateQueueEnvironment()
        #expect(transfer.isCancelled)
        if transfer.isCancelled { await transfer.value }
        #expect(model.updateQueueNetworkAvailable)
        #expect(model.queueWaiting(for: "zzz") == .connection)
        #expect(await fake.calls == ["update:zzz"])
    }

    @Test func offlinePendingAfterCurrentEntryKeepsItsPositionAndOwner() async throws {
        let fake = QueueGameServices(), signals = QueueSignals()
        let model = helpers.fixture(fake, signals: signals)
        try await enqueueAfter("genshin", model: model, fake: fake)
        try await enqueueAfter("zzz", model: model, fake: fake)
        await model.start()
        try await helpers.eventually { model.gameRecords["genshin"]?.pending != nil }
        let transfer = try #require(model.gameTask)
        signals.network = false
        model.refreshUpdateQueueEnvironment()
        try #require(transfer.isCancelled)
        await transfer.value

        #expect(model.afterCurrentPosition(for: "genshin") == 1)
        #expect(model.afterCurrentPosition(for: "zzz") == 2)
        #expect(!model.heldAfterCurrent(for: "genshin"))
        model.resumeGame("genshin")
        #expect(model.afterCurrentPosition(for: "genshin") == 1)
        #expect(model.gameTask == nil)
        #expect(await fake.calls == ["update:genshin"])

        signals.network = true
        model.refreshUpdateQueueEnvironment()
        try await helpers.eventually { await fake.calls == ["update:genshin", "resume:genshin"] }
        #expect(await fake.deliveredProfiles["genshin"] == .standard)
        model.removeQueuedUpdate("zzz")
        await complete("genshin", model: model, fake: fake)
    }

    @Test func scheduleReorderOnlyMovesWithinScheduledRows() async throws {
        let fake = QueueGameServices(), model = helpers.fixture(fake)
        try await enqueueScheduled("zzz", model: model, fake: fake)
        try await enqueueAfter("genshin", model: model, fake: fake)
        try await enqueueScheduled("starrail", model: model, fake: fake)
        #expect(model.canMoveQueuedUpdate("zzz", offset: 1))
        #expect(!model.canMoveQueuedUpdate("zzz", offset: -1))
        #expect(!model.canMoveQueuedUpdate("zzz", offset: Int.max))
        #expect(!model.moveQueuedUpdate("zzz", before: "starrail"))
        #expect(model.moveQueuedUpdate("starrail", before: "zzz"))
        #expect(model.updateQueueEntriesInRunOrder.map(\.id) == ["genshin", "starrail", "zzz"])
        model.moveQueuedUpdate("starrail", by: 1)
        #expect(model.updateQueueEntriesInRunOrder.map(\.id) == ["genshin", "zzz", "starrail"])
    }

    @Test(arguments: [false, true]) func installResultBelongsToItsOwnDurableWrite(firstSucceeds: Bool) async throws {
        let store = FaultingQueueStore(firstSucceeds: firstSucceeds), fake = QueueGameServices(), signals = QueueSignals()
        let model = helpers.fixture(fake, store: store, signals: signals)
        signals.network = false
        await fake.makeUninstalled("hi3-jp")
        await model.start()
        let enqueue = Task {
            try await model.queueInstallAfterCurrent("hi3-jp", voices: [], at: location, approved: true)
        }
        defer { store.releaseFirstWrite() }
        try await helpers.eventually { store.firstWriteStarted }

        model.installGame("hi3-jp", voices: [], at: location, approved: false)
        #expect(model.gameOperation == nil)
        model.saveUpdateQueue { $0.requiresAC = true }
        store.releaseFirstWrite()

        switch await enqueue.result {
        case .success: #expect(firstSucceeds)
        case .failure: #expect(!firstSucceeds)
        }
        await model.flushUpdateQueueWrites()
        #expect(try store.load(migrating: nil).entries.map(\.id) == (firstSucceeds ? ["hi3-jp"] : []))
        #expect(model.updateQueue.entries.map(\.id) == (firstSucceeds ? ["hi3-jp"] : []))
        #expect(await fake.calls.isEmpty)
        if firstSucceeds {
            signals.network = true
            model.refreshUpdateQueueEnvironment()
            try await helpers.eventually { await fake.calls == ["install:hi3-jp"] }
            #expect(await fake.installRequests.first?.approved == true)
            await complete("hi3-jp", model: model, fake: fake)
        }
    }

    @Test(arguments: [false, true]) func updateResultBelongsToItsOwnDurableWrite(firstSucceeds: Bool) async throws {
        let store = FaultingQueueStore(firstSucceeds: firstSucceeds), fake = QueueGameServices()
        let model = helpers.fixture(fake, store: store)
        await model.start()
        model.updateGame("zzz")
        try await helpers.eventually { await fake.calls == ["update:zzz"] }
        try await setUpdateAvailable("genshin", model: model, fake: fake)
        let enqueue = Task { try await model.queueUpdateAfterCurrent("genshin") }
        defer { store.releaseFirstWrite() }
        try await helpers.eventually { store.firstWriteStarted }
        #expect(model.afterCurrentPosition(for: "genshin") == nil)
        #expect(model.updateQueueEntriesInRunOrder.isEmpty)
        model.saveUpdateQueue { $0.requiresAC = true }
        store.releaseFirstWrite()

        switch await enqueue.result {
        case .success: #expect(firstSucceeds)
        case .failure(let error):
            #expect(!firstSucceeds)
            #expect(launcherError(error) == .io("First test write failed"))
        }
        await model.flushUpdateQueueWrites()
        let expected = firstSucceeds ? ["genshin"] : []
        #expect(try store.load(migrating: nil).entries.map(\.id) == expected)
        #expect(model.updateQueue.entries.map(\.id) == expected)
        #expect(model.afterCurrentPosition(for: "genshin") == (firstSucceeds ? 1 : nil))
        #expect(await fake.calls == ["update:zzz"])
        if firstSucceeds { model.removeQueuedUpdate("genshin") }
        await complete("zzz", model: model, fake: fake)
    }

    @Test(arguments: [false, true])
    func continueInPartsKeepsOfflineAfterCurrentPlanBoundAndQueued(useQueueAction: Bool) async throws {
        let fake = QueueGameServices(), signals = QueueSignals()
        let model = helpers.fixture(fake, signals: signals)
        try await enqueueAfter("genshin", model: model, fake: fake)
        await model.start()
        try await helpers.eventually { model.updateQueue.entries.first?.pending != nil }
        let transfer = try #require(model.gameTask)
        await fake.requireApproval("genshin", required: 20, available: 10)
        await transfer.value
        signals.network = false
        model.refreshUpdateQueueEnvironment()
        try await enqueueAfter("starrail", model: model, fake: fake)
        let held = try #require(model.updateQueue.entries.first)
        #expect(held.approval == .init(required: 20, available: 10))

        if useQueueAction { #expect(model.approveQueuedAfterCurrentSpace("genshin")) }
        else { model.approveBatches("genshin") }
        #expect(!model.approveQueuedAfterCurrentSpace("genshin"))
        #expect(model.afterCurrentPosition(for: "genshin") == 1)
        #expect(model.afterCurrentPosition(for: "starrail") == 2)
        #expect(model.updateQueue.entries.first?.ownershipID == held.ownershipID)
        #expect(model.updateQueue.entries.first?.pending == held.pending)
        #expect(model.updateQueue.entries.first?.spaceApproved == true)
        #expect(model.games["genshin"]?.activity == nil)
        #expect(model.gameTask == nil)
        #expect(await fake.calls == ["update:genshin"])
        try #require(model.updateQueue.entries.first?.id == "genshin")

        signals.network = true
        model.refreshUpdateQueueEnvironment()
        try await helpers.eventually { await fake.calls == ["update:genshin", "resume:genshin"] }
        #expect(await fake.resumeExpectation?.queueOwner == held.ownershipID)
        #expect(await fake.resumeExpectation?.record?.pending == held.pending)
        #expect(await fake.resumeApproval == true)
        model.removeQueuedUpdate("starrail")
        await complete("genshin", model: model, fake: fake)
    }

    @Test func confirmedInstallAfterCurrentEnqueuesEvenAfterTheSlotFrees() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = UpdateQueueStore(root: root), fake = QueueGameServices(), signals = QueueSignals()
        await fake.makeUninstalled("hi3-jp")
        let model = helpers.fixture(fake, store: store, signals: signals)
        await model.start()
        model.updateGame("zzz")
        try await helpers.eventually { await fake.calls == ["update:zzz"] }
        #expect(model.canQueueAfterCurrent("hi3-jp"))

        await complete("zzz", model: model, fake: fake)
        #expect(!model.canQueueAfterCurrent("hi3-jp"))
        signals.network = false
        model.refreshUpdateQueueEnvironment()
        try await model.queueInstallAfterCurrent("hi3-jp", voices: ["ja-jp"], at: location, approved: true)

        let entry = try #require(try store.load(migrating: nil).entries.first)
        #expect(entry.afterCurrent)
        #expect(entry.plannedInstall?.approved == true)
        #expect(entry.plannedInstall?.voices == ["ja-jp"])
        #expect(entry.plannedInstall?.location == location)
        #expect(await fake.calls == ["update:zzz"])
    }

    @Test func removingPreparingEntryCancelsItsMetadataAndStartsTheNextEntry() async throws {
        let fake = QueueGameServices(), model = helpers.fixture(fake)
        let check = await fake.blockNextUpdateCheck("genshin")
        defer { check.finish() }
        try await enqueueAfter("genshin", model: model, fake: fake)
        try await enqueueAfter("zzz", model: model, fake: fake)
        await model.start()
        try await helpers.eventually { await fake.checks == ["genshin"] }
        let preparing = try #require(model.updateQueueTask)

        model.removeQueuedUpdate("genshin")
        try #require(preparing.isCancelled)
        try await helpers.eventually { await fake.calls == ["update:zzz"] }
        #expect(await fake.checks == ["genshin", "zzz"])
        #expect(model.queueFailure(for: "genshin") == nil)
        await complete("zzz", model: model, fake: fake)
    }

    @Test(arguments: [false, true]) func queueFailureNotifiesExactlyOnce(started: Bool) async throws {
        let fake = QueueGameServices(), notifier = TestGameNotificationCenter()
        notifier.authorization = .allowed
        let model = helpers.fixture(fake, notifications: notifier)
        if !started { await fake.setUpdateCheck(.locationUnavailable(location), for: "genshin") }
        try await enqueueAfter("genshin", model: model, fake: fake)
        await model.start()

        if started {
            try await helpers.eventually { model.updateQueue.entries.first?.pending != nil }
            let transfer = try #require(model.gameTask)
            await fake.fail("genshin", error: .installVolumeUnavailable)
            await transfer.value
        } else {
            try await helpers.eventually { model.heldAfterCurrent(for: "genshin") }
            #expect(await fake.calls.isEmpty)
        }
        await model.notificationTask?.value
        #expect(model.queueFailure(for: "genshin") == .operation(.installVolumeUnavailable))
        #expect(notifier.delivered.map(\.kind) == [.operationFailed])
        #expect(notifier.delivered.map(\.gameID) == ["genshin"])
    }

    @Test(arguments: [false, true]) func activeQueueEjectNotifiesExactlyOnce(afterCurrent: Bool) async throws {
        let fake = QueueGameServices(), notifier = TestGameNotificationCenter()
        notifier.authorization = .allowed
        let model = helpers.fixture(fake, notifications: notifier)
        if afterCurrent { try await enqueueAfter("genshin", model: model, fake: fake) }
        else { try await enqueueScheduled("genshin", model: model, fake: fake) }
        await model.start()
        try await helpers.eventually { model.updateQueue.entries.first?.pending != nil }
        let transfer = try #require(model.gameTask)
        let path = try #require(model.gameRecord("genshin")?.installPath)

        model.receiveVolumeEvent(.unmounted(path.deletingLastPathComponent()))
        await transfer.value
        await model.volumeEventTask?.value
        await model.notificationTask?.value

        #expect(transfer.isCancelled)
        #expect(model.queueFailure(for: "genshin") == .operation(.installVolumeUnavailable))
        #expect(model.updateQueue.entries.first?.paused == true)
        #expect(notifier.delivered.map(\.kind) == [.operationFailed])
        #expect(notifier.delivered.map(\.gameID) == ["genshin"])
    }

    @Test(arguments: [false, true]) func failedRemovalRetainsTheEntryAndDoesNotCancelItsTransfer(active: Bool) async throws {
        let fake = QueueGameServices(), signals = QueueSignals()
        let id = "genshin"
        let owner = UUID()
        var queue = UpdateQueue()
        queue.enabled = false
        queue.entries = [.init(id: id, source: try await fake.record(id), ownershipID: owner, afterCurrent: true)]
        let store = RemovalFaultQueueStore(initial: queue, edition: id)
        let model = helpers.fixture(fake, store: store, signals: signals)
        signals.network = active
        await model.start()
        if active { try await helpers.eventually { model.updateQueue.entries.first?.pending != nil } }
        await model.flushUpdateQueueWrites()
        let transfer = model.gameTask
        let before = try #require(model.updateQueue.entries.first)
        defer { store.releaseRemovalWrite() }

        model.removeQueuedUpdate(id)
        try await helpers.eventually { store.removalWriteStarted }
        #expect(model.updateQueueEntriesInRunOrder.first == before)
        #expect(transfer?.isCancelled != true)
        store.releaseRemovalWrite()
        await model.flushUpdateQueueWrites()

        #expect(model.updateQueueEntriesInRunOrder.first == before)
        #expect(model.updateQueuePersistenceFailure == .io("Test queue removal failed"))
        #expect(model.queueRemovalFailure(for: id) == .io("Test queue removal failed"))
        #expect(model.lastError != nil)
        #expect(transfer?.isCancelled != true)
        model.saveUpdateQueue { $0.requiresAC = true }
        await model.flushUpdateQueueWrites()
        #expect(model.updateQueuePersistenceFailure == nil)
        #expect(model.queueRemovalFailure(for: id) == .io("Test queue removal failed"))
        let restored = helpers.fixture(fake, store: store, signals: signals)
        await restored.loadUpdateQueue()
        #expect(restored.updateQueue.entries == [before])

        model.removeQueuedUpdate(id)
        await model.flushUpdateQueueWrites()
        #expect(model.queueRemovalFailure(for: id) == nil)
        #expect(model.updateQueueEntriesInRunOrder.isEmpty)
        #expect(try store.load(migrating: nil).entries.isEmpty)
        if let transfer {
            try #require(transfer.isCancelled)
            await transfer.value
        }
        let restarted = helpers.fixture(fake, store: store)
        await restarted.start()
        #expect(!restarted.keepsUpdateQueueRunning)
        #expect(restarted.gameOperation == nil)
        #expect(await fake.calls == (active ? ["update:genshin"] : []))
    }

    @Test func shutdownWaitsForTheLastHeldQueueNotification() async throws {
        let fake = QueueGameServices(), notifier = TestGameNotificationCenter()
        let authorization = AsyncStream<Void>.makeStream()
        defer { authorization.continuation.finish() }
        notifier.requestPermission = {
            var iterator = authorization.stream.makeAsyncIterator()
            _ = await iterator.next()
        }
        let model = helpers.fixture(fake, notifications: notifier)
        try await enqueueAfter("genshin", model: model, fake: fake)
        await model.start()
        try await helpers.eventually { model.updateQueue.entries.first?.pending != nil }
        let transfer = try #require(model.gameTask)
        await fake.requireApproval("genshin", required: 20, available: 10)
        await transfer.value
        try await helpers.eventually { notifier.requests == 1 }
        #expect(model.heldAfterCurrent(for: "genshin"))
        #expect(!model.keepsUpdateQueueRunning)
        #expect(model.gameTask == nil)
        #expect(notifier.delivered.isEmpty)

        let shutdown = try #require(model.drainForApplicationQuit())
        let deliveryAtShutdown = Task {
            await shutdown.value
            return notifier.delivered.map(\.kind)
        }
        authorization.continuation.finish()
        #expect(await deliveryAtShutdown.value == [.pausedForSpace])
        #expect(model.notificationTask == nil)
        #expect(model.drainForApplicationQuit() == nil)
    }

    @Test func failedQueueWriteDisarmsPlayBeforeManualRetry() async throws {
        let fake = QueueGameServices(), id = "genshin"
        var queue = UpdateQueue()
        queue.entries = [.init(id: id, paused: true, source: try await fake.record(id), ownershipID: UUID())]
        let store = RemovalFaultQueueStore(initial: queue, edition: id)
        let model = helpers.fixture(fake, store: store)
        defer { store.releaseRemovalWrite() }
        await model.start()
        model.debugLaunchRuntimesReady = true
        model.setGameState(id, GameState(status: .updateAvailable(from: "1.0", to: "2.0")))
        model.setPlayAfterUpdate(true, for: id)
        try #require(model.updatePlay?.phase == .armed)
        model.updateGame(id)
        try await helpers.eventually { store.removalWriteStarted }
        store.releaseRemovalWrite()
        await model.flushUpdateQueueWrites()
        #expect(model.queueRemovalFailure(for: id) != nil)
        #expect(model.updatePlay == nil)
        #expect(await fake.calls.isEmpty)
        model.updateGame(id)
        await model.flushUpdateQueueWrites()
        try await helpers.eventually { await fake.calls == ["update:genshin"] }
        #expect(model.updatePlay == nil)
        await complete(id, model: model, fake: fake)
    }

    @Test func manualUpdateWaitsForTheQueuedRemovalToCommit() async throws {
        let fake = QueueGameServices()
        let id = "genshin"
        var queue = UpdateQueue()
        queue.entries = [.init(id: id, paused: true, source: try await fake.record(id), ownershipID: UUID(), afterCurrent: true)]
        let store = RemovalFaultQueueStore(initial: queue, edition: id)
        let model = helpers.fixture(fake, store: store)
        await model.start()
        defer { store.releaseRemovalWrite() }

        model.updateGame(id)
        try await helpers.eventually { store.removalWriteStarted }
        #expect(model.gameOperation == nil)
        #expect(await fake.calls.isEmpty)
        store.releaseRemovalWrite()
        await model.flushUpdateQueueWrites()
        #expect(model.heldAfterCurrent(for: id))
        #expect(model.gameOperation == nil)
        #expect(await fake.calls.isEmpty)

        model.updateGame(id)
        await model.flushUpdateQueueWrites()
        try await helpers.eventually { await fake.calls == ["update:genshin"] }
        #expect(try store.load(migrating: nil).entries.isEmpty)
        #expect(model.gameOperation?.isQueuedUpdate == false)
        await complete(id, model: model, fake: fake)
    }

    @Test func shutdownAlsoJoinsANotificationCreatedDuringTransferDrain() async throws {
        let fake = QueueGameServices(), notifier = TestGameNotificationCenter()
        let delivery = AsyncStream<Void>.makeStream()
        defer { delivery.continuation.finish() }
        var deliveryStarted = false
        notifier.authorization = .allowed
        notifier.beforeDelivery = { _ in
            deliveryStarted = true
            var iterator = delivery.stream.makeAsyncIterator()
            _ = await iterator.next()
        }
        let model = helpers.fixture(fake, notifications: notifier)
        try await enqueueAfter("genshin", model: model, fake: fake)
        await model.start()
        try await helpers.eventually { model.updateQueue.entries.first?.pending != nil }
        let finalize = await fake.blockNextRecord("genshin")
        defer { finalize.finish() }
        await fake.fail("genshin", error: .installVolumeUnavailable)
        try await helpers.eventually { await fake.enteredRecordGates.contains("genshin") }
        #expect(model.notificationTask == nil)

        let shutdown = try #require(model.drainForApplicationQuit())
        let noticesAtShutdown = Task {
            await shutdown.value
            return notifier.delivered.map(\.kind)
        }
        finalize.finish()
        try await helpers.eventually { deliveryStarted }
        #expect(notifier.delivered.isEmpty)
        delivery.continuation.finish()
        #expect(await noticesAtShutdown.value == [.operationFailed])
    }

    private func enqueueScheduled(_ id: String, model: AppModel, fake: QueueGameServices) async throws {
        try await setUpdateAvailable(id, model: model, fake: fake)
        model.enqueueUpdate(id)
    }

    private func enqueueAfter(_ id: String, model: AppModel, fake: QueueGameServices) async throws {
        try await setUpdateAvailable(id, model: model, fake: fake)
        try await model.queueUpdateAfterCurrent(id)
    }

    private func setUpdateAvailable(_ id: String, model: AppModel, fake: QueueGameServices) async throws {
        model.setGameRecord(id, try await fake.record(id))
        model.setGameState(id, .init(status: .updateAvailable(from: "1.0", to: "2.0")))
    }

    private func complete(_ id: String, model: AppModel, fake: QueueGameServices) async {
        guard model.gameOperation?.id == id else {
            Issue.record("Expected an active queue transfer for \(id)")
            return
        }
        let transfer = model.gameTask
        await fake.finish(id)
        await transfer?.value
    }
}

/// The gate blocks only the synchronous store callback running on BlockingIO.
private final class FaultingQueueStore: UpdateQueuePersisting {
    private struct State {
        var saved = UpdateQueue()
        var firstWriteStarted = false
    }
    private let state = Mutex(State())
    private let firstWriteGate = DispatchSemaphore(value: 0)
    private let firstSucceeds: Bool

    init(firstSucceeds: Bool) { self.firstSucceeds = firstSucceeds }
    var firstWriteStarted: Bool { state.withLock { $0.firstWriteStarted } }
    func releaseFirstWrite() { firstWriteGate.signal() }

    func load(migrating legacy: Data?) throws -> UpdateQueue { state.withLock { $0.saved } }

    func save(_ queue: UpdateQueue) throws {
        let first = state.withLock {
            guard !$0.firstWriteStarted else { return false }
            $0.firstWriteStarted = true
            return true
        }
        if first {
            guard firstWriteGate.wait(timeout: .now() + 10) == .success, firstSucceeds else {
                throw LauncherError.io("First test write failed")
            }
        } else if firstSucceeds && queue.requiresAC {
            throw LauncherError.io("Later test write failed")
        }
        state.withLock { $0.saved = queue }
    }
}

/// Fails one removal write without blocking the main actor or other store clients.
private final class RemovalFaultQueueStore: UpdateQueuePersisting {
    private struct State {
        var saved: UpdateQueue
        var removalWriteStarted = false
    }

    private let state: Mutex<State>
    private let edition: String
    private let release = DispatchSemaphore(value: 0)

    init(initial: UpdateQueue, edition: String) {
        state = Mutex(State(saved: initial))
        self.edition = edition
    }

    var removalWriteStarted: Bool { state.withLock { $0.removalWriteStarted } }
    func releaseRemovalWrite() { release.signal() }
    func load(migrating legacy: Data?) throws -> UpdateQueue { state.withLock { $0.saved } }

    func save(_ queue: UpdateQueue) throws {
        let shouldFail = state.withLock {
            guard !$0.removalWriteStarted, $0.saved.entries.contains(where: { $0.id == edition }),
                !queue.entries.contains(where: { $0.id == edition }) else { return false }
            $0.removalWriteStarted = true
            return true
        }
        if shouldFail {
            _ = release.wait(timeout: .now() + 10)
            throw LauncherError.io("Test queue removal failed")
        }
        state.withLock { $0.saved = queue }
    }
}
