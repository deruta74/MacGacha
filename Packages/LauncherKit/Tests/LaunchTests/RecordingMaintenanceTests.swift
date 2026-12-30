// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore
import TestSupport
import Testing
@testable import Launch

struct RecordingMaintenanceTests {
    @Test func resumesMissingWorkBeforePruningAndExcludesUnresolvedAndLiveRecordings() async throws {
        let temp = try TempDir()
        let paths = AppPaths(root: temp.url), store = RecordingStore(paths: paths)
        let old = try makeRecorder(temp.url, game: "zzz", at: 1_800_000_001)
        let newest = try makeRecorder(temp.url, game: "zzz", at: 1_800_000_002)
        let unresolved = try makeRecorder(temp.url, game: "starrail", at: 1_800_000_003)
        let running = try makeRecorder(temp.url, game: "genshin", at: 1_800_000_004)
        defer { running.finish(reason: "ended") }
        for recorder in [old, newest, unresolved] {
            recorder.finish(reason: "ended")
            await recorder.waitUntilFinished()
        }
        let runner = FakeProcessRunner { _ in
            let entries = try store.list()
            #expect(entries.count == 4)
            return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data())
        }
        let collectors = RecordingCollectors(paths: paths, runner: runner, crashRoot: nil)
        try await store.maintain(finalize: true, keepingPerGame: 1, running: [running.name],
            excludingGames: ["starrail"], collectors: collectors)
        let remaining = try store.list()
        #expect(remaining.map(\.name) == [newest.name, unresolved.name, running.name])
        let current = try ContainedFileSystem(root: newest.directory)
        #expect(try RecordingStore.read(current).collected?["system.log"]?.contains("unavailable") == true)
        #expect(try current.size(at: RecordingSummary.path) != nil)
        #expect(try ContainedFileSystem(root: unresolved.directory).size(at: RecordingSummary.path) == nil)
        #expect(try ContainedFileSystem(root: running.directory).size(at: RecordingSummary.path) == nil)
        try await store.maintain(finalize: true, keepingPerGame: 1, running: [running.name],
            excludingGames: ["starrail"], collectors: collectors)
        #expect(runner.invocations.count == 2)
        running.finish(reason: "ended")
        await running.waitUntilFinished()
    }

    @Test(arguments: [nil, 3, 4] as [Int?])
    func oldSummaryIsWithheldUntilSanitizedWithCurrentRules(version: Int?) async throws {
        let temp = try TempDir(), paths = AppPaths(root: temp.url)
        let recorder = try makeRecorder(temp.url, game: "zzz")
        recorder.finish(reason: "ended")
        await recorder.waitUntilFinished()
        let fs = try ContainedFileSystem(root: recorder.directory)
        var manifest = try RecordingStore.read(fs)
        manifest.summarySanitized = true
        manifest.summarySanitizerVersion = version
        try RecordingStore.write(manifest, fs: fs)
        try fs.writeLaunchAtomically(Data("stale untrusted summary".utf8), to: RecordingSummary.path)
        #expect(try RecordingExport.diagnosticRecordings(paths: paths).first?.summarySanitized == false)
        let collectors = RecordingCollectors(paths: paths, runner: FakeProcessRunner(), crashRoot: nil)
        try await RecordingStore(paths: paths).maintain(finalize: true, running: [], collectors: collectors)
        #expect(try RecordingExport.diagnosticRecordings(paths: paths).first?.summarySanitized == true)
        let updated = try fs.readFile(at: RecordingSummary.path, maxBytes: 512 << 10)
        #expect(!String(decoding: updated, as: UTF8.self).contains("stale untrusted"))
    }

    @Test func backfillDefersWithoutSpaceAndAutomaticallyContinuesPastOnePass() async throws {
        let temp = try TempDir()
        let paths = AppPaths(root: temp.url), store = RecordingStore(paths: paths)
        let recorder = try makeRecorder(temp.url, game: "zzz", at: 1_800_000_000)
        recorder.finish(reason: "ended")
        await recorder.waitUntilFinished()
        let runner = FakeProcessRunner()
        let low = RecordingCollectors(paths: paths, runner: runner, crashRoot: nil, disk: CollectorTestDisk(bytes: 2 << 30))
        try await store.maintain(finalize: true, running: [], collectors: low)
        #expect(runner.invocations.isEmpty)
        let folder = try ContainedFileSystem(root: recorder.directory)
        #expect(try folder.size(at: RecordingCollectors.systemLog) == nil)

        for index in 1...8 {
            let other = try makeRecorder(temp.url, game: "zzz", at: 1_800_000_000 + Double(index))
            other.finish(reason: "ended")
            await other.waitUntilFinished()
        }
        let ample = RecordingCollectors(paths: paths, runner: runner, crashRoot: nil, disk: CollectorTestDisk(bytes: 5 << 30))
        try await store.maintain(finalize: true, keepingPerGame: 10, running: [], collectors: ample)
        #expect(runner.invocations.count == 9)
        #expect(try store.list().allSatisfy { $0.manifest.summarySanitized == true })
    }

    @Test func interruptedRecordingQueriesThroughItsOriginalLastActivity() async throws {
        let temp = try TempDir()
        let paths = AppPaths(root: temp.url), store = RecordingStore(paths: paths)
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        let lastActivity = at.addingTimeInterval(180)
        var recorder: LaunchRecorder? = try makeRecorder(temp.url, at: at.timeIntervalSince1970)
        let directory = try #require(recorder?.directory)
        recorder?.receiveForTesting(Data("100.000:1:2:warn:test:before Crash\n".utf8))
        recorder?.drainForTesting()
        recorder = nil
        try FileManager.default.setAttributes([.modificationDate: lastActivity],
            ofItemAtPath: RecordingStore.wine.resolved(against: directory).path)
        let runner = FakeProcessRunner()
        let collectors = RecordingCollectors(paths: paths, runner: runner, crashRoot: nil)
        try await store.maintain(finalize: true, running: [], now: at.addingTimeInterval(7200), collectors: collectors)
        let finished = try RecordingStore.read(ContainedFileSystem(root: directory))
        #expect(finished.endedAt == lastActivity)
        #expect(finished.stopReason == "interrupted")
        #expect(runner.invocations.count == 1)
        #expect(runner.invocations.first?.arguments[6] == "2027-01-15 08:03:00+0000")
    }

    @Test func startupAndTheNextLaunchDoNotJoinTheCollector() async throws {
        let fixture = try await ManagerFixture.make()
        let old = try makeRecorder(fixture.paths.root, game: fixture.game.id, at: 1_800_000_000)
        old.finish(reason: "ended")
        await old.waitUntilFinished()
        let entered = TestEvent(), release = TestEvent()
        let runner = FakeProcessRunner { _ in
            entered.signal()
            try await release.wait()
            return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data())
        }
        let summary = try FileAppearanceEvent(RecordingSummary.path.resolved(against: old.directory))
        let manager = fixture.manager(collectorRunner: runner)
        defer { release.signal() }
        let startup = await manager.reattachStartup()
        #expect(startup.sessions.isEmpty)
        try await entered.wait()

        let events = ManagerEvents()
        let observation = await fixture.consume(manager, events: events)
        defer { observation.cancel() }
        await events.waitForRunning()
        await manager.markReady(game: fixture.game.id)
        try await fixture.end(manager)
        await fixture.waitForRestore(manager)
        try await fixture.assertOriginalRestored()
        release.signal()
        try await summary.wait()
        #expect(runner.invocations.count == 1)
    }
}


private struct CollectorTestDisk: DiskSpaceProbe {
    let bytes: Int64
    func availableBytes(at url: URL) throws -> Int64 { bytes }
}
