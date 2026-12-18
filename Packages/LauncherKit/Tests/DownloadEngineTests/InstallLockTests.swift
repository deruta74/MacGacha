// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Darwin
import Foundation
import Testing
import LauncherCore
import DownloadEngine
import TestSupport

final class InstallLockTests {
    private let root: URL
    private let fs: ContainedFileSystem

    convenience init() throws {
        try self.init(parent: FileManager.default.temporaryDirectory)
    }

    fileprivate init(parent: URL) throws {
        root = parent.appendingPathComponent("macgacha-lock-\(UUID().uuidString)", isDirectory: true)
        fs = try ContainedFileSystem(root: root)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    @Test
    func secondLockHolderGetsBusy() throws {
        let path = try SafeRelativePath(".macgacha-staging/lock")
        var first: InstallLock? = try InstallLock(fs: fs, path: path)
        #expect(throws: LauncherError.busy("install root in use")) { _ = try InstallLock(fs: fs, path: path) }
        #expect(first != nil)
        first = nil
        let reacquired = try InstallLock(fs: fs, path: path)
        let size = try fs.size(at: path)
        withExtendedLifetime(reacquired) { #expect(size == 0) }
    }

    @Test
    func explicitLockReleaseDoesNotUnlockNextOwner() throws {
        let path = try SafeRelativePath(".macgacha-staging/lock")
        var first: InstallLock? = try InstallLock(fs: fs, path: path)
        first?.release()
        let next = try InstallLock(fs: fs, path: path)
        first?.release(); first = nil
        _ = withExtendedLifetime(next) {
            #expect(throws: LauncherError.busy("install root in use")) { try InstallLock(fs: fs, path: path) }
        }
    }

    @Test
    func releasingLockUnlocksBeforeDuplicatedDescriptionCloses() throws {
        let path = try SafeRelativePath(".macgacha-staging/lock")
        var owner: InstallLock? = try InstallLock(fs: fs, path: path)
        let absolutePath = path.resolved(against: root).resolvingSymlinksInPath().path
        var duplicate = try withExtendedLifetime(owner) { try duplicateLockDescription(at: absolutePath) }
        defer { if duplicate >= 0 { close(duplicate) } }
        #expect(fcntl(duplicate, F_GETFD) & FD_CLOEXEC != 0)
        _ = withExtendedLifetime(owner) {
            #expect(throws: LauncherError.busy("install root in use")) { try InstallLock(fs: fs, path: path) }
        }

        // posix_spawn temporarily retains open-file descriptions before exec closes CLOEXEC
        // descriptors. A duplicate models that reference deterministically, without timing a child.
        owner = nil
        let next = try InstallLock(fs: fs, path: path)
        close(duplicate); duplicate = -1
        _ = withExtendedLifetime(next) {
            // Closing the old reference must neither delay release nor unlock the new owner.
            #expect(throws: LauncherError.busy("install root in use")) { try InstallLock(fs: fs, path: path) }
        }
    }

    @Test
    func retryingLockWaitsForTheHolderToRelease() throws {
        let path = try SafeRelativePath("Runtimes/.lock")
        var holder: InstallLock? = try InstallLock(fs: fs, path: path)
        var pauses = 0
        // The holder releases during the first pause, as another task or process would.
        let waited = try InstallLock(fs: fs, path: path, retries: 3) { pauses += 1; holder = nil }
        #expect(pauses == 1)
        #expect(holder == nil)
        withExtendedLifetime(waited) {}
    }

    @Test
    func retryingLockGivesUpAfterItsRetries() throws {
        let path = try SafeRelativePath("Runtimes/.lock")
        let holder = try InstallLock(fs: fs, path: path)
        var pauses = 0
        #expect(throws: LauncherError.busy("install root in use")) {
            _ = try InstallLock(fs: fs, path: path, retries: 2) { pauses += 1 }
        }
        #expect(pauses == 2)
        withExtendedLifetime(holder) {}
    }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MACGACHA_SMB_ROOT"] != nil))
func installLockTestsOnSMB() throws {
    let parent = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["MACGACHA_SMB_ROOT"]))
    let tests = try InstallLockTests(parent: parent)
    try tests.secondLockHolderGetsBusy()
    try tests.explicitLockReleaseDoesNotUnlockNextOwner()
    try tests.releasingLockUnlocksBeforeDuplicatedDescriptionCloses()
    try tests.retryingLockWaitsForTheHolderToRelease()
    try tests.retryingLockGivesUpAfterItsRetries()
}

private func duplicateLockDescription(at path: String) throws -> Int32 {
    // The lock intentionally exposes no descriptor. Find only this test's unique lock
    // through the OS, then duplicate it atomically with CLOEXEC just as a spawn retains it.
    var buffer = [UInt8](repeating: 0, count: Int(MAXPATHLEN))
    for fd in 0..<getdtablesize() {
        let status = buffer.withUnsafeMutableBufferPointer { fcntl(fd, F_GETPATH, $0.baseAddress!) }
        guard status == 0 else { continue }
        let found = String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
        guard URL(fileURLWithPath: found).resolvingSymlinksInPath().path == path else { continue }
        let duplicate = fcntl(fd, F_DUPFD_CLOEXEC, 0)
        guard duplicate >= 0 else { throw LauncherError.io("Cannot duplicate test lock description") }
        return duplicate
    }
    throw LauncherError.io("Cannot find test lock descriptor")
}

@Test
func installLockReservesFoldedPathIndependentlyOfFlock() throws {
    let temp = try TempDir(), fs = try ContainedFileSystem(root: temp.url)
    let path = try SafeRelativePath("Runtimes/.lock")
    let alias = try SafeRelativePath("Runtimes/.LOCK")
    let holder = try InstallLock(fs: fs, path: path)
    // Move the locked inode aside so flock alone would admit either contender.
    try fs.moveItem(at: path, to: SafeRelativePath("Runtimes/old"))
    for mode in [InstallLock.Mode.shared, .exclusive] {
        #expect(throws: LauncherError.busy("install root in use")) {
            try InstallLock(fs: fs, path: alias, mode: mode)
        }
        // Opening with O_CREAT would recreate the missing file even without flock.
        #expect(try fs.itemType(at: alias) == nil)
    }
    holder.release()
    _ = try InstallLock(fs: fs, path: alias)
}

@Test
func installLockCountsSharedHoldersUntilLastRelease() throws {
    let temp = try TempDir(), fs = try ContainedFileSystem(root: temp.url)
    let path = try SafeRelativePath("Runtimes/.lock")
    let first = try InstallLock(fs: fs, path: path, mode: .shared)
    let second = try InstallLock(fs: fs, path: path, mode: .shared)
    try fs.moveItem(at: path, to: SafeRelativePath("Runtimes/old"))
    first.release()
    first.release()
    #expect(throws: LauncherError.busy("install root in use")) { try InstallLock(fs: fs, path: path) }
    second.release()
    _ = try InstallLock(fs: fs, path: path)
}

@Test
func installLockRollsBackReservationOnKernelContention() throws {
    let temp = try TempDir(), fs = try ContainedFileSystem(root: temp.url)
    let path = try SafeRelativePath("Runtimes/.lock")
    let other = try fs.openForWriting(at: path, truncate: false)
    defer { try? other.close() }
    try #require(flock(other.fileDescriptor, LOCK_EX | LOCK_NB) == 0)
    #expect(throws: LauncherError.busy("install root in use")) { try InstallLock(fs: fs, path: path) }
    try #require(flock(other.fileDescriptor, LOCK_UN) == 0)
    _ = try InstallLock(fs: fs, path: path)
}

@Test
func installLockRollsBackReservationOnOpenFailure() throws {
    let temp = try TempDir(), fs = try ContainedFileSystem(root: temp.url)
    let path = try SafeRelativePath("Runtimes/.lock")
    try fs.createDirectory(at: path)
    #expect(throws: LauncherError.self) { try InstallLock(fs: fs, path: path) }
    try fs.removeEmptyDirectory(at: path)
    _ = try InstallLock(fs: fs, path: path)
}
