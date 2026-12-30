// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Darwin
import Foundation
import LauncherCore
import Synchronization

extension RecordingExport {
    /// Owns the names before any export work starts. Closing the publication
    /// gate never waits for the filesystem or for ditto.
    public final class Workspace: Sendable {
        private static let exportDirectory = try! SafeRelativePath("RecordingExports")
        private static let stagePrefix = "macgacha-recording-"
        private static let archivePrefix = "MacGacha-Recording-"
        private let paths: AppPaths
        private let id = UUID().uuidString
        private let cancelled = Atomic(false)
        private let state = Mutex(State())

        private struct State {
            var root: ContainedFileSystem?
            var work: ContainedFileSystem?
            var workLock: FileHandle?
            var archiveLock: FileHandle?
        }

        public init(paths: AppPaths) {
            self.paths = paths
        }

        private var rootURL: URL { Self.exportDirectory.resolved(against: paths.root) }
        private var workName: SafeRelativePath { try! SafeRelativePath(Self.stagePrefix + id) }
        private var archiveName: SafeRelativePath { try! SafeRelativePath(Self.archivePrefix + id + ".zip") }

        public func closePublicationGate() {
            cancelled.store(true, ordering: .releasing)
        }

        private func checkOpen() throws {
            try Task.checkCancellation()
            if cancelled.load(ordering: .acquiring) { throw CancellationError() }
        }

        private static func openRoot(in paths: AppPaths, create: Bool) throws -> ContainedFileSystem? {
            let app = try ContainedFileSystem(root: paths.root)
            if create { try app.createRootDurably() }
            guard let pinned = try app.pinRootIfPresent() else { return nil }
            let directory = if create { try pinned.pinOrCreateChildDirectory(at: exportDirectory).directory }
                else { try pinned.pinDirectoryIfPresent(at: exportDirectory) }
            guard let directory else { return nil }
            try directory.withRootDirectoryDescriptor { descriptor in
                var info = stat()
                guard fstat(descriptor, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o777 == 0o700 else {
                    throw LauncherError.fileSystemFailure("Cannot protect recording archive")
                }
            }
            return directory
        }

        func prepare() throws -> (fs: ContainedFileSystem, url: URL) {
            try state.withLock { state in
                try checkOpen()
                guard state.work == nil, state.archiveLock == nil,
                    let root = try Self.openRoot(in: paths, create: true) else { throw CancellationError() }
                let work = try root.createExclusiveDirectory(at: workName)
                state.root = root
                state.work = work
                state.workLock = try work.withRootDirectoryDescriptor { descriptor in
                    let duplicate = fcntl(descriptor, F_DUPFD_CLOEXEC, 0)
                    guard duplicate >= 0 else { throw LauncherError.io("Cannot lock archive staging") }
                    let handle = FileHandle(fileDescriptor: duplicate, closeOnDealloc: true)
                    guard flock(duplicate, LOCK_EX | LOCK_NB) == 0 else { throw LauncherError.io("Cannot lock archive staging") }
                    return handle
                }
                try checkOpen()
                return (work, workName.resolved(against: rootURL))
            }
        }

        func publish(_ file: SafeRelativePath, in work: ContainedFileSystem) throws -> URL {
            try checkOpen()
            let handle = try work.openForWriting(at: file, truncate: false)
            guard fchmod(handle.fileDescriptor, 0o600) == 0, flock(handle.fileDescriptor, LOCK_EX | LOCK_NB) == 0 else {
                throw LauncherError.fileSystemFailure("Cannot protect recording archive")
            }
            return try state.withLock { state in
                try checkOpen()
                guard let root = state.root else { throw CancellationError() }
                state.archiveLock = handle
                try work.moveRegularFile(at: file, to: archiveName, in: root)
                try checkOpen()
                return archiveName.resolved(against: rootURL)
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
            closePublicationGate()
            try? await BlockingIO.finish { self.discard() }
        }

        func discard() {
            closePublicationGate()
            let (root, archive) = state.withLock { ($0.root, $0.archiveLock) }
            clearStaging()
            if let root, let archive {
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

        private static func lockAbandoned(_ fd: Int32, isDirectory: Bool, cutoff: TimeInterval) -> Bool {
            var info = stat()
            return fstat(fd, &info) == 0 && info.st_uid == geteuid() && info.st_mode & 0o077 == 0
                && info.st_mode & S_IFMT == (isDirectory ? S_IFDIR : S_IFREG) && (isDirectory || info.st_nlink == 1)
                && [info.st_mtimespec, info.st_ctimespec, info.st_birthtimespec].allSatisfy {
                    Double($0.tv_sec) + Double($0.tv_nsec) / 1e9 <= cutoff
                } && flock(fd, LOCK_EX | LOCK_NB) == 0
        }

        static func sweep(in paths: AppPaths, now: Date, beforeRemoving: (SafeRelativePath) throws -> Void = { _ in }) throws {
            guard let root = try openRoot(in: paths, create: false) else { return }
            let cutoff = now.timeIntervalSince1970 - 3600
            for path in try root.contentsOfRootDirectory(maximumEntries: 8192) {
                try Task.checkCancellation()
                if hasUUID(path.description, prefix: stagePrefix) {
                    guard let work = try? root.pinDirectoryIfPresent(at: path) else { continue }
                    try? work.withRootDirectoryDescriptor { fd in
                        guard lockAbandoned(fd, isDirectory: true, cutoff: cutoff) else { return }
                        try beforeRemoving(path)
                        try work.removePinnedRoot(onlyIfEmpty: false)
                    }
                } else if hasUUID(path.description, prefix: archivePrefix, suffix: ".zip") {
                    try? root.withRootDirectoryDescriptor { directory in
                        let fd = openat(directory, path.description, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
                        guard fd >= 0 else { return }
                        defer { close(fd) }
                        guard lockAbandoned(fd, isDirectory: false, cutoff: cutoff) else { return }
                        try beforeRemoving(path)
                        guard stillNames(path, file: fd, in: directory) else { return }
                        try root.removeFile(at: path)
                    }
                }
            }
        }
    }

    public static func sweepAbandoned(paths: AppPaths, now: Date = Date()) async throws {
        try await BlockingIO.run { try Workspace.sweep(in: paths, now: now) }
    }
}
