// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore
import Synchronization

/// Blocking I/O for a single recording owner. Call on BlockingIO or a dedicated queue.
/// Recovery may finalize only after the owner has stopped writing.
package final class RecordingLog: Sendable {
    package enum Failure: Error, Equatable { case writeFailed }

    private static let blockBytes = 64 << 10
    let headIdentity: ContainedFileSystem.OwnedFileIdentity
    private let files: Files
    private let limits: Limits
    private let state: Mutex<Writer>

    private struct Limits: Codable {
        let head: Int64
        let tail: Int64
        let segment: Int64

        var valid: Bool {
            head >= 0 && tail >= 0 && segment > 0 && tail / segment <= 4096
        }
    }

    private struct Writer {
        var file: ContainedFileSystem.OwnedRegularFile?
        var headWritten: Int64 = 0
        var tailWritten: Int64 = 0
        var oldestSegment: Int64 = 1
        var stopped = false
        var writeFailure: Failure?

        mutating func takeWriteFailure() -> Failure? {
            defer { writeFailure = nil }
            return writeFailure
        }
    }

    private struct Merge: Codable {
        let head: Int64
        let tailStart: Int64
    }

    private struct Journal: Codable {
        let limits: Limits
        let identity: ContainedFileSystem.OwnedFileIdentity
        var merge: Merge?
        var complete = false
    }

    package init(fs: ContainedFileSystem, name: SafeRelativePath, headBytes: Int, tailBytes: Int,
        segmentBytes: Int = 32 << 20) throws {
        let files = try Files(fs: fs, name: name)
        let limits = Limits(head: Int64(headBytes), tail: Int64(tailBytes), segment: Int64(segmentBytes))
        guard limits.valid, try files.fs.itemType(at: files.journal) == nil,
            let head = try files.fs.createOwnedFile(at: files.name) else {
            throw LauncherError.io("Cannot start recording log")
        }
        headIdentity = head.identity
        self.files = files
        self.limits = limits
        state = Mutex(Writer(file: head))
    }

    package func append(_ data: Data) {
        state.withLock { writer in
            guard !writer.stopped else { return }
            do { try append(data, writer: &writer) }
            catch {
                writer.stopped = true
                writer.writeFailure = .writeFailed
                writer.file = nil
            }
        }
    }

    /// A live consumer can report the stop before finalization.
    package func takeWriteFailure() -> Failure? {
        state.withLock { $0.takeWriteFailure() }
    }

    package func finish(durable: Bool = true) throws {
        try state.withLock { writer in
            writer.stopped = true
            writer.file = nil
            try Self.finalize(files: files, durable: durable)
            if let failure = writer.takeWriteFailure() { throw failure }
        }
    }

    package static func finalize(fs: ContainedFileSystem, name: SafeRelativePath, durable: Bool = true) throws {
        try finalize(files: Files(fs: fs, name: name), durable: durable)
    }

    /// A tail is evidence only while it belongs to the recorded head and a valid segment chain.
    static func tailModificationDate(fs: ContainedFileSystem, name: SafeRelativePath,
        headIdentity: ContainedFileSystem.OwnedFileIdentity, from earliest: Date, through latest: Date) throws -> Date? {
        let files = try Files(fs: fs, name: name)
        guard try files.fs.size(at: files.journal, requiringSingleLink: true) != nil else { return nil }
        let journal = try JSONDecoder().decode(Journal.self, from: files.fs.readFile(at: files.journal, maxBytes: 4096))
        guard journal.limits.valid, journal.identity == headIdentity, !journal.complete else { return nil }
        let indexes = try files.segmentIndexes()
        _ = try Tail(files: files, indexes: indexes, segmentBytes: journal.limits.segment)
        return try indexes.compactMap { index -> Date? in
            guard let date = try files.fs.privateContentModificationDate(at: files.segment(index)),
                date >= earliest, date <= latest else { return nil }
            return date
        }.max()
    }

    private func append(_ data: Data, writer: inout Writer) throws {
        var remaining = data[...]
        while !remaining.isEmpty {
            let headRemaining = limits.head - writer.headWritten
            if headRemaining > 0, let head = writer.file {
                let count = min(remaining.count, Self.blockBytes, Int(headRemaining))
                writer.headWritten = try head.append(remaining.prefix(count))
                remaining = remaining.dropFirst(count)
                continue
            }
            let segmentOffset = writer.tailWritten % limits.segment
            if segmentOffset == 0 {
                if writer.tailWritten == 0, let head = writer.file {
                    try files.save(Journal(limits: limits, identity: head.identity))
                }
                writer.file = try files.fs.createOwnedFile(at: files.segment(writer.tailWritten / limits.segment + 1))
            }
            guard let tail = writer.file else { throw LauncherError.io("Cannot open recording tail") }
            let count = min(remaining.count, Self.blockBytes, Int(limits.segment - segmentOffset))
            try tail.append(remaining.prefix(count))
            remaining = remaining.dropFirst(count)
            writer.tailWritten += Int64(count)

            // Keep the byte before the cut to recognize a cut already at a line boundary.
            let oldest = max(0, writer.tailWritten - limits.tail - 1) / limits.segment + 1
            if writer.oldestSegment < oldest {
                while writer.oldestSegment < oldest {
                    try files.fs.removeFile(at: files.segment(writer.oldestSegment))
                    writer.oldestSegment += 1
                }
            }
        }
    }

    private static func finalize(files: Files, durable: Bool) throws {
        let fs = files.fs, name = files.name
        guard try fs.size(at: files.journal, requiringSingleLink: true) != nil else {
            if try fs.size(at: name, requiringSingleLink: true) != nil { try fs.synchronizeFile(at: name, durable: durable) }
            return
        }
        var journal = try JSONDecoder().decode(Journal.self, from: fs.readFile(at: files.journal, maxBytes: 4096))
        guard journal.limits.valid, try fs.size(at: name, requiringSingleLink: true) != nil,
            let file = try fs.openOwnedFile(at: name, matching: journal.identity) else {
            throw LauncherError.io("Invalid recording log state")
        }
        let indexes = try files.segmentIndexes()
        if !journal.complete {
            let tail = try Tail(files: files, indexes: indexes, segmentBytes: journal.limits.segment)
            let merge: Merge
            if let recorded = journal.merge {
                merge = recorded
            } else {
                guard try file.size() == journal.limits.head else { throw LauncherError.io("Invalid recording head") }
                merge = try makeMerge(files: files, limits: journal.limits, tail: tail)
                journal.merge = merge
                try files.save(journal)
            }
            // A surviving rename of the intent still needs a directory barrier before truncation.
            try fs.synchronizeParentDirectory(of: files.journal)
            guard (0...journal.limits.head).contains(merge.head), (0...tail.end).contains(merge.tailStart),
                merge.tailStart >= tail.firstByte else { throw LauncherError.io("Invalid recording merge") }
            if try file.size() != merge.head { try fs.truncateFile(at: name, toByteCount: merge.head) }
            let (omitted, overflow) = (journal.limits.head - merge.head).addingReportingOverflow(merge.tailStart)
            guard !overflow else { throw LauncherError.io("Invalid recording byte count") }
            if omitted > 0 { try file.append(Data("\n[… \(omitted) bytes left out …]\n".utf8)) }
            try tail.read(from: merge.tailStart, to: tail.end) { data in
                try file.append(data)
                return true
            }
            try fs.synchronizeFile(at: name, durable: durable)
            journal.complete = true
            try files.save(journal)
        }
        // Once complete, even partially deleted segments can never be appended again.
        try fs.synchronizeParentDirectory(of: files.journal)
        for index in indexes { try fs.removeFile(at: files.segment(index)) }
        try fs.removeFile(at: files.journal)
    }

    private static func makeMerge(files: Files, limits: Limits, tail: Tail) throws -> Merge {
        var start = max(tail.firstByte, tail.end - limits.tail)
        guard start > 0 else { return Merge(head: limits.head, tailStart: 0) }
        let headWindow = min(limits.head, Int64(blockBytes))
        var head = limits.head
        if headWindow > 0 {
            let input = try files.fs.openForReading(at: files.name)
            defer { try? input.close() }
            try input.seek(toOffset: UInt64(head - headWindow))
            if let data = try input.read(upToCount: Int(headWindow)), let newline = data.lastIndex(of: 10) {
                head = head - headWindow + Int64(newline - data.startIndex + 1)
            }
        }
        var offset = max(tail.firstByte, start - 1)
        let end = start + min(tail.end - start, Int64(blockBytes))
        try tail.read(from: offset, to: end) { data in
            if let newline = data.firstIndex(of: 10) {
                let next = offset + Int64(newline - data.startIndex + 1)
                if next < tail.end { start = next }
                return false
            }
            offset += Int64(data.count)
            return true
        }
        return Merge(head: head, tailStart: start)
    }

    private struct Files: Sendable {
        let fs: ContainedFileSystem
        let name: SafeRelativePath
        let journal: SafeRelativePath

        init(fs: ContainedFileSystem, name: SafeRelativePath) throws {
            let root = try fs.pinRoot()
            let parents = name.components.dropLast()
            if parents.isEmpty {
                self.fs = root
            } else {
                guard let directory = try root.pinDirectoryIfPresent(at: SafeRelativePath(parents.joined(separator: "/"))) else {
                    throw LauncherError.io("Recording log parent is missing")
                }
                self.fs = directory
            }
            self.name = try SafeRelativePath(name.components.last!)
            journal = try SafeRelativePath(self.name.description + ".tail-state")
        }

        private var segmentPrefix: String { name.description + ".tail-" }

        func segment(_ index: Int64) throws -> SafeRelativePath {
            let digits = String(index)
            return try SafeRelativePath(segmentPrefix + String(repeating: "0", count: max(0, 6 - digits.count)) + digits)
        }

        func segmentIndexes() throws -> [Int64] {
            try fs.contentsOfRootDirectory(maximumEntries: 8192).compactMap { path in
                let name = path.description
                guard name.hasPrefix(segmentPrefix), let index = Int64(name.dropFirst(segmentPrefix.count)),
                    index > 0, try segment(index) == path else { return nil }
                return index
            }.sorted()
        }

        func save(_ value: Journal) throws {
            try fs.writeLaunchAtomically(JSONEncoder().encode(value), to: journal)
        }
    }

    private struct Tail {
        let files: Files
        let segmentBytes: Int64
        let firstByte: Int64
        let end: Int64

        init(files: Files, indexes: [Int64], segmentBytes: Int64) throws {
            self.files = files
            self.segmentBytes = segmentBytes
            guard let first = indexes.first, let last = indexes.last else {
                firstByte = 0
                end = 0
                return
            }
            let (offset, offsetOverflow) = (last - 1).multipliedReportingOverflow(by: segmentBytes)
            guard !offsetOverflow, last - first == indexes.count - 1,
                let lastSize = try files.fs.size(at: files.segment(last), requiringSingleLink: true), lastSize <= segmentBytes else {
                throw LauncherError.io("Invalid recording tail")
            }
            for index in indexes.dropLast() {
                guard try files.fs.size(at: files.segment(index), requiringSingleLink: true) == segmentBytes else {
                    throw LauncherError.io("Invalid recording segment")
                }
            }
            let (end, endOverflow) = offset.addingReportingOverflow(lastSize)
            guard !endOverflow else { throw LauncherError.io("Invalid recording size") }
            firstByte = (first - 1) * segmentBytes
            self.end = end
        }

        func read(from start: Int64, to end: Int64, consume: (Data) throws -> Bool) throws {
            var offset = start
            while offset < end {
                let localOffset = offset % segmentBytes
                let segment = try files.segment(offset / segmentBytes + 1)
                let input = try files.fs.openForReading(at: segment)
                defer { try? input.close() }
                try input.seek(toOffset: UInt64(localOffset))
                var remaining = min(segmentBytes - localOffset, end - offset)
                while remaining > 0 {
                    guard let data = try input.read(upToCount: Int(min(Int64(blockBytes), remaining))), !data.isEmpty else {
                        throw LauncherError.io("Recording segment ended during finalization")
                    }
                    if try !consume(data) { return }
                    remaining -= Int64(data.count)
                    offset += Int64(data.count)
                }
            }
        }
    }
}
