// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore
import DownloadEngine
import Sophon

extension GameLibrary {
    public func preDownload(_ game: GameDefinition) -> AsyncThrowingStream<OperationEvent, any Error> {
        preDownloadStream(game, resume: false, expected: nil)
    }
    public func resumePreDownload(_ game: GameDefinition, expectedPlanID: SafeIdentifier? = nil) -> AsyncThrowingStream<OperationEvent, any Error> {
        preDownloadStream(game, resume: true, expected: expectedPlanID)
    }
    public func deletePreDownload(_ game: GameDefinition) async throws {
        let scope = try await preDownloadScope(game, action: .deletePreDownload)
        defer { withExtendedLifetime(scope) {} }
        try scope.cache.remove()
    }

    /// Refresh may reconcile metadata only under the ordinary mutation exclusion.
    /// Busy/live games retain their cache until a later guarded refresh.
    public func preDownloadInfo(_ game: GameDefinition, refresh: Bool = true) async throws -> PreDownloadInfo {
        guard let record = try await store.load(game.id), let installed = record.installed, !record.uninstalling else { return .unavailable }
        try locationProbe.requireAvailable(at: record.installPath)
        let cache = try PreDownloadStore(fs: ContainedFileSystem(root: record.installPath, expectedRootIdentity: record.installIdentity))
        let saved: PreDownloadState?
        do { saved = try cache.load() }
        catch LauncherError.journalCorrupt {
            let deleteOnly = PreDownloadInfo(state: .unavailable, canDelete: true)
            guard refresh, record.pending == nil else { return deleteOnly }
            do {
                let scope = try await preDownloadScope(game)
                defer { withExtendedLifetime(scope) {} }
                guard scope.record == record else { return deleteOnly }
                saved = try scope.cache.loadOrRetireInvalid()
            } catch LauncherError.busy { return deleteOnly }
        }
        if !refresh { return try cache.info(saved, installed: installed, edition: game.id) }
        if record.pending != nil { return PreDownloadInfo(state: .unavailable, canDelete: saved != nil) }
        let branches: (main: GameBranch, preDownload: GameBranch?)
        do { branches = try await api.branches(biz: game.biz, gameID: game.requiredPublisherID) }
        catch {
            if Task.isCancelled || error is CancellationError || (error as? LauncherError) == .cancelled { throw LauncherError.cancelled }
            return try cache.info(saved, installed: installed, edition: game.id)
        }
        var offered: PreDownloadPlan?
        var discoveryFailed = false
        if saved?.plan.matchesMain(edition: game.id, installed: installed, main: branches.main) != true,
            let future = branches.preDownload, future.diffTags.contains(installed.tag), future.tag != installed.tag {
            do {
                offered = try await discoverPreDownload(game, record: record, branch: future)
            } catch {
                if Task.isCancelled || error is CancellationError || (error as? LauncherError) == .cancelled { throw LauncherError.cancelled }
                discoveryFailed = true
            }
        }
        do {
            let scope = try await preDownloadScope(game)
            defer { withExtendedLifetime(scope) {} }
            guard scope.record == record else { throw LauncherError.busy("game changed during pre-download discovery") }
            let current = try scope.cache.loadOrRetireInvalid()
            // Discovery runs outside exclusion. A transfer, deletion or newer
            // refresh may already have published the state the caller should see.
            guard current == saved else {
                return try scope.cache.info(current, installed: installed, edition: game.id)
            }
            if var promoted = current, promoted.plan.matchesMain(edition: game.id, installed: installed, main: branches.main) {
                // The installed build can consume these parts now. Keep them even
                // if the publisher is already offering a later campaign.
                if promoted.withdrawn != !promoted.completed {
                    promoted.withdrawn = !promoted.completed
                    try scope.cache.save(promoted)
                }
                return try scope.cache.info(promoted, installed: installed, edition: game.id)
            }
            if let offered {
                if let current {
                    let old = current.plan
                    if old.edition == offered.edition, old.sourceTag == offered.sourceTag, old.kind == offered.kind {
                        let sameCampaign = old.sourceTag == branches.main.tag && old.targetTag == offered.targetTag
                        let state = try await BlockingIO.run { try scope.cache.prepareReplacement(offered, from: current) }
                        if sameCampaign || (offered.kind == .chunks && !state.verified.isEmpty) {
                            try scope.cache.publishReplacement(state)
                            return try scope.cache.info(state, installed: installed, edition: game.id)
                        }
                    }
                    try scope.cache.remove()
                }
                return PreDownloadInfo(state: .available, version: offered.targetTag, bytes: try offered.bytes)
            }
            // Without a replacement, branch selectors can still establish
            // staleness when the new config/build/manifest could not be loaded.
            if let old = current, old.plan.edition != game.id || old.plan.sourceTag != installed.tag
                || (branches.main.tag != old.plan.sourceTag && branches.main.tag != old.plan.targetTag)
                || branches.preDownload.map({ $0.tag != old.plan.targetTag }) == true {
                try scope.cache.remove()
                return .unavailable
            }
            if discoveryFailed { return try scope.cache.info(current, installed: installed, edition: game.id) }
            if var current {
                current.withdrawn = branches.main.tag != current.plan.targetTag || !current.completed
                try scope.cache.save(current)
                return try scope.cache.info(current, installed: installed, edition: game.id)
            }
            return .unavailable
        } catch LauncherError.busy {
            // A live session or another operation can defer mutation. Preserve
            // the existing overlay when the discovered campaign still agrees;
            // do not hide a paused/ready cache merely because it cannot prune.
            if let saved,
                saved.plan.edition == game.id, saved.plan.sourceTag == installed.tag,
                branches.main.tag == saved.plan.sourceTag || branches.main.tag == saved.plan.targetTag,
                branches.main.tag == saved.plan.targetTag || (branches.preDownload.map({ $0.tag == saved.plan.targetTag }) ?? true),
                discoveryFailed || branches.main.tag == saved.plan.targetTag || offered != nil {
                return try cache.info(saved, installed: installed, edition: game.id)
            }
            return PreDownloadInfo(state: .unavailable, canDelete: saved != nil)
        }
    }

    private func preDownloadStream(_ game: GameDefinition, resume: Bool, expected: SafeIdentifier?) -> AsyncThrowingStream<OperationEvent, any Error> {
        let session = PreDownloadSession(library: self, game: game, resume: resume, expected: expected)
        return session.stream()
    }

    func preparePreDownload(_ game: GameDefinition, resume: Bool, expected: SafeIdentifier?) async throws -> PreparedPreDownload {
        let settings = await runner.preDownloadSettings()
        try settings.pipeline.validate()
        guard settings.maxConcurrentObjects > 0 else { throw LauncherError.io("Invalid object concurrency limit") }
        let scope = try await preDownloadScope(game)
        defer { withExtendedLifetime(scope) {} }
        var state: PreDownloadState
        if resume {
            guard let saved = try scope.cache.loadOrRetireInvalid(), saved.plan.edition == game.id,
                saved.plan.sourceTag == scope.record.installed?.tag, !saved.withdrawn else { throw LauncherError.io("pre-download plan unavailable") }
            let savedID = try saved.plan.id
            guard expected == nil || expected == savedID else { throw LauncherError.io("pre-download plan changed") }
            state = saved
        } else {
            guard let installed = scope.record.installed else { throw LauncherError.io("game is not installed") }
            let branches = try await api.branches(biz: game.biz, gameID: game.requiredPublisherID)
            let saved = try scope.cache.loadOrRetireInvalid()
            if let saved, saved.plan.matchesMain(edition: game.id, installed: installed, main: branches.main) {
                throw LauncherError.io("pre-download cache belongs to the available update")
            }
            guard let future = branches.preDownload, future.diffTags.contains(installed.tag), future.tag != installed.tag else {
                throw LauncherError.io("pre-download unavailable")
            }
            let plan = try await discoverPreDownload(game, record: scope.record, branch: future)
            state = try await BlockingIO.run { try scope.cache.prepareReplacement(plan, from: saved) }
            try scope.cache.publishReplacement(state)
            hooks.reach(.afterPreDownloadPlanStored)
        }
        state.completed = false
        return PreparedPreDownload(transfer: PreDownloadTransfer(state: state, cache: scope.cache,
            fetcher: settings.fetcher, disk: disk, hooks: hooks, maxConcurrentObjects: settings.maxConcurrentObjects, pipeline: settings.pipeline, deliveryWorkController: settings.deliveryWorkController),
            lease: scope.lease, lock: scope.lock)
    }

    private func preDownloadScope(_ game: GameDefinition, action: GameAction = .preDownload) async throws -> PreDownloadScope {
        try await operationGuard?.willOperate(on: game.id)
        try await store.waitForPipelineDrain()
        let lock = try acquireGameLock(game.id)
        let lease = try await store.acquireOperationLease(retainedGameLock: lock)
        guard let record = try await store.load(game.id) else { throw LauncherError.io("game is not installed") }
        try GameRecordRules.check(action, record: record, others: [])
        try locationProbe.requireAvailable(at: record.installPath)
        let fs = try ContainedFileSystem(root: record.installPath, fileOps: fileOps, expectedRootIdentity: record.installIdentity)
        let cache = try PreDownloadStore(fs: fs)
        try cache.finishDeletion()
        return PreDownloadScope(record: record, cache: cache, lease: lease, lock: lock)
    }

    private func discoverPreDownload(_ game: GameDefinition, record: GameRecord, branch: GameBranch) async throws -> PreDownloadPlan {
        guard let installed = record.installed else { throw LauncherError.io("game is not installed") }
        let config = try await api.config(biz: game.biz, gameID: game.requiredPublisherID)
        guard let enabled = config.reportedEnableLdiff else { throw LauncherError.transport("Pre-download configuration unavailable") }
        let full = try await api.build(branch)
        guard full.tag == branch.tag else { throw LauncherError.io("pre-download target changed") }
        let selected = try SophonPlanner.selectCategories(branch, build: full, voices: installed.voices)
        if !enabled {
            return try await chunkPreDownloadPlan(game, installation: record.installIdentity, installed: installed, full: full, selected: selected)
        }
        let patch = try await api.patchBuild(branch)
        guard patch.tag == full.tag, patch.buildID == full.buildID else { throw LauncherError.io("pre-download target changed") }
        var available: [String: PatchBuildCategory] = [:]
        for category in patch.categories {
            guard available.updateValue(category, forKey: category.id) == nil else { throw LauncherError.io("duplicate patch category") }
        }
        var categories: [PreDownloadCategory] = [], containers: [String: PreDownloadContainer] = [:]
        for full in selected {
            guard let category = available[full.id], category.region == game.region,
                category.matchingField == full.matchingField, category.diffCodec == .identity else { throw LauncherError.io("missing pre-download category") }
            let manifest = try await api.patchManifest(category).manifest
            var ids = Set<String>()
            for file in manifest.files {
                try Task.checkCancellation()
                guard let instruction = file.patches[installed.tag] else { continue }
                let id = SophonPlanner.patchContainerIdentity(id: instruction.containerID, digest: instruction.containerMD5)
                let url = try category.diffURL(id: instruction.containerID)
                var urls = [url]
                if let old = containers[id]?.object {
                    guard old.transferSize == instruction.containerSize, old.decodedDigest == instruction.containerMD5 else { throw LauncherError.io("conflicting pre-download container") }
                    urls = Array(Set(old.urls + urls)).sorted { $0.absoluteString < $1.absoluteString }
                }
                let object = ChunkObject(id: id, urls: Array(urls.prefix(InstallPlan.maximumURLsPerObject)), transferSize: instruction.containerSize,
                    transferDigest: instruction.containerMD5, decodedSize: instruction.containerSize, decodedDigest: instruction.containerMD5)
                containers[id] = PreDownloadContainer(rawID: instruction.containerID, object: object); ids.insert(id)
            }
            categories.append(PreDownloadCategory(id: category.id, matchingField: category.matchingField, containers: ids.sorted()))
        }
        return try PreDownloadPlan(edition: game.id, region: game.region, installation: record.installIdentity, sourceTag: installed.tag,
            targetTag: full.tag, buildID: full.buildID, patchID: patch.patchID, categories: categories, voices: installed.voices, containers: containers)
    }

    private func chunkPreDownloadPlan(_ game: GameDefinition, installation: FileSystemIdentity, installed: InstalledBuild,
        full: SophonBuild, selected: [BuildCategory]) async throws -> PreDownloadPlan {
        guard selected.allSatisfy({ $0.region == game.region }), installed.categories.allSatisfy({ $0.region == game.region }) else {
            throw LauncherError.io("pre-download region mismatch")
        }
        let target = try await planned(selected, game: game)
        let installedCategories = try await planned(installed.categories, game: game)
        let delta = try SophonPlanner.plan(id: SafeIdentifier("predownload"), target: target,
            installed: InstalledSnapshot(categories: installedCategories))
        // Local extents retain remote fallbacks for repair. Only primary chunk
        // extents contribute to the campaign size and transfer descriptors.
        let needed = InstallPlan.primaryObjectIDs(in: delta.files)
        let objects = delta.objects.filter { needed.contains($0.key) }.mapValues { PreDownloadContainer(rawID: $0.id, object: $0) }
        // A file shared with a base category survives voice removal. Only
        // paths owned exclusively by voice categories can invalidate local reuse.
        var sourceVoices: [SafeRelativePath: Set<String>] = [:]
        for entry in installedCategories where installed.voices.contains(entry.category.matchingField) {
            for file in entry.manifest.files { sourceVoices[file.path, default: []].insert(entry.category.matchingField) }
        }
        for entry in installedCategories where !installed.voices.contains(entry.category.matchingField) {
            for file in entry.manifest.files { sourceVoices.removeValue(forKey: file.path) }
        }
        let changed = Dictionary(uniqueKeysWithValues: delta.files.map { ($0.path, $0) })
        let categories = try target.map { entry in
            var ids = Set<String>(), ownerGroups = Set<Set<String>>()
            for file in entry.manifest.files {
                try Task.checkCancellation()
                if let task = changed[file.path] {
                    for extent in task.extents {
                        switch extent.source {
                        case .chunk(let id): ids.insert(id)
                        case .local(let source, _):
                            if let owners = sourceVoices[source] { ownerGroups.insert(owners) }
                        }
                    }
                } else if let owners = sourceVoices[file.path] {
                    ownerGroups.insert(owners) // The delta retains the existing whole file.
                }
            }
            return PreDownloadCategory(id: entry.category.id, matchingField: entry.category.matchingField, containers: ids.sorted(),
                localSourceOwnerGroups: ownerGroups.map { $0.sorted() })
        }
        return try PreDownloadPlan(edition: game.id, region: game.region, installation: installation, sourceTag: installed.tag,
            targetTag: full.tag, buildID: full.buildID, patchID: nil, kind: .chunks, categories: categories, voices: installed.voices, containers: objects)
    }
}

private struct PreDownloadScope: Sendable {
    let record: GameRecord
    let cache: PreDownloadStore
    let lease: GameOperationLease
    let lock: InstallLock
}

extension PreDownloadStore {
    func info(_ state: PreDownloadState?, installed: InstalledBuild, edition: String) throws -> PreDownloadInfo {
        guard let state else { return .unavailable }
        let plan = state.plan, valid = plan.edition == edition && plan.sourceTag == installed.tag
        var downloaded: Int64 = 0
        for id in state.verified {
            if let object = plan.containers[id]?.object, try fs.size(at: part(object)) == object.transferSize { downloaded = try SpaceBudget.adding(downloaded, object.transferSize) }
        }
        let total = try plan.bytes
        let ready = state.completed && downloaded == total && Set(plan.voices) == installed.voices
        return PreDownloadInfo(state: !valid || state.withdrawn ? .unavailable : ready ? .ready : .paused,
            version: plan.targetTag, bytes: try plan.bytes, downloaded: downloaded, planID: try plan.id, planDigest: state.planDigest, canDelete: true)
    }
}

private extension PreDownloadPlan {
    func matchesMain(edition: String, installed: InstalledBuild, main: GameBranch) -> Bool {
        self.edition == edition && sourceTag == installed.tag && targetTag == main.tag
    }
}
