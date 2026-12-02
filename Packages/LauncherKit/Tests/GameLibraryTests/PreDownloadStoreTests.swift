// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import Synchronization
import Testing
import LauncherCore
@testable import DownloadEngine
import Sophon
import TestSupport
@testable import GameLibrary

@Suite struct PreDownloadStoreTests {
    @Test func adoptionMovesTheSamePayloadInodeAndHashesOnce() async throws {
        let root = try TempDir(), fs = try ContainedFileSystem(root: root.url), cache = try PreDownloadStore(fs: fs), future = try cachePlan(fs: fs)
        var state = try cache.replace(future)
        let object = try #require(future.containers.values.first).object
        try fs.writeAtomically(Data("cache".utf8), to: cache.part(object))
        state.verified.insert(object.id); state.completed = true; try cache.save(state)
        let identity = try fs.regularFileIdentity(at: cache.part(object)), hashes = Mutex(0)
        let file = FileTask(path: try SafeRelativePath("file"), size: 5, digest: object.decodedDigest,
            extents: [Extent(source: .chunk(id: object.id), fileOffset: 0, length: 5, digest: object.decodedDigest)],
            recipe: .copy(container: object.id, offset: 0, length: 5))
        let plan = InstallPlan(id: try SafeIdentifier("adoption"), objects: [object.id: object], files: [file])
        let source = InstalledBuild(tag: "1.0", buildID: "source", categories: [], voices: [])
        let target = InstalledBuild(tag: "2.0", buildID: "promoted", categories: [], voices: [])
        let record = GameRecord(installPath: root.url, ownership: .created, executable: file.path, installed: source, installIdentity: try fs.rootIdentity())
        let adapter = try #require(try PreDownloadObjectCache.prepare(edition: "genshin", record: record, target: target, plan: plan, fs: fs, hooks: .none))
        let destination = try StagingLayout(id: plan.id).object(object)
        let adopted = try await OperationWork.$objectHashObserver.withValue({ _ in hashes.withLock { $0 += 1 } }) {
            try await adapter.adopt(object, to: destination, fs: fs)
        }
        #expect(adopted && hashes.withLock { $0 } == 1)
        #expect(try fs.regularFileIdentity(at: destination) == identity)
        #expect(try fs.size(at: cache.part(object)) == nil)
    }

    @Test(arguments: [false, true]) func releasedSubsetPrunesOnceWithoutRepublishingOnResume(chunk: Bool) throws {
        let temp = try TempDir(), ops = CacheFileOps(), fs = try ContainedFileSystem(root: temp.url, fileOps: ops)
        let cache = try PreDownloadStore(fs: fs)
        let base = try cachePlan(fs: fs, rawID: "keep", chunk: chunk)
        let keep = try #require(base.containers.values.first?.object)
        let drop = try cachePlan(fs: fs, rawID: "drop", chunk: chunk)
        let removed = try #require(drop.containers.values.first?.object)
        let objects = base.containers.merging(drop.containers) { first, _ in first }
        let full = try PreDownloadPlan(edition: base.edition, region: base.region, installation: base.installation,
            sourceTag: base.sourceTag, targetTag: base.targetTag, buildID: base.buildID, patchID: base.patchID, kind: base.kind,
            categories: [PreDownloadCategory(id: "game", matchingField: "game", containers: objects.keys.sorted())], voices: [], containers: objects)
        var state = try cache.replace(full)
        let bytes = Data("cache".utf8)
        for object in [keep, removed] {
            try fs.writeAtomically(chunk ? rawZstd(bytes) : bytes, to: cache.part(object))
            if chunk { try fs.writeAtomically(Data([1]), to: cache.transferPart(object)) }
        }
        state.verified = Set(objects.keys); state.completed = !chunk; try cache.save(state)
        let file = FileTask(path: try SafeRelativePath("file"), size: 5, digest: keep.decodedDigest,
            extents: [Extent(source: .chunk(id: keep.id), fileOffset: 0, length: 5, digest: keep.decodedDigest)],
            recipe: chunk ? nil : .copy(container: keep.id, offset: 0, length: 5))
        let released = InstallPlan(id: try SafeIdentifier("released"), objects: [keep.id: keep], files: [file])
        let target = InstalledBuild(tag: full.targetTag, buildID: "release", categories: [], voices: [])
        let record = GameRecord(installPath: temp.url, ownership: .created, executable: file.path,
            installed: InstalledBuild(tag: full.sourceTag, buildID: "source", categories: [], voices: []), installIdentity: full.installation)
        let directory = try #require(try fs.pinDirectoryIfPresent(at: PreDownloadStore.objects))
        let inode = try directory.rootIdentity().inode
        ops.observedDirectory.withLock { $0 = inode }
        for attempt in 0..<2 {
            ops.counts.withLock { $0 = (0, 0) }
            #expect(try PreDownloadObjectCache.prepare(edition: full.edition, record: record, target: target,
                plan: released, fs: fs, hooks: .none) != nil)
            let counts = ops.counts.withLock { $0 }
            #expect(counts.syncs == 1)
            #expect(counts.publications == (!chunk && attempt == 0 ? 1 : 0))
            let saved = try #require(try cache.load())
            #expect(!saved.completed && saved.verified == [keep.id])
            #expect(try fs.size(at: cache.part(removed)) == nil)
            #expect(try fs.size(at: cache.transferPart(removed)) == nil)
            if chunk { #expect(try fs.size(at: cache.transferPart(keep)) == 1) }
        }
    }

    @Test func voiceSourceEncodingPreservesOlderDescriptorsAndCanonicalizesGroups() throws {
        let legacyJSON = Data(#"{"id":"game","matchingField":"game","containers":[],"localSourceVoices":["en-us","ja-jp"]}"#.utf8)
        var legacy = try JSONDecoder().decode(PreDownloadCategory.self, from: legacyJSON)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let canonical = try JSONSerialization.data(withJSONObject: JSONSerialization.jsonObject(with: legacyJSON), options: [.sortedKeys])
        #expect(try encoder.encode(legacy) == canonical)
        let survives = legacy.retainSourceOwners(in: ["en-us"])
        #expect(!survives)
        #expect(legacy.localSourceVoices == ["en-us"])
        let groups = [["ja-jp", "en-us"], ["en-us"], ["en-us", "ja-jp"]]
        #expect(PreDownloadCategory.canonicalGroups(groups) == [["en-us"], ["en-us", "ja-jp"]])
    }

    @Test(arguments: [false, true]) func onlyPatchReceiptsAreListedInSavedState(chunk: Bool) throws {
        let root = try TempDir(), fs = try ContainedFileSystem(root: root.url), store = try PreDownloadStore(fs: fs)
        let plan = try cachePlan(fs: fs, chunk: chunk), object = try #require(plan.containers.values.first?.object)
        var state = try store.replace(plan)
        let payload = chunk ? rawZstd(Data("cache".utf8)) : Data("cache".utf8)
        try fs.writeAtomically(payload, to: store.part(object))
        state.verified.insert(object.id)
        for completed in [false, true] {
            state.completed = completed
            try store.save(state)
            let bytes = try fs.readFile(at: PreDownloadStore.statePath, maxBytes: PreDownloadStore.maximumBytes)
            var json = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            #expect(json["verified"] as? [String] == (chunk ? nil : [object.id]))
            #expect(try store.load() == state)
            if chunk {
                json["verified"] = [object.id] // Legacy states serialized chunk receipts.
                try fs.writeAtomically(JSONSerialization.data(withJSONObject: json), to: PreDownloadStore.statePath)
                #expect(try store.load() == state)
            }
        }
        try fs.removeFile(at: store.part(object))
        if chunk {
            let loaded = try #require(try store.load())
            #expect(loaded.verified.isEmpty && !loaded.completed)
        }
    }

    @Test func descriptorIdentityIsCanonicalAndChangesWithSelectors() throws {
        let root = try TempDir(), fs = try ContainedFileSystem(root: root.url)
        let a = try cachePlan(fs: fs), b = try cachePlan(fs: fs, build: "promoted")
        // These are the exact keys hashed by releases that predate chunk plans.
        let legacy = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(a)) as? [String: Any])
        #expect(Set(legacy.keys) == ["edition", "region", "installation", "sourceTag", "targetTag", "buildID",
            "patchID", "categories", "voices", "containers"])
        let roundTrip = try JSONDecoder().decode(PreDownloadPlan.self, from: JSONEncoder().encode(a))
        try roundTrip.validate()
        #expect(try a.id == roundTrip.id)
        #expect(try a.digest != b.digest)
        #expect(a.containers.keys == b.containers.keys)
    }

    @Test func storeReplacementPublishesVerifiedChunkUnderNewChecksum() throws {
        let root = try TempDir(), fs = try ContainedFileSystem(root: root.url), store = try PreDownloadStore(fs: fs)
        let old = try cachePlan(fs: fs, chunk: true, includeTransferMD5: false)
        let oldObject = try #require(old.containers["raw"]?.object)
        var state = try store.replace(old)
        let payload = rawZstd(Data("cache".utf8))
        try fs.writeAtomically(payload, to: store.part(oldObject))
        state.verified.insert("raw"); state.completed = true; try store.save(state)

        let next = try cachePlan(fs: fs, target: "3.0", chunk: true)
        let nextObject = try #require(next.containers["raw"]?.object)
        let replacement = try store.replace(next)
        #expect(replacement.completed && replacement.verified == ["raw"])
        #expect(try store.load() == replacement)
        #expect(try fs.readFile(at: store.part(nextObject), maxBytes: payload.count) == payload)
        #expect(try fs.size(at: store.part(oldObject)) == nil)
    }

    @Test func statePublicationReplacementAndDeletionAreContained() throws {
        let root = try TempDir(), fs = try ContainedFileSystem(root: root.url), plan = try cachePlan(fs: fs)
        let store = try PreDownloadStore(fs: fs)
        var state = try store.replace(plan)
        let object = try #require(plan.containers.values.first).object
        try fs.writeAtomically(Data("cache".utf8), to: store.part(object))
        state.verified.insert(object.id); state.completed = true; try store.save(state)
        #expect(try store.load() == state)
        let replacement = try cachePlan(fs: fs, build: "promoted")
        let next = try store.replace(replacement)
        #expect(next.verified == [object.id])
        #expect(try fs.readFile(at: store.part(object), maxBytes: 5) == Data("cache".utf8))
        try fs.writeAtomically(Data("user".utf8), to: SafeRelativePath("game.bin"))
        try store.remove()
        #expect(try store.load() == nil)
        #expect(try fs.readFile(at: SafeRelativePath("game.bin"), maxBytes: 4) == Data("user".utf8))
    }

    @Test func copiedStoreCannotBindToAnotherInstallation() throws {
        let a = try TempDir(), b = try TempDir(), fs = try ContainedFileSystem(root: a.url), other = try ContainedFileSystem(root: b.url)
        let store = try PreDownloadStore(fs: fs); _ = try store.replace(cachePlan(fs: fs))
        try other.writeAtomically(fs.readFile(at: PreDownloadStore.statePath, maxBytes: PreDownloadStore.maximumBytes), to: PreDownloadStore.statePath)
        #expect(throws: LauncherError.self) { try PreDownloadStore(fs: other).load() }
    }

    @Test(arguments: [false, true]) func staleInstalledIdentityPrunesStore(changedEdition: Bool) throws {
        let root = try TempDir(), fs = try ContainedFileSystem(root: root.url), cache = try PreDownloadStore(fs: fs)
        _ = try cache.replace(cachePlan(fs: fs))
        let installed = InstalledBuild(tag: changedEdition ? "1.0" : "2.0", buildID: "build", categories: [], voices: [])
        try cache.reconcileInstalled(edition: changedEdition ? "hkrpg" : "genshin", installed: installed)
        #expect(try fs.itemType(at: PreDownloadStore.directory) == nil)
    }

    @Test func removingVoiceKeepsContainerSharedWithGame() throws {
        let root = try TempDir(), fs = try ContainedFileSystem(root: root.url), cache = try PreDownloadStore(fs: fs)
        let base = try cachePlan(fs: fs), id = try #require(base.containers.keys.first)
        let plan = try PreDownloadPlan(edition: base.edition, region: base.region, installation: base.installation,
            sourceTag: base.sourceTag, targetTag: base.targetTag, buildID: base.buildID, patchID: base.patchID,
            categories: base.categories + [PreDownloadCategory(id: "voice", matchingField: "en-us", containers: [id])],
            voices: ["en-us"], containers: base.containers)
        var state = try cache.replace(plan)
        let object = try #require(plan.containers[id]?.object)
        try fs.writeAtomically(Data("cache".utf8), to: cache.part(object))
        state.verified.insert(id); state.completed = true; state.withdrawn = true; try cache.save(state)
        try cache.reconcileInstalled(edition: "genshin", installed: InstalledBuild(tag: "1.0", buildID: "source", categories: [], voices: []))
        let pruned = try #require(try cache.load())
        #expect(pruned.plan.categories == base.categories && pruned.plan.voices.isEmpty)
        #expect(pruned.verified == [id] && pruned.completed && pruned.withdrawn)
        #expect(try fs.readFile(at: cache.part(object), maxBytes: 5) == Data("cache".utf8))
    }

    @Test func reconciliationFinishesInterruptedPruneAndStateLessDeletion() throws {
        let root = try TempDir(), fs = try ContainedFileSystem(root: root.url), cache = try PreDownloadStore(fs: fs)
        _ = try cache.replace(cachePlan(fs: fs))
        let orphan = try SafeRelativePath(".macgacha-predownload/objects/orphan.part")
        try fs.writeAtomically(Data([1]), to: orphan)
        try cache.reconcileInstalled(edition: "genshin", installed: InstalledBuild(tag: "1.0", buildID: "source", categories: [], voices: []))
        #expect(try fs.size(at: orphan) == nil)
        // State is durably removed before recursive deletion. Recovery must
        // finish even if the recursive walk already unlinked its tombstone.
        try fs.removeFile(at: PreDownloadStore.statePath)
        try cache.finishDeletion()
        #expect(try fs.itemType(at: PreDownloadStore.directory) == nil)
    }

    @Test func unsafeDescriptorAndOrphanReceiptAreRejected() throws {
        let root = try TempDir(), fs = try ContainedFileSystem(root: root.url), plan = try cachePlan(fs: fs)
        var data = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(plan)) as? [String: Any])
        var containers = try #require(data["containers"] as? [String: [String: Any]])
        let id = try #require(containers.keys.first)
        var entry = try #require(containers[id]), object = try #require(entry["object"] as? [String: Any])
        object["urls"] = ["https://evil.test/container"]; entry["object"] = object; containers[id] = entry; data["containers"] = containers
        let bad = try JSONDecoder().decode(PreDownloadPlan.self, from: JSONSerialization.data(withJSONObject: data))
        #expect(throws: LauncherError.self) { try bad.validate() }
        var state = try PreDownloadState(plan: plan); state.verified.insert("orphan")
        #expect(throws: LauncherError.self) { try PreDownloadStore(fs: fs).save(state) }
    }

    @Test(arguments: [false, true]) func interruptedCleanupRetainsRecoverablePublication(deleting: Bool) throws {
        let root = try TempDir(), fault = CacheFileOps(), fs = try ContainedFileSystem(root: root.url, fileOps: fault)
        let store = try PreDownloadStore(fs: fs), old = try cachePlan(fs: fs)
        _ = try store.replace(old)
        let object = try #require(old.containers.values.first).object
        try fs.writeAtomically(Data("cache".utf8), to: store.part(object))
        fault.armed.withLock { $0 = true }
        let next = try cachePlan(fs: fs, rawID: "replacement")
        #expect(throws: LauncherError.io("cache unlink interrupted")) {
            if deleting { try store.remove() } else { _ = try store.replace(next) }
        }
        if deleting { #expect(try store.load() == nil); try store.finishDeletion() }
        else {
            #expect(try store.load()?.plan == next)
            _ = try store.replace(next)
        }
        #expect(try fs.size(at: store.part(object)) == nil)
    }
}

func cacheDigest(_ data: Data) -> Digest { var h = StreamingHasher(.md5); h.update(data); return h.finalize() }
func cachePlan(fs: ContainedFileSystem, build: String = "future", target: String = "2.0", rawID: String = "raw", chunk: Bool = false, includeTransferMD5: Bool = true) throws -> PreDownloadPlan {
    let data = Data("cache".utf8), digest = cacheDigest(data)
    let encoded = chunk ? rawZstd(data) : data
    let id = chunk ? rawID : SophonPlanner.patchContainerIdentity(id: rawID, digest: digest)
    let object = ChunkObject(id: id, urls: [URL(string: "https://cdn.hoyoverse.com/raw")!], transferSize: Int64(encoded.count),
        transferDigest: includeTransferMD5 ? cacheDigest(encoded) : nil, decodedSize: Int64(data.count), decodedDigest: digest, codec: chunk ? .zstd : .identity)
    return try PreDownloadPlan(edition: "genshin", region: .global, installation: fs.rootIdentity(), sourceTag: "1.0", targetTag: target,
        buildID: build, patchID: chunk ? nil : "patch", kind: chunk ? .chunks : .patch, categories: [PreDownloadCategory(id: "game", matchingField: "game", containers: [id])], voices: [],
        containers: [id: PreDownloadContainer(rawID: rawID, object: object)])
}

private final class CacheFileOps: FileOps, Sendable {
    let observedDirectory = Mutex<UInt64?>(nil)
    let counts = Mutex((syncs: 0, publications: 0))
    let armed = Mutex(false)
    let base = SystemFileOps()
    func write(_ descriptor: Int32, bytes: UnsafeRawBufferPointer) throws -> Int { try base.write(descriptor, bytes: bytes) }
    func synchronize(_ descriptor: Int32, durable: Bool) throws {
        var info = stat()
        if fstat(descriptor, &info) == 0, observedDirectory.withLock({ $0 == info.st_ino }) {
            counts.withLock { $0.syncs += 1 }
        }
        try base.synchronize(descriptor, durable: durable)
    }
    func rename(from source: String, in sourceDirectory: Int32, to destination: String, in destinationDirectory: Int32, exclusive: Bool) throws {
        if destination == "state.json" { counts.withLock { $0.publications += 1 } }
        try base.rename(from: source, in: sourceDirectory, to: destination, in: destinationDirectory, exclusive: exclusive)
    }
    func unlink(_ name: String, in directory: Int32, isDirectory: Bool) throws {
        if name.hasSuffix(".part"), armed.withLock({ value in let fail = value; value = false; return fail }) {
            throw LauncherError.io("cache unlink interrupted")
        }
        try base.unlink(name, in: directory, isDirectory: isDirectory)
    }
}
