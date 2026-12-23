// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Darwin
import Foundation
import Launch
import LauncherCore
import Synchronization
import Testing
import TestSupport

@Suite(.timeLimit(.minutes(1))) struct RecordingLogTests {
    private static let name = try! SafeRelativePath("wine.log")

    @Test func shortLogIsByteIdentical() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fs = try ContainedFileSystem(root: temp.url)
            let log = try RecordingLog(fs: fs, name: Self.name, headBytes: 5, tailBytes: 8, segmentBytes: 4)
            let bytes = Data([0x61, 0x00, 0xff, 0x0a])
            log.append(bytes)
            try log.finish()
            #expect(try fs.readFile(at: Self.name, maxBytes: 1024) == bytes)
            #expect(try fs.contentsOfRootDirectory() == [Self.name])
        }
    }

    @Test func tailWithoutOmissionHasNoMarker() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fs = try ContainedFileSystem(root: temp.url)
            let log = try RecordingLog(fs: fs, name: Self.name, headBytes: 5, tailBytes: 8, segmentBytes: 4)
            let text = "one\ntwo\nthree"
            log.append(Data(text.utf8))
            try log.finish()
            #expect(try read(fs) == text)
        }
    }

    @Test func retainsExactHeadAndTailWhenThereAreNoLineBreaks() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fs = try ContainedFileSystem(root: temp.url)
            let log = try RecordingLog(fs: fs, name: Self.name, headBytes: 5, tailBytes: 8, segmentBytes: 4)
            log.append(Data("abcdefghijklmnopqrstuvwxyz".utf8))
            #expect(try fs.size(at: SafeRelativePath("wine.log.tail-000001")) == nil)
            #expect(try fs.size(at: SafeRelativePath("wine.log.tail-000006")) == 1)
            try log.finish()
            #expect(try read(fs) == "abcde\n[… 13 bytes left out …]\nstuvwxyz")
            #expect(try fs.contentsOfRootDirectory() == [Self.name])
        }
    }

    @Test func omissionKeepsWholeShortLinesAcrossAppendsAndSegments() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fs = try ContainedFileSystem(root: temp.url)
            let log = try RecordingLog(fs: fs, name: Self.name, headBytes: 7, tailBytes: 9, segmentBytes: 4)
            for chunk in ["one\nse", "cond\nthird", "\nfour", "th\nla", "st\n"] {
                log.append(Data(chunk.utf8))
            }
            try log.finish()
            #expect(try read(fs) == "one\n\n[… 20 bytes left out …]\nlast\n")
        }
    }

    @Test func multiMegabyteUnterminatedLineUsesBoundedWritesAndKeepsItsEnds() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), ops = RecordingFaults()
            let fs = try ContainedFileSystem(root: temp.url, fileOps: ops)
            let log = try RecordingLog(fs: fs, name: Self.name, headBytes: 64 << 10, tailBytes: 96 << 10, segmentBytes: 128 << 10)
            let head = Data(repeating: 0x61, count: 64 << 10), tail = Data(repeating: 0x7a, count: 96 << 10)
            var bytes = head
            bytes.append(Data(repeating: 0x62, count: (3 << 20) - head.count - tail.count))
            bytes.append(tail)
            log.append(bytes)
            try log.finish()
            let expected = head + Data("\n[… 2981888 bytes left out …]\n".utf8) + tail
            #expect(try fs.readFile(at: Self.name, maxBytes: 200 << 10) == expected)
            #expect(ops.maximumWrite <= 64 << 10)
        }
    }

    @Test func aPartialDiskFullWriteStopsRecordingAndReportsOnce() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), ops = RecordingFaults()
            let fs = try ContainedFileSystem(root: temp.url, fileOps: ops)
            let log = try RecordingLog(fs: fs, name: Self.name, headBytes: 32, tailBytes: 8, segmentBytes: 4)
            log.append(Data("before".utf8))
            ops.shortNextWrite()
            log.append(Data("partial".utf8))
            log.append(Data("discarded".utf8))
            #expect(throws: RecordingLog.Failure.writeFailed) { try log.finish() }
            try log.finish()
            #expect(try read(fs) == "beforep")
        }
    }

    @Test func aTailWriteFailureCanBeReportedBeforeFinish() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), ops = RecordingFaults()
            let fs = try ContainedFileSystem(root: temp.url, fileOps: ops)
            let log = try RecordingLog(fs: fs, name: Self.name, headBytes: 6, tailBytes: 8, segmentBytes: 4)
            log.append(Data("beforeold".utf8))
            #expect(log.takeWriteFailure() == nil)
            ops.shortNextWrite()
            log.append(Data("partial".utf8))
            #expect(log.takeWriteFailure() == .writeFailed)
            #expect(log.takeWriteFailure() == nil)
            log.append(Data("discarded".utf8))

            // The merge can still be out of space after the writer stops.
            ops.shortNextWrite()
            #expect(throws: LauncherError.self) { try log.finish() }
            #expect(try read(fs) == "before")
            #expect(try fs.size(at: SafeRelativePath("wine.log.tail-000001")) == 4)

            try RecordingLog.finalize(fs: fs, name: Self.name)
            try log.finish()
            #expect(try read(fs) == "beforeoldp")
        }
    }

    @Test func finalizeAfterWriterDisappearsKeepsTail() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fs = try ContainedFileSystem(root: temp.url)
            try writeInterruptedLog(fs)
            try RecordingLog.finalize(fs: fs, name: Self.name)
            #expect(try read(fs) == "abcde\n[… 13 bytes left out …]\nstuvwxyz")
        }
    }

    @Test func finalizeRetriesEveryMergeAndCleanupBoundary() async throws {
        try await BlockingIO.run {
            let baseline = try TempDir(), recorder = RecordingFaults()
            let baselineFS = try ContainedFileSystem(root: baseline.url, fileOps: recorder)
            try writeInterruptedLog(baselineFS)
            recorder.arm(interruptAfter: nil)
            try RecordingLog.finalize(fs: baselineFS, name: Self.name)
            let steps = recorder.steps
            #expect(steps > 10)
            let expected = try read(baselineFS)

            for step in 1...steps {
                let temp = try TempDir(), ops = RecordingFaults()
                let interrupted = try ContainedFileSystem(root: temp.url, fileOps: ops)
                try writeInterruptedLog(interrupted)
                ops.arm(interruptAfter: step)
                #expect(throws: RecordingFaults.Interrupted.self, "After filesystem step \(step)") {
                    try RecordingLog.finalize(fs: interrupted, name: Self.name)
                }
                let recovered = try ContainedFileSystem(root: temp.url)
                try RecordingLog.finalize(fs: recovered, name: Self.name)
                try RecordingLog.finalize(fs: recovered, name: Self.name)
                #expect(try read(recovered) == expected, "After filesystem step \(step)")
                #expect(try recovered.contentsOfRootDirectory() == [Self.name])
            }
        }
    }

    private func writeInterruptedLog(_ fs: ContainedFileSystem) throws {
        let log = try RecordingLog(fs: fs, name: Self.name, headBytes: 5, tailBytes: 8, segmentBytes: 4)
        log.append(Data("abcdefghijklmnopqrstuvwxyz".utf8))
    }

    private func read(_ fs: ContainedFileSystem) throws -> String {
        String(decoding: try fs.readFile(at: Self.name, maxBytes: 1024), as: UTF8.self)
    }
}

private final class RecordingFaults: FileOps, Sendable {
    struct Interrupted: Error {}
    private struct State {
        var steps = 0
        var interruptAfter: Int?
        var shortWrite = false
        var maximumWrite = 0
    }
    private let state = Mutex(State())
    private let system = SystemFileOps()

    var steps: Int { state.withLock { $0.steps } }
    var maximumWrite: Int { state.withLock { $0.maximumWrite } }

    func arm(interruptAfter: Int?) {
        state.withLock { $0.steps = 0; $0.interruptAfter = interruptAfter }
    }

    func shortNextWrite() {
        state.withLock { $0.shortWrite = true }
    }

    func write(_ descriptor: Int32, bytes: UnsafeRawBufferPointer) throws -> Int {
        let short = state.withLock { state in
            state.maximumWrite = max(state.maximumWrite, bytes.count)
            let short = state.shortWrite
            state.shortWrite = false
            return short
        }
        if short {
            _ = try system.write(descriptor, bytes: UnsafeRawBufferPointer(start: bytes.baseAddress, count: 1))
            throw LauncherError.fileSystemFailure("Simulated full volume", code: ENOSPC)
        }
        let count = try system.write(descriptor, bytes: bytes)
        try checkpoint()
        return count
    }

    func synchronize(_ descriptor: Int32, durable: Bool) throws {
        try system.synchronize(descriptor, durable: durable)
        try checkpoint()
    }

    func rename(from source: String, in sourceDirectory: Int32, to destination: String,
        in destinationDirectory: Int32, exclusive: Bool) throws {
        try system.rename(from: source, in: sourceDirectory, to: destination, in: destinationDirectory, exclusive: exclusive)
        try checkpoint()
    }

    func unlink(_ name: String, in directory: Int32, isDirectory: Bool) throws {
        try system.unlink(name, in: directory, isDirectory: isDirectory)
        if !name.hasPrefix(".macgacha-launch-write-") { try checkpoint() }
    }

    private func checkpoint() throws {
        let interrupted = state.withLock { state in
            state.steps += 1
            return state.steps == state.interruptAfter
        }
        if interrupted { throw Interrupted() }
    }
}
