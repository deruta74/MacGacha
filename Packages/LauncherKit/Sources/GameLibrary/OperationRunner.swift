// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Darwin
import Dispatch
import Foundation
import LauncherCore
import DownloadEngine
import Sophon

public enum RunOutcome: Sendable, Equatable { case completed, paused }

/// Persists exact plans before pending records. Dropping a stream cancels its
/// bounded pipeline; operation ownership is retained until all workers join.
public actor OperationRunner {
    // Synchronous filesystem/cache work must not occupy a cooperative worker.
    nonisolated private let ioQueue = DispatchSerialQueue(label: "org.macgacha.operation-runner")
    public nonisolated var unownedExecutor: UnownedSerialExecutor { ioQueue.asUnownedSerialExecutor() }

    private let store: GameRecordStore
    private let fetcher: ChunkFetcher
    private let disk: any DiskSpaceProbe
    private let log: EventLog?
    private let crashHooks: CrashHooks
    private let identityProvider: any FileSystemIdentityProvider
    private let fileOps: any FileOps
    private let maxConcurrentObjects: Int
    private let pipeline: PipelineConfiguration
    private let deliveryWorkController: DeliveryWorkController
    private let locationProbe: any GameLocationProbing

    public init(store: GameRecordStore, fetcher: ChunkFetcher, disk: any DiskSpaceProbe, log: EventLog?,
        crashHooks: CrashHooks = .none, fileOps: any FileOps = SystemFileOps(),
        identityProvider: any FileSystemIdentityProvider = SystemFileSystemIdentityProvider(),
        maxConcurrentObjects: Int = SpaceBudget.defaultMaxConcurrentObjects, pipeline: PipelineConfiguration = .default,
        locationProbe: any GameLocationProbing = SystemGameLocationProbe(), deliveryWorkController: DeliveryWorkController = DeliveryWorkController()) {
        self.store = store; self.fetcher = fetcher; self.disk = disk; self.log = log
        self.crashHooks = crashHooks; self.fileOps = fileOps; self.identityProvider = identityProvider
        self.maxConcurrentObjects = maxConcurrentObjects; self.pipeline = pipeline; self.deliveryWorkController = deliveryWorkController; self.locationProbe = locationProbe
    }

    /// managedPaths is the complete target build's path set, including files
    /// unchanged by this plan. A delta plan cannot reconstruct that ownership.
    public func start(_ game: String, record: GameRecord, plan: InstallPlan, kind: PendingOperation.Kind,
        target: InstalledBuild, approved: Bool, managedPaths: Set<SafeRelativePath>, profile: DeliveryProfile = .standard) -> AsyncThrowingStream<OperationEvent, any Error> {
        stream(game, request: .start(.record(record), plan, kind, target, managedPaths, []), approved: approved, profile: profile)
    }

    public func resume(_ game: String, approved: Bool, profile: DeliveryProfile = .standard) -> AsyncThrowingStream<OperationEvent, any Error> {
        stream(game, request: .resume, approved: approved, profile: profile)
    }

    package func start(_ game: String, record: GameRecord, plan: InstallPlan, kind: PendingOperation.Kind,
        target: InstalledBuild, approved: Bool, lease: GameOperationLease,
        managedPaths: Set<SafeRelativePath>, reservedLocations: [URL] = [], profile: DeliveryProfile = .standard, queueOwner: UUID? = nil) -> AsyncThrowingStream<OperationEvent, any Error> {
        stream(game, request: .start(.record(record), plan, kind, target, managedPaths, reservedLocations), approved: approved, lease: lease, profile: profile, queueOwner: queueOwner)
    }
    package func resume(_ game: String, approved: Bool, lease: GameOperationLease, profile: DeliveryProfile = .standard) -> AsyncThrowingStream<OperationEvent, any Error> {
        stream(game, request: .resume, approved: approved, lease: lease, profile: profile)
    }

    /// Claims a fresh root under the store lease. A persisted GameRecord is never
    /// manufactured until the root exists and its identity has been measured.
    package func startInstall(_ game: String, at root: URL, executable: SafeRelativePath, plan: InstallPlan,
        target: InstalledBuild, approved: Bool, lease: GameOperationLease? = nil, sandboxListPath: SafeRelativePath? = nil,
        managedPaths: Set<SafeRelativePath>, reservedLocations: [URL] = [], profile: DeliveryProfile = .standard, queueOwner: UUID? = nil) -> AsyncThrowingStream<OperationEvent, any Error> {
        stream(game, request: .start(.fresh(root, executable, sandboxListPath), plan, .install, target, managedPaths, reservedLocations), approved: approved, lease: lease, profile: profile, queueOwner: queueOwner)
    }

    func preDownloadSettings() -> (fetcher: ChunkFetcher, maxConcurrentObjects: Int, pipeline: PipelineConfiguration, deliveryWorkController: DeliveryWorkController) {
        (fetcher, maxConcurrentObjects, pipeline, deliveryWorkController)
    }

    public func reconcile(_ game: String) async throws -> GameRecord? {
        let lease = try await store.acquireOperationLease(waitForPipelineDrain: true)
        defer { withExtendedLifetime(lease) {} }
        guard try await store.readState(SandboxPublisher.journalName, for: game, maxBytes: 65536) == nil else {
            throw LauncherError.busy("Sandbox recovery is required")
        }
        guard let record = try await store.load(game) else {
            try await store.cleanupOrphanGameDirectory(game)
            return nil
        }
        try locationProbe.requireAvailable(at: record.installPath)
        if record.uninstalling { return record }
        let fs = try ContainedFileSystem(root: record.installPath, fileOps: fileOps, expectedRootIdentity: record.installIdentity, identityProvider: identityProvider)
        try CompletionReceipt.discardInterruptedWrites(fs: fs)
        if let installed = record.installed { try PreDownloadStore(fs: fs).reconcileInstalled(edition: game, installed: installed) }
        if let pending = record.pending {
            for receipt in try CompletionReceipt.unacknowledged(fs: fs) where receipt.planID != pending.planID {
                try receipt.finishCleanup(fs: fs)
                try CompletionReceipt.acknowledge(fs: fs, planID: receipt.planID)
            }
            if let receipt = try CompletionReceipt.load(fs: fs, planID: pending.planID) {
                try GameCompletion.requireMatch(receipt, pending)
                return try await GameCompletion.save(game, record: record, receipt: receipt, store: store, hooks: crashHooks, log: log, identityProvider: identityProvider, fileOps: fileOps)
            }
            // Paused before engine setup or with staging: resume owns validation
            // and execution of the stored plan; reconciliation never rebuilds it.
            return record
        }
        try await store.deletePlan(for: game)
        for receipt in try CompletionReceipt.unacknowledged(fs: fs) {
            try receipt.finishCleanup(fs: fs)
            try CompletionReceipt.acknowledge(fs: fs, planID: receipt.planID)
        }
        return record
    }

    private func stream(_ game: String, request: RunnerRequest, approved: Bool, lease: GameOperationLease? = nil,
        profile: DeliveryProfile, queueOwner: UUID? = nil) -> AsyncThrowingStream<OperationEvent, any Error> {
        let (limit, configuration) = profile.pipeline(maxConcurrentObjects: maxConcurrentObjects, configuration: pipeline)
        let session = RunnerSession(game: game, request: request, approved: approved, store: store, fetcher: fetcher,
            disk: disk, log: log, hooks: crashHooks, fileOps: fileOps, lease: lease, identityProvider: identityProvider,
            maxConcurrentObjects: limit, pipeline: configuration, locationProbe: locationProbe,
            deliveryWorkController: deliveryWorkController, quality: profile.quality, queueOwner: queueOwner)
        return AsyncThrowingStream(unfolding: {
            try await BlockingIO.$quality.withValue(profile.quality) { try await session.next() }
        })
    }
}

private enum RunnerRequest: Sendable {
    case start(RunnerRecordProposal, InstallPlan, PendingOperation.Kind, InstalledBuild, Set<SafeRelativePath>, [URL])
    case resume
}

private enum RunnerRecordProposal: Sendable {
    case record(GameRecord)
    case fresh(URL, SafeRelativePath, SafeRelativePath?)
    var record: GameRecord? { if case .record(let value) = self { value } else { nil } }
    var root: URL { switch self { case .record(let value): value.installPath; case .fresh(let root, _, _): root } }
    var sandboxListPath: SafeRelativePath? { switch self { case .record(let value): value.sandboxListPath; case .fresh(_, _, let list): list } }
    var executable: SafeRelativePath { switch self { case .record(let value): value.executable; case .fresh(_, let executable, _): executable } }
}

private actor RunnerSession {
    // Synchronous filesystem/cache work must not occupy a cooperative worker.
    nonisolated private let ioQueue: DispatchSerialQueue
    nonisolated var unownedExecutor: UnownedSerialExecutor { ioQueue.asUnownedSerialExecutor() }

    private let game: String
    private let request: RunnerRequest
    private let approved: Bool
    private let queueOwner: UUID?
    private let store: GameRecordStore
    private let fetcher: ChunkFetcher
    private let disk: any DiskSpaceProbe
    private let log: EventLog?
    private let hooks: CrashHooks
    private let identityProvider: any FileSystemIdentityProvider
    private let fileOps: any FileOps
    private let maxConcurrentObjects: Int
    private let pipeline: PipelineConfiguration
    private let deliveryWorkController: DeliveryWorkController
    private let locationProbe: any GameLocationProbing
    private var lease: GameOperationLease?
    private var iterator: AsyncThrowingStream<OperationEvent, any Error>.Iterator?
    private var record: GameRecord?
    private var prepared = false
    private var done = false
    private var pulling = false
    private var awaitingApprovalFailure = false

    init(game: String, request: RunnerRequest, approved: Bool, store: GameRecordStore, fetcher: ChunkFetcher,
        disk: any DiskSpaceProbe, log: EventLog?, hooks: CrashHooks, fileOps: any FileOps, lease: GameOperationLease?,
        identityProvider: any FileSystemIdentityProvider, maxConcurrentObjects: Int, pipeline: PipelineConfiguration, locationProbe: any GameLocationProbing, deliveryWorkController: DeliveryWorkController,
        quality: BlockingIO.Quality, queueOwner: UUID?) {
        ioQueue = DispatchSerialQueue(label: "org.macgacha.runner-session", qos: quality.actorQoS)
        self.game = game; self.request = request; self.approved = approved; self.store = store
        self.queueOwner = queueOwner
        self.fetcher = fetcher; self.disk = disk; self.log = log; self.hooks = hooks; self.fileOps = fileOps
        self.lease = lease; self.identityProvider = identityProvider
        self.maxConcurrentObjects = maxConcurrentObjects; self.pipeline = pipeline; self.deliveryWorkController = deliveryWorkController; self.locationProbe = locationProbe
    }

    func next() async throws -> OperationEvent? {
        guard !pulling else { throw LauncherError.busy("game stream already in use") }
        pulling = true
        defer { pulling = false }
        if done { return nil }
        do {
            guard !Task.isCancelled else { throw LauncherError.cancelled }
            if !prepared {
                if lease == nil { lease = try await store.acquireOperationLease(waitForPipelineDrain: true) }
                if try await prepare() {
                    finish()
                    return .phase(.completed) // An earlier durable receipt was reconciled.
                }
                prepared = true
            }
            guard var active = iterator else { throw LauncherError.journalCorrupt("Missing engine stream") }
            iterator = nil
            let event = try await active.next(isolation: self)
            iterator = active
            guard !Task.isCancelled else { throw LauncherError.cancelled }
            guard let event else {
                // An exhausted/cancelled iterator is paused unless completed was seen.
                finish(); return nil
            }
            awaitingApprovalFailure = if case .needsBatchApproval = event { true } else { false }
            if event == .phase(.completed) {
                guard let original = record, let pending = original.pending,
                    let receipt = try CompletionReceipt.load(fs: ContainedFileSystem(root: original.installPath,
                        expectedRootIdentity: original.installIdentity, identityProvider: identityProvider), planID: pending.planID),
                    receipt.planDigest == pending.planDigest else {
                    throw LauncherError.journalCorrupt("Missing or mismatched completion receipt")
                }
                guard let current = try await store.load(game), current == original else {
                    throw LauncherError.journalCorrupt("Game record changed during operation")
                }
                _ = try await GameCompletion.save(game, record: current, receipt: receipt, store: store, hooks: hooks, log: log, identityProvider: identityProvider, fileOps: fileOps)
                finish()
            }
            return event
        } catch {
            let approval = awaitingApprovalFailure
            var failure: any Error = error
            if let root = record?.installPath {
                do { try locationProbe.requireAvailable(at: root) }
                catch LauncherError.installVolumeUnavailable { failure = LauncherError.installVolumeUnavailable }
                catch { /* Keep the original operation failure when availability is uncertain. */ }
            }
            finish()
            if Task.isCancelled || error is CancellationError { throw LauncherError.cancelled }
            if approval, case LauncherError.insufficientSpace = error { return nil }
            throw failure
        }
    }

    /// Returns true only when a previous completed run was reconciled offline.
    private func prepare() async throws -> Bool {
        try pipeline.validate()
        guard maxConcurrentObjects > 0 else { throw LauncherError.io("Invalid object concurrency limit") }
        let plan: InstallPlan
        var current: GameRecord
        switch request {
        case .start(let proposal, let requested, let kind, let target, let managedPaths, let reserved):
            guard try await store.readState(SandboxPublisher.journalName, for: game, maxBytes: 65536) == nil else {
                throw LauncherError.busy("Sandbox recovery is required")
            }
            let proposed = proposal.record
            try requested.validate(supportedCodecs: ChunkCodec.supportedCodecs)
            let existing = try await store.load(game)
            try SandboxFiles.requireGamePlanSafe(requested, game: game)
            if existing?.pending != nil || proposed?.pending != nil {
                throw LauncherError.busy("finish or uninstall the paused operation first")
            }
            guard existing?.uninstalling != true, proposed?.uninstalling != true else { throw LauncherError.busy("finish uninstall first") }
            guard existing == nil || existing == proposed else { throw LauncherError.busy("game record changed") }
            try locationProbe.requireAvailable(at: proposal.root)
            let others = try await store.records().filter { $0.key != game }.map(\.value)
            // Standalone runners lack the launcher's reserved roots, so only
            // library operations can admit an adopted game in Application Support.
            let ownership: FolderOwnership = kind == .install || reserved.isEmpty ? .created : proposed?.ownership ?? .created
            try GameRecordRules.checkLocation(proposal.root, others: others, reserved: reserved, ownership: ownership)
            let fresh = kind == .install && proposed?.installed == nil
            if fresh { try GameRecordRules.checkInstallFolder(proposal.root) }
            let root = try ContainedFileSystem(root: proposal.root, fileOps: fileOps,
                expectedRootIdentity: proposed?.installIdentity, identityProvider: identityProvider)
            if proposed == nil { try root.createRootDurably() }
            let pinned = try root.pinRoot()
            let identity = try pinned.rootIdentity()
            // A previous installation can leave unrelated staging on a shared
            // folder. Do not turn a failed repair into a permanent paused plan.
            if !fresh { try InstallOperation.checkExistingStaging(for: requested, in: pinned) }
            // Durable order 1 -> 2. The engine is not constructed until both finish.
            try await store.savePlan(requested, for: game)
            hooks.reach(.afterGamePlanSaved)
            current = proposed ?? GameRecord(installPath: proposal.root, ownership: .created, executable: proposal.executable, installIdentity: identity, sandboxListPath: proposal.sandboxListPath)
            try await store.prepareManagedPaths(managedPaths, target: target, record: current, for: game)
            try GameRecordRules.checkLocation(proposal.root, others: others, reserved: reserved, ownership: ownership)
            if fresh, try !pinned.contentsOfRootDirectory().isEmpty {
                throw LauncherError.io("folder is not empty — use an existing installation instead")
            }
            guard try root.rootIdentity() == identity else { throw LauncherError.io("install folder was replaced") }
            // Publish ownership with the plan. The app may be cancelled before
            // it sees the first stream event or saves its own plan snapshot.
            current.deliveryQueueOwner = queueOwner
            current.pending = PendingOperation(kind: kind, planID: requested.id, planDigest: requested.planDigest, target: target)
            try await store.save(current, for: game)
            hooks.reach(.afterGamePendingSaved)
            plan = requested
        case .resume:
            guard try await store.readState(SandboxPublisher.journalName, for: game, maxBytes: 65536) == nil else {
                throw LauncherError.busy("Sandbox recovery is required")
            }
            guard let saved = try await store.load(game) else { throw LauncherError.io("no pending operation") }
            try GameRecordRules.check(.resume, record: saved, others: [])
            guard let pending = saved.pending else { throw LauncherError.io("no pending operation") }
            try locationProbe.requireAvailable(at: saved.installPath)
            if let receipt = try CompletionReceipt.load(fs: ContainedFileSystem(root: saved.installPath, expectedRootIdentity: saved.installIdentity, identityProvider: identityProvider), planID: pending.planID) {
                try GameCompletion.requireMatch(receipt, pending)
                _ = try await GameCompletion.save(game, record: saved, receipt: receipt, store: store, hooks: hooks, log: log, identityProvider: identityProvider, fileOps: fileOps)
                return true
            }
            guard let stored = try await store.loadPlan(for: game), stored.id == pending.planID,
                stored.planDigest == pending.planDigest else { throw LauncherError.journalCorrupt("Missing or mismatched pending plan") }
            current = saved; plan = stored
            try SandboxFiles.requireGamePlanSafe(stored, game: game)
            _ = try ContainedFileSystem(root: saved.installPath, fileOps: fileOps,
                expectedRootIdentity: saved.installIdentity, identityProvider: identityProvider).rootIdentity()
        }
        record = current
        let cacheFS = try ContainedFileSystem(root: current.installPath, fileOps: fileOps,
            expectedRootIdentity: current.installIdentity, identityProvider: identityProvider)
        let cache = try PreDownloadObjectCache.prepare(edition: game, record: current, target: current.pending!.target,
            plan: plan, fs: cacheFS, hooks: hooks)
        let engine = try InstallOperation(plan: plan, installRoot: current.installPath, fetcher: fetcher, disk: disk,
            mode: .batched(approved: approved), fileOps: fileOps, crashHooks: hooks, writesCompletionReceipt: true,
            requireRequestedPlan: true, expectedRootIdentity: current.installIdentity, identityProvider: identityProvider,
            maxConcurrentObjects: maxConcurrentObjects, pipeline: pipeline, patchApplier: HDiff13PatchApplier(), log: log, objectCache: cache, deliveryWorkController: deliveryWorkController)
        iterator = engine.run(retaining: lease).makeAsyncIterator()
        return false
    }

    private func finish() { done = true; iterator = nil; lease = nil }
}

private enum GameCompletion {
    static func requireMatch(_ receipt: CompletionReceipt, _ pending: PendingOperation) throws {
        guard receipt.planID == pending.planID, receipt.planDigest == pending.planDigest else {
            throw LauncherError.journalCorrupt("Missing or mismatched completion receipt")
        }
    }

    static func save(_ game: String, record: GameRecord, receipt: CompletionReceipt, store: GameRecordStore,
        hooks: CrashHooks, log: EventLog?, identityProvider: any FileSystemIdentityProvider, fileOps: any FileOps) async throws -> GameRecord {
        do {
            return try await BlockingIO.run {
                try await saveOnIO(game, record: record, receipt: receipt, store: store,
                    hooks: hooks, log: log, identityProvider: identityProvider, fileOps: fileOps)
            }
        } catch {
            if Task.isCancelled || error is CancellationError { throw LauncherError.cancelled }
            throw error
        }
    }

    private static func saveOnIO(_ game: String, record: GameRecord, receipt: CompletionReceipt, store: GameRecordStore,
        hooks: CrashHooks, log: EventLog?, identityProvider: any FileSystemIdentityProvider, fileOps: any FileOps) async throws -> GameRecord {
        guard let pending = record.pending else { throw LauncherError.journalCorrupt("Missing pending operation") }
        try requireMatch(receipt, pending)
        let fs = try ContainedFileSystem(root: record.installPath, fileOps: fileOps, expectedRootIdentity: record.installIdentity, identityProvider: identityProvider)
        if pending.kind == .adopt {
            guard try fs.itemType(at: record.executable) == .regularFile else {
                throw LauncherError.io("game executable missing")
            }
        }
        var completed = record; completed.installed = pending.target; completed.pending = nil
        // Require authoritative ownership metadata before advancing the record.
        _ = try await store.managedPaths(for: game, record: completed)
        try receipt.finishCleanup(fs: fs)
        try await store.save(completed, for: game)
        try await store.completeManagedPaths(record: completed, for: game)
        await log?.log(.info, "game-operation", "Operation completed", metadata: [
            "game": game, "tag": pending.target.tag, "build_id": pending.target.buildID,
        ])
        hooks.reach(.afterGameRecordSaved)
        try PreDownloadStore(fs: fs).reconcileInstalled(edition: game, installed: pending.target)
        try await store.deletePlan(for: game)
        hooks.reach(.afterGamePlanDeleted)
        try CompletionReceipt.acknowledge(fs: fs, planID: receipt.planID)
        hooks.reach(.afterReceiptAcknowledged)
        return completed
    }
}

package func requireGameLocationAvailable(_ root: URL) throws {
    try SystemGameLocationProbe().requireAvailable(at: root)
}
