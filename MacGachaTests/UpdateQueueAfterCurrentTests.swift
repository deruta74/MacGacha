// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import GameLibrary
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
        #expect(await fake.calls == ["update:genshin"])
    }

    @Test func afterCurrentRunsAheadOfScheduledFIFO() async throws {
        let fake = QueueGameServices(), model = helpers.fixture(fake)
        try await enqueueScheduled("zzz", model: model, fake: fake)
        try await enqueueAfter("genshin", model: model, fake: fake)
        try await enqueueAfter("starrail", model: model, fake: fake)
        model.moveQueuedUpdate("starrail", before: "genshin")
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
        #expect(model.effectiveDownloadSpeedLimit == 4_000_000)
        await complete("genshin", model: model, fake: fake)
        try await helpers.eventually { await fake.calls == ["update:genshin", "update:zzz"] }
        #expect(model.gameOperation?.deliveryProfile == .quiet)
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
        model.queueUpdateAfterCurrent("genshin")
        #expect(!model.canQueueAfterCurrent("genshin"))
        model.gameOperation = nil
        #expect(model.canQueueAfterCurrent("hi3-jp"))
        await fake.makePending("starrail")
        try await setUpdateAvailable("starrail", model: model, fake: fake)
        #expect(!model.canQueueAfterCurrent("starrail"))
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

    @Test func afterCurrentPreemptsAutomaticDiscoveryWithoutCancellingActiveGameWork() async throws {
        let fake = QueueGameServices(), model = helpers.fixture(fake)
        let check = await fake.blockNextUpdateCheck("zzz")
        defer { check.finish() }
        model.saveUpdateQueue {
            $0.automatic = true
            $0.automaticGames = ["zzz"]
        }
        await model.start()
        try await helpers.eventually { await fake.checks == ["zzz"] }
        let discovery = try #require(model.updateQueueTask)

        try await enqueueAfter("genshin", model: model, fake: fake)
        #expect(discovery.isCancelled)
        check.finish()
        try await helpers.eventually { await fake.calls == ["update:genshin"] }
        #expect(model.gameTask?.isCancelled == false)
        model.saveUpdateQueue { $0.automatic = false }
        await complete("genshin", model: model, fake: fake)
    }

    @Test func afterCurrentRunsBeforeScheduledContinuationWithoutBypassingPlay() async throws {
        let fake = QueueGameServices(), model = helpers.fixture(fake)
        try await enqueueScheduled("genshin", model: model, fake: fake)
        await model.start()
        try await helpers.eventually { model.updateQueue.entries.first?.pending != nil }
        let token = try #require(model.gameOperation)
        model.launchSlotOwner = "starrail"
        try await model.pauseDownloadForPlay(token)
        try await enqueueAfter("zzz", model: model, fake: fake)
        #expect(await fake.calls == ["update:genshin"])
        #expect(model.pausedDownloadForPlay?.token == token)

        model.launchSlotOwner = nil
        model.refreshUpdateQueueEnvironment()
        try await helpers.eventually { await fake.calls == ["update:genshin", "update:zzz"] }
        await complete("zzz", model: model, fake: fake)
        try await helpers.eventually { await fake.calls == ["update:genshin", "update:zzz", "resume:genshin"] }
        await complete("genshin", model: model, fake: fake)
    }

    private func enqueueScheduled(_ id: String, model: AppModel, fake: QueueGameServices) async throws {
        try await setUpdateAvailable(id, model: model, fake: fake)
        model.enqueueUpdate(id)
    }

    private func enqueueAfter(_ id: String, model: AppModel, fake: QueueGameServices) async throws {
        try await setUpdateAvailable(id, model: model, fake: fake)
        model.queueUpdateAfterCurrent(id)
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
