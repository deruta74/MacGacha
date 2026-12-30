// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore
import TestSupport
import Testing
@testable import Launch

struct RecordingExportTests {
    @Test func exportedZipRemovesStampedFormsAndSecretArguments() async throws {
        let temp = try TempDir(), paths = AppPaths(root: temp.url)
        let recorder = try makeRecorder(temp.url, game: "zzz")
        let lines = """
        Content-Disposition: form-data; name="password"

        Winter Garden!
        --request-body--
        101.005:0001:0002:trace:process:spawn --access-token TinyCanary
        101.105:0001:0002:trace:process:spawn ["--password", "ArraySecret!"]
        101.205:0001:0002:trace:process:spawn --pass"word" SplitSecret!
        101.305:0001:0002:trace:process:spawn --password\u{00A0}HiddenSecret!
        [1230/042513.298:INFO:CONSOLE(1)] "Local Alias", source: data:text/html,<body>Hidden Page</body>
        101.400:0001:0002:warn:seh:dispatch_exception "[1230/042513.298:INFO:CONSOLE(1)] \\"Console Alias\\", source: data:text/html,<body>Page Copy</body>\\n"
        [1230/042513.460:ERROR:gpu_process_host.cc(974)] GPU process exited unexpectedly: exit_code=-1073741819
        102.005:0001:0002:err:browser:render Failed to create surface

        """
        recorder.receiveForTesting(Data(lines.utf8))
        recorder.finish(reason: "ended")
        await recorder.waitUntilFinished()
        let fs = try ContainedFileSystem(root: recorder.directory)
        var details = try RecordingStore.read(fs)
        details.launchOptionChanges = [.init(name: "arguments", value: #"--pass"word" 'Hidden Flower'"#, replaced: nil)]
        try RecordingStore.write(details, fs: fs)
        let runner = SystemProcessRunner()
        let archive = try await RecordingExport(paths: paths, runner: runner, crashRoot: nil).make(recording: recorder.directory)
        let unpack = temp.url.appendingPathComponent("unpacked")
        let result = try await runner.run(URL(fileURLWithPath: "/usr/bin/ditto"), arguments: ["-x", "-k", archive.path, unpack.path],
            environment: [:], currentDirectory: nil, timeout: .seconds(30), timeoutWait: { try await Task.sleep(for: $0) })
        #expect(result.exitCode == 0)
        let extracted = try ContainedFileSystem(root: unpack)
        for path in [RecordingStore.wine, RecordingSummary.path] {
            let text = String(decoding: try extracted.readFile(at: path, maxBytes: 1 << 20), as: UTF8.self)
            #expect(text.contains("Failed to create surface"))
            if path == RecordingSummary.path { #expect(text.contains("STATUS_ACCESS_VIOLATION")) }
            for word in ["Winter Garden", "Hidden Flower", "TinyCanary", "ArraySecret!", "SplitSecret!", "HiddenSecret!",
                "Local Alias", "Hidden Page", "Console Alias", "Page Copy"] {
                #expect(!text.contains(word))
            }
        }
    }

    @Test func splicedUnityLogDoesNotExportAMultipartBodyAcrossTheCut() async throws {
        let temp = try TempDir(), paths = AppPaths(root: temp.url)
        let recorder = try makeRecorder(temp.url, game: "zzz")
        recorder.finish(reason: "ended")
        await recorder.waitUntilFinished()
        let fs = try ContainedFileSystem(root: recorder.directory)
        let prefix = try ContainedFileSystem(root: temp.url).createExclusiveDirectory(at: SafeRelativePath("prefix"))
        let log = try #require(LaunchLogFiles.gameLogPaths(for: "zzz").first { $0.components.last == "output_log.txt" })
        let file = try prefix.openForWriting(at: SafeRelativePath("drive_c/users/a/\(log)"), truncate: true)
        let start = "Content-Disposition: form-data; "
        let tail = "name=\"password\"\r\n\r\nWinter Garden!\r\n--request--\r\n\r\nUnity resumed safely\n"
        let lines = Data(String(repeating: "ordinary log line\n", count: 80).utf8)
        try file.write(contentsOf: Data(repeating: 120, count: (8 << 20) - lines.count - 1))
        try file.write(contentsOf: Data([10]) + lines)
        try file.write(contentsOf: Data(repeating: 120, count: (1 << 20) - start.utf8.count - 1))
        try file.write(contentsOf: Data(("\n" + start + tail).utf8))
        try file.write(contentsOf: Data(repeating: 120, count: (24 << 20) - tail.utf8.count))
        try file.close()
        #expect(try RecordingCollectors.copyPlayerLog(game: "zzz", prefix: prefix, to: fs, interval: .distantPast ... .distantFuture))
        let runner = SystemProcessRunner()
        let archive = try await RecordingExport(paths: paths, runner: runner, crashRoot: nil).make(recording: recorder.directory)
        let result = try await runner.run(URL(fileURLWithPath: "/usr/bin/unzip"), arguments: ["-p", archive.path, "game.log"],
            environment: [:], currentDirectory: nil, timeout: .seconds(30), timeoutWait: { try await Task.sleep(for: $0) })
        #expect(result.exitCode == 0)
        let text = String(decoding: result.stdout, as: UTF8.self)
        #expect(!text.contains("Winter Garden"))
        #expect(text.contains("Unity resumed safely"))
    }

    @Test func archiveClaimsTheSelectedIdentityAndKeepsItFromCleanup() async throws {
        let temp = try TempDir(), paths = AppPaths(root: temp.url)
        let recorder = try makeRecorder(temp.url, game: "zzz")
        recorder.finish(reason: "ended")
        await recorder.waitUntilFinished()
        let name = recorder.directory.lastPathComponent
        let date = try manifest(ContainedFileSystem(root: recorder.directory)).startedAt
        let entered = TestEvent(), release = TestEvent()
        let runner = FakeProcessRunner { call in
            entered.signal()
            try await release.wait()
            try Data("zip".utf8).write(to: URL(fileURLWithPath: call.arguments[3]))
            return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
        }
        let exporter = RecordingExport(paths: paths, runner: runner, crashRoot: nil)
        let workspace = RecordingExport.Workspace(paths: AppPaths(root: temp.url))
        await #expect(throws: (any Error).self) {
            try await exporter.make(game: "zzz", name: name, startedAt: date.addingTimeInterval(1), workspace: workspace)
        }
        #expect(runner.invocations.isEmpty)
        let task = Task {
            try await exporter.make(game: "zzz", name: name, startedAt: date, workspace: workspace)
        }
        defer { task.cancel(); release.signal(); workspace.discard() }
        try await entered.wait()
        #expect(try RecordingStore(paths: paths).claim(name) == nil)
        #expect(try await StorageInventory(paths: paths).refresh(.init(region: .global)).candidates.isEmpty)
        release.signal()
        let archive = try await task.value
        #expect(try Data(contentsOf: archive) == Data("zip".utf8))
        workspace.discard()
        #expect(!FileManager.default.fileExists(atPath: archive.path))
    }

    @Test func workspaceDiscardRemovesStagingBeforeTheBuilderReturns() async throws {
        let temp = try TempDir(), paths = AppPaths(root: temp.url)
        let recorder = try makeRecorder(temp.url, game: "zzz")
        recorder.finish(reason: "ended")
        await recorder.waitUntilFinished()
        let date = try manifest(ContainedFileSystem(root: recorder.directory)).startedAt
        let entered = TestEvent(), release = TestEvent()
        let workspace = RecordingExport.Workspace(paths: AppPaths(root: temp.url))
        let runner = FakeProcessRunner { _ in
            entered.signal()
            try await release.wait()
            return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
        }
        let exporter = RecordingExport(paths: paths, runner: runner, crashRoot: nil)
        let task = Task {
            try await exporter.make(game: "zzz", name: recorder.name, startedAt: date, workspace: workspace)
        }
        defer { task.cancel(); release.signal() }
        try await entered.wait()
        workspace.discard()
        let root = try ContainedFileSystem(root: temp.url.appendingPathComponent("RecordingExports"))
        #expect(try root.contentsOfRootDirectory().isEmpty)
        release.signal()
        await #expect(throws: (any Error).self) { try await task.value }
    }

    @Test func cancelledDisposalStillRemovesStaging() async throws {
        let temp = try TempDir()
        let workspace = RecordingExport.Workspace(paths: AppPaths(root: temp.url))
        let work = try workspace.prepare()
        let task = Task {
            try? await Task.sleep(for: .seconds(60))
            await workspace.release()
        }
        task.cancel()
        await task.value
        #expect(!FileManager.default.fileExists(atPath: work.url.path))
    }

    @Test func exportNeverReplacesAnExistingArchiveName() throws {
        let temp = try TempDir()
        let workspace = RecordingExport.Workspace(paths: AppPaths(root: temp.url))
        defer { workspace.discard() }
        let work = try workspace.prepare()
        let root = try ContainedFileSystem(root: work.url.deletingLastPathComponent())
        let uuid = work.url.lastPathComponent.dropFirst("macgacha-recording-".count)
        let existing = try SafeRelativePath("MacGacha-Recording-\(uuid).zip")
        try root.writeLaunchAtomically(Data([1]), to: existing)
        let archive = try SafeRelativePath("recording.zip")
        try work.fs.writeLaunchAtomically(Data([2]), to: archive)
        #expect(throws: (any Error).self) { try workspace.publish(archive, in: work.fs) }
        #expect(try root.readFile(at: existing, maxBytes: 8) == Data([1]))
    }

    @Test func sweepChecksExactNamesAgeAndOwnership() async throws {
        let temp = try TempDir(), paths = AppPaths(root: temp.url)
        let workspace = RecordingExport.Workspace(paths: paths)
        let active = try workspace.prepare().url
        let root = try ContainedFileSystem(root: active.deletingLastPathComponent())
        let outside = try ContainedFileSystem(root: temp.url)
        defer { workspace.discard() }
        let oldStage = "macgacha-recording-\(UUID().uuidString)"
        let oldArchive = "MacGacha-Recording-\(UUID().uuidString).zip"
        let young = "MacGacha-Recording-\(UUID().uuidString).zip"
        let foreign = "MacGacha-Recording-not-a-uuid.zip"
        let link = "MacGacha-Recording-\(UUID().uuidString).zip"
        let permissive = "MacGacha-Recording-\(UUID().uuidString).zip"
        _ = try root.createExclusiveDirectory(at: SafeRelativePath(oldStage))
        _ = try outside.createExclusiveDirectory(at: SafeRelativePath(oldStage))
        try outside.writeLaunchAtomically(Data([1]), to: SafeRelativePath(oldArchive))
        for name in [oldArchive, young, foreign, permissive] {
            try root.writeLaunchAtomically(Data([1]), to: SafeRelativePath(name))
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: active.deletingLastPathComponent().appendingPathComponent(permissive).path)
        try root.createSymbolicLink(at: SafeRelativePath(link), target: temp.url.appendingPathComponent(foreign).path)
        let now = Date().addingTimeInterval(7200)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-3599)],
            ofItemAtPath: active.deletingLastPathComponent().appendingPathComponent(young).path)
        try await RecordingExport.sweepAbandoned(paths: paths, now: now)
        #expect(try outside.itemType(at: SafeRelativePath(oldStage)) == .directory)
        #expect(try outside.itemType(at: SafeRelativePath(oldArchive)) == .regularFile)
        #expect(try root.itemType(at: SafeRelativePath(oldStage)) == nil)
        #expect(try root.itemType(at: SafeRelativePath(oldArchive)) == nil)
        for name in [young, foreign, link, permissive, active.lastPathComponent] {
            #expect(try root.itemType(at: SafeRelativePath(name), allowingLeafSymlink: true) != nil)
        }
    }

    @Test(arguments: ["release", "cancel", "deadline"])
    func exportWaitsForBusyClaimsOutsideMaintenance(outcome: String) async throws {
        let temp = try TempDir(), paths = AppPaths(root: temp.url), clock = ManagerClock()
        let recorder = try makeRecorder(temp.url, game: "zzz")
        recorder.finish(reason: "ended")
        await recorder.waitUntilFinished()
        let date = try manifest(ContainedFileSystem(root: recorder.directory)).startedAt
        let store = RecordingStore(paths: paths)
        let claim = try #require(try store.claim(recorder.name))
        defer { claim.1.release() }
        let runner = FakeProcessRunner { call in
            try Data("zip".utf8).write(to: URL(fileURLWithPath: call.arguments[3]))
            return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
        }
        let workspace = RecordingExport.Workspace(paths: paths)
        let exporter = RecordingExport(paths: paths, runner: runner, crashRoot: nil, clock: clock)
        let task = Task {
            try await exporter.make(game: "zzz", name: recorder.name, startedAt: date, workspace: workspace)
        }
        defer { task.cancel(); workspace.discard() }
        await clock.waitForSleep(1)
        #expect(runner.invocations.isEmpty)

        // Another store pass can finish while the export is waiting on the claim.
        try await store.maintain(finalize: true, running: [recorder.name])
        switch outcome {
        case "release":
            claim.1.release()
            clock.advance(by: .seconds(1))
            #expect(FileManager.default.fileExists(atPath: try await task.value.path))
        case "cancel":
            task.cancel()
            await #expect(throws: (any Error).self) { try await task.value }
        default:
            clock.advance(by: .seconds(120))
            await #expect(throws: LauncherError.busy("Recording unavailable")) { try await task.value }
        }
    }

    @Test func aMissingRecordingNeverWaitsForAClaim() async throws {
        let temp = try TempDir(), paths = AppPaths(root: temp.url), clock = ManagerClock()
        let runner = FakeProcessRunner()
        let exporter = RecordingExport(paths: paths, runner: runner, crashRoot: nil, clock: clock)
        await #expect(throws: LauncherError.busy("Recording unavailable")) {
            try await exporter.make(game: "zzz", name: "zzz-20261225-123000", startedAt: Date(),
                workspace: RecordingExport.Workspace(paths: paths))
        }
        #expect(clock.sleepCount == 0)
        #expect(runner.invocations.isEmpty)
    }

    @Test func sweepDoesNotRemoveAReplacementForTheLockedStagingDirectory() async throws {
        let temp = try TempDir(), paths = AppPaths(root: temp.url)
        let workspace = RecordingExport.Workspace(paths: paths)
        let staged = try workspace.prepare().url
        let root = staged.deletingLastPathComponent()
        workspace.discard()
        let fs = try ContainedFileSystem(root: root)
        let path = try SafeRelativePath(staged.lastPathComponent)
        _ = try fs.createExclusiveDirectory(at: path)
        let moved = root.appendingPathComponent("moved")
        try await BlockingIO.run {
            try RecordingExport.Workspace.sweep(in: paths, now: Date().addingTimeInterval(7200), beforeRemoving: { candidate in
                #expect(candidate == path)
                try FileManager.default.moveItem(at: staged, to: moved)
                _ = try fs.createExclusiveDirectory(at: path)
            })
        }
        #expect(FileManager.default.fileExists(atPath: staged.path))
        #expect(FileManager.default.fileExists(atPath: moved.path))
    }

    @Test func cancellationDoesNotLeaveTemporaryStaging() async throws {
        let temp = try TempDir()
        let recorder = try makeRecorder(temp.url, game: "zzz")
        recorder.finish(reason: "ended")
        await recorder.waitUntilFinished()
        let entered = TestEvent(), hold = TestEvent()
        let runner = FakeProcessRunner { _ in
            entered.signal()
            try await hold.wait()
            return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
        }
        let exporter = RecordingExport(paths: AppPaths(root: temp.url), runner: runner,
            crashRoot: nil)
        let work = Task { try await exporter.make(recording: recorder.directory) }
        defer { work.cancel(); hold.signal() }
        try await entered.wait()
        work.cancel()
        await #expect(throws: (any Error).self) { try await work.value }
        let fs = try ContainedFileSystem(root: temp.url)
        let exports = try #require(try fs.pinDirectoryIfPresent(at: SafeRelativePath("RecordingExports")))
        #expect(try exports.contentsOfRootDirectory().isEmpty)
    }

    @Test(arguments: [false, true]) func unityTailWaitsForABlankLineAndReportsMissingContext(hasBoundary: Bool) async throws {
        let temp = try TempDir()
        let paths = AppPaths(root: temp.url)
        let (folder, directory) = try makeFinishedExportFolder(paths: paths, at: Date(timeIntervalSince1970: 1_800_000_000))
        let manifest = RecordingManifest(game: "zzz", startedAt: Date(timeIntervalSince1970: 1_800_000_000),
            bootSessionUUID: UUID().uuidString, uptimeOffset: 0, profile: "standard", topics: [], reducedForSpace: false,
            endedAt: Date(timeIntervalSince1970: 1_800_000_030), stopReason: "ended")
        try RecordingStore.write(manifest, fs: folder)
        let output = try folder.openForWriting(at: RecordingCollectors.gameLog, truncate: true)
        let padding = Data(String(repeating: String(repeating: "x", count: 65_536) + "\n", count: 16).utf8)
        // The first 64 lines after a splice have no trusted multipart context.
        let tail = "fragment\n\npossibly detached private value\n" + String(repeating: "continuation\n", count: 64)
            + "\nPrivate page text\nHidden account\", source: https://example.test/Account (2)\n"
            + "partial-credential\n  continuing-password\nAuthorization: Bearer\n\nfolded password value\n"
            + (hasBoundary ? "\n  indented-credential\n\n[Unity] Loaded scene from local assets\n" : "[Unity] No boundary\n")
        var bytes = 0
        for _ in 0..<7 { try output.write(contentsOf: padding); bytes += padding.count }
        try output.write(contentsOf: Data(repeating: 120, count: (8 << 20) - bytes))
        try output.write(contentsOf: Data(tail.utf8))
        bytes = (8 << 20) + tail.utf8.count
        for _ in 0..<23 { try output.write(contentsOf: padding); bytes += padding.count }
        try output.write(contentsOf: Data(repeating: 120, count: (32 << 20) - bytes))
        try output.close()
        let runner = FakeProcessRunner { call in
            let stage = try ContainedFileSystem(root: URL(fileURLWithPath: call.arguments[2]))
            let game = String(decoding: try stage.readFile(at: RecordingCollectors.gameLog, maxBytes: 64 << 10), as: UTF8.self)
            let summary = String(decoding: try stage.readFile(at: RecordingSummary.path, maxBytes: 64 << 10), as: UTF8.self)
            #expect(game.contains("Loaded scene from local assets") == hasBoundary)
            #expect(summary.contains("game.log: tail discarded because no complete Unity record was found") == !hasBoundary)
            #expect(!game.contains("possibly detached private value"))
            #expect(!game.contains("Private page text") && !game.contains("Hidden account"))
            for secret in ["partial-credential", "continuing-password", "indented-credential", "folded password value"] { #expect(!game.contains(secret)) }
            try Data("zip".utf8).write(to: URL(fileURLWithPath: call.arguments[3]))
            return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
        }
        _ = try await RecordingExport(paths: paths, runner: runner, crashRoot: nil).make(recording: directory)
    }

    @Test func makesBoundedRedactedArchiveWithoutChangingRecordingAndChecksLateReports() async throws {
        let temp = try TempDir(), paths = AppPaths(root: temp.url)
        let root = try ContainedFileSystem(root: temp.url)
        let crashRoot = temp.url.appendingPathComponent("reports")
        let crashes = try root.createExclusiveDirectory(at: SafeRelativePath("reports"))
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let (folder, directory) = try makeFinishedExportFolder(paths: paths, at: date)
        let wine = try #require(try folder.createOwnedFile(at: RecordingStore.wine))
        let timeline = try #require(try folder.createOwnedFile(at: RecordingStore.timeline))
        let manifest = RecordingManifest(game: "zzz", startedAt: date, bootSessionUUID: UUID().uuidString,
            uptimeOffset: 0, profile: "standard", topics: [], reducedForSpace: false,
            logIdentities: .init(wine: wine.identity, timeline: timeline.identity),
            endedAt: date.addingTimeInterval(30), stopReason: "ended", collected: ["crash/": "no matching crash report"])
        try RecordingStore.write(manifest, fs: folder)
        let cookie = #"102.100:1:2:trace:wininet:InternetSetCookieW (L"https://account.example.test/", L"login_ticket", L"mQfPzHnLvKrWdXsYtCbAeJuG")"#
        let head = "102.000:1:2:err:seh:head KEEP HEAD uid=1504875130\n" + cookie + "\n"
        let tail = "103.000:1:2:trace:seh:tail KEEP TAIL https://example.test/game?custom=test-token\n"
        try wine.append(Data((head + String(repeating: "padding line\n", count: 20_000) + tail
            + "102.000:1:2:err:test:partial endFragment8").utf8))
        try timeline.append(Data("~2027-01-15T08:00:02.000+00:00 process appeared Game.exe pid=42 start=1800000001000000 game=yes\n".utf8))
        try crashes.writeLaunchAtomically(Data("""
            {"name":"Game"}
            {"pid":42,"procName":"Game.exe","procLaunch":"2027-01-15 08:00:01.000 +0000",
            "captureTime":"2027-01-15 08:00:29.500 +0000","account":"late-account",
            "asi":{"Game":["privateFreeForm"]},"exception":{"type":"EXC_BAD_ACCESS","secretKey":"privateField"},
            "faultingThread":0,"threads":[{"frames":[{"imageIndex":0,"symbol":"GameRenderingFunction","imageOffset":24,"secretKey":"privateFrame"}]}],
            "usedImages":[{"name":"Game.exe","path":"/Volumes/Alice/Private.exe"}]}
            """.utf8), to: SafeRelativePath("late.ips"))
        try folder.writeLaunchAtomically(Data("""
            Process: Game.exe
            Path: /Volumes/Alice/Private.exe
            Call graph:
                10 GameRenderingFunction  (in Game.exe) + 24  [0x1234]
            Binary Images:
                0x1000 - 0x2000 +Game.exe (1) <UUID> /Volumes/Alice/Private.exe

            """.utf8), to: SafeRelativePath("hang/080001/42-1800000001000000.sample"))
        try folder.createSymbolicLink(at: SafeRelativePath("system.log"), target: crashRoot.appendingPathComponent("late.ips").path)
        let before = try folder.readFile(at: RecordingStore.wine, maxBytes: 1 << 20)
        let beforeManifest = try folder.readFile(at: RecordingStore.manifestPath, maxBytes: 8192)
        let runner = FakeProcessRunner { call in
            let stage = try ContainedFileSystem(root: URL(fileURLWithPath: call.arguments[2]))
            let input = try stage.readFile(at: RecordingStore.wine, maxBytes: 8000)
            let log = String(decoding: input, as: UTF8.self)
            #expect(log.contains("KEEP HEAD"))
            #expect(log.contains("KEEP TAIL"))
            #expect(!log.contains("1504875130"))
            #expect(!log.contains("test-token"))
            #expect(log.contains("InternetSetCookieW"))
            #expect(!log.contains("mQfPzHnLvKrWdXsYtCbAeJuG"))
            let summary = String(decoding: try stage.readFile(at: RecordingSummary.path, maxBytes: 8000), as: UTF8.self)
            #expect(summary.contains("macOS crash report"))
            #expect(summary.contains("system.log: omitted"))
            #expect(!summary.contains("endFragment8"))
            let crash = String(decoding: try stage.readFile(at: SafeRelativePath("crash/1.ips"), maxBytes: 8000), as: UTF8.self)
            #expect(crash.contains("EXC_BAD_ACCESS"))
            #expect(crash.contains("GameRenderingFunction"))
            for secret in ["late-account", "privateFreeForm", "privateField", "privateFrame", "/Volumes"] {
                #expect(!crash.contains(secret))
            }
            let sample = String(decoding: try stage.readFile(
                at: SafeRelativePath("hang/080001/42-1800000001000000.sample"), maxBytes: 8000), as: UTF8.self)
            #expect(sample.contains("GameRenderingFunction"))
            #expect(sample.contains("Game.exe"))
            #expect(!sample.contains("/Volumes"))
            #expect(!sample.contains("Process:"))
            #expect(try stage.allocatedBytes(maximumEntries: 128) <= 64 << 10)
            try Data("zip".utf8).write(to: URL(fileURLWithPath: call.arguments[3]))
            return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
        }
        let archive = try await RecordingExport(paths: paths, runner: runner, crashRoot: crashRoot,
            byteLimit: 8000).make(recording: directory)
        #expect(try Data(contentsOf: archive) == Data("zip".utf8))
        #expect(try folder.readFile(at: RecordingStore.wine, maxBytes: 1 << 20) == before)
        #expect(try folder.readFile(at: RecordingStore.manifestPath, maxBytes: 8192) == beforeManifest)
        #expect(try folder.itemType(at: SafeRelativePath("crash")) == nil)
    }
    private func makeFinishedExportFolder(paths: AppPaths, at date: Date) throws -> (ContainedFileSystem, URL) {
        let (folder, lock, directory) = try RecordingStore(paths: paths).create(game: "zzz", at: date, timeZone: .gmt)
        withExtendedLifetime(lock) {}
        return (folder, directory)
    }
}
