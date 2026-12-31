// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import AppKit
import Foundation
import GameLibrary
import Launch
import LauncherCore
import Observation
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
        let marker = try #require(menu.items.first { $0.title == model.recordingMarkerTitle })
        let target = try #require(marker.representedObject as? RecordingMarkerTarget)
        #expect(target.game == game)
        #expect(await model.markRecording(target))
        #expect(await !model.markRecording(.init(game: game, name: "previous")))
        #expect(await services.markers == 1)
        #expect(await services.captures == 0)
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
        #expect(await !model.markRecording(target))
        #expect(model.recordingMarkerTarget(game) == nil)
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
        let latest = try #require(model.savableRecording(for: "genshin"))
        #expect(model.savableRecording(for: "zzz") == nil)
        #expect(model.recordingArchiveName(latest) == "MacGacha-genshin-20261223-175834-2")
        model.liveLaunchGames.insert("genshin")
        #expect(model.savableRecording(for: "genshin") == nil)
        #expect(model.canShowRecording("genshin"))
        await #expect(throws: LauncherError.busy("Recording unavailable")) { try await model.makeRecordingArchive(latest) }
        model.liveLaunchGames.remove("genshin")
        let path = model.paths.logs.appendingPathComponent("Recordings/\(latest.name)/wine.log")
        model.launchLogURLs["genshin"] = path
        #expect(model.canOpenLaunchLog("genshin"))

        let candidates = try await model.refreshStorage().candidates
        #expect(candidates.count == 2 && candidates.allSatisfy { $0.kind == .recording })
        try await model.cleanUp(candidates)
        #expect(model.savableRecording(for: "genshin") == nil)
        #expect(!model.canOpenLaunchLog("genshin"))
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

    @Test(arguments: [false, true]) func quitWaitsForArchiveDisposalOrFiveSeconds(timesOut: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let clock = NativeWindowClock()
        let model = AppModel(paths: AppPaths(root: root), services: PreviewRuntimeServices(), defaults: nil,
            recordingClock: clock)
        let entered = RecordingGate(), release = RecordingGate()
        let disposalEntered = RecordingGate(), releaseDisposal = RecordingGate(), terminated = RecordingGate()
        model.buildRecordingArchive = { _, _ in
            await entered.signal()
            await release.wait()
            try Task.checkCancellation()
            throw LauncherError.io("Unexpected completion")
        }
        model.disposeRecordingArchive = { workspace in
            await disposalEntered.signal()
            await releaseDisposal.wait()
            await workspace.release()
        }
        let item = RecordingItem(game: "genshin", name: "genshin-20261223-175834", startedAt: Date())
        let archive = Task {
            defer { Task { await entered.signal() } }
            return try await model.makeRecordingArchive(item)
        }
        defer {
            archive.cancel()
            Task { await release.signal(); await releaseDisposal.signal() }
        }
        await entered.wait()
        let delegate = LauncherAppDelegate()
        delegate.bind(model)
        var replies: [Bool] = []
        delegate.replyToTermination = { reply in
            replies.append(reply)
            Task { await terminated.signal() }
        }
        try #require(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateLater)
        await disposalEntered.wait()
        await clock.waitForSleep(.seconds(5))
        #expect(replies.isEmpty)
        #expect(!model.isRecordingOperationInProgress)
        if timesOut { clock.advance(by: .seconds(5)) }
        else { await releaseDisposal.signal() }
        await terminated.wait()
        #expect(replies == [true])
        await release.signal()
        await releaseDisposal.signal()
        await #expect(throws: CancellationError.self) { try await archive.value }
    }

    @Test func archiveReservationSurvivesBuildingUntilTheExactURLIsReleased() async throws {
        let model = AppModel.preview(games: [:])
        defer { try? FileManager.default.removeItem(at: model.paths.root) }
        let item = try writeRecording(paths: model.paths, name: "genshin-20261223-175834", finished: true)
        let archive = try await model.makeRecordingArchive(item)
        #expect(FileManager.default.fileExists(atPath: archive.path))
        #expect(model.isBusyForUpdates)
        #expect(model.languageRestartBlocker == .recordingWork)
        await model.releaseRecordingArchive(archive.appendingPathExtension("foreign"))
        #expect(model.isBusyForUpdates)
        await model.releaseRecordingArchive(archive)
        #expect(!FileManager.default.fileExists(atPath: archive.path))
        #expect(!model.isBusyForUpdates)
        #expect(model.languageRestartBlocker == nil)
    }

    @Test func gatedCompletionRefreshesListingsAndMatchesOnlyTheShownFailure() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = AppPaths(root: root), services = RecordingLaunchServices(root: root)
        let model = AppModel(paths: paths, services: PreviewRuntimeServices(), defaults: nil, launchServices: services)
        let game = "genshin", attempt = UUID()
        let prior = try writeRecording(paths: paths, name: "genshin-20261223-175833", finished: true, start: 0)
        let name = "genshin-20261223-175834"
        _ = try writeRecording(paths: paths, name: name, finished: false)
        await model.refreshRecordings()
        #expect(model.savableRecording(for: game) == prior)

        let pending = RecordingGate()
        withObservationTracking { _ = model.recordingUpdate } onChange: { Task { await pending.signal() } }
        model.startRecordingObservation()
        await services.publish(.init(pending: [game]))
        await pending.wait()
        await model.handleLaunch(.failed(.init(stage: .prepare, message: "", logURL: nil,
            unverifiedBuild: false, recordingAttemptID: attempt)), id: game)
        #expect(model.savableRecording(for: game) == nil)
        #expect(model.recordingOfShownLaunch(game) == nil)
        await model.recordingsRefreshTask?.value

        let finalized = RecordingGate(), published = RecordingGate()
        withObservationTracking { _ = model.recordingListings } onChange: { Task { await published.signal() } }
        let complete = Task {
            await finalized.wait()
            let finished = try writeRecording(paths: paths, name: name, finished: true)
            await services.publish(.init(completed: [game: .init(attemptID: attempt, name: name)], revision: 1))
            return finished
        }
        defer { Task { await finalized.signal() } }
        #expect(model.recordingOfShownLaunch(game) == nil)
        await finalized.signal()
        let item = try await complete.value
        await published.wait()
        #expect(model.savableRecording(for: game) == item)
        #expect(model.recordingOfShownLaunch(game) == item)
        await model.handleLaunch(.failed(.init(stage: .prepare, message: "", logURL: nil, unverifiedBuild: false)), id: game)
        #expect(model.recordingOfShownLaunch(game) == nil)
        #expect(model.savableRecording(for: game) == item)
    }

    @Test(arguments: [false, true]) func shortcutWaitsForFinalizationOrDeadline(timesOut: Bool) async throws {
        let clock = NativeWindowClock()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let services = RecordingLaunchServices(root: root)
        let model = AppModel(paths: AppPaths(root: root), services: PreviewRuntimeServices(), defaults: nil,
            launchServices: services, recordingClock: clock)
        await services.publish(.init(pending: ["genshin"]))
        let wait = Task { await model.waitForShortcutRecording("genshin") }
        defer { wait.cancel() }
        await clock.waitForSleep(.seconds(20))
        if timesOut { clock.advance(by: .seconds(20)) }
        else { await services.publish(.init(revision: 1)) }
        await wait.value
        #expect(clock.activeSleeps == 0)
    }

    private func writeRecording(paths: AppPaths, name: String, finished: Bool, start: Double = 1) throws -> RecordingItem {
        let fs = try ContainedFileSystem(root: paths.root)
        var entry: [String: Any] = ["schema": 1, "game": "genshin", "startedAt": start,
            "bootSessionUUID": UUID().uuidString, "uptimeOffset": 0,
            "profile": "standard", "topics": [], "reducedForSpace": false]
        if finished { entry["endedAt"] = start + 1; entry["stopReason"] = "ended" }
        try fs.writeAtomically(JSONSerialization.data(withJSONObject: entry),
            to: SafeRelativePath("Logs/Recordings/\(name)/manifest.json"))
        return RecordingItem(game: "genshin", name: name, startedAt: Date(timeIntervalSinceReferenceDate: start))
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
    private(set) var markers = 0
    func markRecording(game: String, name: String) -> Bool {
        guard name == recordingActivity(game: game)?.name else { return false }
        markers += 1
        return true
    }
    private var recording = true
    private var update: LaunchRecordingUpdate?
    private var continuation: AsyncStream<LaunchRecordingUpdate>.Continuation?

    init(root: URL, sampledProcesses: Int = 2) {
        self.root = root; self.sampledProcesses = sampledProcesses
    }

    func publish(_ update: LaunchRecordingUpdate) {
        self.update = update
        continuation?.yield(update)
    }
    func recordingUpdates() -> AsyncStream<LaunchRecordingUpdate> {
        let pair = AsyncStream.makeStream(of: LaunchRecordingUpdate.self, bufferingPolicy: .bufferingNewest(1))
        continuation = pair.continuation
        if let update { pair.continuation.yield(update) }
        return pair.stream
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
