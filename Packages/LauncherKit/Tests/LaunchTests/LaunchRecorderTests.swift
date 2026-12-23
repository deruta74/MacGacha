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
        let gate = DispatchSemaphore(value: 0), entered = TestEvent()
        let first = Mutex(true)
        let recorder = try await BlockingIO.run {
            try makeRecorder(root, limits: .init(bufferBytes: packetLimit ? 32 << 20 : 12,
                bufferPackets: packetLimit ? 1 : 4096), now: { Date(timeIntervalSince1970: 0) }, beforeWrite: {
                let shouldWait = first.withLock { state in
                    defer { state = false }
                    return state
                }
                if shouldWait {
                    entered.signal()
                    _ = gate.wait(timeout: .now() + .seconds(5))
                }
            })
        }
        recorder.receiveForTesting(Data("first\n".utf8))
        try await entered.wait()
        recorder.receiveForTesting(Data("lost one\n".utf8))
        recorder.receiveForTesting(Data("lost two\n".utf8))
        gate.signal()
        try await BlockingIO.run {
            recorder.drainForTesting()
            recorder.receiveForTesting(Data("last\n".utf8))
        }
        recorder.finish(reason: "ended")
        await recorder.waitUntilFinished()
        let fs = try ContainedFileSystem(root: recorder.directory)
        #expect(try read(fs, "wine.log") == "~1970-01-01T00:00:00.000Z first\n\n[… 18 bytes dropped by recorder …]\n~1970-01-01T00:00:00.000Z last\n")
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
        await clock.waitForSleep(1, duration: .seconds(60))
        disk.bytes.withLock { $0 = 1 << 30 }
        clock.advance(by: .seconds(60))
        await recorder.waitUntilFinished()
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
        let gate = DispatchSemaphore(value: 0), entered = TestEvent()
        let first = Mutex(true)
        let recorder = try await BlockingIO.run {
            try makeRecorder(root, now: { time.withLock { $0 } }, beforeWrite: {
                let stall = first.withLock { value in
                    defer { value = false }
                    return value
                }
                if stall { entered.signal(); _ = gate.wait(timeout: .now() + .seconds(5)) }
            })
        }
        defer { gate.signal() }
        let wine = "1000.382:00e8:00ec:warn:d3d:example\n"
        let nslog = "2026-12-23 14:41:25.170 wine[1:2] ordinary\n"
        recorder.receiveForTesting(Data((wine + nslog + "start").utf8))
        try await entered.wait()
        time.withLock { $0 = Date(timeIntervalSince1970: 2) }
        let long = String(repeating: "a", count: 70 << 10)
        recorder.receiveForTesting(Data((" end\n" + long).utf8))
        time.withLock { $0 = Date(timeIntervalSince1970: 3) }
        recorder.receiveForTesting(Data(" tail\nnew line".utf8))
        time.withLock { $0 = Date(timeIntervalSince1970: 59) }
        gate.signal()
        recorder.finish(reason: "ended")
        await recorder.waitUntilFinished()
        let fs = try ContainedFileSystem(root: recorder.directory)
        let expected = wine + nslog + "~1970-01-01T00:00:00.000Z start end\n"
            + "~1970-01-01T00:00:02.000Z " + long + " tail\n"
            + "~1970-01-01T00:00:03.000Z new line"
        #expect(try read(fs, "wine.log") == expected)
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
    func recorderSocketBurstBenchmark() async throws {
        let temp = try TempDir(), root = temp.url
        let (baseline, recorder) = try await BlockingIO.run {
            let baseline = try SessionLog.create(paths: AppPaths(root: root), game: "genshin", header: [:])
            try burst(output: baseline.processOutput, root: root)
            baseline.finish()
            let recorder = try makeRecorder(root)
            try burst(output: recorder.output, root: root)
            recorder.finish(reason: "ended")
            return (baseline.url, recorder)
        }
        await recorder.waitUntilFinished()
        try await BlockingIO.run {
            let before = try countBurst(url: baseline)
            let after = try countBurst(url: recorder.directory.appendingPathComponent("wine.log"))
            print("Recording burst: attempted=\(Self.lines) lines (\(Self.lines * 512) bytes), baseline=\(before), recorder=\(after), lost before=\(Self.lines - before), lost after=\(Self.lines - after)")
        }
    }

    private static let lines = 102_400

    private func burst(output: ProcessOutput, root: URL) throws {
        let script = """
            use Errno qw(EAGAIN EWOULDBLOCK EINTR);
            for my $i (0..\(Self.lines - 1)) {
                my $line = sprintf("burst %06d ", $i) . ("x" x 498) . "\\n";
                my $n = syswrite(STDOUT, $line);
                if (defined($n) && $n > 0 && $n < length($line)) {
                    while ($n < length($line)) {
                        my $next = syswrite(STDOUT, $line, length($line) - $n, $n);
                        if (defined($next)) { $n += $next; }
                        elsif (!$!{EAGAIN} && !$!{EWOULDBLOCK} && !$!{EINTR}) { exit 2; }
                    }
                }
            }
            """
        let child = try SystemProcessSpawner().spawn(URL(fileURLWithPath: "/usr/bin/perl"), arguments: ["-e", script],
            environment: [:], currentDirectory: root, output: output)
        var status: Int32 = 0
        var result: Int32
        repeat { result = waitpid(child.pid, &status, 0) } while result < 0 && errno == EINTR
        try #require(result == child.pid && status == 0)
    }

    private func countBurst(url: URL) throws -> Int {
        let fs = try ContainedFileSystem(root: url.deletingLastPathComponent())
        let data = try fs.readFile(at: SafeRelativePath(url.lastPathComponent), maxBytes: 64 << 20)
        var last = -1, count = 0
        for raw in data.split(separator: 10) {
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
        return count
    }

    private func mode(_ url: URL) throws -> Int {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        return try #require(attrs[.posixPermissions] as? Int)
    }
}

func makeRecorder(_ root: URL, game: String = "genshin", at: TimeInterval = 1_800_000_000,
    limits: LaunchRecorder.Limits = .init(), bootSessionUUID: String = "33D5C991-B5EB-4C0C-AE05-914B2F207CD8",
    now: @escaping @Sendable () -> Date = { Date() }, beforeWrite: @escaping @Sendable () -> Void = {}) throws -> LaunchRecorder {
    let plan = DebugLogPlan(settings: DebugModeSettings(enabled: true), lowSpace: false)!
    return try LaunchRecorder.start(paths: AppPaths(root: root), game: game, plan: plan,
        manifest: RecordingManifest(game: game, startedAt: Date(timeIntervalSince1970: at),
            bootSessionUUID: bootSessionUUID, uptimeOffset: at - 13,
            profile: "standard", topics: ["errors"], reducedForSpace: false), limits: limits, now: now, beforeWrite: beforeWrite)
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
