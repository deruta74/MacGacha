// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import AppKit
import Foundation
import Launch
import LauncherCore

struct RecordingMarkerTarget: Equatable {
    let game: String
    let name: String
}

struct RecordingItem: Identifiable, Hashable {
    let game: String
    let name: String
    let startedAt: Date
    var id: String { name }
}

struct RecordingArchiveJob {
    let workspace: RecordingExport.Workspace
    let task: Task<URL, any Error>
    var url: URL?
}

struct RecordingsOverview: Equatable {
    var count: Int
    var bytes: Int64
}

enum FreezeCaptureState: Equatable {
    case capturing, captured(processes: Int), failed
}

@MainActor extension AppModel {
    var recordingsOverview: RecordingsOverview? { recordingsStatus }

    func refreshRecordings() async {
        #if DEBUG
        guard !previewRecordings else { return }
        #endif
        if let task = recordingsRefreshTask { await task.value; return }
        let paths = paths
        let task = Task { [weak self] in
            repeat {
                self?.recordingsRefreshPending = false
                if let entries = try? await RecordingExport.recordings(paths: paths), let self {
                    self.recordingListings = entries
                    self.dropMissingRecordingLogs(entries)
                    self.recordingsStatus = RecordingsOverview(count: entries.count, bytes: entries.reduce(0) { $0 + $1.bytes })
                }
            } while self?.recordingsRefreshPending == true
            self?.recordingsRefreshTask = nil
        }
        recordingsRefreshTask = task
        await task.value
    }

    func recordingsChanged() async {
        // A scan already in flight might have read the store before the change.
        if recordingsRefreshTask != nil { recordingsRefreshPending = true }
        await refreshRecordings()
    }

    func activeRecording(for id: String) -> DebugModeSettings.Profile? { recordingActivities[id]?.profile }
    func recordingReduced(for id: String) -> Bool { recordingActivities[id]?.reduced == true }

    func savableRecording(for id: String) -> RecordingItem? {
        guard recordingCanBeSaved(for: id) else { return nil }
        return finishedRecording(for: id)
    }

    func recordingOfShownLaunch(_ id: String) -> RecordingItem? {
        guard recordingCanBeSaved(for: id) else { return nil }
        #if DEBUG
        if previewFinishedRecordingGame == id { return finishedRecording(for: id) }
        #endif
        if case .failed(let failure) = launchStates[id], let attempt = failure.recordingAttemptID,
            let completed = recordingUpdate.completed[id], completed.attemptID == attempt {
            return finishedRecording(for: id, named: completed.name)
        }
        guard let name = reportableLaunch(id)?.recording else { return nil }
        return finishedRecording(for: id, named: name)
    }

    func canShowRecording(_ id: String) -> Bool {
        recordingActivities[id] != nil || finishedRecording(for: id) != nil
    }

    private func recordingCanBeSaved(for id: String) -> Bool {
        !liveLaunchGames.contains(id) && !recordingUpdate.pending.contains(id) && recordingActivities[id] == nil
    }

    private func finishedRecording(for id: String, named name: String? = nil) -> RecordingItem? {
        #if DEBUG
        if previewFinishedRecordingGame == id, name == nil {
            return RecordingItem(game: id, name: "\(id)-20261223-175834", startedAt: Date(timeIntervalSince1970: 1_798_054_714))
        }
        #endif
        guard let entry = recordingListings.last(where: { $0.game == id && $0.finished && (name == nil || $0.name == name) }) else {
            return nil
        }
        return RecordingItem(game: entry.game, name: entry.name, startedAt: entry.startedAt)
    }

    func startRecordingObservation() {
        guard recordingObservationTask == nil else { return }
        let services = launchServices
        recordingObservationTask = Task { [weak self] in
            for await update in await services.recordingUpdates() {
                guard let self else { return }
                let refresh = self.recordingsStatus == nil || update.revision != self.recordingUpdate.revision
                self.recordingUpdate = update
                if refresh {
                    Task { [weak self] in await self?.recordingsChanged() }
                }
            }
        }
    }

    func applyRecordingActivity(_ activity: LaunchRecordingActivity?, id: String) {
        if recordingActivities[id] != activity { recordingActivities[id] = activity }
    }

    private func dropMissingRecordingLogs(_ entries: [RecordingExport.Listing]) {
        let names = Set(entries.map(\.name))
        let missing = launchLogURLs.filter { id, url in
            isRecordingLog(url) && !names.contains(url.deletingLastPathComponent().lastPathComponent)
                && !liveLaunchGames.contains(id) && !recordingUpdate.pending.contains(id)
        }
        for id in missing.keys { launchLogURLs[id] = nil }
    }

    func refreshRecordingActivity(_ id: String) async {
        let generation = launchObservationGenerations[id]
        let activity = await launchServices.recordingActivity(game: id)
        guard !Task.isCancelled, launchObservationGenerations[id] == generation,
            !knownEndedLaunchGames.contains(id) else { return }
        applyRecordingActivity(activity, id: id)
    }

    var recordingMarkerTitle: String { String(localized: "Mark This Moment") }

    func recordingMarkerTarget(_ game: String) -> RecordingMarkerTarget? {
        guard launchStates[game] == .running || launchStates[game] == .ready,
            let name = recordingActivities[game]?.name else { return nil }
        return RecordingMarkerTarget(game: game, name: name)
    }

    @discardableResult
    func markRecording(_ target: RecordingMarkerTarget) async -> Bool {
        guard recordingMarkerTarget(target.game) == target else { return false }
        return await launchServices.markRecording(game: target.game, name: target.name)
    }

    var captureFreezeTitle: String { String(localized: "Capture a Freeze") }

    func canCaptureFreeze(_ id: String) -> Bool {
        (launchStates[id] == .running || launchStates[id] == .ready) && recordingActivities[id]?.canCaptureFreeze == true
            && freezeCaptureTask == nil && !updateQueueShuttingDown && languageRestart == nil && !updater.isInstallingUpdate
    }

    func freezeCaptureState(for id: String) -> FreezeCaptureState? { freezeCaptureStates[id] }

    func clearFreezeCapture() {
        freezeCaptureGeneration = UUID()
        freezeCaptureExpiry?.cancel()
        freezeCaptureExpiry = nil
        freezeCaptureStates.removeAll()
    }

    func startFreezeCapture(_ id: String) {
        guard canCaptureFreeze(id) else { return }
        clearFreezeCapture()
        let generation = freezeCaptureGeneration, services = launchServices
        freezeCaptureStates[id] = .capturing
        freezeCaptureTask = Task { [self] in
            defer { freezeCaptureTask = nil }
            let state: FreezeCaptureState
            do {
                let result = try await services.captureFreeze(game: id)
                guard result.processes > 0 else { throw LauncherError.busy("Freeze capture unavailable") }
                state = .captured(processes: result.processes)
            } catch {
                recordingLog.post(.warning, "recording", "Freeze capture failed",
                    metadata: ["game": id, "reason": launcherError(error).logCase])
                state = .failed
            }
            guard freezeCaptureGeneration == generation else { return }
            freezeCaptureStates[id] = state
            let clock = recordingClock
            freezeCaptureExpiry = Task { [weak self] in
                do { try await clock.sleep(for: .seconds(10)) } catch { return }
                guard let self, self.freezeCaptureGeneration == generation else { return }
                self.freezeCaptureStates[id] = nil
                self.freezeCaptureExpiry = nil
            }
            await refreshRecordingActivity(id)
        }
    }

    func showRecording(for id: String) { revealRecordingDirectory(game: id) }
    func showRecordings() { revealRecordingDirectory(game: nil) }

    private func revealRecordingDirectory(game: String?) {
        #if DEBUG
        guard !previewRecordings else { return }
        #endif
        let paths = paths
        Task { [weak self] in
            do {
                let directory = try await RecordingExport.directory(for: game, paths: paths)
                NSWorkspace.shared.activateFileViewerSelecting([directory])
            } catch { self?.show(error) }
        }
    }

    func makeRecordingArchive(_ item: RecordingItem) async throws -> URL {
        guard !isExporting, !updateQueueShuttingDown, languageRestart == nil, !updater.isInstallingUpdate else {
            throw LauncherError.busy("Diagnostics export already in progress")
        }
        guard recordingCanBeSaved(for: item.game) else { throw LauncherError.busy("Recording unavailable") }
        try Task.checkCancellation()
        let workspace = RecordingExport.Workspace(paths: paths)
        let build = buildRecordingArchive
        let task = Task { try await build(item, workspace) }
        recordingArchive = RecordingArchiveJob(workspace: workspace, task: task)
        isExporting = true
        do {
            let url = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            try Task.checkCancellation()
            guard recordingArchive?.workspace === workspace else { throw CancellationError() }
            recordingArchive?.url = url
            return url
        } catch {
            await workspace.release()
            endRecordingArchive(workspace)
            throw error
        }
    }

    func releaseRecordingArchive(_ url: URL) async {
        guard let job = recordingArchive, job.url == url else { return }
        await job.workspace.release()
        endRecordingArchive(job.workspace)
        await recordingsChanged()
    }

    func cancelRecordingArchiveForQuit() -> Task<Void, Never>? {
        if let task = recordingQuitDisposal { return task }
        guard let job = recordingArchive else { return nil }
        job.workspace.closePublicationGate()
        job.task.cancel()
        endRecordingArchive(job.workspace)

        let finished = AsyncStream.makeStream(of: Void.self)
        let dispose = disposeRecordingArchive, clock = recordingClock
        Task.detached {
            await dispose(job.workspace)
            finished.continuation.finish()
        }
        let task = Task { [weak self] in
            // The disposer can be blocked in filesystem I/O. Race a signal
            // against the deadline so cancellation does not join that worker.
            let timeout = Task {
                do { try await clock.sleep(for: .seconds(5)) } catch { return }
                finished.continuation.finish()
            }
            var completion = finished.stream.makeAsyncIterator()
            _ = await completion.next()
            timeout.cancel()
            self?.recordingQuitDisposal = nil
        }
        recordingQuitDisposal = task
        return task
    }

    private func endRecordingArchive(_ workspace: RecordingExport.Workspace) {
        guard recordingArchive?.workspace === workspace else { return }
        recordingArchive = nil
        isExporting = false
    }

    func recordingArchiveName(_ item: RecordingItem) -> String { "MacGacha-\(item.name)" }

    var isRecordingOperationInProgress: Bool { freezeCaptureTask != nil || recordingArchive != nil }
}
