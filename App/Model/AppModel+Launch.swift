// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import AppKit
import Foundation
import LauncherCore
import Launch
import GameLibrary
import RuntimeManager

@MainActor extension AppModel {
    func launchState(for id: String) -> LaunchUIState? { launchStates[id] }
    func launchSettings(for id: String) -> LaunchSettings { launchSettingsCache[id] ?? .defaults(for: id) }

    func metalHUD(for gameID: String) -> Bool { launchSettings(for: gameID).metalHUD }

    func setMetalHUD(_ enabled: Bool, for gameID: String) throws {
        var settings = launchSettings(for: gameID)
        settings.metalHUD = enabled
        try saveLaunchSettings(settings, for: gameID)
    }

    /// The synchronous view API validates immediately and updates its observable
    /// snapshot. Serialized durable writes leave the main actor; Play and export
    /// join the queue, and a write failure is surfaced rather than launching with
    /// an unpersisted setting.
    func saveLaunchSettings(_ settings: LaunchSettings, for id: String) throws {
        guard languageRestart == nil else { throw LauncherError.busy("Application language restart is in progress") }
        guard GameDefinition.all.contains(where: { $0.id == id }) else { throw LauncherError.io("Invalid launch settings") }
        if GenshinFps.applies(to: id), settings.unlockFPS, !genshinFpsRiskAcknowledged { throw LauncherError.genshinFpsRiskNotAcknowledged }
        try settings.validate(for: id)
        if settings.profileSlot != launchSettings(for: id).profileSlot {
            setPlayAfterUpdate(false, for: id)
            profileLabels.used.insert(id)
        }
        let revision = UUID(), preferences = launchPreferences
        launchSettingsRevision = revision; launchSettingsRevisions[id] = revision; launchSettingsCache[id] = settings
        refreshDependencyConsentGames()
        enqueueSettingsWrite(key: id) {
            try preferences.save(settings, game: id)
        } didCommit: { [weak self] in self?.durableLaunchSettings[id] = settings } rollback: { [weak self] in
            guard let self, self.launchSettingsRevisions[id] == revision else { return }
            self.launchSettingsCache[id] = self.durableLaunchSettings[id] ?? .defaults(for: id)
        }
    }

    var sessionLogsEnabled: Bool {
        get { globalLaunchSettings.sessionLogsEnabled }
        set { setGlobalLaunchPreference(\.sessionLogsEnabled, to: newValue) }
    }

    var gameModeEnabled: Bool {
        get { globalLaunchSettings.gameModeEnabled }
        set { setGlobalLaunchPreference(\.gameModeEnabled, to: newValue) }
    }

    var debugMode: DebugModeSettings {
        get { globalLaunchSettings.debugMode }
        set { setGlobalLaunchPreference(\.debugMode, to: newValue) }
    }

    func setGlobalLaunchPreference<Value>(_ key: WritableKeyPath<GlobalLaunchSettings, Value>, to value: Value) {
        var settings = globalLaunchSettings
        settings[keyPath: key] = value
        do { try saveGlobalLaunchSettings(settings) }
        catch { show(error) }
    }

    func saveGlobalLaunchSettings(_ settings: GlobalLaunchSettings) throws {
        // No settings writes may enter behind the restart's final flush.
        guard languageRestart == nil else { throw LauncherError.busy("Application language restart is in progress") }
        let preferences = launchPreferences, revision = UUID()
        globalLaunchSettings = settings
        launchSettingsRevision = revision; launchSettingsRevisions["global"] = revision
        enqueueSettingsWrite(key: "global") { try preferences.saveGlobal(settings) } didCommit: { [weak self] in
            self?.durableGlobalLaunchSettings = settings
        } rollback: { [weak self] in
            guard let self, self.launchSettingsRevisions["global"] == revision else { return }
            self.globalLaunchSettings = self.durableGlobalLaunchSettings
        }
    }

    func enqueueSettingsWrite(key: String, _ write: @escaping @Sendable () throws -> Void,
        didCommit: @escaping @MainActor () -> Void, rollback: @escaping @MainActor () -> Void) {
        let previous = settingsWriteTask
        settingsWriteTask = Task { [weak self] in
            await previous?.value
            do { try await BlockingIO.run(write); didCommit(); self?.settingsWriteErrors[key] = nil }
            catch { rollback(); self?.settingsWriteErrors[key] = launcherError(error); self?.show(error) }
        }
    }
    func flushLaunchSettings() async throws {
        // A view can enqueue another write while this task is suspended.
        while let task = settingsWriteTask {
            let revision = launchSettingsRevision
            await task.value
            if launchSettingsRevision == revision { break }
        }
        if let error = settingsWriteErrors.sorted(by: { $0.key < $1.key }).first?.value { throw error }
    }

    func reattachOnStart() async {
        startRecordingObservation()
        let playTimeStartup = startPlayTime()
        if let task = launchStartupTask { await task.value; await playTimeStartup.value; return }
        let services = launchServices, preferences = launchPreferences
        let task = Task { [weak self] in
            guard let self else { return }
            do {
                // Recovery runs first even if launch preferences are corrupt.
                let startup = try await services.startupReattachment()
                for id in startup.unresolved.sorted() {
                    self.liveLaunchGames.insert(id)
                    self.showRecovery(id)
                    self.monitorUncertainLaunch(id)
                }
                for (id, session) in startup.sessions {
                    await self.applySession(session, id: id)
                    if self.launchSlotOwner == id { self.monitorReattached(id) }
                }
                self.recoveryNotices = try await services.notices()
                try await self.flushLaunchSettings()
                let revisions = self.launchSettingsRevisions
                let paths = self.paths
                let settings = try await BlockingIO.run {
                    (try preferences.loadGames(), try preferences.loadGlobal(), WineProfileLabels.existingProfiles(paths))
                }
                self.profileLabels.used.formUnion(settings.2)
                for (id, value) in settings.0 where revisions[id] == self.launchSettingsRevisions[id] {
                    self.launchSettingsCache[id] = value; self.durableLaunchSettings[id] = value
                }
                if revisions["global"] == self.launchSettingsRevisions["global"] {
                    #if DEBUG
                    let previewed = self.previewRecordings ? self.globalLaunchSettings.debugMode : settings.1.debugMode
                    #endif
                    self.globalLaunchSettings = settings.1; self.durableGlobalLaunchSettings = settings.1
                    #if DEBUG
                    self.globalLaunchSettings.debugMode = previewed
                    #endif
                }
            } catch { self.launchStartupError = launcherError(error); self.show(error) }
        }
        launchStartupTask = task
        await task.value
        await playTimeStartup.value
        await refreshPlayTime()
        await refreshLaunchHistory()
    }

    /// Shared with the launcher view's selection, so it opens on the last game opened or started.
    static let selectedGameKey = "selectedGame"

    func refreshLaunchHistory() async {
        let revision = UUID()
        launchHistoryRevision = revision
        guard let history = try? await launchServices.launchHistory(), launchHistoryRevision == revision else { return }
        successfulLaunches = history.successful
        recentLaunches = history.recent
    }

    func reportableLaunch(_ id: String) -> RecentLaunch? {
        guard let recent = recentLaunches[id] else { return nil }
        switch launchStates[id] {
        case .ready, .running: return recent.endedAt == nil ? recent : nil
        case nil: return recent.endedAt == nil ? nil : recent
        case .failed(let failure):
            // A forced quit before the first window can be both a freeze and a launch failure.
            return recent.endedAt != nil && failure.sessionID == recent.sessionID ? recent : nil
        case .starting, .recoveryNeeded: return nil
        }
    }

    func markFreeze(_ id: String, sessionID: UUID, stage: FreezeStage) async throws {
        guard reportableLaunch(id)?.sessionID == sessionID else { throw LauncherError.busy("Launch session changed") }
        try await launchServices.markFreeze(game: id, sessionID: sessionID, stage: stage)
        await refreshLaunchHistory()
    }

    func launchIssueContext(_ id: String) -> LaunchIssueContext? {
        guard let game = GameDefinition.find(id) else { return nil }
        let recent = reportableLaunch(id), baseline = successfulLaunches[id]
        if case .failed(let failure) = launchStates[id], recent?.freezeStage == nil {
            return LaunchIssueContext(game: game, configuration: failure.diagnosis?.attempted ?? recent?.configuration,
                gameVersion: gameRecord(id)?.installed?.tag, previous: failure.diagnosis?.previous?.configuration,
                problem: .failure(failure.stage, failure.diagnosis?.reason ?? .unknown))
        }
        return LaunchIssueContext(game: game, configuration: recent?.configuration, gameVersion: gameRecord(id)?.installed?.tag,
            previous: baseline?.sessionID == recent?.sessionID ? nil : baseline?.configuration,
            problem: recent?.freezeStage.map(LaunchIssueContext.Problem.freeze))
    }

    func hostsFileRedirects(for gameID: String) -> HostsFileRedirects? { launchHostsFileRedirects[gameID] }

    func hasLaunchDetails(_ id: String) -> Bool {
        if launchHostsFileRedirects[id] != nil { return true }
        if case .failed(let failure) = launchStates[id], failure.diagnosis != nil { return true }
        return reportableLaunch(id) != nil || successfulLaunches[id] != nil
    }

    func launchChangedValues(previous: LaunchConfiguration, attempted: LaunchConfiguration) -> [LaunchChangedValue] {
        LaunchDiagnosticText.changedValues(previous: previous, attempted: attempted, manifest: manifest)
    }

    func launchConfigurationDisplay(_ configuration: LaunchConfiguration) -> LaunchConfigurationDisplay {
        LaunchDiagnosticText.configurationDisplay(configuration, manifest: manifest)
    }

    func canRetrySuccessfulLaunch(_ id: String) -> Bool {
        guard installedRecordForPlay(id) != nil,
            case .failed(let failure) = launchStates[id], failure.diagnosis?.retryID != nil else { return false }
        return canBeginGameOrRuntimeOperation() && launchSlotOwner == nil && launchTasks.isEmpty &&
            !runtimeCatalogUnavailable && runtimeCatalogMutationID == nil && canPlayAlongsideGameOperation(id)
    }

    func retrySuccessfulLaunch(_ id: String) {
        guard canRetrySuccessfulLaunch(id), case .failed(let failure) = launchStates[id],
            let retryID = failure.diagnosis?.retryID else { return }
        play(id, retryID: retryID)
    }

    func play(_ id: String, profile: AccountProfile? = nil, onInstallationChanged: (@MainActor () -> Void)? = nil) {
        play(id, retryID: nil, profile: profile, onInstallationChanged: onInstallationChanged)
    }

    func installedRecordForPlay(_ id: String) -> GameRecord? {
        guard localGameRecordsRead.contains(id), let record = gameRecords[id],
            record.installed != nil, record.pending == nil, !record.uninstalling else { return nil }
        return record
    }

    private func recheckInstalledRecordForPlay(_ id: String) async -> GameRecord? {
        while !Task.isCancelled {
            let previous = gameRecords[id], revision = gameRevisions[id]
            do {
                let record = try await gameServices.record(id)
                if record != gameRecords[id] || !localGameRecordsRead.contains(id) {
                    // Retry a superseded read instead of refusing a still-launchable game.
                    guard gameRevisions[id] == revision, gameRecords[id] == previous else { continue }
                    gameRevisions[id] = UUID()
                    applyLocalGameRecord(record, id: id)
                }
                return installedRecordForPlay(id)
            } catch {
                guard gameRevisions[id] == revision, gameRecords[id] == previous else { continue }
                markGameRecordUnread(id)
                return nil
            }
        }
        return nil
    }

    func playUpdatedGame(_ request: UpdatePlayRequest) {
        play(request.gameID, retryID: nil, updateRequest: request)
    }

    private func play(_ id: String, retryID: UUID?, profile: AccountProfile? = nil,
        updateRequest: UpdatePlayRequest? = nil, onInstallationChanged: (@MainActor () -> Void)? = nil) {
        guard installedRecordForPlay(id) != nil else { return }
        guard canBeginGameOrRuntimeOperation() else { return }
        guard !runtimeCatalogUnavailable, runtimeCatalogMutationID == nil, launchSlotOwner == nil, launchTasks.isEmpty,
            canPlayAlongsideGameOperation(id),
            let game = GameDefinition.all.first(where: { $0.id == id }) else { return }
        if case .recoveryNeeded = launchStates[id] { return }
        guard launchSettings(for: id).accountProfile != nil else { showUnsupportedProfile(); return }
        let preDownload = gameOperation.flatMap { $0.id == id && $0.isPreDownload ? $0 : nil }
        let otherDownload = gameOperation.flatMap { $0.id != id && $0.permitsOtherGamePlay && !globalLaunchSettings.downloadWhilePlaying ? $0 : nil }
        let automaticSandbox = gameOperation.flatMap { $0.automaticSandboxVersion != nil ? $0 : nil }
        let sandboxTask = automaticSandbox == nil ? nil : gameTask
        // Reserve before any await, and assume potentially live before spawning.
        // A post-spawn journal write may suspend before the .watch event arrives.
        updatePlay = nil
        launchSlotOwner = id; liveLaunchGames.insert(id)
        automaticSandboxYieldingToPlay = automaticSandbox?.generation
        sandboxTask?.cancel()
        // A game started from the Dock menu or a shortcut is the one the launcher opens on next.
        rememberHonkaiServer(for: id)
        defaults?.set(id, forKey: Self.selectedGameKey)
        launchHistoryRevision = UUID()
        recentLaunches[id] = nil
        launchLogURLs[id] = nil; launchFailures[id] = nil; launchNotes[id] = nil
        launchHostsFileRedirects[id] = nil
        knownEndedLaunchGames.remove(id); launchRecoveryConflicts.remove(id)
        launchObservationGenerations[id] = UUID()
        clearFreezeCapture()
        applyRecordingActivity(nil, id: id)
        launchStates[id] = .starting(.preflight)
        let generation = UUID(); launchTaskGenerations[id] = generation
        let services = launchServices
        launchTasks[id] = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.launchTaskGenerations[id] == generation { self.launchTasks[id] = nil; self.launchTaskGenerations[id] = nil }
                self.resumeDownloadAfterPlayIfPossible()
            }
            do {
                if automaticSandbox != nil {
                    await sandboxTask?.value
                    try await self.gameServices.waitForSandboxDrain(id)
                }
                if let preDownload { _ = try await self.stopPreDownloadOperation(preDownload) }
                if let otherDownload { try await self.pauseDownloadForPlay(otherDownload) }
                await self.reattachOnStart()
                if let error = self.launchStartupError { throw error }
                await self.refreshRosetta()
                if self.rosetta == .missing { throw LauncherError.rosettaMissing }
                guard self.launchSlotOwner == id, self.launchTaskGenerations[id] == generation else {
                    if self.launchSlotOwner != id { self.launchStates[id] = nil; self.liveLaunchGames.remove(id) }
                    return
                }
                try await self.flushLaunchSettings()
                try await self.recheckGameLocation(id)
                // Preferences can change during startup/location/settings reads.
                // Join a toggle's stop before crossing the actual launch boundary.
                if !self.globalLaunchSettings.downloadWhilePlaying {
                    if let pause = self.playDownloadPauseTask { await pause.value }
                    else if let operation = self.gameOperation, operation.id != id, operation.permitsOtherGamePlay {
                        try await self.pauseDownloadForPlay(operation)
                    }
                }
                // A local refresh can retire the installation while Play is preparing.
                guard self.installedRecordForPlay(id) != nil,
                    let record = await self.recheckInstalledRecordForPlay(id) else {
                    onInstallationChanged?()
                    _ = await self.refreshLaunchSession(id)
                    return
                }
                if let request = updateRequest {
                    // The installed build, profile or console can change during Play preflight.
                    guard request.matches(record, profile: self.launchSettings(for: id).accountProfile),
                        self.isUserSessionUnlocked(), self.notificationIsFrontmost(),
                        !self.updateQueueShuttingDown, self.languageRestart == nil else {
                        _ = await self.refreshLaunchSession(id)
                        self.restoreUpdatePlay(request)
                        return
                    }
                }
                let choice: LaunchProfileChoice
                if let request = updateRequest { choice = .afterUpdate(request.profile) }
                else if let profile { choice = .shortcut(profile) }
                else { choice = .current }
                let events = if let retryID {
                    try await services.retryLastSuccessful(game: game, record: record, retryID: retryID)
                } else {
                    try await services.launch(game: game, record: record, profile: choice)
                }
                for await event in events {
                    if Task.isCancelled { return } // Detaches the observer; core supervision survives.
                    if case .failed = event, await self.recheckInstalledRecordForPlay(id) == nil {
                        onInstallationChanged?()
                        continue
                    }
                    await self.handleLaunch(event, id: id)
                }
                // .restored may be delivered before the core releases its context.
                _ = await self.refreshLaunchSession(id)
            } catch LauncherError.installVolumeUnavailable {
                self.launchStates[id] = nil
                self.liveLaunchGames.remove(id)
                if self.launchSlotOwner == id { self.launchSlotOwner = nil }
            } catch {
                if let installed = await self.recheckInstalledRecordForPlay(id)?.installed {
                    let diagnosed = await services.diagnose(game: id, gameBuild: installed.tag, gameBuildID: installed.buildID, reason: .classify(error))
                    if self.installedRecordForPlay(id) != nil {
                        let diagnosis = retryID == nil ? diagnosed : LaunchDiagnosis(reason: diagnosed.reason,
                            previous: diagnosed.previous, attempted: diagnosed.attempted)
                        self.recordLaunchFailure(LaunchFailureInfo(stage: .preflight,
                            message: launcherError(error).userMessage, hasLog: false, unverifiedBuild: false, diagnosis: diagnosis), id: id)
                    } else { onInstallationChanged?() }
                } else { onInstallationChanged?() }
                _ = await self.refreshLaunchSession(id)
            }
        }
    }

    func handleLaunch(_ event: LaunchEvent, id: String) async {
        switch event {
        case .stage(let stage):
            guard stage != .report else { return }
            if case .recoveryNeeded = launchStates[id] { return }
            launchStates[id] = .starting(stage)
            await captureLog(id)
        case .note(let note):
            switch note {
            case .starRailSettingsMissing: launchNotes[id] = .starRailSettingsMissing
            case .surroundUnavailable: launchNotes[id] = .surroundUnavailable
            case .surroundPreviewUnavailable:
                launchNotes[id] = .surroundPreviewUnavailable
                if surroundPreviewInstalled { scheduleRuntimeRescan() }
            case .fpsUnlockUnavailable: launchNotes[id] = .fpsUnlockUnavailable
            case .hostsFileRedirects(let matches): launchHostsFileRedirects[id] = matches
            // Informational only, so it never replaces a note the player has to act on.
            case .frameLimitLeftToGame(let limit, let refreshHz):
                if launchNotes[id] == nil { launchNotes[id] = .frameLimitLeftToGame(limit: limit, refreshHz: refreshHz) }
            }
        case .running:
            launchSlotOwner = id; liveLaunchGames.insert(id)
            if launchStates[id] != .ready { launchStates[id] = .running }
            await captureLog(id)
            observeGameWindow(id, transferFocus: true)
            await refreshLaunchHistory()
        case .recordingChanged:
            await refreshRecordingActivity(id)
        case .ready: launchStates[id] = .ready; launchWindows.ready(gameID: id)
        case .ended:
            recordVerifiedEnd(id)
            await refreshPlayTime()
            await refreshLaunchHistory()
        case .restored(let outcome):
            switch outcome {
            case .pending:
                showRecovery(id)
                // The core may still be supervising uncertain process state.
                // Only its guarded path can decide whether restoring is safe.
                if !knownEndedLaunchGames.contains(id) { liveLaunchGames.insert(id) }
                monitorUncertainLaunch(id)
            case .conflict:
                launchRecoveryConflicts.insert(id)
                showRecovery(id)
                _ = await refreshLaunchSession(id)
            case .clean:
                _ = await refreshLaunchSession(id)
            }
            await refreshPlayTime()
            await refreshLaunchHistory()
        case .failed(let failure):
            let url = failure.logURL ?? launchLogURLs[id]
            launchLogURLs[id] = url.flatMap { sessionLogsEnabled || isRecordingLog($0) ? $0 : nil }
            recordLaunchFailure(LaunchFailureInfo(stage: failure.stage,
                message: LaunchFailureInfo.safeMessage(for: failure),
                hasLog: launchLogURLs[id] != nil, unverifiedBuild: failure.unverifiedBuild,
                cause: failure.cause, diagnosis: failure.diagnosis, hostsFileRedirects: failure.hostsFileRedirects,
                sessionID: failure.sessionID, recordingAttemptID: failure.recordingAttemptID), id: id)
            _ = await refreshLaunchSession(id)
        }
    }

    func clearLaunchFailure(_ id: String) {
        launchFailures[id] = nil
        if case .failed = launchStates[id] { launchStates[id] = nil }
    }

    private func recordLaunchFailure(_ failure: LaunchFailureInfo, id: String) {
        // Recovery owns the visible state until durable finalization, but its
        // completion must not discard the launch failure or its current log.
        launchFailures[id] = failure
        if case .recoveryNeeded = launchStates[id] {} else { launchStates[id] = .failed(failure) }
    }

    private func captureLog(_ id: String) async {
        let generation = launchObservationGenerations[id]
        let session = await launchServices.session(id)
        guard launchObservationGenerations[id] == generation else { return }
        if let url = session?.recordingLogURL(in: paths.logs) { launchLogURLs[id] = url }
        else if !sessionLogsEnabled { launchLogURLs[id] = nil }
        else if let url = session?.sessionLogURL { launchLogURLs[id] = url }
    }
    func observeGameWindow(_ id: String, transferFocus: Bool = false) {
        let services = launchServices
        launchWindows.running(gameID: id, transferFocus: transferFocus, processIDs: { await services.gameProcessIDs(id) },
            markReady: { [weak self] in
                await services.markReady(id)
                await self?.windowBecameReady(id)
            })
    }
    private func windowBecameReady(_ id: String) {
        guard liveLaunchGames.contains(id), launchStates[id] == .running else { return }
        launchStates[id] = .ready
    }
    var liveSessionGameName: String? {
        guard let id = liveLaunchGames.sorted().first else { return nil }
        return LauncherGame.all.first { $0.id == id }.map(editionDisplayName)
    }

    func isRecordingLog(_ url: URL) -> Bool {
        url.isFileURL && url.lastPathComponent == "wine.log" &&
            url.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL.path ==
            paths.logs.appendingPathComponent("Recordings").standardizedFileURL.path
    }

    func canOpenLaunchLog(_ id: String) -> Bool {
        guard let url = launchLogURLs[id] else { return false }
        return sessionLogsEnabled || isRecordingLog(url)
    }

    func openLaunchLog(_ id: String) {
        guard canOpenLaunchLog(id), let url = launchLogURLs[id] else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
    func revealRecovery(_ notice: RecoveryNotice) { NSWorkspace.shared.activateFileViewerSelecting(notice.movedTo) }
    func acknowledge(_ notice: RecoveryNotice) {
        Task { [weak self] in
            guard let self else { return }
            do {
                try await launchServices.acknowledge(notice.id)
                recoveryNotices = try await launchServices.notices()
            } catch { show(error) }
        }
    }
    func missingComponents(for id: String) -> Bool {
        runtimeSetupRequirements(for: id).map { !$0.isEmpty } ?? true
    }
}
