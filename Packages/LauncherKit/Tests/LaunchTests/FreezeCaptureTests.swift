// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Darwin
import Foundation
import LauncherCore
import Synchronization
import TestSupport
import Testing
@testable import Launch

struct FreezeCaptureTests {
    @Test func samplesGameFirstAndAtMostEightVerifiedIdentities() async throws {
        let temp = try TempDir()
        let fs = try ContainedFileSystem(root: temp.url)
        let processes = (1...12).map { ProcessIdentity(pid: Int32($0), startTime: UInt64($0)) }
        let game = processes[10]
        let runner = FakeProcessRunner { _ in
            ProcessResult(exitCode: 0, stdout: Data("sample\n".utf8), stderr: Data())
        }
        let capture = FreezeCapture(runner: runner)
        let result = try await capture.run(in: fs, directory: temp.url, at: Date(), timeZone: .gmt,
            processes: processes, games: [game], isAlive: { _ in true }, isRecording: { true })
        #expect(runner.invocations.first?.arguments.first == String(game.pid))
        #expect(runner.invocations.count == 8)
        #expect(runner.invocations.allSatisfy { Array($0.arguments.dropFirst()) == ["3", "10", "-mayDie", "-file", "/dev/stdout"] })
        #expect(result.processes == 8)
    }

    @Test func cappedSampleKeepsCompleteFramesAndMarksTheExport() async throws {
        let temp = try TempDir()
        let fs = try ContainedFileSystem(root: temp.url)
        let game = ProcessIdentity(pid: 42, startTime: 13)
        let runner = FakeProcessRunner { _ in
            var data = Data("Process: /Users/private/Game\nCall graph:\n    12 Render (in Game.exe) + 12 [0x123]\n".utf8)
            let cut = Data("\n    9 Incomplete (in Game.exe) + 2 [0x12".utf8)
            data.append(Data(repeating: 32, count: FreezeCapture.sampleLimit - data.count - cut.count))
            data.append(cut)
            return ProcessResult(exitCode: 0, stdout: data, stderr: Data())
        }
        let result = try await FreezeCapture(runner: runner).run(in: fs, directory: temp.url, at: Date(), timeZone: .gmt,
            processes: [game], games: [game], isAlive: { _ in true }, isRecording: { true })
        try #require(result.processes == 1)
        let file = try ContainedFileSystem(root: result.directory)
        let sample = try file.readFile(at: SafeRelativePath("42-13.sample"), maxBytes: FreezeCapture.sampleLimit)
        #expect(!sample.contains(Data("Incomplete".utf8)))
        let exported = try RecordingSampleReport.sanitized(sample, using: LogSanitizer())
        let text = String(decoding: exported, as: UTF8.self)
        #expect(text.contains("Render (in Game.exe)"))
        #expect(text.contains("truncated"))
        #expect(!text.contains("private"))
        #expect(!text.contains("0x123"))
    }

    @Test(arguments: [0, 1] as [Int32])
    func cappedSampleRequiresACompleteGraphLineAndSuccessfulExit(exitCode: Int32) async throws {
        let temp = try TempDir()
        let fs = try ContainedFileSystem(root: temp.url)
        let game = ProcessIdentity(pid: 42, startTime: 13)
        let runner = FakeProcessRunner { _ in
            var data = Data("Process: Game\nCall graph:\n".utf8)
            if exitCode != 0 { data.append(contentsOf: "    12 Render (in Game.exe)\n".utf8) }
            data.append(Data(repeating: 32, count: FreezeCapture.sampleLimit - data.count))
            return ProcessResult(exitCode: exitCode, stdout: data, stderr: Data())
        }
        let result = try await FreezeCapture(runner: runner).run(in: fs, directory: temp.url, at: Date(), timeZone: .gmt,
            processes: [game], games: [game], isAlive: { _ in true }, isRecording: { true })
        #expect(result.processes == 0)
        #expect(try ContainedFileSystem(root: result.directory).contentsOfRootDirectory().isEmpty)
    }

    @Test func skipsReusedPIDAndDiscardsResultIfIdentityChanges() async throws {
        let temp = try TempDir()
        let fs = try ContainedFileSystem(root: temp.url)
        let prior = ProcessIdentity(pid: 42, startTime: 12)
        let during = ProcessIdentity(pid: 43, startTime: 13)
        let live = Mutex(Set([during]))
        let runner = FakeProcessRunner { _ in
            live.withLock { $0.removeAll() }
            return ProcessResult(exitCode: 0, stdout: Data("unrelated process".utf8), stderr: Data())
        }
        let result = try await FreezeCapture(runner: runner).run(in: fs, directory: temp.url, at: Date(), timeZone: .gmt,
            processes: [prior, during], games: [prior], isAlive: { id in live.withLock { $0.contains(id) } },
            isRecording: { true })
        #expect(runner.invocations.map { $0.arguments.first } == ["43"])
        #expect(result.processes == 0)
        #expect(try ContainedFileSystem(root: result.directory).contentsOfRootDirectory().isEmpty)
    }

    @Test func timedOutSamplerDoesNotPublishAndLimitSurvivesAReopen() async throws {
        let temp = try TempDir()
        let fs = try ContainedFileSystem(root: temp.url)
        let identity = ProcessIdentity(pid: 42, startTime: 12)
        let runner = FakeProcessRunner { _ in
            try await Task.sleep(for: .seconds(60))
            return ProcessResult(exitCode: 0, stdout: Data("unexpected".utf8), stderr: Data())
        }
        let at = Date()
        for _ in 0..<10 {
            let result = try await FreezeCapture(runner: runner, timeoutWait: { duration in
                #expect(duration == .seconds(20))
            }).run(in: fs, directory: temp.url, at: at, timeZone: .gmt,
                processes: [identity], games: [], isAlive: { _ in true }, isRecording: { true })
            #expect(result.processes == 0)
        }
        await #expect(throws: (any Error).self) {
            try await FreezeCapture(runner: runner).run(in: fs, directory: temp.url, at: at, timeZone: .gmt,
                processes: [identity], games: [], isAlive: { _ in true }, isRecording: { true })
        }
    }

    @Test func managerRejectsUnrecordedCapture() async throws {
        let f = try await ManagerFixture.make()
        let manager = f.manager()
        #expect(await !manager.canCaptureFreeze(game: f.game.id))
        do {
            _ = try await manager.captureFreeze(game: f.game.id)
            Issue.record("Capture should require an active recording")
        } catch LauncherError.busy {
            #expect(f.spawner.calls.isEmpty)
        }
    }

    @Test func activeFreezeSkipsForeignPrefixCandidates() async throws {
        let f = try await ManagerFixture.make()
        let paths = f.paths
        let name = try await BlockingIO.run { try makeRecorder(paths.root, game: f.game.id).name }
        var snapshot = try await f.saveSnapshot(state: .running, processes: [f.gameProcess.identity])
        snapshot.recording = name
        let saved = snapshot
        try await BlockingIO.run { try LaunchJournal(paths: paths).write(saved) }
        let foreign = InspectedProcess(identity: ProcessIdentity(pid: 7319, startTime: 1),
            executablePath: "/usr/bin/zsh", arguments: [])
        f.inspector.update {
            $0.processes.append(foreign)
            $0.alive.insert(foreign.identity)
        }
        let prepared = TestEvent()
        let runner = FakeProcessRunner { _ in
            ProcessResult(exitCode: 0, stdout: Data("sample".utf8), stderr: Data())
        }
        let manager = f.manager(freezeRunner: runner, didPrepareRecording: { _ in prepared.signal() })
        _ = await manager.reattachStartup()
        try await prepared.wait()
        let capture = try await manager.captureFreeze(game: f.game.id)
        #expect(capture.processes == 1)
        #expect(await manager.canCaptureFreeze(game: f.game.id))
        #expect(runner.invocations.map { $0.arguments.first } == [String(f.gameProcess.identity.pid)])
        try await f.end(manager)
        await f.waitForRestore(manager)
        try await f.assertOriginalRestored()
    }

    @Test func reattachmentRejectsConcurrentCaptureWithoutDelayingRestore() async throws {
        let f = try await ManagerFixture.make()
        let paths = f.paths
        let name = try await BlockingIO.run { try makeRecorder(paths.root, game: f.game.id).name }
        var snapshot = try await f.saveSnapshot(state: .running, processes: [f.gameProcess.identity])
        snapshot.recording = name
        let saved = snapshot
        try await BlockingIO.run { try LaunchJournal(paths: paths).write(saved) }
        let prepared = TestEvent(), entered = TestEvent(), release = TestEvent()
        let runner = FakeProcessRunner { _ in
            entered.signal()
            try await release.wait()
            return ProcessResult(exitCode: 0, stdout: Data("sample".utf8), stderr: Data())
        }
        let manager = f.manager(freezeRunner: runner, didPrepareRecording: { _ in prepared.signal() })
        _ = await manager.reattachStartup()
        try await prepared.wait()
        #expect(await manager.canCaptureFreeze(game: f.game.id))
        let capture = Task { try await manager.captureFreeze(game: f.game.id) }
        defer { release.signal(); capture.cancel() }
        try await entered.wait()
        #expect(await !manager.canCaptureFreeze(game: f.game.id))
        await #expect(throws: FreezeCapture.unavailable) { try await manager.captureFreeze(game: f.game.id) }
        try await f.end(manager)
        await f.waitForRestore(manager)
        try await f.assertOriginalRestored()
        release.signal()
        #expect(try await capture.value.processes == 0)
        #expect(runner.invocations.map { $0.arguments.first } == [String(f.gameProcess.identity.pid)])
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MACGACHA_LIVE_FREEZE_TEST"] == "1"))
    func samplesOnlyItsOwnChild() async throws {
        let temp = try TempDir()
        let fs = try ContainedFileSystem(root: temp.url)
        let identity = try SystemProcessSpawner().spawn(URL(fileURLWithPath: "/bin/sleep"),
            arguments: ["30"], environment: [:], currentDirectory: temp.url, output: .discard)
        let inspector = SystemProcessInspector()
        defer {
            if inspector.isAlive(identity) { kill(identity.pid, SIGTERM) }
            var status: Int32 = 0
            while waitpid(identity.pid, &status, 0) < 0 && errno == EINTR {}
        }
        let result = try await FreezeCapture(runner: SystemProcessRunner(stdoutLimit: 8 << 20, stderrLimit: 16 << 10))
            .run(in: fs, directory: temp.url, at: Date(), timeZone: .gmt,
                processes: [identity], games: [identity], isAlive: inspector.isAlive, isRecording: { true })
        #expect(result.processes == 1)
    }
}
