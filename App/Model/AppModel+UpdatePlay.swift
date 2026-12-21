// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import AppKit
import GameLibrary
import Launch
import LauncherCore

/// An in-memory request for one manual update. The generation is assigned only
/// after admission so a queued or resumed download can never inherit it.
struct UpdatePlayRequest: Equatable {
    enum Phase: Equatable {
        case armed
        case updating(UUID)
        case ready(InstalledBuild)
    }

    let id = UUID()
    let gameID: String
    let profile: AccountProfile
    let version: String
    let path: URL
    let identity: FileSystemIdentity
    var phase: Phase = .armed

    var isReady: Bool { if case .ready = phase { true } else { false } }

    func matches(_ record: GameRecord?, profile current: AccountProfile?) -> Bool {
        guard profile == current, let record, record.installPath == path, record.installIdentity == identity,
            !record.uninstalling, record.pending == nil else { return false }
        if case .ready(let build) = phase { return record.installed == build }
        return record.installed != nil
    }
}

@MainActor extension AppModel {
    static func consoleIsUnlocked() -> Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any],
            session[kCGSessionOnConsoleKey as String] as? Bool == true,
            session[kCGSessionLoginDoneKey as String] as? Bool == true else { return false }
        return session["CGSSessionScreenIsLocked"] as? Bool != true
    }

    func canOfferPlayAfterUpdate(_ id: String) -> Bool {
        guard case .update = primaryGameAction(id), gameOperation == nil, !canQueueAfterCurrent(id),
            installedRecordForPlay(id) != nil, launchSettings(for: id).accountProfile != nil,
            launchSlotOwner == nil, launchTasks.isEmpty, liveLaunchGames.isEmpty,
            languageRestart == nil, !updateQueueShuttingDown, !updateQueuePendingRemovals.contains(id),
            !updateQueue.entries.contains(where: { $0.id == id && $0.afterCurrent }) else { return false }
        return true
    }

    func setPlayAfterUpdate(_ enabled: Bool, for id: String) {
        guard enabled else {
            if updatePlay?.gameID == id { updatePlay = nil }
            return
        }
        guard canOfferPlayAfterUpdate(id), case .update(let version) = primaryGameAction(id),
            let record = installedRecordForPlay(id), let profile = launchSettings(for: id).accountProfile else { return }
        updatePlay = UpdatePlayRequest(gameID: id, profile: profile, version: version,
            path: record.installPath, identity: record.installIdentity)
    }

    func bindPlayAfterUpdate(_ token: GameOperationToken, requestID: UUID?) {
        guard token.automaticSandboxVersion == nil, let request = updatePlay, request.gameID == token.id else { return }
        guard request.id == requestID, request.phase == .armed, !token.isQueuedUpdate,
            token.notificationCompletion == .updateFinished, case .updateAvailable(_, request.version) = games[token.id]?.status,
            request.matches(installedRecordForPlay(token.id), profile: launchSettings(for: token.id).accountProfile)
        else { updatePlay = nil; return }
        updatePlay?.phase = .updating(token.generation)
    }

    /// Called after the consumer published the durable record and released its reservation.
    func finishPlayAfterUpdate(_ token: GameOperationToken, completed: Bool) -> UUID? {
        guard var request = updatePlay, request.gameID == token.id, request.phase == .updating(token.generation) else { return nil }
        updatePlay = nil
        guard completed, !Task.isCancelled, !updateQueueShuttingDown, languageRestart == nil,
            let record = installedRecordForPlay(token.id), let build = record.installed, build.tag == request.version,
            request.matches(record, profile: launchSettings(for: token.id).accountProfile),
            case .installed(tag: build.tag) = games[token.id]?.status, canPlayInstalledGame(token.id) else { return nil }
        request.phase = .ready(build)
        if notificationIsFrontmost(), isUserSessionUnlocked(), visibleGames.contains(where: { $0.id == token.id }) {
            playUpdatedGame(request)
            return nil
        }
        updatePlay = request
        return request.id
    }

    /// The player left or locked the Mac during Play preflight. Offer the same update
    /// again in the launcher and in a notification.
    func restoreUpdatePlay(_ request: UpdatePlayRequest) {
        guard updatePlay == nil, request.isReady, launchSlotOwner == nil, !updateQueueShuttingDown, languageRestart == nil,
            !notificationIsFrontmost() || !isUserSessionUnlocked(),
            request.matches(installedRecordForPlay(request.gameID), profile: launchSettings(for: request.gameID).accountProfile) else { return }
        updatePlay = request
        notify(.updateFinished, gameID: request.gameID, playID: request.id)
    }

    /// Selecting a ready card, like tapping the notification body, never starts the game.
    func revealUpdatedGame(_ request: UpdatePlayRequest) {
        guard updatePlay == request, request.isReady, let game = GameDefinition.find(request.gameID) else { return }
        region = game.region
        revealLauncher(selecting: game.id)
    }

    func playFromUpdateNotification(gameID: String, notificationID: String) {
        guard let request = updatePlay, request.id.uuidString == notificationID, request.gameID == gameID,
            request.isReady else { return }
        revealUpdatedGame(request)
        // When Play can't start now, the ready card stays in the launcher.
        guard isUserSessionUnlocked(), !updateQueueShuttingDown, canPlayFromDock(gameID),
            request.matches(installedRecordForPlay(gameID), profile: launchSettings(for: gameID).accountProfile) else { return }
        playUpdatedGame(request)
    }
}
