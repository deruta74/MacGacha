// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore
import DownloadEngine

/// Caller owns the operation lease and drained game exclusion for every mutation.
struct PreDownloadStore: Sendable {
    static let maximumBytes = 64 << 20
    static let directory = try! SafeRelativePath(".macgacha-predownload")
    static let statePath = try! SafeRelativePath(".macgacha-predownload/state.json")
    private static let deleting = try! SafeRelativePath(".macgacha-predownload/deleting")
    private static let objects = try! SafeRelativePath(".macgacha-predownload/objects")
    let fs: ContainedFileSystem
    init(fs: ContainedFileSystem) throws { self.fs = try fs.pinRoot() }
    func part(_ object: ChunkObject) throws -> SafeRelativePath {
        var name = object.partFileName
        if object.codec == .zstd {
            // A publisher can reuse an opaque ID. Bind complete and partial files to
            // the exact payload, independently of URL, campaign and build identifiers.
            name += ".\(object.decodedDigest.hex).\(object.decodedSize).\(object.transferSize).\(object.transferDigest?.hex ?? "decoded").verified"
        }
        return try SafeRelativePath(".macgacha-predownload/objects/\(name)")
    }

    func transferPart(_ object: ChunkObject) throws -> SafeRelativePath {
        let final = try part(object)
        return object.codec == .zstd ? try SafeRelativePath(final.description + ".partial") : final
    }

    func load() throws -> PreDownloadState? {
        if try fs.size(at: Self.deleting) != nil { return nil }
        guard try fs.itemType(at: Self.statePath) != nil else { return nil }
        var state: PreDownloadState
        do { state = try JSONDecoder().decode(PreDownloadState.self, from: fs.readFile(at: Self.statePath, maxBytes: Self.maximumBytes)) }
        catch { throw LauncherError.journalCorrupt("invalid pre-download state") }
        try state.validate()
        guard state.plan.installation == (try fs.rootIdentity()) else { throw LauncherError.journalCorrupt("pre-download installation changed") }
        if state.plan.kind == .chunks {
            // Probe only the saved descriptors. Interrupted replacement can leave
            // unrelated files, and a campaign can exceed the general walk limit.
            state.verified = try Set(state.plan.containers.values.compactMap { entry in
                try fs.size(at: part(entry.object)) == entry.object.transferSize ? entry.object.id : nil
            })
            state.completed = state.completed && state.verified.count == state.plan.containers.count
        }
        return state
    }
    func save(_ state: PreDownloadState) throws {
        try state.validate()
        guard state.plan.installation == (try fs.rootIdentity()) else { throw LauncherError.journalCorrupt("pre-download installation changed") }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(state)
        guard data.count <= Self.maximumBytes else { throw LauncherError.io("pre-download state size limit") }
        try fs.createDirectoryDurably(at: Self.objects)
        try fs.writeAtomically(data, to: Self.statePath)
    }
    @discardableResult func replace(_ plan: PreDownloadPlan, updating: (inout PreDownloadState) -> Void = { _ in }) throws -> PreDownloadState {
        if try fs.size(at: Self.deleting) != nil { try remove() }
        let old = try load()
        var state = try PreDownloadState(plan: plan)
        if let old, old.plan.edition == plan.edition, old.plan.sourceTag == plan.sourceTag, old.plan.targetTag == plan.targetTag {
            state.verified = Set(old.verified.filter { id in
                guard let a = old.plan.containers[id]?.object, let b = plan.containers[id]?.object else { return false }
                return a.transferDigest == b.transferDigest && a.matchesPreDownloadPayload(b)
            })
            state.completed = old.completed && state.verified == Set(plan.containers.keys)
        }
        updating(&state)
        // Publication precedes pruning: a crash leaves harmless extra parts,
        // never a resumable plan whose required parts were removed first.
        try save(state)
        try pruneUnreferencedParts(state)
        return state
    }
    func pruneUnreferencedParts(_ state: PreDownloadState) throws {
        var keep = Set<String>()
        for entry in state.plan.containers.values {
            try keep.insert(part(entry.object).components.last!)
            if state.plan.kind == .chunks { try keep.insert(transferPart(entry.object).components.last!) }
        }
        try fs.pruneFlatDirectory(at: Self.objects, keeping: keep)
    }
    func remove() throws {
        guard try fs.itemType(at: Self.directory) != nil else { return }
        try fs.writeAtomically(Data([1]), to: Self.deleting)
        // Retire resumability durably before an unordered recursive walk can
        // unlink the tombstone. Absence of state also identifies partial cleanup.
        try fs.removeFile(at: Self.statePath)
        if try fs.itemType(at: Self.objects, allowingLeafSymlink: true) == .directory {
            try fs.pruneFlatDirectory(at: Self.objects, keeping: [])
        }
        try fs.removeItem(at: Self.directory)
        try fs.synchronizeParentDirectory(of: Self.directory)
    }
    func finishDeletion() throws {
        if try fs.size(at: Self.deleting) != nil ||
            (fs.itemType(at: Self.directory) != nil && fs.itemType(at: Self.statePath) == nil) { try remove() }
    }
}

extension ChunkObject {
    func matchesPreDownloadPayload(_ other: Self) -> Bool {
        // Promotion can add a compressed checksum to an existing decoded MD5.
        // Adoption always verifies the released descriptor before crediting bytes.
        if let a = transferDigest, let b = other.transferDigest, a != b { return false }
        return id == other.id && codec == other.codec && transferSize == other.transferSize
            && decodedSize == other.decodedSize && decodedDigest == other.decodedDigest
    }
}
