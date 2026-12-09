// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Darwin
import Foundation
import Testing
@testable import LauncherCore

/// SMB volumes reject F_FULLFSYNC and RENAME_EXCL with ENOTSUP. Injected syscalls let
/// these tests reproduce that on a local volume.
@Suite struct VolumeFallbackTests {
    private final class Calls: @unchecked Sendable { var names: [String] = [] }

    private func failing(_ code: Int32) -> Int32 { errno = code; return -1 }

    @Test(arguments: [ENOTSUP, ENOTTY])
    func durableSyncFallsBackToFsyncWhenFullSyncIsUnsupported(code: Int32) throws {
        let calls = Calls()
        try ContainedFileSystem.synchronizeFileDescriptor(7, durable: true,
            fullSync: { _ in calls.names.append("full"); return failing(code) },
            sync: { _ in calls.names.append("sync"); return 0 })
        #expect(calls.names == ["full", "sync"])
    }

    @Test func durableSyncRetriesInterruptionAndReportsOtherErrors() throws {
        let calls = Calls()
        var interrupted = false
        try ContainedFileSystem.synchronizeFileDescriptor(7, durable: true,
            fullSync: { _ in
                calls.names.append("full")
                if !interrupted { interrupted = true; return failing(EINTR) }
                return 0
            },
            sync: { _ in calls.names.append("sync"); return 0 })
        #expect(calls.names == ["full", "full"])

        #expect(throws: LauncherError.self) {
            try ContainedFileSystem.synchronizeFileDescriptor(7, durable: true,
                fullSync: { _ in failing(EIO) }, sync: { _ in Issue.record("fsync must not hide EIO"); return 0 })
        }
        #expect(throws: LauncherError.self) {
            try ContainedFileSystem.synchronizeFileDescriptor(7, durable: true,
                fullSync: { _ in failing(ENOTSUP) }, sync: { _ in failing(EIO) })
        }
    }

    @Test func ordinarySyncNeverRequestsFullSync() throws {
        let calls = Calls()
        try ContainedFileSystem.synchronizeFileDescriptor(7, durable: false,
            fullSync: { _ in calls.names.append("full"); return 0 },
            sync: { _ in calls.names.append("sync"); return 0 })
        #expect(calls.names == ["sync"])
    }

    @Test func exclusiveRenameFallsBackOnlyToAnAbsentDestination() throws {
        let calls = Calls()
        try SystemFileOps.rename(from: "a", in: 3, to: "b", in: 4, exclusive: true,
            exclusiveRename: { _, _, _, _ in calls.names.append("exclusive"); return failing(ENOTSUP) },
            plainRename: { _, source, _, destination in calls.names.append("plain \(source)->\(destination)"); return 0 },
            destinationExists: { _, name in calls.names.append("exists? \(name)"); return false })
        #expect(calls.names == ["exclusive", "exists? b", "plain a->b"])

        calls.names = []
        #expect(throws: LauncherError.io("Cannot rename file (errno \(EEXIST))")) {
            try SystemFileOps.rename(from: "a", in: 3, to: "b", in: 4, exclusive: true,
                exclusiveRename: { _, _, _, _ in failing(ENOTSUP) },
                plainRename: { _, _, _, _ in calls.names.append("plain"); return 0 },
                destinationExists: { _, _ in true })
        }
        #expect(calls.names.isEmpty)
    }

    @Test func exclusiveRenameKeepsOtherFailuresAndSuccesses() throws {
        let calls = Calls()
        #expect(throws: LauncherError.io("Cannot rename file (errno \(EEXIST))")) {
            try SystemFileOps.rename(from: "a", in: 3, to: "b", in: 4, exclusive: true,
                exclusiveRename: { _, _, _, _ in failing(EEXIST) },
                plainRename: { _, _, _, _ in calls.names.append("plain"); return 0 },
                destinationExists: { _, _ in calls.names.append("exists?"); return false })
        }
        try SystemFileOps.rename(from: "a", in: 3, to: "b", in: 4, exclusive: true,
            exclusiveRename: { _, _, _, _ in 0 },
            plainRename: { _, _, _, _ in calls.names.append("plain"); return 0 },
            destinationExists: { _, _ in calls.names.append("exists?"); return false })
        try SystemFileOps.rename(from: "a", in: 3, to: "b", in: 4, exclusive: false,
            exclusiveRename: { _, _, _, _ in calls.names.append("exclusive"); return 0 },
            plainRename: { _, _, _, _ in calls.names.append("plain"); return 0 },
            destinationExists: { _, _ in calls.names.append("exists?"); return false })
        #expect(calls.names == ["plain"])
    }

    /// The real absence probe with a forced ENOTSUP, on a local directory.
    @Test func fallbackRefusesExistingEntriesIncludingDanglingSymlinksAndKeepsQuotaErrors() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("volume-fallback-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("source".utf8).write(to: root.appendingPathComponent("source"))
        try Data("kept".utf8).write(to: root.appendingPathComponent("file"))
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("dangling").path, withDestinationPath: "missing")
        let directory = open(root.path, O_RDONLY | O_DIRECTORY)
        #expect(directory >= 0)
        defer { close(directory) }
        func move(to name: String, plain: @escaping (Int32, String, Int32, String) -> Int32 = { renameat($0, $1, $2, $3) }) throws {
            try SystemFileOps.rename(from: "source", in: directory, to: name, in: directory, exclusive: true,
                exclusiveRename: { _, _, _, _ in failing(ENOTSUP) }, plainRename: plain,
                destinationExists: SystemFileOps.entryExists)
        }
        for name in ["file", "dangling"] {
            #expect(throws: LauncherError.io("Cannot rename file (errno \(EEXIST))")) { try move(to: name) }
        }
        #expect(try Data(contentsOf: root.appendingPathComponent("file")) == Data("kept".utf8))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: root.appendingPathComponent("dangling").path) == "missing")
        #expect(throws: LauncherError.insufficientSpace(required: 1, available: 0)) {
            try move(to: "new", plain: { _, _, _, _ in failing(EDQUOT) })
        }
        try move(to: "new")
        #expect(try Data(contentsOf: root.appendingPathComponent("new")) == Data("source".utf8))
    }

    /// Opt-in check against a real network volume, for example
    /// `MACGACHA_SMB_ROOT=/Volumes/Share/empty-folder`. It creates and removes only its own files.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MACGACHA_SMB_ROOT"] != nil))
    func realVolumeWithoutFullSyncOrExclusiveRename() throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["MACGACHA_SMB_ROOT"]!)
            .appendingPathComponent("macgacha-volume-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let fs = try ContainedFileSystem(root: root)
        let file = try SafeRelativePath("a/file")
        try fs.writeAtomically(Data("one".utf8), to: file)
        try fs.synchronizeFile(at: file, durable: true)
        try fs.moveItem(at: file, to: SafeRelativePath("b/file"))
        try fs.writeAtomically(Data("two".utf8), to: SafeRelativePath("a/file"))
        #expect(throws: LauncherError.self) { try fs.moveItem(at: SafeRelativePath("a/file"), to: SafeRelativePath("b/file")) }
        #expect(try fs.readFile(at: SafeRelativePath("b/file"), maxBytes: 10) == Data("one".utf8))
        #expect(try fs.readFile(at: SafeRelativePath("a/file"), maxBytes: 10) == Data("two".utf8))
    }
}
