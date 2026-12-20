// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import Observation
import LauncherCore
import GameLibrary

@MainActor extension AppModel {
    var keepsUpdateQueueRunning: Bool {
        hasPendingQueueEntries || (updateQueue.enabled && hasAutomaticQueueDiscovery)
    }

    private var hasPendingQueueEntries: Bool {
        updateQueue.entries.contains { !$0.paused && ($0.afterCurrent || updateQueue.enabled) }
    }

    private var hasAutomaticQueueDiscovery: Bool {
        updateQueue.automatic && !updateQueue.automaticGames.isEmpty
    }

    func queueEditionDisplayName(_ id: String) -> String? {
        LauncherGame.all.first { $0.id == id }.map(editionDisplayName)
    }

    var automaticCheckGameGroups: [AutomaticCheckGameGroup] {
        Region.allCases.flatMap { region in
            let games = LauncherGame.games(in: region)
            return games.compactMap { game -> AutomaticCheckGameGroup? in
                let server = HonkaiImpactServer(rawValue: game.id)
                if let server, server != .europeAmericas { return nil }
                let editions = server == nil ? [game] : games.filter { HonkaiImpactServer(rawValue: $0.id) != nil }
                return AutomaticCheckGameGroup(id: game.id, displayName: game.name, region: region, editions: editions.map { edition in
                    .init(id: edition.id, displayName: editionDisplayName(edition), region: region,
                        isInstalled: gameRecords[edition.id]?.installed != nil && gameRecords[edition.id]?.uninstalling == false)
                })
            }
        }
    }

    func queueFailure(for id: String) -> UpdateQueueFailure? {
        if let approval = updateQueue.entries.first(where: { $0.id == id })?.approval {
            return .approvalRequired(required: approval.required, available: approval.available)
        }
        return updateQueueFailures[id]
    }

    func queueRemovalFailure(for id: String) -> LauncherError? {
        updateQueueRemovalFailures[id]
    }

    var installLaterLabel: String { String(localized: "Install Later") }

    func scheduledInstall(for id: String) -> ScheduledInstallState? {
        guard updateQueueUncommittedEntries[id] == nil,
            let entry = updateQueue.entries.first(where: { $0.id == id && !$0.afterCurrent }),
            let request = entry.plannedInstall else { return nil }
        return ScheduledInstallState(request: request, isHeld: entry.paused,
            isRunning: gameOperation?.id == id && gameOperation?.isQueuedUpdate == true, failure: queueFailure(for: id))
    }

    private var canEditUpdateQueue: Bool {
        (updateQueueStore == nil || updateQueueLoaded) && languageRestart == nil && !updateQueueShuttingDown
    }

    func scheduleInstall(_ id: String, voices: Set<String>, at location: URL, approved: Bool, startDate: Date) async throws {
        try await enqueueInstall(id, voices: voices, at: location, approved: approved, startDate: startDate, afterCurrent: false)
    }

    func canQueueAfterCurrent(_ id: String) -> Bool {
        guard canEditUpdateQueue, canEnqueueAfterCurrent(id) else { return false }
        if gameOperation != nil { return true }
        guard let next = nextAfterCurrent, updateQueueNetworkAvailable, queueHasStartSlot,
            pausingDownloadForPlay == nil else { return false }
        if let continuation = runnablePlayContinuation {
            // The head can be about to start through its own Play continuation.
            return continuation.token.isQueuedUpdate && continuation.token.id == next.id
        }
        return queueEntryCanPrepare(next)
    }

    private func canEnqueueAfterCurrent(_ id: String) -> Bool {
        guard GameDefinition.find(id) != nil, gameOperation?.id != id,
            !updateQueue.entries.contains(where: { $0.id == id }),
            updateQueueUncommittedEntries[id] == nil else { return false }
        guard let record = gameRecords[id] else { return true }
        guard record.installed != nil, record.pending == nil, !record.uninstalling,
            case .updateAvailable = games[id]?.status else { return false }
        return true
    }

    func queueInstallAfterCurrent(_ id: String, voices: Set<String>, at location: URL, approved: Bool) async throws {
        // The active operation may finish while the user confirms the install sheet.
        try await enqueueInstall(id, voices: voices, at: location, approved: approved, startDate: eventsNow(), afterCurrent: true)
    }

    func queueUpdateAfterCurrent(_ id: String) async throws {
        guard canEditUpdateQueue else { throw LauncherError.busy("Queue settings are unavailable during startup or restart") }
        guard canEnqueueAfterCurrent(id), let source = gameRecords[id] else {
            throw LauncherError.busy("This edition is no longer available to queue")
        }
        updateQueueFailures[id] = nil
        try await enqueueDurably(.init(id: id, source: source, afterCurrent: true))
    }

    // Keeps synchronous view callers working until they can await the enqueue.
    func queueUpdateAfterCurrent(_ id: String) {
        Task { [weak self] in
            guard let self else { return }
            do { try await self.queueUpdateAfterCurrent(id) }
            catch { self.show(error) }
        }
    }

    /// Priority order before per-entry gates. Gated and held rows stay visible.
    var updateQueueEntriesInRunOrder: [UpdateQueue.Entry] {
        let saved = updateQueue.entries.filter { updateQueueUncommittedEntries[$0.id] == nil }
        return saved.filter(\.afterCurrent) + saved.filter { !$0.afterCurrent }
    }

    private var nextAfterCurrent: UpdateQueue.Entry? {
        updateQueue.entries.first { $0.afterCurrent && !$0.paused }
    }

    func afterCurrentPosition(for id: String) -> Int? {
        // Unrelated work on the same edition does not start its queued transfer.
        let runningQueueID = gameOperation?.isQueuedUpdate == true ? gameOperation?.id : nil
        return updateQueue.entries.lazy.filter {
            $0.afterCurrent && !$0.paused && $0.id != runningQueueID && self.updateQueueUncommittedEntries[$0.id] == nil
        }
            .enumerated().first(where: { $0.element.id == id }).map { $0.offset + 1 }
    }

    func heldAfterCurrent(for id: String) -> Bool {
        updateQueue.entries.contains { $0.id == id && $0.afterCurrent && $0.paused }
    }

    func hasQueuedAfterCurrentInstall(_ id: String) -> Bool {
        updateQueueUncommittedEntries[id] == .install ||
            updateQueue.entries.contains { $0.id == id && $0.afterCurrent && $0.plannedInstall != nil }
    }

    private func enqueueInstall(_ id: String, voices: Set<String>, at location: URL, approved: Bool,
        startDate: Date, afterCurrent: Bool) async throws {
        guard canEditUpdateQueue else { throw LauncherError.busy("Queue settings are unavailable during startup or restart") }
        guard GameDefinition.find(id) != nil, location.isFileURL, location.host == nil || location.host == "localhost",
            startDate.timeIntervalSinceReferenceDate.isFinite else { throw LauncherError.io("Invalid scheduled install") }
        guard gameRecords[id] == nil, gameOperation?.id != id, !updateQueue.entries.contains(where: { $0.id == id }),
            updateQueueUncommittedEntries[id] == nil else {
            throw LauncherError.busy("This edition already has an installation or queued work")
        }
        let request = UpdateQueue.PlannedInstall(startDate: startDate, location: location, voices: voices, approved: approved)
        if afterCurrent { updateQueueFailures[id] = nil }
        try await enqueueDurably(.init(id: id, plannedInstall: request, afterCurrent: afterCurrent))
    }

    private func enqueueDurably(_ proposed: UpdateQueue.Entry) async throws {
        var entry = proposed
        let id = entry.id, owner = UUID()
        entry.ownershipID = owner
        updateQueueUncommittedEntries[id] = entry.kind
        defer {
            updateQueueUncommittedEntries[id] = nil
            refreshUpdateQueueEnvironment()
        }
        let write = editUpdateQueue(committingEntry: owner) { $0.entries.append(entry) }
        await write?.value
        if let failure = updateQueueEnqueueWriteFailures.removeValue(forKey: owner) { throw failure }
    }

    func cancelScheduledInstall(_ id: String) {
        guard updateQueue.entries.contains(where: { $0.id == id && $0.plannedInstall != nil }) else { return }
        removeQueuedUpdate(id)
    }

    var keepMacAwakeForScheduledDownloads: Bool { updateQueue.keepMacAwakeForScheduledDownloads }

    var keepMacAwakeForScheduledDownloadsLabel: String {
        String(localized: "Keep this Mac awake for scheduled downloads")
    }

    var scheduledDownloadsSleepExplanation: String {
        String(localized: "The display can sleep. Closing the lid still puts this Mac to sleep.")
    }

    func setKeepMacAwakeForScheduledDownloads(_ enabled: Bool) {
        saveUpdateQueue { $0.keepMacAwakeForScheduledDownloads = enabled }
    }

    var updateQueueSleepHint: UpdateQueueSleepHint? {
        guard keepAwakeCandidate(at: eventsNow()) != nil else { return nil }
        if updateQueueOnAC == false { return .onBattery }
        if updateQueueOnAC == nil { return .powerUnknown }
        if !keepMacAwakeForScheduledDownloads { return .disabled }
        return isKeepingMacAwakeForQueue ? nil : .unavailable
    }

    private func keepAwakeCandidate(at date: Date) -> String? {
        guard updateQueue.enabled, !updateQueueShuttingDown else { return nil }
        if let token = gameOperation, token.isScheduledQueueDownload,
            updateQueue.entries.contains(where: { $0.id == token.id && !$0.paused }) {
            return token.id
        }
        return updateQueue.entries.first {
            !$0.afterCurrent && !$0.paused && updateQueueUncommittedEntries[$0.id] == nil &&
                ($0.plannedInstall != nil || (updateQueue.scheduled && updateQueue.isInsideDailyWindow(at: date)))
        }?.id
    }

    private func refreshQueuePowerAssertion() {
        guard keepMacAwakeForScheduledDownloads, updateQueueOnAC == true,
            let game = keepAwakeCandidate(at: eventsNow()), let name = queueEditionDisplayName(game) else {
            releaseQueuePowerAssertion()
            return
        }
        guard updateQueueAssertionGame != game else { return }
        releaseQueuePowerAssertion()
        let reason = String(localized: "MacGacha is waiting to download \(name)")
        if updateQueuePowerAssertion?.acquire(reason: reason) == true {
            updateQueueAssertionGame = game
            isKeepingMacAwakeForQueue = true
        }
    }

    private func releaseQueuePowerAssertion() {
        guard updateQueueAssertionGame != nil else { return }
        updateQueuePowerAssertion?.release()
        updateQueueAssertionGame = nil
        isKeepingMacAwakeForQueue = false
    }

    func saveUpdateQueue(_ edit: (inout UpdateQueue) -> Void) {
        _ = editUpdateQueue(edit)
    }

    private func editUpdateQueue(committingEntry: UUID? = nil, _ edit: (inout UpdateQueue) -> Void) -> Task<Void, Never>? {
        guard canEditUpdateQueue else { return nil }
        let previousGames = updateQueue.automaticGames
        edit(&updateQueue)
        if updateQueue.automaticGames != previousGames {
            updateQueue.retainDiscoveryDeadlines(for: updateQueue.automaticGames)
        }
        let removed = updateQueue.entries.filter { $0.automatic && (!updateQueue.automatic || !updateQueue.automaticGames.contains($0.id)) }.map(\.id)
        updateQueue.entries.removeAll { removed.contains($0.id) }
        for id in removed {
            updateQueueFailures[id] = nil
            updateQueueRemovalFailures[id] = nil
            if pausedDownloadForPlay?.token.id == id, pausedDownloadForPlay?.token.isQueuedUpdate == true { cancelPlayDownloadResume(for: id) }
        }
        let write = persistUpdateQueue(committingEntry: committingEntry)
        updateQueueTimer?.cancel(); updateQueueTimer = nil
        startUpdateQueueMonitoring()
        evaluateUpdateQueue()
        return write
    }

    func enqueueUpdate(_ id: String) {
        guard GameDefinition.find(id) != nil, gameRecords[id]?.installed != nil,
            gameRecords[id]?.pending == nil, gameRecords[id]?.uninstalling != true,
            updateQueueUncommittedEntries[id] == nil,
            !updateQueue.entries.contains(where: { $0.id == id }),
            !(gameOperation?.id == id && gameOperation?.isQueuedUpdate == true) else { return }
        updateQueueFailures[id] = nil
        saveUpdateQueue { $0.entries.append(.init(id: id, source: gameRecords[id], ownershipID: UUID())) }
    }

    func removeQueuedUpdate(_ id: String) {
        requestQueueRemoval(id)
    }

    func afterRemovingQueuedUpdate(_ id: String, perform: @escaping @MainActor (AppModel) -> Void) {
        guard !updateQueuePendingRemovals.contains(id) else { return }
        if updateQueue.entries.contains(where: { $0.id == id }) {
            requestQueueRemoval(id, onCommit: perform)
        } else {
            perform(self)
        }
    }

    private struct QueueRemoval {
        let id: String
        let unattended: Bool
        let onCommit: (@MainActor (AppModel) -> Void)?
        let playRequestID: UUID?
    }

    private func requestQueueRemoval(_ id: String, unattended: Bool = false, onCommit: (@MainActor (AppModel) -> Void)? = nil) {
        guard canEditUpdateQueue, updateQueue.entries.contains(where: { $0.id == id }),
            !updateQueuePendingRemovals.contains(id) else { return }
        let playID = onCommit != nil && updatePlay?.gameID == id && updatePlay?.phase == .armed ? updatePlay?.id : nil
        let removal = QueueRemoval(id: id, unattended: unattended, onCommit: onCommit, playRequestID: playID)
        if updateQueueStore == nil {
            finishQueueRemoval(removal, failure: nil)
        } else {
            // Keep the row and any live transfer intact until removal is durable.
            // Speculative preparation may stop now, but must not acquire a transfer.
            updateQueuePendingRemovals.insert(id)
            persistUpdateQueue(removing: removal)
            refreshUpdateQueueEnvironment()
        }
    }

    private func finishQueueRemoval(_ removal: QueueRemoval, failure: LauncherError?) {
        let id = removal.id
        updateQueuePendingRemovals.remove(id)
        defer { refreshUpdateQueueEnvironment() }
        if let failure {
            if let playID = removal.playRequestID, updatePlay?.id == playID { updatePlay = nil }
            if removal.unattended { holdQueuedUpdate(id, failure: .operation(failure)) }
            else {
                if updateQueue.entries.contains(where: { $0.id == id }) { updateQueueRemovalFailures[id] = failure }
                show(failure)
            }
            return
        }
        updateQueueFailures[id] = nil
        updateQueueRemovalFailures[id] = nil
        updateQueue.entries.removeAll { $0.id == id }
        if gameOperation?.id == id, gameOperation?.isQueuedUpdate == true { gameTask?.cancel() }
        if pausedDownloadForPlay?.token.id == id, pausedDownloadForPlay?.token.isQueuedUpdate == true {
            cancelPlayDownloadResume(for: id)
        }
        if !updateQueueShuttingDown, languageRestart == nil { removal.onCommit?(self) }
    }

    @discardableResult
    func moveQueuedUpdate(_ id: String, before target: String) -> Bool {
        let scheduled = updateQueue.entries.filter { !$0.afterCurrent }
        guard canEditUpdateQueue,
            let from = scheduled.firstIndex(where: { $0.id == id }),
            let to = scheduled.firstIndex(where: { $0.id == target }),
            from != to, from + 1 != to else { return false }
        saveUpdateQueue { queue in
            guard let from = queue.entries.firstIndex(where: { $0.id == id }) else { return }
            let entry = queue.entries.remove(at: from)
            if let to = queue.entries.firstIndex(where: { $0.id == target }) { queue.entries.insert(entry, at: to) }
        }
        return true
    }

    var updateQueueWaitingReason: String? { updateQueueWaiting?.userMessage }

    var updateQueueWaiting: UpdateQueueWaiting? {
        guard keepsUpdateQueueRunning, gameOperation?.isQueuedUpdate != true else { return nil }
        let date = updateQueueObservedDate ?? eventsNow()
        if let entry = nextQueuedUpdate ?? updateQueue.entries.first(where: { !$0.paused }) {
            guard updateQueueUncommittedEntries[entry.id] == nil else { return nil }
            return queueWaiting(entry, at: date)
        }
        return queueWaiting(nil, at: date)
    }

    func queueWaiting(for id: String) -> UpdateQueueWaiting? {
        guard updateQueueUncommittedEntries[id] == nil,
            let entry = updateQueue.entries.first(where: { $0.id == id && !$0.paused }),
            !(gameOperation?.id == id && gameOperation?.isQueuedUpdate == true) else { return nil }
        return queueWaiting(entry, at: updateQueueObservedDate ?? eventsNow())
    }

    private func queueWaiting(_ entry: UpdateQueue.Entry?, at date: Date) -> UpdateQueueWaiting? {
        if entry?.afterCurrent == true { return updateQueueNetworkAvailable ? nil : .networkUnavailable }
        if let start = entry?.plannedInstall?.startDate, start > date { return .scheduledInstall(start) }
        if !updateQueueNetworkAllowed { return .connection }
        if updateQueue.requiresAC && updateQueueOnAC != true { return .acPower }
        if entry?.plannedInstall == nil, !updateQueue.isInsideDailyWindow(at: date) { return .dailyWindow }
        let needsIdle = updateQueue.requiresIdle || entry?.plannedInstall != nil || (entry?.automatic ?? hasAutomaticQueueDiscovery)
        if needsIdle && updateQueueIdleSeconds < queueIdleThreshold { return .idle }
        return nil
    }

    private var queueIdleThreshold: TimeInterval { Double(max(1, updateQueue.idleMinutes)) * 60 }

    private func scheduledMoveIndices(_ id: String, offset: Int) -> (from: Int, to: Int)? {
        guard canEditUpdateQueue, offset != 0 else { return nil }
        let scheduled = updateQueue.entries.indices.filter { !updateQueue.entries[$0].afterCurrent }
        guard let index = scheduled.firstIndex(where: { updateQueue.entries[$0].id == id }),
            (-index..<(scheduled.count - index)).contains(offset) else { return nil }
        return (scheduled[index], scheduled[index + offset])
    }

    func canMoveQueuedUpdate(_ id: String, offset: Int) -> Bool {
        scheduledMoveIndices(id, offset: offset) != nil
    }

    func moveQueuedUpdate(_ id: String, by offset: Int) {
        guard let indices = scheduledMoveIndices(id, offset: offset) else { return }
        saveUpdateQueue { $0.entries.swapAt(indices.from, indices.to) }
    }

    func retryQueuedUpdate(_ id: String, approved: Bool = false) {
        guard canEditUpdateQueue, !updateQueuePendingRemovals.contains(id),
            let entry = updateQueue.entries.first(where: { $0.id == id && $0.paused }), gameOperation?.id != id else { return }
        updateQueueFailures[id] = nil
        if approved, entry.approval != nil, var state = games[id], case .needsApproval = state.activity {
            state.activity = nil
            state.spaceShortage = nil
            setGameState(id, state)
        }
        saveUpdateQueue { queue in
            guard let index = queue.entries.firstIndex(where: { $0.id == id }) else { return }
            if approved, entry.approval != nil { queue.entries[index].approvedRetry = true }
            queue.entries[index].approval = nil
            queue.entries[index].paused = false
        }
    }

    @discardableResult
    func approveQueuedAfterCurrentSpace(_ id: String) -> Bool {
        guard canEditUpdateQueue, gameOperation?.id != id, !updateQueuePendingRemovals.contains(id),
            updateQueue.entries.contains(where: { $0.id == id && $0.afterCurrent && $0.paused && $0.approval != nil }) else { return false }
        retryQueuedUpdate(id, approved: true)
        return true
    }

    func manuallyPauseQueuedUpdate(_ id: String) {
        guard gameOperation?.id == id, gameOperation?.isQueuedUpdate == true,
            updateQueue.entries.contains(where: { $0.id == id }) else { return }
        saveUpdateQueue { queue in
            if let index = queue.entries.firstIndex(where: { $0.id == id }) { queue.entries[index].paused = true }
        }
    }

    func loadUpdateQueue() async {
        guard let store = updateQueueStore, !updateQueueLoaded else { return }
        defer { updateQueueLoaded = true }
        let legacy = defaults?.data(forKey: UpdateQueueStore.legacyKey)
        do {
            let loaded = try await BlockingIO.run { try store.load(migrating: legacy) }
            updateQueueLastSaved = loaded
            updateQueue = loaded
            defaults?.removeObject(forKey: UpdateQueueStore.legacyKey)
        } catch {
            reportUpdateQueuePersistenceFailure(error)
        }
    }

    @discardableResult
    private func persistUpdateQueue(committingEntry owner: UUID? = nil, removing removal: QueueRemoval? = nil) -> Task<Void, Never>? {
        guard let store = updateQueueStore else { return nil }
        let previous = updateQueueWriteTask, revision = UUID()
        updateQueueWriteRevision = revision
        let write = Task { [weak self] in
            await previous?.value
            guard let self, owner != nil || removal != nil || self.updateQueueWriteRevision == revision else { return }
            // Capture after the preceding write settled. A rejected entry must not
            // be carried into a successor snapshot that was queued while it saved.
            var replacement = self.updateQueue
            if let removal { replacement.entries.removeAll { $0.id == removal.id } }
            let snapshot = replacement
            var removalFailure: LauncherError?
            do {
                try await BlockingIO.run { try store.save(snapshot) }
                self.updateQueueLastSaved = snapshot
                if self.updateQueueWriteRevision == revision { self.updateQueuePersistenceFailure = nil }
                self.defaults?.removeObject(forKey: UpdateQueueStore.legacyKey)
            } catch {
                if let owner, self.updateQueueLastSaved?.entries.contains(where: { $0.ownershipID == owner }) != true {
                    self.updateQueueEnqueueWriteFailures[owner] = launcherError(error)
                    self.updateQueue.entries.removeAll { $0.ownershipID == owner }
                }
                if let removal, self.updateQueueLastSaved?.entries.contains(where: { $0.id == removal.id }) != false {
                    removalFailure = launcherError(error)
                }
                if self.updateQueueWriteRevision == revision { self.reportUpdateQueuePersistenceFailure(error) }
            }
            if self.updateQueueWriteRevision == revision { self.updateQueueWriteTask = nil }
            if let removal { self.finishQueueRemoval(removal, failure: removalFailure) }
        }
        updateQueueWriteTask = write
        return write
    }

    func flushUpdateQueueWrites() async {
        while let write = updateQueueWriteTask { await write.value }
    }

    func stopUpdateQueuePreparation() async {
        let preparation = updateQueueTask
        preparation?.cancel()
        await preparation?.value
    }

    private func reportUpdateQueuePersistenceFailure(_ error: any Error) {
        let failure = launcherError(error)
        updateQueuePersistenceFailure = failure
        updateQueueLog?.post(.warning, "update-queue", "Queue state unavailable", metadata: ["case": failure.logCase])
    }

    func stopUpdateQueueForQuit() -> Task<Void, Never>? {
        updateQueueShuttingDown = true
        updateQueueTimer?.cancel()
        let discovery = updateQueueTask
        discovery?.cancel()
        updateQueueEnvironment.stop()
        releaseQueuePowerAssertion()
        let transfer = gameOperation?.isQueuedUpdate == true ? gameTask : nil
        transfer?.cancel()
        guard discovery != nil || transfer != nil || updateQueueWriteTask != nil else { return nil }
        return Task {
            await discovery?.value
            await transfer?.value
            await flushUpdateQueueWrites()
        }
    }

    func startUpdateQueueMonitoring() {
        guard startupFinished, !updateQueueShuttingDown, keepsUpdateQueueRunning else {
            if !keepsUpdateQueueRunning {
                updateQueueTimer?.cancel(); updateQueueTimer = nil
                updateQueueEnvironment.stop()
            }
            return
        }
        if updateQueueSignals == nil {
            updateQueueEnvironment.start { [weak self] in self?.refreshUpdateQueueEnvironment() }
        }
        guard updateQueueTimer == nil else { return }
        let delay = nextUpdateQueueDelay()
        updateQueueTimer = Task { [weak self] in
            guard let sleep = self?.eventsSleep else { return }
            do { try await sleep(.seconds(delay)) }
            catch { return }
            guard let self, !Task.isCancelled else { return }
            self.updateQueueTimer = nil
            self.evaluateUpdateQueue()
            self.startUpdateQueueMonitoring()
        }
    }

    func refreshUpdateQueueEnvironment() {
        updateQueueTimer?.cancel(); updateQueueTimer = nil
        evaluateUpdateQueue()
        startUpdateQueueMonitoring()
    }

    private func queueSignals() -> (network: Bool, onAC: Bool?, idle: TimeInterval, available: Bool) {
        updateQueueSignals?() ?? (updateQueueEnvironment.permitsNetwork, updateQueueEnvironment.onAC,
            updateQueueEnvironment.idleSeconds, updateQueueEnvironment.networkAvailable)
    }

    /// A nil entry represents automatic discovery.
    private func queueCanContinue(_ entry: UpdateQueue.Entry?) -> Bool {
        guard !updateQueueShuttingDown, languageRestart == nil else { return false }
        let signals = queueSignals()
        if entry?.afterCurrent == true { return signals.available }
        let automatic = entry?.automatic ?? true
        guard updateQueue.enabled, !automatic || (updateQueue.automatic && automaticQueueHasNoGameSession) else { return false }
        return signals.network && (!updateQueue.requiresAC || signals.onAC == true)
    }

    private func queueEnvironmentPermits(_ entry: UpdateQueue.Entry?) -> Bool {
        guard queueCanContinue(entry) else { return false }
        if entry?.afterCurrent == true { return true }
        let automatic = entry?.automatic ?? true
        let install = entry?.plannedInstall
        let signals = queueSignals()
        let date = eventsNow()
        guard install.map({ $0.startDate <= date }) ?? updateQueue.isInsideDailyWindow(at: date),
            !(updateQueue.requiresIdle || automatic || install != nil) || signals.idle >= queueIdleThreshold else { return false }
        return true
    }

    private var automaticQueueHasNoGameSession: Bool {
        launchSlotOwner == nil && launchTasks.isEmpty && liveLaunchGames.isEmpty &&
            !launchStates.values.contains {
                switch $0 {
                case .starting, .running, .ready, .recoveryNeeded: true
                default: false
                }
            }
    }

    func queuedPlayContinuationPermitted(_ token: GameOperationToken) -> Bool {
        guard token.isQueuedUpdate else { return true }
        guard !updateQueuePendingRemovals.contains(token.id),
            let entry = updateQueue.entries.first(where: { $0.id == token.id }), !entry.paused else { return false }
        return !olderAfterCurrentPrecedesContinuation(entry) &&
            (!entry.automatic || updateQueue.automaticGames.contains(entry.id)) && queueEnvironmentPermits(entry)
    }

    private func olderAfterCurrentPrecedesContinuation(_ entry: UpdateQueue.Entry) -> Bool {
        guard entry.afterCurrent, let first = nextAfterCurrent else { return false }
        return first.id != entry.id
    }

    private var runnablePlayContinuation: PlayPausedDownload? {
        guard let saved = pausedDownloadForPlay, canResumePlayDownload(saved) else { return nil }
        return saved
    }

    private var playContinuationBlocksQueueStart: Bool {
        pausingDownloadForPlay != nil || runnablePlayContinuation != nil
    }

    private var queueHasStartSlot: Bool {
        startupFinished && gameOperation == nil && !isStarting &&
            languageRestart == nil && !updater.isInstallingUpdate &&
            !storageCleanupInProgress && prefixResetGame == nil && !gameMoveRecoveryReservation &&
            runtimeCatalogMutationID == nil && !isRuntimeOperationRunning && launchStartupError == nil
    }

    private func queueEntryCanPrepare(_ entry: UpdateQueue.Entry) -> Bool {
        updateQueueUncommittedEntries[entry.id] == nil && !updateQueuePendingRemovals.contains(entry.id) &&
            canOperateGameDuringPlay(entry.id, isDownload: true) &&
            gameUpdateCheck[entry.id] != .checking && gameUpdateCheckTasks[entry.id] == nil
    }

    func evaluateUpdateQueue() {
        guard startupFinished, !updateQueueShuttingDown else { return }
        let signals = queueSignals()
        updateQueueNetworkAllowed = signals.network
        updateQueueNetworkAvailable = signals.available
        updateQueueOnAC = signals.onAC
        updateQueueIdleSeconds = signals.idle
        updateQueueObservedDate = eventsNow()
        refreshQueuePowerAssertion()
        watchUpdateQueueReservations()
        if let preparation = updateQueueTask {
            let permitted = queueCanContinue(updateQueuePreparingEntry)
            let preemptedByAfterCurrent = updateQueuePreparingEntry?.afterCurrent != true && nextAfterCurrent != nil
            let obsolete = updateQueuePreparingEntry.map { selected in
                updateQueuePendingRemovals.contains(selected.id) || !updateQueue.entries.contains {
                    $0.id == selected.id && !$0.paused && (selected.ownershipID == nil || $0.ownershipID == selected.ownershipID)
                }
            } ?? false
            // A queued transfer that already owns the slot can finish. Lower-priority
            // preparation and discovery do not own it and must yield.
            if obsolete || !permitted || preemptedByAfterCurrent || playContinuationBlocksQueueStart {
                preparation.cancel()
            }
        }
        if let token = gameOperation, token.isQueuedUpdate {
            let entry = updateQueue.entries.first { $0.id == token.id }
            if let entry, !entry.paused, queueCanContinue(entry) { return }
            gameTask?.cancel()
            return
        }
        guard updateQueueTask == nil, queueHasStartSlot else { return }
        if let saved = pausedDownloadForPlay, saved.token.isQueuedUpdate,
            !updateQueue.entries.contains(where: { $0.id == saved.token.id && !$0.paused }) {
            // A held row keeps its durable plan, but cannot block other work.
            cancelPlayDownloadResume(for: saved.token.id)
        }
        if playContinuationBlocksQueueStart {
            resumeDownloadAfterPlayIfPossible()
            return
        }
        if let entry = nextQueuedUpdate {
            guard queueEntryCanPrepare(entry), queueEnvironmentPermits(entry) else { return }
            updateQueuePreparingEntry = entry
            updateQueueTask = Task { [weak self] in
                guard let self else { return }
                defer {
                    self.updateQueuePreparingEntry = nil
                    self.updateQueueTask = nil
                    self.refreshUpdateQueueEnvironment()
                }
                await self.prepareQueuedEntry(entry)
            }
        } else {
            discoverQueuedUpdatesIfNeeded()
        }
    }

    private func prepareQueuedEntry(_ selected: UpdateQueue.Entry) async {
        var entry = selected
        do {
            // A migrated entry may predate ownership identifiers. A fresh
            // publication must always have a matching durable queue intent.
            if entry.ownershipID == nil, let index = updateQueue.entries.firstIndex(of: entry) {
                entry.ownershipID = UUID()
                updateQueue.entries[index] = entry
                persistUpdateQueue()
            }
            await flushUpdateQueueWrites()
            try Task.checkCancellation()
            guard queueEntryCanStart(entry) else { return }
            if updateQueueStore != nil, updateQueueLastSaved?.entries.contains(entry) != true {
                throw updateQueuePersistenceFailure ?? LauncherError.io("Queue entry is not saved")
            }

            try await gameServices.waitUntilIdle(entry.id)
            let record = try await gameServices.record(entry.id)
            try Task.checkCancellation()
            guard queueEntryCanStart(entry) else { return }
            setGameRecord(entry.id, record)
            if let record, let pending = record.pending {
                guard entry.ownsPlan(in: record) else {
                    holdQueuedUpdate(entry.id, failure: .pendingOperation)
                    return
                }
                beginQueuedGame(entry.id, pending: pending)
                return
            }
            // Completion retains the publication owner, so it can be
            // recognized even if the app never observed the pending plan.
            if let record, let installed = record.installed, !record.uninstalling, entry.matchesLocation(record),
                entry.ownsPublication(in: record) || (record.deliveryQueueOwner == nil && entry.pending?.target == installed) {
                requestQueueRemoval(entry.id, unattended: true)
                return
            }
            if let request = entry.plannedInstall {
                guard record == nil, entry.pending == nil else {
                    holdQueuedUpdate(entry.id, failure: .installationChanged)
                    return
                }
                beginQueuedGame(entry.id, initial: .init(request: .install(request.voices, request.location, entry.spaceApproved), record: nil))
                return
            }
            guard let record, entry.matchesLocation(record), record.installed != nil, !record.uninstalling,
                record.installed == entry.source?.installed, entry.pending == nil else {
                holdQueuedUpdate(entry.id, failure: .installationChanged)
                return
            }
            let status = try await gameServices.checkForUpdate(entry.id)
            try Task.checkCancellation()
            guard queueEntryCanStart(entry) else { return }
            if queuedUpdateCanStart(entry, status: status) {
                beginQueuedGame(entry.id, initial: .init(request: .update, record: record))
            }
        } catch {
            if !Task.isCancelled, queueEntryCanStart(entry) {
                holdQueuedUpdate(entry.id, failure: .operation(launcherError(error)))
            }
        }
    }

    private func queueEntryCanStart(_ entry: UpdateQueue.Entry) -> Bool {
        nextQueuedUpdate == entry && gameOperation == nil && !isRuntimeOperationRunning &&
            !playContinuationBlocksQueueStart &&
            !updateQueuePendingRemovals.contains(entry.id) &&
            updateQueueUncommittedEntries[entry.id] == nil && queueEnvironmentPermits(entry) &&
            canBeginGameOrRuntimeOperation(reportBusy: false) && canOperateGameDuringPlay(entry.id, isDownload: true)
    }

    /// Fresh metadata decides both ordinary queue starts and unresolved Play resumptions.
    func queuedUpdateCanStart(_ entry: UpdateQueue.Entry, status: GameStatus) -> Bool {
        switch status {
        case .updateAvailable: return true
        case .installed where !entry.afterCurrent: requestQueueRemoval(entry.id, unattended: true)
        case .locationUnavailable: holdQueuedUpdate(entry.id, failure: .operation(.installVolumeUnavailable))
        default: holdQueuedUpdate(entry.id, failure: .installationChanged)
        }
        return false
    }

    func recordQueueFailure(_ id: String, _ failure: UpdateQueueFailure) {
        updateQueueFailures[id] = failure
        updateQueueLog?.post(.warning, "update-queue", "Queued work failed",
            metadata: ["game": GameDefinition.find(id)?.id ?? "unknown", "case": failure.logCase])
    }

    func holdQueuedUpdate(_ id: String, failure: UpdateQueueFailure, notifyFailure: Bool = true) {
        guard let index = updateQueue.entries.firstIndex(where: { $0.id == id }) else { return }
        let newlyHeld = !updateQueue.entries[index].paused
        updateQueue.entries[index].paused = true
        if case .approvalRequired(let required, let available) = failure {
            updateQueue.entries[index].approval = .init(required: required, available: available)
        }
        recordQueueFailure(id, failure)
        persistUpdateQueue()
        if newlyHeld, notifyFailure {
            switch failure {
            case .approvalRequired, .operation(.insufficientSpace): notify(.pausedForSpace, gameID: id)
            default: notify(.operationFailed, gameID: id)
            }
        }
    }

    func recordQueuedPlan(_ token: GameOperationToken, record: GameRecord?) {
        guard token.isQueuedUpdate, gameOperation == token,
            let index = updateQueue.entries.firstIndex(where: { $0.id == token.id }),
            let record, let pending = record.pending, updateQueue.entries[index].pending == nil,
            updateQueue.entries[index].ownsPlan(in: record) else { return }
        if updateQueue.entries[index].source == nil { updateQueue.entries[index].source = record }
        updateQueue.entries[index].pending = pending
        updateQueue.entries[index].planID = pending.planID.rawValue
        persistUpdateQueue()
    }

    func queuedUpdateFinished(_ token: GameOperationToken, outcome: GameConsumerOutcome,
        failure: LauncherError?, activity: GameActivity?) {
        guard token.isQueuedUpdate, let index = updateQueue.entries.firstIndex(where: { $0.id == token.id }) else { return }
        if case .completed = outcome {
            updateQueue.entries.remove(at: index)
            updateQueueFailures[token.id] = nil
            updateQueueRemovalFailures[token.id] = nil
            persistUpdateQueue()
        } else if case .needsApproval(let required, let available) = activity {
            // The transfer consumer already owns post-start notifications.
            holdQueuedUpdate(token.id, failure: .approvalRequired(required: required, available: available), notifyFailure: false)
        } else if let failure {
            holdQueuedUpdate(token.id, failure: .operation(failure), notifyFailure: false)
        }
        Task { [weak self] in self?.refreshUpdateQueueEnvironment() }
    }

    private var nextQueuedUpdate: UpdateQueue.Entry? {
        // Keep an in-flight After Current enqueue at the head until it becomes durable.
        if let after = nextAfterCurrent { return after }
        let date = eventsNow()
        return updateQueue.entries.first { entry in
            !entry.paused && updateQueueUncommittedEntries[entry.id] == nil && (entry.plannedInstall.map { $0.startDate <= date } ?? updateQueue.isInsideDailyWindow(at: date))
        }
    }

    private func watchUpdateQueueReservations() {
        guard keepsUpdateQueueRunning, updateQueueWatchID == nil else { return }
        let generation = UUID()
        updateQueueWatchID = generation
        withObservationTracking {
            _ = isStarting; _ = gameOperation; _ = launchSlotOwner; _ = launchTasks; _ = liveLaunchGames; _ = launchStates
            _ = languageRestart; _ = storageCleanupInProgress; _ = prefixResetGame
            _ = gameMoveRecoveryReservation; _ = runtimeCatalogMutationID; _ = isRuntimeOperationRunning
            _ = globalLaunchSettings; _ = updater.isInstallingUpdate; _ = gameUpdateCheck
            _ = pausedDownloadForPlay; _ = pausingDownloadForPlay; _ = isResumingPlayDownload
            _ = gameRecords
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.updateQueueWatchID == generation else { return }
                self.updateQueueWatchID = nil
                self.refreshUpdateQueueEnvironment()
            }
        }
    }

    /// No UI polling: sleep to the next wall-clock/discovery deadline where possible.
    func nextUpdateQueueDelay() -> TimeInterval {
        let date = eventsNow()
        if gameOperation?.isQueuedUpdate == true { return 30 }

        var deadlines = updateQueue.entries.compactMap { entry -> Date? in
            guard !entry.afterCurrent, !entry.paused, let start = entry.plannedInstall?.startDate, start > date else { return nil }
            return start
        }
        if updateQueue.scheduled, updateQueue.startMinute != updateQueue.endMinute,
            hasAutomaticQueueDiscovery || updateQueue.entries.contains(where: { !$0.afterCurrent && !$0.paused && $0.plannedInstall == nil }) {
            let minute = updateQueue.isInsideDailyWindow(at: date) ? updateQueue.endMinute : updateQueue.startMinute
            let wallTime = DateComponents(hour: minute / 60, minute: minute % 60, second: 0)
            if let boundary = Calendar.current.nextDate(after: date, matching: wallTime, matchingPolicy: .nextTime) {
                deadlines.append(boundary)
            }
        }

        if let next = nextQueuedUpdate {
            let permitsNetworkAndPower = next.afterCurrent ? updateQueueNetworkAvailable :
                updateQueueNetworkAllowed && (!updateQueue.requiresAC || updateQueueOnAC == true)
            if permitsNetworkAndPower { deadlines.append(date.addingTimeInterval(30)) }
        }
        if updateQueueNetworkAllowed, !updateQueue.requiresAC || updateQueueOnAC == true {
            if updateQueue.isInsideDailyWindow(at: date),
                let discoveryAt = automaticDiscoveryCandidates.map({ updateQueue.discoveryDeadline(for: $0) ?? date }).min() {
                deadlines.append(max(date.addingTimeInterval(30), discoveryAt))
            }
        }
        return max(1, deadlines.min().map { date.distance(to: $0) } ?? 3600)
    }

    private var automaticDiscoveryCandidates: [String] {
        guard updateQueue.enabled, hasAutomaticQueueDiscovery else { return [] }
        let queued = Set(updateQueue.entries.map(\.id))
        return GameDefinition.all.map(\.id).filter { id in
            updateQueue.automaticGames.contains(id) && !queued.contains(id) && canDiscoverUpdate(for: gameRecords[id])
        }
    }

    private func canDiscoverUpdate(for record: GameRecord?) -> Bool {
        record?.installed != nil && record?.pending == nil && record?.uninstalling == false
    }

    private func deferDiscovery(_ id: String, completed: Bool) {
        updateQueue.setDiscoveryDeadline(eventsNow().addingTimeInterval(completed ? 6 * 3600 : 3600), for: id)
        persistUpdateQueue()
    }

    private func discoverQueuedUpdatesIfNeeded() {
        guard queueEnvironmentPermits(nil) else { return }
        let date = eventsNow()
        let due = automaticDiscoveryCandidates.filter { (updateQueue.discoveryDeadline(for: $0) ?? date) <= date }
        guard !due.isEmpty else { return }
        updateQueueTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.updateQueueTask = nil; self.refreshUpdateQueueEnvironment()
            }
            for id in due {
                guard !Task.isCancelled, self.queueEnvironmentPermits(nil), self.gameOperation == nil else { return }
                guard self.automaticDiscoveryCandidates.contains(id) else { continue }
                do {
                    let record = try await self.gameServices.record(id)
                    guard !Task.isCancelled, self.queueEnvironmentPermits(nil), self.gameOperation == nil else { return }
                    guard self.automaticDiscoveryCandidates.contains(id) else { continue }
                    guard self.canDiscoverUpdate(for: record) else {
                        self.deferDiscovery(id, completed: false)
                        continue
                    }
                    let status = try await self.gameServices.checkForUpdate(id)
                    try Task.checkCancellation()
                    let current = try await self.gameServices.record(id)
                    guard !Task.isCancelled, self.queueEnvironmentPermits(nil), self.gameOperation == nil else { return }
                    guard self.automaticDiscoveryCandidates.contains(id) else { continue }
                    guard current == record else {
                        self.deferDiscovery(id, completed: false)
                        continue
                    }
                    self.updateQueueFailures[id] = nil
                    switch status {
                    case .updateAvailable:
                        self.updateQueue.entries.append(.init(id: id, source: record, automatic: true, ownershipID: UUID()))
                        self.deferDiscovery(id, completed: true)
                    case .installed:
                        self.deferDiscovery(id, completed: true)
                    default:
                        self.deferDiscovery(id, completed: false)
                    }
                } catch {
                    guard !Task.isCancelled, self.queueEnvironmentPermits(nil), self.gameOperation == nil else { return }
                    guard self.automaticDiscoveryCandidates.contains(id) else { continue }
                    self.recordQueueFailure(id, .operation(launcherError(error)))
                    self.deferDiscovery(id, completed: false)
                }
            }
        }
    }
}
