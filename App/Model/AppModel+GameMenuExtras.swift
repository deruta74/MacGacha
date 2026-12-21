// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import AppKit
import Foundation
import GameLibrary
import Launch
import LauncherCore
import RuntimeManager

/// Confirmation presentation belongs to the settings view. The action rechecks
/// every guard after confirmation and retains its reservation until I/O joins.
enum PrefixResetBlocker: Equatable {
    case unknownGame, startup, game, recovery, gameOperation, runtimeWork, resetting, languageRestart, updating

    var reason: String {
        switch self {
        case .unknownGame: String(localized: "Game is not available.")
        case .startup: String(localized: "Available after MacGacha finishes starting.")
        case .game: String(localized: "Available after the game closes.")
        case .recovery: String(localized: "Available after file recovery finishes.")
        case .gameOperation: String(localized: "Available after the current game operation finishes.")
        case .runtimeWork: String(localized: "Available after the current runtime setup finishes.")
        case .resetting: String(localized: "Available after the Wine prefix reset finishes.")
        case .languageRestart: String(localized: "Available after the language restart finishes.")
        case .updating: String(localized: "Available after the app update finishes.")
        }
    }
}

struct DockGame: Identifiable, Equatable {
    let id: String
    let name: String
    let canPlay: Bool
    var playTitle: String { String(localized: "Play \(name)", comment: "Dock menu action with the localized game name") }
}

@MainActor extension AppModel {
    func offersScreenshots(for id: String) -> Bool {
        GameDefinition.find(id)?.screenshotsPath != nil && gameRecords[id]?.installed != nil && gameRecords[id]?.uninstalling == false && gameLocationURL(for: id) != nil
    }

    /// Metadata-only lookup. Never creates the folder and rejects linked ancestors or leaves.
    func screenshotsURL(for id: String) -> URL? {
        guard offersScreenshots(for: id), let root = gameLocationURL(for: id),
            let path = GameDefinition.find(id)?.screenshotsPath else { return nil }
        do {
            let fs = try ContainedFileSystem(root: root)
            guard try fs.itemType(at: path) == .directory else { return nil }
            return path.resolved(against: root)
        } catch { return nil }
    }

    /// Reveals the edition's newest session log, or the Logs folder when it has none yet.
    func showSessionLogs(for id: String) {
        let logs = paths.logs
        Task {
            let newest = try? await BlockingIO.run { try LaunchLogFiles.latestSessionLogURL(for: id, in: logs) }
            NSWorkspace.shared.activateFileViewerSelecting([newest ?? logs])
        }
    }

    var screenshotsMenuTitle: String { String(localized: "Open Screenshots") }
    var prefixResetTitle: String { String(localized: "Reset Wine Prefix…") }
    var gameDataCopyTitle: String { String(localized: "Copy Game Data from Older Prefixes…") }
    var gameDataCopyConfirmation: String {
        String(localized: "The next time you play, MacGacha copies this game’s settings and album entries that exist only in older Wine prefixes. Nothing in the current prefix is overwritten and the older prefixes stay unchanged.")
    }
    var gameDataCopyConfirmButton: String { String(localized: "Copy") }
    var gameDataCopyRequested: String { String(localized: "Game data will be copied the next time you play.") }
    var gameDataCopyNoOlderPrefix: String { String(localized: "No older Wine prefix of this game was found.") }
    var screenshotsHelp: String { String(localized: "Screenshots you take in game appear here") }
    var prefixResetConfirmation: String {
        String(localized: "This resets all Wine profiles for this edition of the game and deletes all settings and data in their prefixes. Game files, saved logins in the game folder and launcher settings are kept.")
    }

    func prefixResetBlocker(for id: String) -> PrefixResetBlocker? {
        guard GameDefinition.find(id) != nil else { return .unknownGame }
        if prefixResetGame != nil { return .resetting }
        if isStarting { return .startup }
        if languageRestart != nil { return .languageRestart }
        if updater.isInstallingUpdate { return .updating }
        if launchStartupError != nil || !recoveryNotices.isEmpty || launchStates.values.contains(where: { if case .recoveryNeeded = $0 { true } else { false } }) { return .recovery }
        if launchSlotOwner != nil || !liveLaunchGames.isEmpty || !launchTasks.isEmpty { return .game }
        if gameMoveRecoveryReservation || isGameOperationRunning { return .gameOperation }
        if dependencyAutoUpdateReservation || runtimeCatalogMutationID != nil || isRuntimeOperationRunning || consentRequest != nil || importState != nil || !runtimeSetupRosettaChecks.isEmpty ||
            runtimeSetupProgress.values.contains(where: { if case .installing = $0 { true } else { false } }) { return .runtimeWork }
        return nil
    }

    func winePrefixResetPreview(_ id: String) async throws -> WinePrefixResetPreview {
        if let blocker = prefixResetBlocker(for: id) { throw LauncherError.busy(blocker.reason) }
        return try await prefixResetter.preview(game: id)
    }

    func resetWinePrefix(_ id: String, preview: WinePrefixResetPreview? = nil) async throws {
        try await withPrefixReservation(id) {
            try await prefixResetter.reset(game: id, preview: preview)
        }
    }

    func requestGameDataCopy(_ id: String) async throws -> Bool {
        let profile = try launchSettings(for: id).requireProfile()
        return try await withPrefixReservation(id) {
            try await prefixResetter.requestGameDataCopy(game: id, profile: profile) > 0
        }
    }

    /// The current prefix counts as one of the profile's prefixes, so copying needs at least two.
    /// A game that has not created its current prefix yet copies on first Play without a request.
    func hasOlderGameDataPrefix(_ id: String) async -> Bool {
        guard let profile = launchSettings(for: id).accountProfile else { return false }
        return ((try? await prefixResetter.gameDataPrefixCount(game: id, profile: profile)) ?? 0) > 1
    }

    private func withPrefixReservation<Result>(_ id: String, _ operation: @MainActor () async throws -> Result) async throws -> Result {
        if let blocker = prefixResetBlocker(for: id) { throw LauncherError.busy(blocker.reason) }
        prefixResetGame = id
        defer {
            prefixResetGame = nil
            scheduleDependencyAutoUpdates()
        }
        return try await operation()
    }

    var dockGames: [DockGame] {
        visibleGames.compactMap { game in
            guard gameRecords[game.id]?.installed != nil, gameRecords[game.id]?.uninstalling == false else { return nil }
            return DockGame(id: game.id, name: editionDisplayName(game), canPlay: canPlayFromDock(game.id))
        }
    }

    var dockRunningGame: DockGame? {
        guard let game = LauncherGame.all.first(where: { liveLaunchGames.contains($0.id) && !knownEndedLaunchGames.contains($0.id) && (launchStates[$0.id] == .running || launchStates[$0.id] == .ready) }) else { return nil }
        return DockGame(id: game.id, name: editionDisplayName(game), canPlay: false)
    }

    func canPlayFromDock(_ id: String) -> Bool {
        visibleGames.contains(where: { $0.id == id }) && canPlayInstalledGame(id)
    }

    func canPlayInstalledGame(_ id: String) -> Bool {
        guard installedRecordForPlay(id) != nil,
            (!isStarting || localLaunchReady), launchStartupError == nil,
            prefixResetGame == nil, !gameMoveRecoveryReservation, languageRestart == nil, !updater.isInstallingUpdate,
            !runtimeCatalogUnavailable, runtimeCatalogMutationID == nil, launchSlotOwner == nil, launchTasks.isEmpty,
            canPlayAlongsideGameOperation(id) else { return false }
        return primaryGameAction(id) == .play
    }

    func playFromDock(_ id: String) {
        guard canPlayFromDock(id) else { return }
        play(id)
        // Like shortcut Play, a refused Dock launch must surface its error even without a window.
        if !liveLaunchGames.contains(id) { revealLauncher(selecting: id) }
    }
}
