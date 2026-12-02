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
        // The durable installed record still owns caches for later targets.
        // Completion reconciles their source after the record advances.
        guard saved.plan.targetTag == target.tag else { return nil }
        let adapter = PreDownloadObjectCache(cache: cache, plan: saved.plan, hooks: hooks)
        if saved.plan.kind == .chunks, plan.files.contains(where: { $0.recipe != nil }) {
            // Patch recipes can displace previously downloaded chunks. Keep those
            // parts until the installed record advances. For a mixed release the
            // engine still requests primary chunks for files without a recipe.
            return plan.files.contains(where: { $0.recipe == nil }) ? adapter : nil
        }
        let needed = saved.plan.kind == .chunks ? InstallPlan.primaryObjectIDs(in: plan.files) : Set(plan.files.compactMap { $0.recipe?.containerID })
        // A chunk plan is not evidence of replacement patch metadata: ldiff may
        // be disabled or discovery may have failed. Keep cache ownership until
        // durable completion rather than deleting it before space preflight.
        guard !needed.isEmpty else { return nil }
        let matching = Set(saved.plan.containers.compactMap { id, container -> String? in
            guard needed.contains(id), let target = plan.objects[id], target.matchesPreDownloadPayload(container.object) else { return nil }
            return id
        })
        let removed = Set(saved.plan.containers.keys).subtracting(matching)
        if !removed.isEmpty {
            saved.verified.subtract(removed); saved.completed = false; try cache.save(saved)
            for id in removed {
                let object = saved.plan.containers[id]!.object
                try cache.fs.removeFile(at: cache.part(object))
                if saved.plan.kind == .chunks { try cache.fs.removeFile(at: cache.transferPart(object)) }
            }
        }
        guard !matching.isEmpty else { return nil }
        return adapter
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
                    state.verified.remove(object.id); state.completed = false; try cache.save(state)
                }
                try cache.fs.removeFile(at: source)
                return false
            }
            if plan.kind == .patch, var state = try cache.load() {
                state.verified.remove(object.id); state.completed = false; try cache.save(state)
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
