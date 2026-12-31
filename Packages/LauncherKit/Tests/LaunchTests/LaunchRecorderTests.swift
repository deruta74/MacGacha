// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Darwin
import Foundation
@testable import Launch
import Synchronization
import LauncherCore
import TestSupport
import Testing

@Suite(.timeLimit(.minutes(1))) struct LaunchRecorderTests {
    @Test func outputAndSplitHUDLineDrainBeforeManifestEnds() async throws {
        let temp = try TempDir(), root = temp.url
        let recorder = try await BlockingIO.run { try makeRecorder(root) }
        recorder.receiveForTesting(Data("2026-12-23 14:41:25.170 wine[1:2] metal-HUD: 17,3.2,".utf8))
        recorder.receiveForTesting(Data("5.4,8.00,0.00\nordinary\n".utf8))
        recorder.append(line: "stage spawn")
        recorder.finish(reason: "ended")
        recorder.finish(reason: "duplicate")
        await recorder.waitUntilFinished()
        try await BlockingIO.run {
            let fs = try ContainedFileSystem(root: recorder.directory)
            #expect(try mode(recorder.directory) == 0o700)
            for name in ["wine.log", "timeline.log", "metal-hud.csv", "manifest.json"] {
                #expect(try mode(recorder.directory.appendingPathComponent(name)) == 0o600)
            }
            let wine = try read(fs, "wine.log")
            #expect(wine.hasPrefix("2026-12-23 14:41:25.170 wine[1:2] metal-HUD: 17,3.2,5.4,8.00,0.00\n~"))
            #expect(wine.hasSuffix(" ordinary\n"))
            #expect(try read(fs, "metal-hud.csv").split(separator: "\n").count == 2)
            #expect(try read(fs, "timeline.log").contains("stage spawn"))
            let record = try manifest(fs)
            #expect(record.endedAt != nil)
            #expect(record.stopReason == "ended")
        }
    }

    @Test(arguments: [false, true])
    func overflowMarkersSitBetweenIntactChunksWithAStalledWriter(packetLimit: Bool) async throws {
        let temp = try TempDir(), root = temp.url
        let gate = BlockingTestGate()
        defer { gate.release() }
        let first = Mutex(true)
        let recorder = try await BlockingIO.run {
            try makeRecorder(root, limits: .init(bufferBytes: packetLimit ? 32 << 20 : 12,
                bufferPackets: packetLimit ? 1 : 4096), now: { Date(timeIntervalSince1970: 0) }, beforeWrite: {
                let shouldWait = first.withLock { state in
                    defer { state = false }
                    return state
                }
                if shouldWait { gate.block() }
            })
        }
        recorder.receiveForTesting(Data("first\n".utf8))
        try await gate.entered.wait()
        recorder.receiveForTesting(Data("lost one\n".utf8))
        // Timeline events have a separate budget even while the child writer is full.
        #expect(recorder.mark())
        recorder.receiveForTesting(Data("lost two\n".utf8))
        gate.release()
        try await BlockingIO.run {
            recorder.drainForTesting()
            recorder.receiveForTesting(Data("last\n".utf8))
        }
        recorder.finish(reason: "ended")
        await recorder.waitUntilFinished()
        let fs = try ContainedFileSystem(root: recorder.directory)
        #expect(try read(fs, "wine.log") == "~1970-01-01T00:00:00.000Z first\n\n[… 18 bytes dropped by recorder …]\n~1970-01-01T00:00:00.000Z last\n")
        let summary = try RecordingSummary.render(in: fs, manifest: manifest(fs))
        #expect(summary.contains("wine.log: 18 bytes dropped by the recorder queue"))
        #expect(try read(fs, "timeline.log") == "~1970-01-01T00:00:00.000Z user marker\n")
        #expect(summary.contains("00:00:00.000Z user marker"))
    }

    @Test(arguments: ["millisecond", "bytes", "gap"])
    func adjacentWritesShareOneQueueSlotWithinReceiptAndBudget(boundary: String) async throws {
        let temp = try TempDir(), root = temp.url
        let gate = BlockingTestGate(), clock = Mutex(Date(timeIntervalSince1970: 0))
        defer { gate.release() }
        let recorder = try await BlockingIO.run {
            try makeRecorder(root, limits: .init(bufferBytes: boundary == "bytes" ? 15 : 20,
                bufferPackets: boundary == "millisecond" ? 2 : 3),
                now: { clock.withLock { $0 } }, beforeWrite: { gate.block() })
        }
        recorder.receiveForTesting(Data("busy\n".utf8))
        try await gate.entered.wait()
        recorder.receiveForTesting(Data("two\n".utf8))
        clock.withLock { $0 = Date(timeIntervalSince1970: 0.0004) }
        recorder.receiveForTesting(Data("three\n".utf8))
        if boundary == "millisecond" { clock.withLock { $0 = Date(timeIntervalSince1970: 0.100) } }
        if boundary == "gap" {
            recorder.receiveForTesting(Data("lost!\n".utf8))
            recorder.receiveForTesting(Data("last\n".utf8))
        } else {
            recorder.receiveForTesting(Data("lost\n".utf8))
        }
        gate.release()
        recorder.finish(reason: "ended")
        await recorder.waitUntilFinished()
        let output = try read(ContainedFileSystem(root: recorder.directory), "wine.log")
        #expect(output.contains("00:00:00.000Z three\n"))
        if boundary == "gap" {
            #expect(output.contains("6 bytes dropped by recorder …]\n~1970-01-01T00:00:00.000Z last\n"))
        } else {
            #expect(output.contains("5 bytes dropped by recorder"))
        }
        #expect(!output.contains("lost"))
    }

    @Test func lowSpaceReducesAtStartAndStopsOnTheMinute() async throws {
        let temp = try TempDir(), root = temp.url, disk = RecordingTestDisk(), clock = ManagerClock()
        let events = Mutex<[String]>([])
        let recorder = try await BlockingIO.run {
            try LaunchRecorder.start(paths: AppPaths(root: root), game: "genshin",
                settings: DebugModeSettings(enabled: true, profile: .graphics),
                startedAt: Date(timeIntervalSince1970: 1_800_000_000),
                bootSessionUUID: "33D5C991-B5EB-4C0C-AE05-914B2F207CD8", uptimeOffset: 0,
                disk: disk, clock: clock, now: { Date(timeIntervalSince1970: 1_800_000_060) },
                failure: { reason in events.withLock { $0.append(reason) } })
        }
        #expect(recorder.activity?.profile == .standard)
        #expect(recorder.activity?.reduced == true)
        #expect(recorder.activity?.canCaptureFreeze == true)
        await clock.waitForSleep(1, duration: .seconds(60))
        disk.bytes.withLock { $0 = 1 << 30 }
        clock.advance(by: .seconds(60))
        await recorder.waitUntilFinished()
        #expect(recorder.activity == nil)
        let fs = try ContainedFileSystem(root: recorder.directory)
        let result = try manifest(fs)
        #expect(result.reducedForSpace)
        #expect(result.profile == "standard")
        #expect(result.stopReason == "lowSpace")
        #expect(events.withLock { $0 } == ["lowSpace"])
    }

    @Test func untimedChildLinesUseTheirFirstReceiptAndLongLinesAreStampedOnce() async throws {
        let temp = try TempDir(), root = temp.url
        let time = Mutex(Date(timeIntervalSince1970: 0))
        let gate = BlockingTestGate()
        defer { gate.release() }
        let first = Mutex(true)
        let recorder = try await BlockingIO.run {
            try makeRecorder(root, now: { time.withLock { $0 } }, beforeWrite: {
                let stall = first.withLock { value in
                    defer { value = false }
                    return value
                }
                if stall { gate.block() }
            })
        }
        let wine = "1000.382:00e8:00ec:warn:d3d:example\n"
        let nslog = "2026-12-23 14:41:25.170 wine[1:2] ordinary\n"
        recorder.receiveForTesting(Data((wine + nslog + "start").utf8))
        try await gate.entered.wait()
        time.withLock { $0 = Date(timeIntervalSince1970: 2) }
        let long = String(repeating: "a", count: 70 << 10)
        recorder.receiveForTesting(Data((" end\n" + long).utf8))
        time.withLock { $0 = Date(timeIntervalSince1970: 3) }
        recorder.receiveForTesting(Data(" tail\nnew line".utf8))
        time.withLock { $0 = Date(timeIntervalSince1970: 59) }
        gate.release()
        recorder.finish(reason: "ended")
        await recorder.waitUntilFinished()
        let fs = try ContainedFileSystem(root: recorder.directory)
        let expected = wine + nslog + "~1970-01-01T00:00:00.000Z start end\n"
            + "~1970-01-01T00:00:02.000Z " + long + " tail\n"
            + "~1970-01-01T00:00:03.000Z new line"
        #expect(try read(fs, "wine.log") == expected)
    }

    @Test func rateLimitKeepsTheFirstHundredPerKeyAndSummarizesOnlySuppressedTimes() async throws {
        let temp = try TempDir(), root = temp.url
        let recorder = try await BlockingIO.run { try makeRecorder(root) }
        let first = "42.100:00e8:00ec:trace:seh:__processing_throw ()\n"
        let other = "42.100:00e8:00ec:trace:mmdevapi:__processing_throw ()\n"
        let exemptError = "43.000:00e8:00ec:err:seh:__processing_throw ignored\n"
        let exemptFixme = "43.000:00e8:00ec:fixme:seh:__processing_throw ignored\n"
        let malformed = "44.000:not-a-pid:00ec:trace:seh:__processing_throw keep\n"
        var input = "", retained = ""
        for _ in 0..<100 { input += first + other; retained += first + other }
        input += "43.000:00ff:00aa:trace:seh:__processing_throw ()\n"
        input += String(repeating: exemptError + exemptFixme + malformed, count: 105)
        retained += String(repeating: exemptError + exemptFixme + malformed, count: 105)
        input += "49.999:00ff:00aa:trace:seh:__processing_throw ()\n"
        input += "49.999:00ff:00aa:trace:mmdevapi:__processing_throw ()\n"
        let boundary = "50.000:00e8:00ec:warn:seh:other archive\n"
        input += boundary
        retained += "[… 2 more lines from trace:seh:__processing_throw between 43.000 and 49.999 …]\n"
        retained += "[… 1 more lines from trace:mmdevapi:__processing_throw between 49.999 and 49.999 …]\n"
        retained += boundary
        recorder.receiveForTesting(Data(input.utf8))
        recorder.finish(reason: "ended")
        await recorder.waitUntilFinished()
        #expect(try read(ContainedFileSystem(root: recorder.directory), "wine.log") == retained)
    }

    @Test func wrapAndBackwardJumpOverOneSecondResetEvenWithinAWindow() async throws {
        let temp = try TempDir(), root = temp.url
        let recorder = try await BlockingIO.run { try makeRecorder(root) }
        let key = "trace:seh:__processing_throw"
        var input = "", expected = ""
        for timestamp in ["4294967.290", "0005.999", "0004.998"] {
            let line = "\(timestamp):00e8:00ec:\(key) ()\n"
            input += String(repeating: line, count: 101)
            expected += String(repeating: line, count: 100)
            expected += "[… 1 more lines from \(key) between \(timestamp) and \(timestamp) …]\n"
        }
        recorder.receiveForTesting(Data(input.utf8))
        recorder.finish(reason: "ended")
        await recorder.waitUntilFinished()
        #expect(try read(ContainedFileSystem(root: recorder.directory), "wine.log") == expected)
    }

    @Test func backwardSkewStaysInTheCurrentWindowAndSummaryUsesExtremes() async throws {
        let temp = try TempDir(), root = temp.url
        let recorder = try await BlockingIO.run { try makeRecorder(root) }
        let line = ":00e8:00ec:trace:seh:__processing_throw ()\n"
        let retained = String(repeating: "100.005" + line, count: 100)
        let skewed = ["100.010", "99.999", "98.999", "100.020", "100.015"].map { $0 + line }.joined()
        let next = "110.000" + line
        recorder.receiveForTesting(Data((retained + skewed + next).utf8))
        recorder.finish(reason: "ended")
        await recorder.waitUntilFinished()
        let expected = retained + "[… 5 more lines from trace:seh:__processing_throw between 98.999 and 100.020 …]\n" + next
        #expect(try read(ContainedFileSystem(root: recorder.directory), "wine.log") == expected)
    }

    @Test func onlyTraceAndWarnAreLimitedAndLoaddllAlwaysPasses() async throws {
        let temp = try TempDir(), root = temp.url
        let recorder = try await BlockingIO.run { try makeRecorder(root) }
        let through = ["err:seh:example", "fixme:seh:example", "info:seh:example", "debug:seh:example",
            "trace:loaddll:build_module", "warn:loaddll:build_module"].map { "120.100:00e8:00ec:\($0) ()\n" }
        let exempt = String(repeating: through.joined(), count: 101)
        let warn = "120.100:00e8:00ec:warn:seh:example ()\n"
        recorder.receiveForTesting(Data((exempt + String(repeating: warn, count: 101)).utf8))
        recorder.finish(reason: "ended")
        await recorder.waitUntilFinished()
        let expected = exempt + String(repeating: warn, count: 100)
            + "[… 1 more lines from warn:seh:example between 120.100 and 120.100 …]\n"
        #expect(try read(ContainedFileSystem(root: recorder.directory), "wine.log") == expected)
    }

    @Test func dispatchExceptionKeepsAThousandLinesWithoutRaisingOtherAllowances() async throws {
        let temp = try TempDir(), root = temp.url
        let recorder = try await BlockingIO.run { try makeRecorder(root) }
        let dispatch = "130.100:00e8:00ec:trace:seh:dispatch_exception record\n"
        let other = "130.100:00e8:00ec:trace:seh:dispatch_exception_other record\n"
        recorder.receiveForTesting(Data((String(repeating: dispatch, count: 1001) + String(repeating: other, count: 101)).utf8))
        recorder.finish(reason: "ended")
        await recorder.waitUntilFinished()
        let expected = String(repeating: dispatch, count: 1000) + String(repeating: other, count: 100)
            + "[… 1 more lines from trace:seh:dispatch_exception between 130.100 and 130.100 …]\n"
            + "[… 1 more lines from trace:seh:dispatch_exception_other between 130.100 and 130.100 …]\n"
        #expect(try read(ContainedFileSystem(root: recorder.directory), "wine.log") == expected)
    }

    @Test func aFragmentedLineUsesOneAllowanceAndItsSuppressedContinuationIsDropped() async throws {
        let temp = try TempDir(), root = temp.url
        let recorder = try await BlockingIO.run { try makeRecorder(root) }
        let header = "60.001:00e8:00ec:trace:seh:__processing_throw "
        let short = header + "()\n"
        let long = String(repeating: "x", count: 65 << 10)
        let retained = String(repeating: short, count: 99)
        recorder.receiveForTesting(Data(retained.utf8))
        recorder.receiveForTesting(Data((header + long).utf8))
        recorder.receiveForTesting(Data(" kept\n".utf8))
        recorder.receiveForTesting(Data((header + long).utf8))
        recorder.receiveForTesting(Data(" dropped\n61.002:00e8:00ec:trace:seh:other ()\n".utf8))
        recorder.finish(reason: "ended")
        await recorder.waitUntilFinished()
        let note = "[… 1 more lines from trace:seh:__processing_throw between 60.001 and 60.001 …]\n"
        let expected = retained + header + long + " kept\n61.002:00e8:00ec:trace:seh:other ()\n" + note
        #expect(try read(ContainedFileSystem(root: recorder.directory), "wine.log") == expected)
    }

    @Test func overflowInTheMiddleOfASuppressedLineDoesNotLeakItsRemainder() async throws {
        let temp = try TempDir(), root = temp.url
        let gate = BlockingTestGate(), writes = Mutex(0)
        defer { gate.release() }
        let recorder = try await BlockingIO.run {
            try makeRecorder(root, limits: .init(bufferPackets: 1), beforeWrite: {
                if writes.withLock({ $0 += 1; return $0 }) == 2 { gate.block() }
            })
        }
        let header = "90.001:00e8:00ec:trace:seh:__processing_throw "
        let retained = String(repeating: header + "()\n", count: 100)
        try await BlockingIO.run {
            recorder.receiveForTesting(Data(retained.utf8))
            recorder.drainForTesting()
        }
        let block = String(repeating: "x", count: 65 << 10)
        recorder.receiveForTesting(Data((header + block).utf8))
        try await gate.entered.wait()
        recorder.receiveForTesting(Data(block.utf8))
        gate.release()
        let next = "91.002:00e8:00ec:trace:seh:other ()\n"
        try await BlockingIO.run {
            recorder.drainForTesting()
            recorder.receiveForTesting(Data(("silence this remainder\n" + next).utf8))
        }
        recorder.finish(reason: "ended")
        await recorder.waitUntilFinished()
        let expected = retained + "\n[… 66560 bytes dropped by recorder …]\n" + next
            + "[… 1 more lines from trace:seh:__processing_throw between 90.001 and 90.001 …]\n"
        #expect(try read(ContainedFileSystem(root: recorder.directory), "wine.log") == expected)
    }

    @Test func suppressedNewlineDoesNotSilenceTheRemainderOfANewErrorLine() async throws {
        let temp = try TempDir(), root = temp.url
        let gate = BlockingTestGate(), writes = Mutex(0)
        defer { gate.release() }
        let recorder = try await BlockingIO.run {
            try makeRecorder(root, limits: .init(bufferPackets: 1), beforeWrite: {
                if writes.withLock({ $0 += 1; return $0 }) == 2 { gate.block() }
            })
        }
        let trace = "90.001:00e8:00ec:trace:seh:__processing_throw ()\n"
        let retained = String(repeating: trace, count: 100)
        try await BlockingIO.run {
            recorder.receiveForTesting(Data(retained.utf8))
            recorder.drainForTesting()
        }
        recorder.receiveForTesting(Data(trace.utf8))
        try await gate.entered.wait()
        let errorPrefix = Data(("90.002:00e8:00ec:err:seh:report " + String(repeating: "x", count: 65 << 10)).utf8)
        recorder.receiveForTesting(errorPrefix)
        gate.release()
        try await BlockingIO.run {
            recorder.drainForTesting()
            recorder.receiveForTesting(Data("error remainder\n".utf8))
        }
        recorder.finish(reason: "ended")
        await recorder.waitUntilFinished()
        let expected = retained + "\n[… \(errorPrefix.count) bytes dropped by recorder …]\nerror remainder\n"
            + "[… 1 more lines from trace:seh:__processing_throw between 90.001 and 90.001 …]\n"
        #expect(try read(ContainedFileSystem(root: recorder.directory), "wine.log") == expected)
    }

    @Test(arguments: [false, true])
    func explicitCustomChannelsBypassTheLimiter(extra: Bool) async throws {
        let temp = try TempDir(), root = temp.url
        let settings = DebugModeSettings(enabled: true, profile: .custom, topics: [.errors],
            extraChannels: extra ? "+seh" : "")
        let recorder = try await BlockingIO.run { try makeRecorder(root, settings: settings) }
        let line = "75.200:00e8:00ec:trace:seh:__processing_throw ()\n"
        let input = String(repeating: line, count: 102)
        recorder.receiveForTesting(Data(input.utf8))
        recorder.finish(reason: "ended")
        await recorder.waitUntilFinished()
        let expected = extra ? input : String(repeating: line, count: 100)
            + "[… 2 more lines from trace:seh:__processing_throw between 75.200 and 75.200 …]\n"
        #expect(try read(ContainedFileSystem(root: recorder.directory), "wine.log") == expected)
    }

    @Test func aFullKeyTableLeavesNewKeysUnlimited() async throws {
        let temp = try TempDir(), root = temp.url
        let recorder = try await BlockingIO.run { try makeRecorder(root) }
        var keys = ""
        for index in 0..<2048 { keys += "80.000:0001:0001:trace:seh:call\(index) ()\n" }
        let known = "80.010:0001:0001:trace:seh:call0 ()\n"
        let unknown = String(repeating: "80.020:0001:0001:trace:seh:new_key ()\n", count: 105)
        recorder.receiveForTesting(Data(keys.utf8))
        recorder.receiveForTesting(Data((String(repeating: known, count: 101) + unknown).utf8))
        recorder.finish(reason: "ended")
        await recorder.waitUntilFinished()
        let expected = keys + String(repeating: known, count: 99) + unknown
            + "[… 2 more lines from trace:seh:call0 between 80.010 and 80.010 …]\n"
        #expect(try read(ContainedFileSystem(root: recorder.directory), "wine.log") == expected)
    }

    @Test func recordingZoneNamesFoldersAndStampsBothStreams() async throws {
        let temp = try TempDir(), root = temp.url
        let zone = try #require(TimeZone(identifier: "Europe/Zurich"))
        let timestamp = Date(timeIntervalSince1970: 1_798_045_114.125)
        let recorder = try await BlockingIO.run {
            try makeRecorder(root, at: timestamp.timeIntervalSince1970, timeZone: zone, now: { timestamp })
        }
        recorder.receiveForTesting(Data("untimed\n".utf8))
        recorder.append(line: "launcher event")
        recorder.finish(reason: "ended")
        await recorder.waitUntilFinished()
        let fs = try ContainedFileSystem(root: recorder.directory)
        #expect(recorder.name == "genshin-20261223-175834")
        let json = try #require(JSONSerialization.jsonObject(with: fs.readFile(at: SafeRelativePath("manifest.json"),
            maxBytes: 8192)) as? [String: Any])
        #expect(json["timeZoneIdentifier"] as? String == zone.identifier)
        #expect(try read(fs, "wine.log") == "~2026-12-23T17:58:34.125+01:00 untimed\n")
        #expect(try read(fs, "timeline.log") == "~2026-12-23T17:58:34.125+01:00 launcher event\n")
    }

    @Test func repeatedLocalHourUsesAnOrdinalAndResumeKeepsTheOriginalZone() async throws {
        let temp = try TempDir(), root = temp.url
        let zone = try #require(TimeZone(identifier: "Europe/Zurich"))
        let resumedAt = Date(timeIntervalSince1970: 1_792_891_800.125)
        let (firstName, repeated) = try await BlockingIO.run {
            let first = try makeRecorder(root, at: 1_792_888_200, timeZone: zone)
            let second = try makeRecorder(root, at: 1_792_891_800, timeZone: zone)
            return (first.name, second)
        }
        repeated.finish(reason: "ended")
        await repeated.waitUntilFinished()
        #expect(firstName == "genshin-20261025-023000")
        #expect(repeated.name == "genshin-20261025-023000-2")
        let resumed = try await BlockingIO.run {
            let recorder = try LaunchRecorder.resume(store: RecordingStore(paths: AppPaths(root: root)),
                name: firstName, game: "genshin", clock: ContinuousClock(), disk: RecordingTestDisk(),
                now: { resumedAt }, failure: { _ in })
            return try #require(recorder)
        }
        resumed.append(line: "resumed")
        resumed.finish(reason: "ended")
        await resumed.waitUntilFinished()
        let fs = try ContainedFileSystem(root: resumed.directory)
        #expect(try read(fs, "timeline.log") == "~2026-10-25T02:30:00.125+01:00 resumed\n")
    }

    @Test func socketBatchesPreserveLongLinesTimestampsAndTheFinalFragment() async throws {
        let temp = try TempDir(), root = temp.url
        let long = String(repeating: "x", count: 70 << 10)
        let timed = "1000.382:00e8:00ec:warn:d3d:example\n"
        let bytes = Data((String(repeating: long + "\n" + timed, count: 3) + "tail").utf8)
        let recorder = try await BlockingIO.run {
            let recorder = try makeRecorder(root, now: { Date(timeIntervalSince1970: 0) })
            defer { recorder.finish(reason: "ended") }
            guard case .session(let stream) = recorder.output else { throw LauncherError.io("Missing test stream") }
            let fd = try stream.duplicate()
            defer { close(fd) }
            try bytes.withUnsafeBytes { buffer in
                let base = try #require(buffer.baseAddress)
                var sent = 0
                while sent < buffer.count {
                    let n = Darwin.write(fd, base.advanced(by: sent), min(3071, buffer.count - sent))
                    if n > 0 { sent += n; continue }
                    let code = errno
                    if n < 0 && code == EINTR { continue }
                    try #require(n < 0 && (code == EAGAIN || code == EWOULDBLOCK))
                    var event = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    try #require(Darwin.poll(&event, 1, 3000) > 0)
                }
            }
            return recorder
        }
        await recorder.waitUntilFinished()
        let prefix = "~1970-01-01T00:00:00.000Z "
        let expected = String(repeating: prefix + long + "\n" + timed, count: 3) + prefix + "tail"
        let output = try read(ContainedFileSystem(root: recorder.directory), "wine.log")
        #expect(output.utf8.count == expected.utf8.count)
        #expect(output.utf8.elementsEqual(expected.utf8))
    }

    @Test func stalledSocketCountsFailedNonblockingWritesWithoutSchedulingAssumptions() throws {
        let socket = try #require(LogOutputSocket(label: "MacGacha.tests.stalled-reader", qos: .userInitiated, largeBuffers: true))
        socket.source.activate()
        guard case .session(let stream) = socket.output else { Issue.record("Missing socket output"); return }
        let fd = try stream.duplicate()
        defer { close(fd) }
        try #require(fcntl(fd, F_GETFL) & O_NONBLOCK != 0)
        let payload = Data(repeating: 0x6c, count: 16 << 10)
        var admitted = 0, refused = 0, failedWrites = 0
        // Nothing drains the peer until the sending loop is complete.
        for _ in 0..<512 {
            let sent = payload.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
            if sent >= 0 { admitted += sent; refused += payload.count - sent }
            else {
                try #require(errno == EAGAIN || errno == EWOULDBLOCK)
                failedWrites += 1
                refused += payload.count
            }
        }
        #expect(admitted > 0)
        #expect(failedWrites > 0)
        #expect(refused > 0)
        #expect(admitted + refused == 512 * payload.count)
        var received = 0, buffer = [UInt8](repeating: 0, count: payload.count)
        while true {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(socket.input, $0.baseAddress, $0.count) }
            if count < 0 {
                try #require(errno == EAGAIN || errno == EWOULDBLOCK)
                break
            }
            try #require(count > 0)
            #expect(buffer.prefix(count).allSatisfy { $0 == 0x6c })
            received += count
        }
        #expect(received == admitted)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MACGACHA_RECORDING_BENCHMARK"] == "1"))
    func writerRateLimiterBenchmark() async throws {
        let temp = try TempDir(), root = temp.url
        let recorder = try await BlockingIO.run { try makeRecorder(root) }
        let batches = (0..<10).map { window in
            let tick = "\(42_000 + window * 10).125:00e8:00ec:"
            return Data((String(repeating: tick + "trace:seh:__processing_throw ()\n", count: 980)
                + String(repeating: tick + "trace:mmdevapi:SAO_GetBuffer buf 01234567\n", count: 19)
                + tick + "err:seh:example error\n").utf8)
        }
        let lines = batches.count * 100 * 1000
        let clock = ContinuousClock(), start = clock.now
        try await BlockingIO.run {
            for batch in batches {
                for _ in 0..<100 {
                    recorder.receiveForTesting(batch)
                    recorder.drainForTesting()
                }
            }
        }
        recorder.finish(reason: "ended")
        await recorder.waitUntilFinished()
        let elapsed = start.duration(to: clock.now).components
        let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
        print("Recording writer benchmark: \(lines) input lines in \(seconds) s, \(Int(Double(lines) / seconds)) lines/s")
        let output = try read(ContainedFileSystem(root: recorder.directory), "wine.log")
        #expect(output.split(separator: "\n").count == 3020)
        #expect(output.contains("97900 more lines from trace:seh:__processing_throw"))
        #expect(!output.contains("bytes dropped by recorder"))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MACGACHA_RECORDING_BENCHMARK"] == "1"))
    func recorderSocketBurstBenchmark() async throws {
        let temp = try TempDir(), root = temp.url
        let (baseline, recorder, accepted) = try await BlockingIO.run {
            let baseline = try SessionLog.create(paths: AppPaths(root: root), game: "genshin", header: [:])
            _ = try burst(output: baseline.processOutput, root: root)
            baseline.finish()
            let recorder = try makeRecorder(root)
            let accepted = try burst(output: recorder.output, root: root)
            recorder.finish(reason: "ended")
            return (baseline.url, recorder, accepted)
        }
        await recorder.waitUntilFinished()
        try await BlockingIO.run {
            let (before, _) = try countBurst(url: baseline)
            let (after, dropped) = try countBurst(url: recorder.directory.appendingPathComponent("wine.log"))
            #expect(accepted == after + dropped / 512)
            #expect(dropped % 512 == 0)
            print("Recording burst: attempted=\(Self.lines), baseline=\(before), accepted=\(accepted), recorder=\(after), socket losses=\(Self.lines - accepted), queue losses=\(dropped / 512)")
        }
    }

    private static let lines = 102_400

    private func burst(output: ProcessOutput, root: URL) throws -> Int {
        let script = """
            use Errno qw(EAGAIN EWOULDBLOCK EINTR);
            my $accepted = 0;
            for my $i (0..\(Self.lines - 1)) {
                my $line = sprintf("burst %06d ", $i) . ("x" x 498) . "\\n";
                my $n = syswrite(STDOUT, $line);
                $accepted++ if defined($n) && $n > 0;
                if (defined($n) && $n > 0 && $n < length($line)) {
                    while ($n < length($line)) {
                        my $next = syswrite(STDOUT, $line, length($line) - $n, $n);
                        if (defined($next)) { $n += $next; }
                        elsif (!$!{EAGAIN} && !$!{EWOULDBLOCK} && !$!{EINTR}) { exit 2; }
                    }
                }
            }
            open(my $result, ">", "accepted") or exit 3;
            print $result $accepted;
            close $result or exit 4;
            """
        let child = try SystemProcessSpawner().spawn(URL(fileURLWithPath: "/usr/bin/perl"), arguments: ["-e", script],
            environment: [:], currentDirectory: root, output: output)
        var status: Int32 = 0
        var result: Int32
        repeat { result = waitpid(child.pid, &status, 0) } while result < 0 && errno == EINTR
        try #require(result == child.pid && status == 0)
        return try #require(Int(String(contentsOf: root.appendingPathComponent("accepted"), encoding: .utf8)))
    }

    private func countBurst(url: URL) throws -> (lines: Int, dropped: Int) {
        let fs = try ContainedFileSystem(root: url.deletingLastPathComponent())
        let data = try fs.readFile(at: SafeRelativePath(url.lastPathComponent), maxBytes: 64 << 20)
        var last = -1, count = 0, dropped = 0
        for raw in data.split(separator: 10) {
            if raw.first == 91, let gap = String(decoding: raw, as: UTF8.self).wholeMatch(of: /\[… ([0-9]+) bytes dropped by recorder …\]/) {
                dropped += try #require(Int(gap.1))
                continue
            }
            let line: Data
            if raw.first == 126, let separator = raw.firstIndex(of: 32) {
                line = raw[raw.index(after: separator)...]
            } else { line = raw }
            guard line.starts(with: "burst ".utf8) else { continue }
            try #require(line.count == 511)
            let number = try #require(Int(String(decoding: line.dropFirst(6).prefix(6), as: UTF8.self)))
            try #require(number > last && number < Self.lines)
            try #require(line.dropFirst(13).allSatisfy { $0 == 120 })
            last = number
            count += 1
        }
        return (count, dropped)
    }

    private func mode(_ url: URL) throws -> Int {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        return try #require(attrs[.posixPermissions] as? Int)
    }
}

func makeRecorder(_ root: URL, game: String = "genshin", at: TimeInterval = 1_800_000_000,
    limits: LaunchRecorder.Limits = .init(), bootSessionUUID: String = "33D5C991-B5EB-4C0C-AE05-914B2F207CD8",
    settings: DebugModeSettings = DebugModeSettings(enabled: true),
    timeZone: TimeZone = TimeZone(secondsFromGMT: 0)!,
    now: @escaping @Sendable () -> Date = { Date() }, beforeWrite: @escaping @Sendable () -> Void = {}) throws -> LaunchRecorder {
    let plan = DebugLogPlan(settings: settings, lowSpace: false)!
    return try LaunchRecorder.start(paths: AppPaths(root: root), game: game, plan: plan,
        manifest: RecordingManifest(game: game, startedAt: Date(timeIntervalSince1970: at),
            bootSessionUUID: bootSessionUUID, uptimeOffset: at - 13,
            profile: settings.profile.rawValue, topics: plan.topics.map(\.rawValue).sorted(), reducedForSpace: false), limits: limits, timeZone: timeZone, now: now, beforeWrite: beforeWrite)
}

func manifest(_ fs: ContainedFileSystem) throws -> RecordingManifest {
    try JSONDecoder().decode(RecordingManifest.self, from: fs.readFile(at: SafeRelativePath("manifest.json"), maxBytes: 8192))
}

func read(_ fs: ContainedFileSystem, _ name: String) throws -> String {
    String(decoding: try fs.readFile(at: SafeRelativePath(name), maxBytes: 1 << 20), as: UTF8.self)
}

private final class RecordingTestDisk: DiskSpaceProbe {
    let bytes = Mutex<Int64>(4 << 30)
    func availableBytes(at url: URL) throws -> Int64 { bytes.withLock { $0 } }
}
