// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import DownloadEngine
import Foundation
@testable import Launch
import LauncherCore
import Synchronization
import Darwin
import TestSupport
import Testing

@Suite struct RecordingStoreTests {
    @Test func pruneCountsByEditionSkipsLiveAndInvalidFoldersThenAppliesTotal() async throws {
        let temp = try TempDir(), root = temp.url
        let (old, live, latest, other) = try await BlockingIO.run {
            (try makeRecorder(root), try makeRecorder(root, at: 1_800_000_001),
                try makeRecorder(root, at: 1_800_000_002), try makeRecorder(root, game: "starrail", at: 1_800_000_003))
        }
        for recorder in [old, latest, other] {
            recorder.finish(reason: "ended")
            await recorder.waitUntilFinished()
        }
        try await BlockingIO.run {
            let paths = AppPaths(root: root)
            let store = RecordingStore(paths: paths)
            let fs = try ContainedFileSystem(root: paths.logs)
            let invalid = try SafeRelativePath("Recordings/genshin-20270115-080010")
            try fs.createDirectory(at: invalid)
            try fs.createSymbolicLink(at: SafeRelativePath("Recordings/genshin-20270115-080011"),
                target: latest.directory.lastPathComponent)
            try await store.prune(keepingPerGame: 2, totalBytes: .max, running: [])
            #expect(try store.list().map(\.name) == [live.name, latest.name, other.name])
            try await store.prune(keepingPerGame: 2, totalBytes: 0, running: [other.name])
            #expect(try store.list().map(\.name) == [live.name, other.name])
            #expect(try fs.itemType(at: invalid) == .directory)
            try fs.writeLaunchAtomically(Data("nested transcript".utf8),
                to: SafeRelativePath("Recordings/\(live.name)/genshin-20261223-144125.log"))
            #expect(try LaunchLogFiles.latestSessionLogURLs(in: paths.logs).isEmpty)
        }
        live.finish(reason: "ended")
        await live.waitUntilFinished()
    }

    @Test func repeatedBusyPassesCoalesceIntoATrailingPrune() async throws {
        let temp = try TempDir(), root = temp.url
        let old = try await BlockingIO.run { try makeRecorder(root) }
        let newest = try await BlockingIO.run { try makeRecorder(root, at: 1_800_000_010) }
        for recorder in [old, newest] {
            recorder.finish(reason: "ended")
            await recorder.waitUntilFinished()
        }
        let paths = AppPaths(root: root), gate = BlockingTestGate()
        let firstOps = MaintenanceTestOps(stallRemoving: old.name, gate: gate)
        let bypassed = MaintenanceTestOps()
        let trailing = MaintenanceTestOps()
        let first = Task {
            try await BlockingIO.run {
                try await RecordingStore(paths: paths, fileOps: firstOps).prune(keepingPerGame: 1, running: [])
            }
        }
        defer { gate.release() }
        try await gate.entered.wait()
        try await BlockingIO.run {
            let directory = try ContainedFileSystem(root: paths.logs.appendingPathComponent("Recordings"))
            let contention = try directory.withRootDirectoryDescriptor { fd in
                let result = flock(fd, LOCK_EX | LOCK_NB), code = errno
                if result == 0 { _ = flock(fd, LOCK_UN) }
                return result == -1 && (code == EWOULDBLOCK || code == EAGAIN)
            }
            #expect(contention)
            try await RecordingStore(paths: paths, fileOps: bypassed).prune(keepingPerGame: 0, running: [])
            try await RecordingStore(paths: paths, fileOps: trailing).prune(keepingPerGame: 0, running: [])
            #expect(try RecordingStore(paths: paths).list().count == 2)
        }
        gate.release()
        try await first.value
        let remaining = try await BlockingIO.run { try RecordingStore(paths: paths).list() }
        #expect(remaining.isEmpty)
        #expect(firstOps.removed.withLock { $0 } == [old.name])
        #expect(bypassed.removed.withLock { $0 }.isEmpty)
        #expect(trailing.removed.withLock { $0 } == [newest.name])
    }

    @Test func fullDiskPruneDoesNotCreateAStoreLockFile() async throws {
        let temp = try TempDir(), root = temp.url
        let recorder = try await BlockingIO.run { try makeRecorder(root) }
        recorder.finish(reason: "ended")
        await recorder.waitUntilFinished()
        try await BlockingIO.run {
            let paths = AppPaths(root: root), ops = MaintenanceTestOps(refuseNewLock: true)
            let store = RecordingStore(paths: paths, fileOps: ops)
            try await store.prune(keepingPerGame: 0, running: [])
            #expect(try store.list().isEmpty)
            let fs = try ContainedFileSystem(root: paths.logs)
            #expect(try fs.itemType(at: SafeRelativePath("Recordings/.maintenance.lock")) == nil)
        }
    }

    @Test(arguments: [false, true])
    func failedMergeStillPrunesAndRetriesOnlyOnce(keepFailing: Bool) async throws {
        let temp = try TempDir(), root = temp.url
        let old = try await BlockingIO.run { try makeRecorder(root, at: 1_800_000_000) }
        old.finish(reason: "ended")
        await old.waitUntilFinished()
        try await BlockingIO.run {
            let paths = AppPaths(root: root)
            var recorder: LaunchRecorder? = try makeRecorder(root, at: 1_800_000_001,
                limits: .init(headBytes: 5, tailBytes: 8, segmentBytes: 4))
            let name = try #require(recorder?.name)
            let fs = try ContainedFileSystem(root: #require(recorder?.directory))
            recorder?.receiveForTesting(Data("1000.382:abcdefghijklmnopqrstuvwxyz\n".utf8))
            recorder?.drainForTesting()
            recorder = nil
            // A stopped recording may already have a finished manifest even though its merge failed.
            try RecordingStore.end(fs, manifest: manifest(fs), reason: "lowSpace", at: Date())
            let fault = MergeAfterPruneFault(oldName: old.name, keepFailing: keepFailing)
            let store = RecordingStore(paths: paths, fileOps: fault)
            if keepFailing {
                await #expect(throws: LauncherError.self) { try await store.maintain(finalize: true, keepingPerGame: 0, running: []) }
            } else {
                try await store.maintain(finalize: true, keepingPerGame: 0, running: [])
            }
            #expect(fault.attempts == 2)
            #expect(try store.list().map(\.name) == [name])
            #expect(try manifest(fs).stopReason == "lowSpace")
            #expect(try (fs.itemType(at: SafeRelativePath("wine.log.tail-state")) != nil) == keepFailing)
        }
    }

    @Test func stoppedRecordingCanRetryItsMergeWithoutReplacingTheStopReason() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), root = temp.url
            let store = RecordingStore(paths: AppPaths(root: root))
            var recorder: LaunchRecorder? = try makeRecorder(root, limits: .init(headBytes: 5, tailBytes: 8, segmentBytes: 4))
            let fs = try ContainedFileSystem(root: #require(recorder?.directory))
            recorder?.receiveForTesting(Data("1000.382:abcdefghijklmnopqrstuvwxyz\n".utf8))
            recorder?.drainForTesting()
            recorder = nil
            let end = Date(timeIntervalSince1970: 1_800_000_010)
            try RecordingStore.end(fs, manifest: manifest(fs), reason: "lowSpace", at: end)
            try await store.finalizeInterrupted(running: [])
            #expect(try read(fs, "wine.log").hasSuffix("tuvwxyz\n"))
            #expect(try manifest(fs).stopReason == "lowSpace")
            #expect(try manifest(fs).endedAt == end)
        }
    }

    @Test func interruptedRecordingIsFinalizedOnlyOnce() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), root = temp.url
            let paths = AppPaths(root: root)
            var recorder: LaunchRecorder? = try makeRecorder(root, limits: .init(headBytes: 5, tailBytes: 8, segmentBytes: 4))
            let directory = try #require(recorder?.directory)
            let fs = try ContainedFileSystem(root: directory)
            recorder?.receiveForTesting(Data("1000.382:abcdefghijklmnopqrstuvwxyz\n".utf8))
            recorder?.drainForTesting()
            recorder = nil
            let store = RecordingStore(paths: paths)
            try await store.finalizeInterrupted(running: [])
            let completed = try manifest(fs)
            #expect(completed.stopReason == "interrupted")
            #expect(try read(fs, "wine.log") == "1000.\n[… 23 bytes left out …]\ntuvwxyz\n")
            try await store.finalizeInterrupted(running: [])
            #expect(try manifest(fs).endedAt == completed.endedAt)
        }
    }
}


private final class MaintenanceTestOps: AllocationFileOps, Sendable {
    private let system = SystemFileOps()
    private let stallRemoving: String?
    private let gate: BlockingTestGate?
    private let refuseNewLock: Bool
    let removed = Mutex<[String]>([])

    init(stallRemoving: String? = nil, gate: BlockingTestGate? = nil, refuseNewLock: Bool = false) {
        self.stallRemoving = stallRemoving
        self.gate = gate
        self.refuseNewLock = refuseNewLock
    }

    func beginAllocation() {}
    func endAllocation() {}
    func openedForWriting(_ descriptor: Int32) throws {
        guard refuseNewLock else { return }
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let name = path.withUnsafeMutableBufferPointer { buffer -> String? in
            guard fcntl(descriptor, F_GETPATH, buffer.baseAddress!) == 0 else { return nil }
            return String(cString: buffer.baseAddress!)
        }
        if name?.hasSuffix("/.maintenance.lock") == true {
            throw LauncherError.fileSystemFailure("Simulated disk full creating store lock", code: ENOSPC)
        }
    }

    func write(_ descriptor: Int32, bytes: UnsafeRawBufferPointer) throws -> Int { try system.write(descriptor, bytes: bytes) }
    func synchronize(_ descriptor: Int32, durable: Bool) throws { try system.synchronize(descriptor, durable: durable) }

    func rename(from source: String, in sourceDirectory: Int32, to destination: String,
        in destinationDirectory: Int32, exclusive: Bool) throws {
        try system.rename(from: source, in: sourceDirectory, to: destination, in: destinationDirectory, exclusive: exclusive)
    }

    func unlink(_ name: String, in directory: Int32, isDirectory: Bool) throws {
        if name == "manifest.json", let stallRemoving {
            var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            let matches = path.withUnsafeMutableBufferPointer { buffer in
                fcntl(directory, F_GETPATH, buffer.baseAddress!) == 0 &&
                    String(cString: buffer.baseAddress!).hasSuffix("/" + stallRemoving)
            }
            if matches { gate?.block() }
        }
        try system.unlink(name, in: directory, isDirectory: isDirectory)
        if isDirectory { removed.withLock { $0.append(name) } }
    }
}

private final class MergeAfterPruneFault: FileOps, Sendable {
    private let system = SystemFileOps()
    private let state = Mutex((attempts: 0, pruned: false))
    let oldName: String
    let keepFailing: Bool
    init(oldName: String, keepFailing: Bool) {
        self.oldName = oldName
        self.keepFailing = keepFailing
    }
    var attempts: Int { state.withLock { $0.attempts } }

    func write(_ fd: Int32, bytes: UnsafeRawBufferPointer) throws -> Int { try system.write(fd, bytes: bytes) }
    func synchronize(_ fd: Int32, durable: Bool) throws { try system.synchronize(fd, durable: durable) }

    func rename(from source: String, in sourceDirectory: Int32, to destination: String,
        in destinationDirectory: Int32, exclusive: Bool) throws {
        if destination == "wine.log.tail-state", state.withLock({
            if !$0.pruned || keepFailing { $0.attempts += 1; return true }
            if $0.attempts == 1 { $0.attempts += 1 }
            return false
        }) { throw LauncherError.fileSystemFailure("Simulated full recording volume", code: ENOSPC) }
        try system.rename(from: source, in: sourceDirectory, to: destination, in: destinationDirectory, exclusive: exclusive)
    }

    func unlink(_ name: String, in directory: Int32, isDirectory: Bool) throws {
        try system.unlink(name, in: directory, isDirectory: isDirectory)
        if isDirectory, name == oldName { state.withLock { $0.pruned = true } }
    }
}
