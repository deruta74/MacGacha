// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Darwin
import Foundation
import Testing
import LauncherCore
@testable import Launch

/// Volumes such as SMB shares renumber a file on rename. Hiding there identifies
/// files by size, mtime and SHA-256 instead of the inode.
@Suite(.timeLimit(.minutes(1))) struct ContentIdentityTests {
    private static let byContent = HiddenFiles(keepsFileIdentity: { _ in false })

    @Test func hideAndRestoreByContentIsClean() async throws {
        try await BlockingIO.run {
            let f = try LaunchFixture(); try f.fs.writeAtomically(oldBytes, to: gamePath)
            try Self.byContent.hide([gamePath], session: &f.session, journal: f.journal)
            #expect(try f.fs.itemType(at: gamePath, allowingLeafSymlink: true) == nil)
            #expect(try Self.byContent.restore(session: &f.session, journal: f.journal) == .clean)
            #expect(try f.fs.readFile(at: gamePath, maxBytes: 100) == oldBytes)
            #expect(try f.journal.read(game: "starrail") == nil)
        }
    }

    @Test func recreatedOriginalStaysAndHiddenCopyMovesToRecovery() async throws {
        try await BlockingIO.run {
            let f = try LaunchFixture(); try f.fs.writeAtomically(oldBytes, to: gamePath)
            try Self.byContent.hide([gamePath], session: &f.session, journal: f.journal)
            try f.fs.writeAtomically(newBytes, to: gamePath)
            #expect(try Self.byContent.restore(session: &f.session, journal: f.journal) == .conflict(movedTo: [f.recovery]))
            #expect(try f.fs.readFile(at: gamePath, maxBytes: 100) == newBytes)
            #expect(try Data(contentsOf: f.recovery) == oldBytes)
        }
    }

    @Test func changedHiddenCopyIsNotRestoredAsTheOriginal() async throws {
        try await BlockingIO.run {
            let f = try LaunchFixture(); try f.fs.writeAtomically(oldBytes, to: gamePath)
            try Self.byContent.hide([gamePath], session: &f.session, journal: f.journal)
            try f.fs.writeAtomically(newBytes, to: f.hidden)
            #expect(try Self.byContent.restore(session: &f.session, journal: f.journal) == .conflict(movedTo: [f.recovery]))
            #expect(try f.fs.itemType(at: gamePath, allowingLeafSymlink: true) == nil)
            #expect(try Data(contentsOf: f.recovery) == newBytes)
        }
    }

    /// A writer can swap the restored name for other bytes with the same size and
    /// mtime. Content identity must hash what the name holds, report it, and leave
    /// both files where they are.
    @Test func swappedRestoreWithMatchingMetadataIsReportedAndLeftInPlace() async throws {
        try await BlockingIO.run {
            let f = try LaunchFixture(); try f.fs.writeAtomically(oldBytes, to: gamePath)
            try Self.byContent.hide([gamePath], session: &f.session, journal: f.journal)
            let root = f.session.installRoot
            let aside = root.appendingPathComponent("data/aside.dll")
            let impostor = Data(repeating: 0x58, count: oldBytes.count)
            let hooks = LaunchFileHooks(at: .afterClaimRename) {
                let original = gamePath.resolved(against: root)
                guard let mtime = (try? FileManager.default.attributesOfItem(atPath: original.path))?[.modificationDate] as? Date,
                    rename(original.path, aside.path) == 0, (try? impostor.write(to: original)) != nil else { return }
                try? FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: original.path)
                var info = stat(); stat(aside.path, &info)
                var times = [info.st_mtimespec, info.st_mtimespec]
                utimensat(AT_FDCWD, original.path, &times, 0)
            }
            let worker = HiddenFiles(hooks: hooks, keepsFileIdentity: { _ in false })
            let outcome = try worker.restore(session: &f.session, journal: f.journal)
            #expect(outcome == .conflict(movedTo: [gamePath.resolved(against: root)]))
            #expect(try f.fs.readFile(at: gamePath, maxBytes: 100) == impostor)
            #expect(try Data(contentsOf: aside) == oldBytes)
            #expect(try f.journal.read(game: "starrail") != nil)
        }
    }

    /// A read failure while verifying the restored name is not evidence of a
    /// different file. The restore stays pending and the next attempt finishes it.
    @Test func unreadableRestoredFileStaysPendingThenRestoresCleanly() async throws {
        try await BlockingIO.run {
            let f = try LaunchFixture(); try f.fs.writeAtomically(oldBytes, to: gamePath)
            try Self.byContent.hide([gamePath], session: &f.session, journal: f.journal)
            let original = gamePath.resolved(against: f.session.installRoot)
            let hooks = LaunchFileHooks(at: .afterClaimRename) { chmod(original.path, 0) }
            guard case .pending = try HiddenFiles(hooks: hooks, keepsFileIdentity: { _ in false }).restore(session: &f.session, journal: f.journal) else {
                Issue.record("Expected a pending restore"); return
            }
            #expect(chmod(original.path, 0o644) == 0)
            f.session = try #require(try f.journal.read(game: "starrail"))
            #expect(try Self.byContent.restore(session: &f.session, journal: f.journal) == .clean)
            #expect(try f.fs.readFile(at: gamePath, maxBytes: 100) == oldBytes)
            #expect(try f.journal.read(game: "starrail") == nil)
        }
    }

    /// A restored file whose size changes before verification is a definite
    /// mismatch: it is reported where it is and never moved.
    @Test func restoredFileChangedBeforeVerificationIsReportedInPlace() async throws {
        try await BlockingIO.run {
            let f = try LaunchFixture(); try f.fs.writeAtomically(oldBytes, to: gamePath)
            try Self.byContent.hide([gamePath], session: &f.session, journal: f.journal)
            let original = gamePath.resolved(against: f.session.installRoot)
            let hooks = LaunchFileHooks(at: .afterClaimRename) { truncate(original.path, 1) }
            let outcome = try HiddenFiles(hooks: hooks, keepsFileIdentity: { _ in false }).restore(session: &f.session, journal: f.journal)
            #expect(outcome == .conflict(movedTo: [original]))
            #expect(try f.fs.size(at: gamePath) == 1)
        }
    }

    @Test func contentStampsIgnoreInodesButNotSizeOrMtime() throws {
        let f = try LaunchFixture()
        try f.fs.writeAtomically(oldBytes, to: gamePath)
        let fs = f.fs.identifyingByContent(true)
        let stamp = try #require(try fs.entryStamp(at: gamePath))
        #expect(stamp.inode == 0 && stamp.byContent == true)
        #expect(try #require(try f.fs.entryStamp(at: gamePath)).byContent == nil)
        let copy = try SafeRelativePath("data/copy.dll")
        try f.fs.writeAtomically(oldBytes, to: copy)
        var times = [timespec(tv_sec: Int(stamp.mtimeSeconds), tv_nsec: Int(stamp.mtimeNanos)),
            timespec(tv_sec: Int(stamp.mtimeSeconds), tv_nsec: Int(stamp.mtimeNanos))]
        #expect(utimensat(AT_FDCWD, copy.resolved(against: f.session.installRoot).path, &times, AT_SYMLINK_NOFOLLOW) == 0)
        #expect(stamp.sameObject(as: try #require(try fs.entryStamp(at: copy))))
        times[1].tv_nsec = (times[1].tv_nsec + 1) % 1_000_000_000
        #expect(utimensat(AT_FDCWD, copy.resolved(against: f.session.installRoot).path, &times, AT_SYMLINK_NOFOLLOW) == 0)
        #expect(!stamp.sameObject(as: try #require(try fs.entryStamp(at: copy))))
        // Journals written before this field decode as inode stamps.
        let legacy = try JSONEncoder().encode(try #require(try f.fs.entryStamp(at: gamePath)))
        #expect(!String(decoding: legacy, as: UTF8.self).contains("byContent"))
        #expect(try JSONDecoder().decode(ContainedFileSystem.ClaimStamp.self, from: legacy).byContent == nil)
        let content = try JSONDecoder().decode(ContainedFileSystem.ClaimStamp.self, from: JSONEncoder().encode(stamp))
        #expect(content == stamp)
    }

    /// Opt-in: `MACGACHA_SMB_ROOT=/Volumes/Share/folder` on an SMB share without persistent object IDs.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MACGACHA_SMB_ROOT"] != nil), arguments: [false, true])
    func smbShareHidesAndRestores(conflict: Bool) async throws {
        try await BlockingIO.run {
            let share = URL(fileURLWithPath: ProcessInfo.processInfo.environment["MACGACHA_SMB_ROOT"]!)
                .appendingPathComponent("content-identity-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: share) }
            let f = try LaunchFixture(); f.session = try testSession(root: share.appendingPathComponent("game"))
            try f.fs.writeAtomically(oldBytes, to: gamePath)
            try HiddenFiles().hide([gamePath], session: &f.session, journal: f.journal)
            if conflict { try f.fs.writeAtomically(newBytes, to: gamePath) }
            let outcome = try HiddenFiles().restore(session: &f.session, journal: f.journal)
            if conflict {
                let location = try #require(f.session.recoveryLocation)
                #expect(outcome == .conflict(movedTo: [gamePath.resolved(against: location.root)]))
                #expect(try f.fs.readFile(at: gamePath, maxBytes: 100) == newBytes)
                #expect(try ContainedFileSystem(root: location.root).readFile(at: gamePath, maxBytes: 100) == oldBytes)
            } else {
                #expect(outcome == .clean)
                #expect(try f.fs.readFile(at: gamePath, maxBytes: 100) == oldBytes)
            }
            #expect(try f.journal.read(game: "starrail") == nil)
        }
    }

    /// The inode identity used on local volumes cannot finish a restore on such a share.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MACGACHA_SMB_ROOT"] != nil))
    func smbShareCannotRestoreByInode() async throws {
        try await BlockingIO.run {
            let share = URL(fileURLWithPath: ProcessInfo.processInfo.environment["MACGACHA_SMB_ROOT"]!)
                .appendingPathComponent("content-identity-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: share) }
            let f = try LaunchFixture(); f.session = try testSession(root: share.appendingPathComponent("game"))
            try f.fs.writeAtomically(oldBytes, to: gamePath)
            let byInode = HiddenFiles(keepsFileIdentity: { _ in true })
            try byInode.hide([gamePath], session: &f.session, journal: f.journal)
            guard case .pending = try byInode.restore(session: &f.session, journal: f.journal) else {
                Issue.record("Expected inode identity to stay pending on this share"); return
            }
            #expect(try HiddenFiles().restore(session: &f.session, journal: f.journal) == .clean)
            #expect(try f.fs.readFile(at: gamePath, maxBytes: 100) == oldBytes)
        }
    }
}
