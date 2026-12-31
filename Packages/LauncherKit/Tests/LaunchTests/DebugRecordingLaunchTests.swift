// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Darwin
import Foundation
import LauncherCore
import RuntimeManager
import Synchronization
import TestSupport
import Testing
@testable import Launch

@Suite(.timeLimit(.minutes(1))) struct DebugRecordingLaunchTests {
    @Test(arguments: [true, false])
    func outputRoutesIndependentlyOfSessionLogsAndRecordedPlayNeverQualifies(logsEnabled: Bool) async throws {
        let f = try await ManagerFixture.make(logsEnabled: logsEnabled)
        let prepared = TestEvent(), allowEnd = TestEvent()
        let capture = Mutex<LaunchRecorder?>(nil), paths = f.paths
        try await BlockingIO.run {
            let preferences = GlobalLaunchSettingsStore(paths: paths)
            var settings = try preferences.load()
            settings.debugMode = DebugModeSettings(enabled: true, profile: .network)
            try preferences.save(settings)
            try RuntimeAutomaticUpdateStore(paths: paths).retain(familyID: "bundle-dxmt", previousID: "previous-runtime",
                replacementID: f.bundle.id.rawValue)
        }
        let runner = FakeProcessRunner { invocation in
            if invocation.arguments == ["-w"] { try await allowEnd.wait() }
            return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
        }
        let started = Date(), clock = f.clock
        let manager = f.manager(runner: runner, now: {
            started.addingTimeInterval(Double(clock.now.offset.components.seconds))
        }, inspectHostsFile: { _ in try? await prepared.wait(); return nil },
            recordingDisk: LaunchTestDisk(bytes: 10 << 30), didPrepareRecording: { recorder in
                capture.withLock { $0 = recorder }
                prepared.signal()
            })
        let events = ManagerEvents()
        let consumer = await f.consume(manager, events: events)
        await events.waitForRunning()
        let recorder = try #require(capture.withLock { $0 })
        let session = try #require(await manager.liveSession(for: f.game.id))
        #expect(session.recording == recorder.name)
        #expect((session.sessionLogURL != nil) == logsEnabled)
        let spawn = try #require(f.spawner.calls.first)
        #expect(spawn.environment["WINEDEBUG"] == "fixme-all,+timestamp,+pid,err+all,+seh,+loaddll,+process,+winsock,+winhttp,+wininet")
        try await writeChildLine(spawn.output, root: f.temp.url)
        await manager.markReady(game: f.game.id)
        await events.waitForReady()
        // The optional session log also has a five-second tick. Join both
        // registrations before moving time or replacing the game's identity.
        let tickers = logsEnabled ? 2 : 1
        await f.clock.waitForSleep(tickers, duration: .seconds(5))
        f.clock.advance(by: .seconds(120))
        await f.clock.waitForSleep(2 * tickers, duration: .seconds(5))
        // A real ZF renderer kept wineserver -w blocked after the parent
        // exited. Keep observing even after the 120-second qualification.
        let helper = InspectedProcess(identity: .init(pid: 521, startTime: 781),
            executablePath: f.paths.runtimes.appendingPathComponent("bin/wine").path,
            arguments: ["ZFGameBrowser.exe", "never-record-this"])
        let debugger = InspectedProcess(identity: .init(pid: 522, startTime: 782), executablePath: helper.executablePath,
            arguments: ["winedbg", "--auto", "76", "36", "never-record-this"])
        f.inspector.update { $0.processes = [helper, debugger]; $0.alive = [helper.identity, debugger.identity] }
        f.clock.advance(by: .seconds(5))
        await f.clock.waitForSleep(1, duration: .seconds(15))
        f.clock.advance(by: .seconds(15))
        await f.clock.waitForSleep(2, duration: .seconds(15))
        let live = try #require(await manager.liveSession(for: f.game.id))
        #expect(live.confirmedRunningSeconds == 120)
        #expect(!live.processes.contains(helper.identity))
        #expect(!live.processes.contains(debugger.identity))
        #expect(recorder.isCapturing)
        f.inspector.update { $0.processes = []; $0.alive = [] }
        allowEnd.signal()
        await f.clock.waitForSleep(1, duration: .seconds(3))
        f.clock.advance(by: .seconds(3))
        await consumer.value
        await manager.flushLogs()
        await recorder.waitUntilFinished()
        #expect(try await manager.launchHistory().recent[f.game.id]?.recording == recorder.name)
        try await f.assertOriginalRestored()
        try await BlockingIO.run {
            let recording = try ContainedFileSystem(root: recorder.directory)
            #expect(try read(recording, "wine.log").contains("recorded child output"))
            let timeline = try read(recording, "timeline.log")
            #expect(timeline.contains("process exit verified"))
            #expect(timeline.contains(RecordingEvents.browserWait))
            #expect(timeline.contains("Wine debugger still present after 15 seconds without a game process"))
            #expect(!timeline.contains("never-record-this"))
            #expect(timeline.contains("globaldp-prod-os01.starrails.com:443 block"))
            #expect(try manifest(recording).endedAt != nil)
            if let ordinaryLog = session.sessionLogURL {
                let logs = try ContainedFileSystem(root: paths.logs)
                let text = try read(logs, ordinaryLog.lastPathComponent)
                #expect(!text.contains("recorded child output"))
                #expect(text.contains("stage spawn"))
            }
            #expect(try LaunchHistoryStore(paths: paths).load()[f.game.id] == nil)
            #expect(try RuntimeAutomaticUpdateStore(paths: paths).load().replacements.first?.verified == false)
            #expect((try PlayTimeStore(paths: paths).load()[f.game.id]?.totalSeconds ?? 0) >= 120)
        }
    }

    @Test func recorderFinalizesWhileVerifiedExitIsWaitingOnJournalIO() async throws {
        let f = try await ManagerFixture.make()
        let prepared = TestEvent(), pause = EndPublicationPause()
        let capture = Mutex<LaunchRecorder?>(nil)
        defer { pause.release.signal() }
        try GlobalLaunchSettingsStore(paths: f.paths).save(GlobalLaunchSettings(debugMode: DebugModeSettings(enabled: true)))
        let manager = f.manager(journalFileOps: pause, inspectHostsFile: { _ in try? await prepared.wait(); return nil },
            recordingDisk: LaunchTestDisk(bytes: 10 << 30), didPrepareRecording: { recorder in
                capture.withLock { $0 = recorder }
                prepared.signal()
            })
        let events = ManagerEvents(), consumer = await f.consume(manager, events: events)
        await events.waitForRunning()
        await manager.markReady(game: f.game.id)
        let recorder = try #require(capture.withLock { $0 })
        try await f.end(manager)
        try await pause.entered.wait()
        #expect(!recorder.isCapturing)
        if !recorder.isCapturing {
            await recorder.waitUntilFinished()
            #expect(try manifest(ContainedFileSystem(root: recorder.directory)).stopReason == "ended")
            #expect(try RecordingStore(paths: f.paths).claim(recorder.name) != nil)
        }
        try await f.assertHidden()
        pause.release.signal()
        await consumer.value
        try await f.assertOriginalRestored()
    }

    @Test(arguments: [false, true])
    func disabledOrUnavailableRecordingLeavesOrdinaryOutputAndEnvironment(failedStart: Bool) async throws {
        let f = try await ManagerFixture.make()
        let prepared = TestEvent(), paths = f.paths
        try await BlockingIO.run {
            try GlobalLaunchSettingsStore(paths: paths).save(GlobalLaunchSettings(
                debugMode: DebugModeSettings(enabled: failedStart, profile: .graphics)))
        }
        let manager = f.manager(inspectHostsFile: { _ in
            if failedStart { try? await prepared.wait() }
            return nil
        }, recordingDisk: LaunchTestDisk(bytes: 1), didPrepareRecording: { _ in prepared.signal() })
        let events = ManagerEvents(), consumer = await f.consume(manager, events: events)
        await events.waitForRunning()
        let spawn = try #require(f.spawner.calls.first)
        let session = try #require(await manager.liveSession(for: f.game.id))
        #expect(session.recording == nil)
        #expect(spawn.environment["WINEDEBUG"] == "fixme-all")
        #expect(spawn.environment["MTL_HUD_LOG_ENABLED"] == nil)
        try await writeChildLine(spawn.output, root: f.temp.url)
        try await f.end(manager)
        await consumer.value
        await manager.flushLogs()
        try await BlockingIO.run {
            let logs = try ContainedFileSystem(root: paths.logs)
            let ordinary = try #require(session.sessionLogURL)
            #expect(try read(logs, ordinary.lastPathComponent).contains("recorded child output"))
            #expect(try logs.itemType(at: SafeRelativePath("Recordings")) == nil)
            let events = try read(logs, "macgacha.log").split(separator: "\n")
            #expect(events.filter { $0.contains("\"recording\"") }.count == (failedStart ? 1 : 0))
        }
    }

    @Test func preflightFailureClosesTheRecordingWithoutSpawning() async throws {
        let f = try await ManagerFixture.make()
        let paths = f.paths, prepared = TestEvent(), capture = Mutex<LaunchRecorder?>(nil)
        try await BlockingIO.run {
            try GlobalLaunchSettingsStore(paths: paths).save(GlobalLaunchSettings(debugMode: DebugModeSettings(enabled: true)))
            try ContainedFileSystem(root: f.installRoot).removeFile(at: SafeRelativePath("StarRail.exe"))
        }
        let manager = f.manager(inspectHostsFile: { _ in try? await prepared.wait(); return nil },
            recordingDisk: LaunchTestDisk(bytes: 10 << 30), didPrepareRecording: { recorder in
                capture.withLock { $0 = recorder }
                prepared.signal()
            })
        let events = ManagerEvents()
        await (await f.consume(manager, events: events)).value
        let recorder = try #require(capture.withLock { $0 })
        await recorder.waitUntilFinished()
        #expect(f.spawner.calls.isEmpty)
        #expect(try manifest(ContainedFileSystem(root: recorder.directory)).endedAt != nil)
    }

    @Test(arguments: [(0, 12_345.0), (1, 12_345.0), (3, 12_345.0), (3, 0.0), (0, 4_294_967_295.0)])
    func graphicsSpawnerUsesDXMTConsoleAndWrappedWineTick(wraps: Int, tick: Double) async throws {
        let f = try await ManagerFixture.make(logsEnabled: false)
        let prepared = TestEvent(), capture = Mutex<LaunchRecorder?>(nil)
        let wall = Date(timeIntervalSince1970: 2_100_000_000)
        let uptime = (Double(wraps) * 4_294_967_296 + tick) / 1000
        try await BlockingIO.run {
            try GlobalLaunchSettingsStore(paths: f.paths).save(GlobalLaunchSettings(sessionLogsEnabled: false,
                debugMode: DebugModeSettings(enabled: true, profile: .graphics)))
            let settings = LaunchSettingsStore(paths: f.paths)
            var launch = try settings.load(f.game.id)
            launch.backend = .dxmt
            try settings.save(launch, for: f.game.id)
        }
        let manager = f.manager(playTimeInstant: { (ManagerFixture.bootSessionUUID, uptime) }, now: { wall },
            inspectHostsFile: { _ in try? await prepared.wait(); return nil },
            recordingDisk: LaunchTestDisk(bytes: 10 << 30), didPrepareRecording: { recorder in
                capture.withLock { $0 = recorder }
                prepared.signal()
            })
        let events = ManagerEvents(), consumer = await f.consume(manager, events: events)
        await events.waitForRunning()
        try await f.end(manager)
        await consumer.value
        let recorder = try #require(capture.withLock { $0 })
        await recorder.waitUntilFinished()
        let call = try #require(f.spawner.calls.first)
        #expect(call.environment["DXMT_LOG_LEVEL"] == "debug")
        #expect(call.environment["DXMT_LOG_PATH"] == "none")
        let fs = try ContainedFileSystem(root: recorder.directory)
        let recorded = try manifest(fs)
        #expect(abs(recorded.uptimeOffset - (wall.timeIntervalSince1970 - tick / 1000)) < 0.000_001)
    }

    @Test(arguments: [false, true])
    func resumeSkipsTimelineWithoutTheManifestIdentity(replaced: Bool) async throws {
        try await BlockingIO.run {
            let temp = try TempDir()
            let store = RecordingStore(paths: AppPaths(root: temp.url))
            let (name, fs) = try abandonedTimeline(in: temp.url)
            if replaced {
                try fs.rename(from: RecordingStore.timeline, to: SafeRelativePath("old-timeline.log"))
                let replacement = try #require(try fs.createOwnedFile(at: RecordingStore.timeline))
                try replacement.append(Data("unowned timeline".utf8))
            } else {
                var oldManifest = try manifest(fs)
                oldManifest.logIdentities = nil
                try RecordingStore.write(oldManifest, fs: fs)
            }
            let recorder = try LaunchRecorder.resume(store: store, name: name, game: "genshin",
                clock: ContinuousClock(), disk: LaunchTestDisk(bytes: 10 << 30), now: { Date() }, failure: { _ in })
            #expect(recorder == nil)
        }
    }

    private func abandonedTimeline(in root: URL) throws -> (String, ContainedFileSystem) {
        let recorder = try makeRecorder(root)
        return (recorder.name, try ContainedFileSystem(root: recorder.directory))
    }

    @Test func reattachmentKeepsOriginalChildOutputAndAddsAGap() async throws {
        let f = try await ManagerFixture.make()
        let paths = f.paths, prepared = TestEvent(), capture = Mutex<LaunchRecorder?>(nil)
        let name = try await BlockingIO.run {
            let recorder = try makeRecorder(paths.root, game: f.game.id)
            recorder.receiveForTesting(Data("1000.382:00e8:00ec:warn:d3d:before relaunch\n".utf8))
            recorder.drainForTesting()
            return recorder.name
        }
        var snapshot = try await f.saveSnapshot(state: .running, processes: [f.gameProcess.identity])
        snapshot.recording = name
        let saved = snapshot
        try await BlockingIO.run {
            try LaunchJournal(paths: paths).write(saved)
            let store = RecordingStore(paths: paths)
            // Simulate maintenance whose earlier scan did not know the journal name.
            try await store.finalizeInterrupted(running: [])
            #expect(try store.list().first?.manifest.endedAt == nil)
        }
        let manager = f.manager(recordingDisk: LaunchTestDisk(bytes: 10 << 30), didPrepareRecording: { recorder in
            capture.withLock { $0 = recorder }
            prepared.signal()
        })
        let startup = await manager.reattachStartup()
        #expect(startup.sessions[f.game.id]?.recording == name)
        try await prepared.wait()
        let recorder = try #require(capture.withLock { $0 })
        try await f.end(manager)
        await f.waitForRestore(manager)
        await recorder.waitUntilFinished()
        try await f.assertOriginalRestored()
        #expect(f.spawner.calls.isEmpty)
        try await BlockingIO.run {
            let fs = try ContainedFileSystem(root: recorder.directory)
            #expect(try read(fs, "wine.log") == "1000.382:00e8:00ec:warn:d3d:before relaunch\n")
            let timeline = try read(fs, "timeline.log")
            #expect(timeline.contains("recording gap"))
            #expect(timeline.contains("process appeared StarRail.exe pid=23456"))
            #expect(try manifest(fs).endedAt != nil)
        }
    }

    @Test func slowRecordingStartCannotHoldLaunchOrRestoration() async throws {
        let f = try await ManagerFixture.make(logsEnabled: false)
        let disk = SlowLaunchTestDisk(), prepared = TestEvent(), capture = Mutex<LaunchRecorder?>(nil)
        defer { disk.release.signal() }
        try await BlockingIO.run {
            try GlobalLaunchSettingsStore(paths: f.paths).save(GlobalLaunchSettings(sessionLogsEnabled: false,
                debugMode: DebugModeSettings(enabled: true)))
        }
        let manager = f.manager(inspectHostsFile: { _ in try? await disk.entered.wait(); return nil },
            recordingDisk: disk, didPrepareRecording: { recorder in
                capture.withLock { $0 = recorder }
                prepared.signal()
            })
        let updates = await manager.recordingUpdates()
        var iterator = updates.makeAsyncIterator()
        _ = await iterator.next()
        let events = ManagerEvents(), consumer = await f.consume(manager, events: events)
        await events.waitForRunning()
        #expect(await manager.liveSession(for: f.game.id)?.recording == nil)
        let pending = await iterator.next()
        #expect(pending?.pending == [f.game.id])
        try await f.end(manager)
        await consumer.value
        try await f.assertOriginalRestored()
        disk.release.signal()
        try await prepared.wait()
        let recorder = try #require(capture.withLock { $0 })
        await recorder.waitUntilFinished()
        let fs = try ContainedFileSystem(root: recorder.directory)
        #expect(try manifest(fs).stopReason == "notReady")
        let completed = await iterator.next()
        #expect(completed?.pending.isEmpty == true)
        #expect(completed?.completed[f.game.id]?.name == recorder.name)
    }

    @Test func startupMaintenancePublishesAnInventoryUpdate() async throws {
        let f = try await ManagerFixture.make(initialGame: false)
        let paths = f.paths
        let name = try await BlockingIO.run {
            let (folder, lock, directory) = try RecordingStore(paths: paths).create(game: f.game.id,
                at: Date(), timeZone: .gmt)
            try RecordingStore.write(.init(game: f.game.id, startedAt: Date(), bootSessionUUID: UUID().uuidString,
                uptimeOffset: 0, profile: "standard", topics: [], reducedForSpace: false), fs: folder)
            withExtendedLifetime(lock) {}
            return directory.lastPathComponent
        }
        let manager = f.manager()
        let updates = await manager.recordingUpdates()
        var iterator = updates.makeAsyncIterator()
        let initial = await iterator.next()
        _ = await manager.reattachStartup()
        let maintained = await iterator.next()
        #expect(maintained?.revision != initial?.revision)
        #expect(try await RecordingExport.recordings(paths: paths).first { $0.name == name }?.finished == true)
    }

    @Test func olderJournalWithoutRecordingStillDecodes() async throws {
        let fixture = try await ManagerFixture.make(initialGame: false)
        let session = try await fixture.saveSnapshot(state: .preparing, processes: [])
        let encoded = try JSONEncoder().encode(session)
        let json = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(json["recording"] == nil)
        #expect(try JSONDecoder().decode(LaunchSession.self, from: encoded).recording == nil)
    }

    private func writeChildLine(_ output: ProcessOutput, root: URL) async throws {
        try await BlockingIO.run {
            let child = try SystemProcessSpawner().spawn(URL(fileURLWithPath: "/usr/bin/perl"),
                arguments: ["-e", "print qq(recorded child output\\n);"], environment: [:], currentDirectory: root, output: output)
            var status: Int32 = 0, result: Int32
            repeat { result = waitpid(child.pid, &status, 0) } while result < 0 && errno == EINTR
            try #require(result == child.pid && status == 0)
        }
    }
}

private struct LaunchTestDisk: DiskSpaceProbe {
    let bytes: Int64
    func availableBytes(at url: URL) throws -> Int64 { bytes }
}

private final class SlowLaunchTestDisk: DiskSpaceProbe {
    let entered = TestEvent()
    let release = DispatchSemaphore(value: 0)

    func availableBytes(at url: URL) throws -> Int64 {
        entered.signal()
        guard release.wait(timeout: .now() + .seconds(10)) == .success else {
            throw LauncherError.io("Test did not release recording capacity check")
        }
        return 10 << 30
    }
}

private final class EndPublicationPause: FileOps, Sendable {
    let entered = TestEvent()
    let release = DispatchSemaphore(value: 0)
    func write(_ descriptor: Int32, bytes: UnsafeRawBufferPointer) throws -> Int {
        try SystemFileOps().write(descriptor, bytes: bytes)
    }
    func synchronize(_ descriptor: Int32, durable: Bool) throws {
        try SystemFileOps().synchronize(descriptor, durable: durable)
    }
    func rename(from source: String, in sourceDirectory: Int32, to destination: String, in destinationDirectory: Int32,
        exclusive: Bool) throws {
        if destination == "launch-session.json",
            let data = try readSnapshot(source, in: sourceDirectory), data.state == .ending && data.endLogged != true {
            entered.signal()
            release.wait()
        }
        try SystemFileOps().rename(from: source, in: sourceDirectory, to: destination, in: destinationDirectory, exclusive: exclusive)
    }
    private func readSnapshot(_ source: String, in directory: Int32) throws -> LaunchSession? {
        let fd = openat(directory, source, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard let bytes = try file.read(upToCount: 1 << 20) else { return nil }
        return try JSONDecoder().decode(LaunchSession.self, from: bytes)
    }
    func unlink(_ name: String, in directory: Int32, isDirectory: Bool) throws {
        try SystemFileOps().unlink(name, in: directory, isDirectory: isDirectory)
    }
}
