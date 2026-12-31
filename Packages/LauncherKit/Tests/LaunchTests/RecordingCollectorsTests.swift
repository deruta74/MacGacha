// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore
import TestSupport
import Testing
@testable import Launch

struct RecordingCollectorsTests {
    @Test(arguments: ["standard", "custom-off", "custom-on"])
    func systemLogTopicControlsCollection(profile: String) async throws {
        let temp = try TempDir()
        let fs = try ContainedFileSystem(root: temp.url)
        let runner = FakeProcessRunner { _ in ProcessResult(exitCode: 0, stdout: Data("synthetic log".utf8), stderr: Data()) }
        let collectors = RecordingCollectors(paths: AppPaths(root: temp.url), runner: runner, crashRoot: nil)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let manifest = RecordingManifest(game: "zzz", startedAt: start, bootSessionUUID: UUID().uuidString,
            uptimeOffset: 0, profile: profile == "standard" ? profile : "custom",
            topics: profile == "custom-on" ? ["systemLog"] : [], reducedForSpace: false,
            endedAt: start.addingTimeInterval(60), stopReason: "ended")
        let result = try await collectors.collect(in: fs, manifest: manifest)
        #expect(runner.invocations.count == (profile == "custom-off" ? 0 : 1))
        #expect(result.collected?["system.log"] == (profile == "custom-off" ? "not selected" : "collected"))
        if profile == "custom-off" {
            #expect(try fs.itemType(at: RecordingCollectors.systemLog) == nil)
            #expect(try RecordingSummary.render(in: fs, manifest: manifest).contains("system.log: not selected"))
        }
    }

    @Test func capturesFreshUnityOutputFromTheSameEditionOnly() throws {
        let temp = try TempDir(), root = try ContainedFileSystem(root: temp.url)
        let prefix = try root.createExclusiveDirectory(at: SafeRelativePath("prefix"))
        let folder = try root.createExclusiveDirectory(at: SafeRelativePath("recording"))
        let log = try #require(LaunchLogFiles.gameLogPaths(for: "petit-planet-cn").first { $0.components.last == "output_log.txt" })
        let path = try SafeRelativePath("drive_c/users/a/\(log)")
        let file = try prefix.openForWriting(at: path, truncate: true)
        let data = Data("[1226/223005.922:INFO:API.cpp(330)] zfb_init: Started browser\n".utf8)
        try file.write(contentsOf: data)
        try file.close()
        let interval = Date.distantPast...Date.distantFuture
        #expect(try !RecordingCollectors.copyPlayerLog(game: "zzz", prefix: prefix, to: folder, interval: interval))
        #expect(try RecordingCollectors.copyPlayerLog(game: "petit-planet-cn", prefix: prefix, to: folder, interval: interval))
        #expect(try folder.readFile(at: RecordingCollectors.gameLog, maxBytes: 4096) == data)
    }

    @Test func copiesOnlyFreshPlayerLogAndKeepsHeadAndTail() async throws {
        let temp = try TempDir()
        let root = try ContainedFileSystem(root: temp.url)
        let prefix = try root.createExclusiveDirectory(at: SafeRelativePath("prefix"))
        let folder = try root.createExclusiveDirectory(at: SafeRelativePath("recording"))
        let path = try SafeRelativePath("drive_c/users/user/\(LaunchLogFiles.gameLogPaths(for: "zzz")[0])")
        let line = Data(repeating: 65, count: 1 << 20)
        let file = try prefix.openForWriting(at: path, truncate: true)
        for byte in UInt8(65)..<UInt8(100) {
            try file.write(contentsOf: byte == 65 ? line : Data(repeating: byte, count: line.count))
        }
        try file.close()
        let now = Date(), start = now.addingTimeInterval(-10), end = now.addingTimeInterval(10)
        #expect(try RecordingCollectors.copyPlayerLog(game: "zzz", prefix: prefix, to: folder, interval: start...end))
        let log = try folder.openForReading(at: SafeRelativePath("game.log"))
        #expect(try log.read(upToCount: 1) == Data([65]))
        try log.seek(toOffset: 8 << 20)
        #expect(try log.read(upToCount: 1) == Data([76]))
        #expect(try log.seekToEnd() == 32 << 20)
        #expect(try !RecordingCollectors.copyPlayerLog(game: "zzz", prefix: prefix, to: folder,
            interval: end...end.addingTimeInterval(10)))
    }

    @Test func longSystemLogQueriesBoundedWindowsAndFilters() async throws {
        let temp = try TempDir()
        let fs = try ContainedFileSystem(root: temp.url)
        let runner = FakeProcessRunner { _ in ProcessResult(exitCode: 0, stdout: Data("system\n".utf8), stderr: Data()) }
        let collectors = RecordingCollectors(paths: AppPaths(root: temp.url), runner: runner, crashRoot: nil)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let end = start.addingTimeInterval(10_800)
        let freeze = start.addingTimeInterval(5000)
        let identities = [ProcessIdentity(pid: 42, startTime: 1)]
        try await collectors.collectSystemLog(to: fs, interval: start...end, identities: identities, freezes: [freeze], confirmedThrough: [identities[0]: end])
        let calls = runner.invocations
        #expect(calls.count == 3)
        #expect(calls.map { $0.arguments[6] } == [
            "2027-01-15 08:05:00+0000",
            "2027-01-15 09:25:20+0000", "2027-01-15 11:00:00+0000",
        ])
        let predicate = try #require(calls.first?.arguments.last)
        for term in ["processIdentifier IN {42}", "com.apple.gamepolicyd", "com.apple.cache_delete",
            "com.apple.metal.hud", "com.apple.xpc", "com.apple.appintents", "com.apple.corespotlight",
            "libMTLHud.dylib", "AGX", "GPU", "memorystatus", "thermalmonitord", "coreaudiod"] {
            #expect(predicate.contains(term))
        }
        #expect(try fs.size(at: SafeRelativePath("system.log")) == 21)
    }

    @Test func processPredicatesNeverQueryAfterLastVerifiedIdentity() async throws {
        let temp = try TempDir()
        let fs = try ContainedFileSystem(root: temp.url)
        let runner = FakeProcessRunner()
        let collector = RecordingCollectors(paths: AppPaths(root: temp.url), runner: runner, crashRoot: nil)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let helper = ProcessIdentity(pid: 42, startTime: 1_800_000_005_250_000)
        let lastSeen = start.addingTimeInterval(15.75)
        try await collector.collectSystemLog(to: fs, interval: start...start.addingTimeInterval(60), identities: [helper],
            freezes: [], confirmedThrough: [helper: lastSeen])
        let processCalls = runner.invocations.filter { $0.arguments.last?.contains("processIdentifier") == true }
        #expect(processCalls.count == 1)
        #expect(processCalls.first?.arguments[4] == "2027-01-15 08:00:06+0000")
        #expect(processCalls.first?.arguments[6] == "2027-01-15 08:00:15+0000")
        #expect(runner.invocations.contains { $0.arguments[6] == "2027-01-15 08:01:00+0000"
            && $0.arguments.last?.contains("processIdentifier") == false })
    }

    @Test(arguments: [false, true]) func systemLogFailureDoesNotPublish(timeout: Bool) async throws {
        let temp = try TempDir(), date = Date()
        let fs = try ContainedFileSystem(root: temp.url)
        let runner = FakeProcessRunner { _ in
            if timeout { try await Task.sleep(for: .seconds(60)) }
            return ProcessResult(exitCode: 1, stdout: Data("partial data".utf8), stderr: Data())
        }
        let collectors = RecordingCollectors(paths: AppPaths(root: temp.url), runner: runner, crashRoot: nil,
            timeoutWait: { _ in if !timeout { try await Task.sleep(for: .seconds(60)) } })
        await #expect(throws: (any Error).self) {
            try await collectors.collectSystemLog(to: fs, interval: date...date, identities: [], freezes: [])
        }
        #expect(try fs.size(at: SafeRelativePath("system.log")) == nil)
    }

    @Test func durableReceiptsSkipFinishedCollectorsAfterRestart() async throws {
        let temp = try TempDir()
        let fs = try ContainedFileSystem(root: temp.url)
        let runner = FakeProcessRunner { _ in ProcessResult(exitCode: 1, stdout: Data(), stderr: Data()) }
        let collectors = RecordingCollectors(paths: AppPaths(root: temp.url), runner: runner, crashRoot: nil)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let manifest = RecordingManifest(game: "zzz", startedAt: start, bootSessionUUID: UUID().uuidString,
            uptimeOffset: 0, profile: "standard", topics: [], reducedForSpace: false,
            endedAt: start.addingTimeInterval(600), stopReason: "ended", collected: ["game.log": "collected"])
        let first = try await collectors.collect(in: fs, manifest: manifest)
        #expect(first.collected?["game.log"] == "collected")
        #expect(first.collected?["system.log"]?.contains("unavailable") == true)
        let reloaded = try RecordingStore.read(fs)
        let second = try await collectors.collect(in: fs, manifest: reloaded)
        #expect(second.collected == first.collected)
        #expect(runner.invocations.count == 1)
    }

    @Test func crashReportsRequireMatchingPIDAndStartAndRegularBoundedFile() throws {
        let temp = try TempDir()
        let root = try ContainedFileSystem(root: temp.url)
        let reports = try root.createExclusiveDirectory(at: SafeRelativePath("reports"))
        let folder = try root.createExclusiveDirectory(at: SafeRelativePath("recording"))
        func report(_ name: String, _ pid: Int, _ launch: String, process: String = "Game.exe") throws {
            let text = """
                {"app_name":"Game"}
                {"pid":\(pid),"procName":"\(process)","procLaunch":"\(launch)"}
                """
            try reports.writeLaunchAtomically(Data(text.utf8), to: SafeRelativePath(name))
        }
        let start = try Date.ISO8601FormatStyle().parse("2027-01-15T08:00:00Z")
        let identity = ProcessIdentity(pid: 42, startTime: UInt64(start.timeIntervalSince1970) * 1_000_000)
        try report("good.ips", 42, "2027-01-15 09:00:00.000 +0100")
        try report("reused.ips", 42, "2027-01-15 09:00:00.021 +0100"
        )
        try report("wrong-name.ips", 42, "2027-01-15 09:00:00.000 +0100", process: "Replacement.exe")
        try report("wrong.ips", 43, "2027-01-15 09:00:00.000 +0100")
        try report("unreadable.ips", 42, "2027-01-15 09:00:00.000 +0100")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: temp.url.appendingPathComponent("reports/unreadable.ips").path)
        try reports.createSymbolicLink(at: SafeRelativePath("link.ips"), target: "good.ips")
        try report("oversized.ips", 42, "2027-01-15 09:00:00.000 +0100")
        let oversized = try reports.openForWriting(at: SafeRelativePath("oversized.ips"), truncate: false)
        try oversized.truncate(atOffset: (8 << 20) + 1)
        try oversized.close()
        let found = try RecordingCollectors.copyCrashReports(from: reports, to: folder, identities: [identity], names: [identity: "Game.exe"])
        #expect(found == 1)
        #expect(try folder.contentsOfDirectory(at: SafeRelativePath("crash")).map(\.description) == ["crash/1.ips"])
    }
}
