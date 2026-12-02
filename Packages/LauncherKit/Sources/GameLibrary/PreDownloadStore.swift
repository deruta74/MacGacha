// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore
import DownloadEngine

/// Caller owns the operation lease and drained game exclusion for every mutation.
struct PreDownloadStore: Sendable {
    static let maximumBytes = InstallPlan.maximumEncodedBytes
    static let directory = try! SafeRelativePath(".macgacha-predownload")
    static let statePath = try! SafeRelativePath(".macgacha-predownload/state.json")
    private static let deleting = try! SafeRelativePath(".macgacha-predownload/deleting")
    static let objects = try! SafeRelativePath(".macgacha-predownload/objects")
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
        do { return try readState() }
        catch LauncherError.unsafePath { throw LauncherError.journalCorrupt("invalid pre-download path") }
        catch LauncherError.fileTooLarge { throw LauncherError.journalCorrupt("oversized pre-download state") }
    }

    /// Only callers holding the mutation lease may discard a malformed cache.
    func loadOrRetireInvalid() throws -> PreDownloadState? {
        try finishDeletion()
        do { return try load() }
        catch LauncherError.journalCorrupt { try remove(); return nil }
    }

    private func readState() throws -> PreDownloadState? {
        if try fs.size(at: Self.deleting) != nil { return nil }
        guard try fs.itemType(at: Self.statePath) != nil else { return nil }
        var state: PreDownloadState
        let bytes = try fs.readFile(at: Self.statePath, maxBytes: Self.maximumBytes)
        do {
            state = try JSONDecoder().decode(PreDownloadState.self, from: bytes)
            try state.validate(checkReceipts: state.plan.kind == .patch)
        } catch { throw LauncherError.journalCorrupt("invalid pre-download state") }
        guard state.plan.installation == (try fs.rootIdentity()) else { throw LauncherError.journalCorrupt("pre-download installation changed") }
        // Unknown siblings can remain after replacement. Probe the exact saved
        // paths without walking the cache or trusting a nonregular payload.
        if let type = try fs.itemType(at: Self.objects), type != .directory {
            throw LauncherError.journalCorrupt("invalid pre-download object directory")
        }
        var completeChunks = Set<String>()
        for entry in state.plan.containers.values {
            let size = try fs.size(at: part(entry.object), requiringSingleLink: true)
            if state.plan.kind == .chunks {
                _ = try fs.size(at: transferPart(entry.object), requiringSingleLink: true)
                if size == entry.object.transferSize { completeChunks.insert(entry.object.id) }
            }
        }
        if state.plan.kind == .chunks {
            state.verified = completeChunks
            state.completed = state.completed && completeChunks.count == state.plan.containers.count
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
        var state = try replacementState(plan, from: load())
        updating(&state)
        try publishReplacement(state)
        return state
    }

    private func replacementState(_ plan: PreDownloadPlan, from old: PreDownloadState?) throws -> PreDownloadState {
        var state = try PreDownloadState(plan: plan)
        if let old, old.plan.edition == plan.edition, old.plan.sourceTag == plan.sourceTag, old.plan.kind == plan.kind,
            old.plan.targetTag == plan.targetTag || plan.kind == .chunks {
            state.verified = Set(old.verified.filter { id in
                guard let a = old.plan.containers[id]?.object, let b = plan.containers[id]?.object else { return false }
                return a.transferDigest == b.transferDigest && a.matchesPreDownloadPayload(b)
            })
            state.completed = old.completed && state.verified == Set(plan.containers.keys)
        }
        return state
    }

    /// A changed optional wire checksum selects a different receipt filename.
    /// Keep the published source intact until the new plan commits.
    func prepareReplacement(_ plan: PreDownloadPlan, from old: PreDownloadState?) async throws -> PreDownloadState {
        try await BlockingIO.run {
            var state = try replacementState(plan, from: old)
            guard let old, old.plan.kind == .chunks, plan.kind == .chunks,
                old.plan.edition == plan.edition, old.plan.sourceTag == plan.sourceTag else { return state }
            for id in old.verified where !state.verified.contains(id) {
                try Task.checkCancellation()
                guard let source = old.plan.containers[id]?.object, let target = plan.containers[id]?.object,
                    source.matchesPreDownloadPayload(target), source.transferDigest != target.transferDigest else { continue }
                let destination = try part(target)
                if try fs.size(at: destination, requiringSingleLink: true) != nil {
                    // Interrupted publication may have already prepared the new receipt.
                    if try await ChunkFetcher.verifiedPart(target, fs: fs, part: destination) {
                        state.verified.insert(id)
                        continue
                    }
                    try fs.removeFile(at: destination)
                }
                let partial = try transferPart(target)
                if try fs.size(at: partial, requiringSingleLink: true) != nil { try fs.removeFile(at: partial) }
                _ = try fs.copyRegularFile(at: part(source), to: partial, in: fs, maxBytes: target.transferSize, preferClone: true)
                if try await ChunkFetcher.verifiedPart(target, fs: fs, part: partial) {
                    try fs.fullSync(at: partial)
                    try fs.rename(from: partial, to: destination)
                    state.verified.insert(id)
                } else { try fs.removeFile(at: partial) }
            }
            state.completed = old.completed && state.verified.count == plan.containers.count
            return state
        }
    }

    func publishReplacement(_ state: PreDownloadState) throws {
        // Publication precedes pruning: a crash leaves harmless extra parts,
        // never a resumable plan whose required parts were removed first.
        try save(state)
        try pruneUnreferencedParts(state)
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
        guard let type = try fs.itemType(at: Self.directory, allowingLeafSymlink: true) else { return }
        if type == .directory {
            // Retire resumability durably first. A missing state also identifies
            // interrupted deletion, including stores with a malformed tombstone.
            try fs.removeOwnedItem(at: Self.statePath)
        }
        try fs.removeOwnedItem(at: Self.directory)
    }
    func finishDeletion() throws {
        guard let type = try fs.itemType(at: Self.directory, allowingLeafSymlink: true) else { return }
        if try type != .directory || fs.itemType(at: Self.deleting, allowingLeafSymlink: true) != nil
            || fs.itemType(at: Self.statePath, allowingLeafSymlink: true) != .regularFile { try remove() }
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
