// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Darwin
import Foundation
import LauncherCore
import Synchronization

extension RecordingExport {
    /// Owns both names before any export work starts. Cancellation closes the
    /// publication gate before removing files, even if ditto is still running.
    public final class Workspace: Sendable {
        private static let stagePrefix = "macgacha-recording-"
        private static let archivePrefix = "MacGacha-Recording-"
        private let temporaryRoot: URL
        private let id = UUID().uuidString
        private let state = Mutex(State())

        private struct State {
            var cancelled = false
            var work: ContainedFileSystem?
            var workLock: FileHandle?
            var archiveLock: FileHandle?
        }

        public init(temporaryRoot: URL = FileManager.default.temporaryDirectory) {
            self.temporaryRoot = temporaryRoot
        }

        private var workName: SafeRelativePath { try! SafeRelativePath(Self.stagePrefix + id) }
        private var archiveName: SafeRelativePath { try! SafeRelativePath(Self.archivePrefix + id + ".zip") }

        func prepare() throws -> (fs: ContainedFileSystem, url: URL) {
            try state.withLock { state in
                try Task.checkCancellation()
                guard !state.cancelled, state.work == nil, state.archiveLock == nil else { throw CancellationError() }
                let temporary = try ContainedFileSystem(root: temporaryRoot)
                let path = workName
                let work = try temporary.createExclusiveDirectory(at: path)
                state.work = work
                state.workLock = try work.withRootDirectoryDescriptor { descriptor in
                    let duplicate = fcntl(descriptor, F_DUPFD_CLOEXEC, 0)
                    guard duplicate >= 0 else { throw LauncherError.io("Cannot lock archive staging") }
                    let handle = FileHandle(fileDescriptor: duplicate, closeOnDealloc: true)
                    guard flock(duplicate, LOCK_EX | LOCK_NB) == 0 else { throw LauncherError.io("Cannot lock archive staging") }
                    return handle
                }
                return (work, path.resolved(against: temporaryRoot))
            }
        }

        func publish(_ file: SafeRelativePath, in work: ContainedFileSystem) throws -> URL {
            let handle = try work.openForWriting(at: file, truncate: false)
            guard fchmod(handle.fileDescriptor, 0o600) == 0, flock(handle.fileDescriptor, LOCK_EX | LOCK_NB) == 0 else {
                throw LauncherError.fileSystemFailure("Cannot protect recording archive")
            }
            return try state.withLock { state in
                try Task.checkCancellation()
                guard !state.cancelled else { throw CancellationError() }
                let temporary = try ContainedFileSystem(root: temporaryRoot)
                state.archiveLock = handle
                try work.moveRegularFile(at: file, to: archiveName, in: temporary)
                return archiveName.resolved(against: temporaryRoot)
            }
        }

        func clearStaging() {
            let (work, lock) = state.withLock { ($0.work, $0.workLock) }
            guard let work else { return }
            defer { withExtendedLifetime(lock) {} }
            do {
                try work.removePinnedRoot(onlyIfEmpty: false)
                state.withLock { $0.work = nil; $0.workLock = nil }
            } catch { /* Allow a later release or abandoned-workspace sweep to retry. */ }
        }

        /// Joins disposal even if the caller's save task was cancelled.
        public func release() async {
            try? await BlockingIO.finish { self.discard() }
        }

        /// Joins only workspace metadata changes. The caller owns cancellation
        /// of the builder and can discard its names without joining the process.
        public func discard() {
            let archive = state.withLock { state in
                state.cancelled = true
                return state.archiveLock
            }
            clearStaging()
            if let archive, let root = try? ContainedFileSystem(root: temporaryRoot) {
                try? root.withRootDirectoryDescriptor { directory in
                    if Self.stillNames(archiveName, file: archive.fileDescriptor, in: directory) {
                        try root.removeFile(at: archiveName)
                    }
                }
            }
            state.withLock { $0.archiveLock = nil }
        }

        private static func stillNames(_ name: SafeRelativePath, file: Int32, in directory: Int32) -> Bool {
            var original = stat(), current = stat()
            return fstat(file, &original) == 0 && fstatat(directory, name.description, &current, AT_SYMLINK_NOFOLLOW) == 0
                && original.st_dev == current.st_dev && original.st_ino == current.st_ino
        }

        private static func hasUUID(_ name: String, prefix: String, suffix: String = "") -> Bool {
            guard name.hasPrefix(prefix), name.hasSuffix(suffix) else { return false }
            let uuid = name.dropFirst(prefix.count).dropLast(suffix.count)
            return uuid.utf8.count == 36 && UUID(uuidString: String(uuid)) != nil
        }

        static func sweep(in temporaryRoot: URL, now: Date) throws {
            let root = try ContainedFileSystem(root: temporaryRoot).pinRoot()
            let cutoff = now.timeIntervalSince1970 - 3600
            for path in try root.contentsOfRootDirectory(maximumEntries: 8192) {
                try Task.checkCancellation()
                let isStage = hasUUID(path.description, prefix: stagePrefix)
                guard isStage || hasUUID(path.description, prefix: archivePrefix, suffix: ".zip") else { continue }
                try? root.withRootDirectoryDescriptor { directory in
                    let fd = openat(directory, path.description, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
                    guard fd >= 0 else { return }
                    defer { close(fd) }
                    var info = stat()
                    guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0,
                        info.st_mode & S_IFMT == (isStage ? S_IFDIR : S_IFREG), isStage || info.st_nlink == 1,
                        [info.st_mtimespec, info.st_ctimespec, info.st_birthtimespec].allSatisfy({
                            Double($0.tv_sec) + Double($0.tv_nsec) / 1e9 <= cutoff
                        }), flock(fd, LOCK_EX | LOCK_NB) == 0, stillNames(path, file: fd, in: directory) else { return }
                    if isStage {
                        try root.pinDirectoryIfPresent(at: path)?.removePinnedRoot(onlyIfEmpty: false)
                    } else {
                        try root.removeFile(at: path)
                    }
                }
            }
        }
    }

    public static func sweepAbandoned(temporaryRoot: URL = FileManager.default.temporaryDirectory, now: Date = Date()) async throws {
        try await BlockingIO.run { try Workspace.sweep(in: temporaryRoot, now: now) }
    }
}
