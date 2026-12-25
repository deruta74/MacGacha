// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import AppKit
import Foundation
import Launch
import LauncherCore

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

    func hasRecording(_ id: String) -> Bool {
        #if DEBUG
        if previewFinishedRecordingGame == id { return true }
        #endif
        return recordingListings.contains { $0.game == id && $0.finished }
    }

    func applyRecordingActivity(_ activity: LaunchRecordingActivity?, id: String) {
        let previous = recordingActivities[id]
        guard previous != activity else { return }
        recordingActivities[id] = activity
        if let activity, previous?.name != activity.name, let completion = activity.completion {
            // Recorder finalization can finish after the launch stream ends.
            Task { [weak self] in
                await completion()
                await self?.recordingsChanged()
            }
        }
    }

    func refreshRecordingActivity(_ id: String) async {
        let generation = launchObservationGenerations[id]
        let activity = await launchServices.recordingActivity(game: id)
        guard !Task.isCancelled, launchObservationGenerations[id] == generation,
            !knownEndedLaunchGames.contains(id) else { return }
        applyRecordingActivity(activity, id: id)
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

    func makeRecordingArchive(for id: String) async throws -> URL {
        guard !isExporting, !updateQueueShuttingDown, languageRestart == nil, !updater.isInstallingUpdate else {
            throw LauncherError.busy("Diagnostics export already in progress")
        }
        isExporting = true
        isBuildingRecordingArchive = true
        defer {
            isBuildingRecordingArchive = false
            isExporting = false
        }
        guard let source = try await RecordingExport.latest(for: id, paths: paths) else {
            throw LauncherError.busy("Recording unavailable")
        }
        let archive = try await buildRecordingArchive(paths, source)
        recordingArchiveNames[id] = source.lastPathComponent
        return archive
    }

    func recordingArchiveName(for id: String) -> String {
        let name = recordingArchiveNames[id] ?? recordingListings.last { $0.game == id && $0.finished }?.name
        return ["MacGacha", name ?? id].joined(separator: "-")
    }

    var isRecordingOperationInProgress: Bool { freezeCaptureTask != nil || isBuildingRecordingArchive }
}
