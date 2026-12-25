// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import AppKit
import Foundation
import GameLibrary
import Launch
import LauncherCore
import Testing
@testable import MacGacha

@MainActor struct RecordingModelTests {
    @Test func recordedActivityAndCaptureFollowTheLaunchObservation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = NativeWindowClock()
        let services = RecordingLaunchServices(root: root)
        defer { Task { await services.release.signal() } }
        let model = AppModel(paths: AppPaths(root: root), services: PreviewRuntimeServices(), defaults: nil,
            launchServices: services, recordingClock: clock)
        let game = "genshin"
        #expect(model.activeRecording(for: game) == nil)
        await model.handleLaunch(.running, id: game)
        await model.handleLaunch(.recordingChanged, id: game)
        #expect(model.activeRecording(for: game) == .standard)
        #expect(model.recordingReduced(for: game))
        #expect(model.canCaptureFreeze(game))
        #expect(!model.canCaptureFreeze("genshin-cn"))

        let delegate = LauncherAppDelegate()
        delegate.bind(model)
        let menu = try #require(delegate.applicationDockMenu(NSApplication.shared))
        let item = try #require(menu.items.first { $0.title == model.captureFreezeTitle })
        #expect(item.representedObject as? String == game)
        model.startFreezeCapture(game)
        model.startFreezeCapture(game)
        #expect(model.freezeCaptureState(for: game) == .capturing)
        #expect(!model.canCaptureFreeze(game))
        let capture = try #require(model.freezeCaptureTask)
        await services.entered.wait()
        let drain = try #require(model.drainForApplicationQuit())
        await services.release.signal()
        await drain.value
        await capture.value
        #expect(await services.captures == 1)
        #expect(model.freezeCaptureState(for: game) == .captured(processes: 2))
        await clock.waitForSleep(.seconds(10))
        clock.advance(by: .seconds(10))
        await model.freezeCaptureExpiry?.value
        #expect(model.freezeCaptureState(for: game) == nil)

        await services.stopRecording()
        await model.handleLaunch(.recordingChanged, id: game)
        #expect(model.activeRecording(for: game) == nil)
        #expect(!model.recordingReduced(for: game))
        #expect(!model.canCaptureFreeze(game))
        #expect(model.launchState(for: game) == .running)
    }

    @Test func refreshListsFinishedRecordingsAndUsesTheirExactFolderName() async throws {
        let model = AppModel.preview(games: [:])
        let root = model.paths.root
        defer { try? FileManager.default.removeItem(at: root) }
        let fs = try ContainedFileSystem(root: root)
        for (name, game, seconds, finished) in [
            ("genshin-20261223-175834", "genshin", 1.0, true),
            ("genshin-20261223-175834-2", "genshin", 2.0, true),
            ("zzz-20261223-175834", "zzz", 3.0, false)
        ] {
            var entry: [String: Any] = ["schema": 1, "game": game, "startedAt": seconds,
                "bootSessionUUID": UUID().uuidString, "uptimeOffset": 0,
                "profile": "standard", "topics": [], "reducedForSpace": false]
            if finished {
                entry["endedAt"] = seconds + 1
                entry["stopReason"] = "ended"
            }
            try fs.writeAtomically(JSONSerialization.data(withJSONObject: entry),
                to: SafeRelativePath("Logs/Recordings/\(name)/manifest.json"))
            try fs.writeAtomically(Data(), to: SafeRelativePath("Logs/Recordings/\(name)/.recording.lock"))
        }

        #expect(model.recordingsOverview == nil)
        async let first: Void = model.refreshRecordings()
        async let second: Void = model.refreshRecordings()
        _ = await (first, second)
        #expect(model.recordingsOverview?.count == 3)
        #expect(model.hasRecording("genshin"))
        #expect(!model.hasRecording("zzz"))
        #expect(model.recordingArchiveName(for: "genshin") == "MacGacha-genshin-20261223-175834-2")

        let candidates = try await model.refreshStorage().candidates
        #expect(candidates.count == 2 && candidates.allSatisfy { $0.kind == .recording })
        try await model.cleanUp(candidates)
        #expect(!model.hasRecording("genshin"))
        #expect(model.recordingsOverview?.count == 1)
    }

    @Test func freezeWithNoSurvivingSamplesIsReportedAsFailed() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let services = RecordingLaunchServices(root: root, sampledProcesses: 0)
        let model = AppModel(paths: AppPaths(root: root), services: PreviewRuntimeServices(), defaults: nil,
            launchServices: services)
        await services.release.signal()
        await model.handleLaunch(.running, id: "genshin")
        await model.handleLaunch(.recordingChanged, id: "genshin")
        model.startFreezeCapture("genshin")
        let task = try #require(model.freezeCaptureTask)
        await task.value
        #expect(model.freezeCaptureState(for: "genshin") == .failed)
        await model.recordingLog.flush()
        let event = try String(contentsOf: model.paths.logs.appendingPathComponent("macgacha.log"), encoding: .utf8)
        #expect(event.contains("Freeze capture failed"))
        #expect(!event.contains(root.path))
        model.clearFreezeCapture()
        #expect(model.freezeCaptureState(for: "genshin") == nil)
    }

    @Test func archiveDefersRelaunchButNotQuit() async throws {
        let model = AppModel.preview(games: [:])
        let root = model.paths.root
        defer { try? FileManager.default.removeItem(at: root) }
        let fs = try ContainedFileSystem(root: root)
        let manifest = #"{"schema":1,"game":"genshin","startedAt":1,"endedAt":2,"stopReason":"ended","bootSessionUUID":"00000000-0000-0000-0000-000000000000","uptimeOffset":0,"profile":"standard","topics":[],"reducedForSpace":false}"#
        try fs.writeAtomically(Data(manifest.utf8), to: SafeRelativePath("Logs/Recordings/genshin-20261223-175834/manifest.json"))
        let entered = RecordingGate(), release = RecordingGate()
        let output = root.appendingPathComponent("recording.zip")
        model.buildRecordingArchive = { _, _ in
            await entered.signal()
            await release.wait()
            try Data([1]).write(to: output)
            return output
        }
        let archive = Task {
            defer { Task { await entered.signal() } }
            return try await model.makeRecordingArchive(for: "genshin")
        }
        defer { archive.cancel(); Task { await release.signal() } }
        await entered.wait()
        let delegate = LauncherAppDelegate()
        delegate.bind(model)
        delegate.replyToTermination = { _ in }
        #expect(model.isBusyForUpdates)
        #expect(model.languageRestartBlocker == .runtimeWork)
        // The copy is temporary and already redacted, so quitting just abandons it.
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) != .terminateCancel)
        await release.signal()
        #expect(try await archive.value == output)
        #expect(FileManager.default.fileExists(atPath: output.path))
        #expect(model.recordingArchiveName(for: "genshin") == "MacGacha-genshin-20261223-175834")
        #expect(!model.isBusyForUpdates)
        #expect(model.languageRestartBlocker == nil)
    }

    #if DEBUG
    @Test func debugArgumentsPopulateOnlyInMemory() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("playing", forKey: "MacGachaDebugGameState")
        defaults.set("graphics", forKey: "MacGachaDebugRecording")
        defaults.set(true, forKey: "MacGachaDebugStorage")
        let model = try #require(AppModel.debugPreview(defaults: defaults))
        let game = try #require(model.launchSlotOwner)
        #expect(model.activeRecording(for: game) == .graphics)
        #expect(model.recordingsOverview == RecordingsOverview(count: 3, bytes: 412_000_000))
        #expect(model.storage?.candidates.filter { $0.kind == .recording }.count == 2)
        #expect(!FileManager.default.fileExists(atPath: model.paths.root.path))
    }
    #endif
}

private actor RecordingLaunchServices: LaunchServices {
    let entered = RecordingGate()
    let release = RecordingGate()
    let root: URL
    let sampledProcesses: Int
    private(set) var captures = 0
    private var recording = true
    init(root: URL, sampledProcesses: Int = 2) {
        self.root = root; self.sampledProcesses = sampledProcesses
    }

    func stopRecording() { recording = false }
    func recordingActivity(game: String) -> LaunchRecordingActivity? {
        guard recording, game == "genshin" else { return nil }
        return .init(name: "genshin-20261223-175834", profile: .standard, reduced: true, canCaptureFreeze: true)
    }
    func captureFreeze(game: String) async throws -> FreezeCaptureResult {
        captures += 1
        await entered.signal()
        await release.wait()
        return .init(processes: sampledProcesses, directory: root)
    }
    func reattach() async throws -> [String: LaunchSession] { [:] }
    func launch(game: GameDefinition, record: GameRecord, profile: LaunchProfileChoice) async throws -> AsyncStream<LaunchEvent> {
        AsyncStream { $0.finish() }
    }
    func observation(_ id: String) async throws -> LaunchObservation? { nil }
    func recover(_ id: String) async throws {}
    func session(_ id: String) async -> LaunchSession? { nil }
    func gameProcessIDs(_ id: String) async -> [Int32] { [] }
    func markReady(_ id: String) async {}
    func notices() async throws -> [RecoveryNotice] { [] }
    func acknowledge(_ id: UUID) async throws {}
}

private actor RecordingGate {
    private var open = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if !open { await withCheckedContinuation { waiters.append($0) } }
    }
    func signal() {
        open = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
}
