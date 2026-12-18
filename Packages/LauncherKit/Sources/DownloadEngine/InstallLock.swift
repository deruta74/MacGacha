// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Darwin
import Foundation
import Synchronization
import LauncherCore

/// Hold one shared install-root lock path for the operation's lifetime. Explicitly
/// unlock before closing: a concurrent spawn can temporarily retain the open-file
/// description even with CLOEXEC. Retain the lock file so its inode stays stable.
public final class InstallLock: Sendable {
    public enum Mode: Sendable { case exclusive, shared }
    // smbfs can grant conflicting flocks to one process. Reserve the same name
    // as PipelineRootRetention even on shares without persistent inode numbers.
    private struct Holders {
        let mode: Mode
        var count: Int
    }
    private static let held = Mutex<[String: Holders]>([:])
    private let key: String
    private let handle: Mutex<FileHandle?>

    /// Attempts and pause for short-lived locks that are better waited for than refused,
    /// such as the runtime store lock: about 10 seconds in total.
    public static let shortWaitRetries = 200
    public static let shortWaitPause: @Sendable () -> Void = { usleep(50_000) }

    /// `retries` re-attempts a lock held elsewhere, calling `pause` between attempts.
    /// Only call with retries from a thread that may block (BlockingIO), never a cooperative one.
    public init(fs: ContainedFileSystem, path: SafeRelativePath, mode: Mode = .exclusive,
        retries: Int = 0, pause: () -> Void = InstallLock.shortWaitPause) throws {
        key = fs.caseFoldedPathKey(for: path)
        var remaining = retries
        while true {
            guard !Task.isCancelled else { throw LauncherError.cancelled }
            if let opened = try Self.acquire(fs: fs, path: path, key: key, mode: mode) {
                handle = Mutex(opened)
                return
            }
            guard remaining > 0 else { throw LauncherError.busy("install root in use") }
            remaining -= 1
            pause()
        }
    }

    private static func acquire(fs: ContainedFileSystem, path: SafeRelativePath, key: String,
        mode: Mode) throws -> FileHandle? {
        // On smbfs even opening and closing a refused contender can strand the holder's lock.
        let reserved = held.withLock { table in
            if let current = table[key], current.mode == .exclusive || mode == .exclusive { return false }
            table[key, default: Holders(mode: mode, count: 0)].count += 1
            return true
        }
        guard reserved else { return nil }

        var acquired = false
        defer { if !acquired { relinquish(key) } }
        let opened = try fs.openForWriting(at: path, truncate: false)
        defer { if !acquired { try? opened.close() } }

        // Never hold the table mutex across filesystem calls or retry pauses.
        while true {
            guard !Task.isCancelled else { throw LauncherError.cancelled }
            if flock(opened.fileDescriptor, (mode == .exclusive ? LOCK_EX : LOCK_SH) | LOCK_NB) == 0 {
                acquired = true
                return opened
            }
            let failure = errno
            if failure == EWOULDBLOCK || failure == EAGAIN { return nil }
            guard failure == EINTR else { throw LauncherError.io("Cannot lock install root") }
        }
    }

    private static func relinquish(_ key: String) {
        held.withLock { table in
            table[key]!.count -= 1
            if table[key]!.count == 0 { table.removeValue(forKey: key) }
        }
    }

    /// Ownership barriers must unlock before publishing completion, even if
    /// references to this wrapper outlive the barrier. Repeated release is inert.
    package func release() {
        handle.withLock { value in
            guard let opened = value else { return }
            // flock belongs to the shared open-file description, not just this descriptor.
            // Closing alone can leave it held until a concurrent posix_spawn reaches exec.
            while flock(opened.fileDescriptor, LOCK_UN) != 0 {
                if errno != EINTR { break }
            }
            try? opened.close()
            Self.relinquish(key)
            value = nil
        }
    }

    deinit { release() }
}
