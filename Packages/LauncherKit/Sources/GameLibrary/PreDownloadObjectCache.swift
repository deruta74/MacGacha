// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore
import DownloadEngine

struct PreDownloadObjectCache: InstallObjectCache {
    let cache: PreDownloadStore
    let plan: PreDownloadPlan
    let hooks: CrashHooks

    static func prepare(edition: String, record: GameRecord, target: InstalledBuild, plan: InstallPlan,
        fs: ContainedFileSystem, hooks: CrashHooks) throws -> PreDownloadObjectCache? {
        let cache = try PreDownloadStore(fs: fs)
        guard var saved = try cache.loadOrRetireInvalid() else { return nil }
        guard saved.plan.edition == edition, saved.plan.sourceTag == record.installed?.tag else { try cache.remove(); return nil }
        let adapter = PreDownloadObjectCache(cache: cache, plan: saved.plan, hooks: hooks)
        let selection = adapter.releaseSelection(for: target, released: plan)
        if let ids = selection.retained, ids.count < saved.plan.containers.count,
            saved.completed || (saved.plan.kind == .patch && !saved.verified.isSubset(of: ids)) {
            saved.verified.formIntersection(ids)
            saved.completed = false
            try cache.updateReceipts(saved)
        }
        // Finish interrupted publication before any free-space probe, including
        // when the pending operation leaves the entire future campaign intact.
        try cache.pruneUnreferencedParts(saved, keeping: selection.retained)
        return selection.canAdopt ? adapter : nil
    }

    /// A nil subset retains all saved descriptors until the installed record advances.
    private func releaseSelection(for target: InstalledBuild, released: InstallPlan) -> (retained: Set<String>?, canAdopt: Bool) {
        guard plan.targetTag == target.tag else { return (nil, false) }
        if plan.kind == .chunks, released.files.contains(where: { $0.recipe != nil }) {
            // Keep chunks displaced by patch recipes. Mixed releases can still
            // adopt the primary chunks of files without recipes.
            return (nil, released.files.contains(where: { $0.recipe == nil }))
        }
        let needed = plan.kind == .chunks ? InstallPlan.primaryObjectIDs(in: released.files) : Set(released.files.compactMap { $0.recipe?.containerID })
        // An all-chunk fallback cannot establish that saved patch metadata is obsolete.
        guard !needed.isEmpty else { return (nil, false) }
        let matching = Set(needed.filter { id in
            guard let cached = plan.containers[id]?.object, let object = released.objects[id] else { return false }
            return object.matchesPreDownloadPayload(cached)
        })
        return (matching, !matching.isEmpty)
    }

    func adopt(_ object: ChunkObject, to destination: SafeRelativePath, fs: ContainedFileSystem) async throws -> Bool {
        guard let cached = plan.containers[object.id]?.object, cached.matchesPreDownloadPayload(object) else { return false }
        return try await BlockingIO.run {
            guard try fs.rootIdentity() == plan.installation else { return false }
            let source = try cache.part(cached)
            // A previous process can die after the move and before its engine
            // receipt. This owned staging destination is still verified once.
            if try fs.size(at: destination) == object.transferSize,
                try await ChunkFetcher.verifiedPart(object, fs: fs, part: destination) { return true }
            guard try cache.fs.size(at: source) == object.transferSize else { return false }
            guard try await ChunkFetcher.verifiedPart(object, fs: cache.fs, part: source) else {
                if plan.kind == .patch, var state = try cache.load() {
                    state.verified.remove(object.id); state.completed = false; try cache.updateReceipts(state)
                }
                try cache.fs.removeFile(at: source)
                return false
            }
            if plan.kind == .patch, var state = try cache.load() {
                state.verified.remove(object.id); state.completed = false; try cache.updateReceipts(state)
            }
            // Both locations are inside the same pinned installation. Rename
            // preserves the payload allocation; live free-space probes count it.
            try fs.rename(from: source, to: destination)
            try fs.fullSync(at: destination)
            hooks.reach(.afterPreDownloadContainerMoved)
            return true
        }
    }
}

extension PreDownloadStore {
    func reconcileInstalled(edition: String, installed: InstalledBuild) throws {
        guard let state = try loadOrRetireInvalid() else { return }
        guard state.plan.edition == edition, state.plan.sourceTag == installed.tag else { try remove(); return }
        try pruneUnreferencedParts(state)
        let known = Set(GameDefinition.find(edition)?.voices.map(\.code) ?? [])
        var categories = state.plan.categories.filter { !known.contains($0.matchingField) || installed.voices.contains($0.matchingField) }
        let needed = Set(categories.flatMap(\.containers))
        let voices = Set(state.plan.voices).intersection(installed.voices)
        guard categories != state.plan.categories || voices != Set(state.plan.voices) else { return }
        let old = state.plan
        var needsDiscovery = false
        if old.kind == .chunks && voices.count < old.voices.count {
            for index in categories.indices {
                if !categories[index].retainSourceOwners(in: voices) { needsDiscovery = true }
            }
        }
        let plan = try PreDownloadPlan(edition: old.edition, region: old.region, installation: old.installation, sourceTag: old.sourceTag,
            targetTag: old.targetTag, buildID: old.buildID, patchID: old.patchID, kind: old.kind, categories: categories, voices: voices,
            containers: old.containers.filter { needed.contains($0.key) })
        try replace(plan) { next in
            next.withdrawn = state.withdrawn || needsDiscovery
            if needsDiscovery { next.completed = false }
        }
    }
}
