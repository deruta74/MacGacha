// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
@testable import Launch
import LauncherCore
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
            try store.prune(keepingPerGame: 2, totalBytes: .max, running: [])
            #expect(try store.list().map(\.name) == [live.name, latest.name, other.name])
            try store.prune(keepingPerGame: 2, totalBytes: 0, running: [other.name])
            #expect(try store.list().map(\.name) == [live.name, other.name])
            #expect(try fs.itemType(at: invalid) == .directory)
            try fs.writeLaunchAtomically(Data("nested transcript".utf8),
                to: SafeRelativePath("Recordings/\(live.name)/genshin-20261223-144125.log"))
            #expect(try LaunchLogFiles.latestSessionLogURLs(in: paths.logs).isEmpty)
        }
        live.finish(reason: "ended")
        await live.waitUntilFinished()
    }

    @Test func stoppedRecordingCanRetryItsMergeWithoutReplacingTheStopReason() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), root = temp.url
            let store = RecordingStore(paths: AppPaths(root: root))
            var recorder: LaunchRecorder? = try makeRecorder(root, limits: .init(headBytes: 5, tailBytes: 8, segmentBytes: 4))
            let fs = try ContainedFileSystem(root: #require(recorder?.directory))
            recorder?.receiveForTesting(Data("abcdefghijklmnopqrstuvwxyz\n".utf8))
            recorder?.drainForTesting()
            recorder = nil
            let end = Date(timeIntervalSince1970: 1_800_000_010)
            try RecordingStore.end(fs, manifest: manifest(fs), reason: "lowSpace", at: end)
            try store.finalizeInterrupted(running: [])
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
            recorder?.receiveForTesting(Data("abcdefghijklmnopqrstuvwxyz\n".utf8))
            recorder?.drainForTesting()
            recorder = nil
            let store = RecordingStore(paths: paths)
            try store.finalizeInterrupted(running: [])
            let completed = try manifest(fs)
            #expect(completed.stopReason == "interrupted")
            #expect(try read(fs, "wine.log") == "abcde\n[… 14 bytes left out …]\ntuvwxyz\n")
            try store.finalizeInterrupted(running: [])
            #expect(try manifest(fs).endedAt == completed.endedAt)
        }
    }
}
