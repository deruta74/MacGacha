// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import GameLibrary
import LauncherCore

struct MoveSuggestionKey: Hashable, Sendable {
    let gameID: String
    let installIdentity: FileSystemIdentity
}

struct GameMoveSuggestion: Equatable, Identifiable, Sendable {
    let key: MoveSuggestionKey
    var gameID: String { key.gameID }
    let host: AdoptionHost
    let installPath: URL
    let destination: URL
    var id: MoveSuggestionKey { key }
}

/// A move that finished, for the view to confirm once. A same-volume move is a
/// single rename, so without it nothing on screen would show that it happened.
struct GameMoveCompletion: Equatable, Identifiable {
    let id = UUID()
    let gameID: String
    let folder: URL
    var originalFolder: URL? = nil
}

enum MoveSuggestionResult: Equatable {
    case started, busy, playing, destinationExists, unavailable, stale
}

struct MoveSuggestionHistory: Codable {
    struct Installation: Codable, Equatable {
        let path: URL
        let identity: FileSystemIdentity

        init?(_ record: GameRecord?) {
            guard let record, record.ownership == .adopted, record.installed != nil, !record.uninstalling else { return nil }
            path = record.installPath
            identity = record.installIdentity
        }
    }

    private static let key = "gameMoveSuggestions.v1"
    var pending: [String: Installation] = [:]
    var declined: [String: Set<FileSystemIdentity>] = [:]

    static func load(_ defaults: UserDefaults?) -> Self {
        guard let data = defaults?.data(forKey: key), let history = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return history
    }

    func save(_ defaults: UserDefaults?) {
        if let data = try? JSONEncoder().encode(self) { defaults?.set(data, forKey: Self.key) }
    }
}

@MainActor extension AppModel {
    func moveSuggestion(for id: String) -> GameMoveSuggestion? {
        guard localGameRecordsRead.contains(id), let host = moveSuggestionHosts[id],
            let installation = moveSuggestionHistory.pending[id] else { return nil }
        let key = MoveSuggestionKey(gameID: id, installIdentity: installation.identity)
        return GameMoveSuggestion(key: key, host: host, installPath: installation.path, destination: installRoot)
    }

    var presentableMoveSuggestion: GameMoveSuggestion? { presentableMoveSuggestion(excluding: []) }

    /// The view owns postponements for this session and defers presentation over other sheets.
    func presentableMoveSuggestion(excluding postponed: Set<MoveSuggestionKey>) -> GameMoveSuggestion? {
        guard consentRequest == nil, importState == nil, canBeginGameOrRuntimeOperation(reportBusy: false) else { return nil }
        for game in GameDefinition.inRegion(region) {
            if let offer = moveSuggestion(for: game.id), !postponed.contains(offer.key), canMoveGame(game.id) { return offer }
        }
        return nil
    }

    func offerMoveAfterAdoption(_ id: String, record: GameRecord, host: AdoptionHost) {
        guard let installation = MoveSuggestionHistory.Installation(record),
            moveSuggestionHistory.declined[id]?.contains(installation.identity) != true else { return }
        moveSuggestionChecks.removeValue(forKey: id)?.cancel()
        moveSuggestionHistory.pending[id] = installation
        moveSuggestionHistory.save(defaults)
        moveSuggestionHosts[id] = host
    }

    // A record read can restore or invalidate an offer, never create one.
    func reconcileMoveSuggestion(_ id: String, record: GameRecord?) {
        guard let installation = moveSuggestionHistory.pending[id] else { return }
        guard MoveSuggestionHistory.Installation(record) == installation else {
            clearMoveSuggestion(id)
            return
        }
        moveSuggestionChecks[id]?.cancel()
        moveSuggestionChecks[id] = Task { [weak self, home] in
            let host: AdoptionHost?
            do { host = try await BlockingIO.run { try AdoptionHost.classify(installation.path, home: home) } }
            catch {
                // A failed lookup cannot prove that the folder left the container.
                guard let self, !Task.isCancelled else { return }
                self.moveSuggestionChecks[id] = nil
                self.moveSuggestionHosts[id] = nil
                return
            }
            guard let self, !Task.isCancelled, self.moveSuggestionHistory.pending[id] == installation else { return }
            self.moveSuggestionChecks[id] = nil
            guard let host else { self.clearMoveSuggestion(id); return }
            self.moveSuggestionHosts[id] = host
        }
    }

    private func clearMoveSuggestion(_ id: String) {
        moveSuggestionChecks.removeValue(forKey: id)?.cancel()
        moveSuggestionHosts[id] = nil
        moveSuggestionHistory.pending[id] = nil
        moveSuggestionHistory.save(defaults)
    }

    /// Declines only the installation the dialog showed, so a replacement
    /// installation of the same edition keeps its own offer.
    func declineMoveSuggestion(_ offer: GameMoveSuggestion) {
        guard let installation = moveSuggestionHistory.pending[offer.gameID],
            MoveSuggestionKey(gameID: offer.gameID, installIdentity: installation.identity) == offer.key else { return }
        declineMoveSuggestion(offer.gameID)
    }

    func declineMoveSuggestion(_ id: String) {
        guard let installation = moveSuggestionHistory.pending[id] else { return }
        moveSuggestionHistory.declined[id, default: []].insert(installation.identity)
        clearMoveSuggestion(id)
    }

    private func moveBlocker(_ id: String) -> MoveSuggestionResult? {
        guard canOperateGameDuringPlay(id, isDownload: false) else { return .playing }
        guard canMoveGame(id), canBeginGameOrRuntimeOperation(reportBusy: false) else { return .busy }
        return nil
    }

    func acceptMoveSuggestion(_ id: String) async -> MoveSuggestionResult {
        guard let offer = moveSuggestion(for: id) else { return .unavailable }
        return await acceptMoveSuggestion(offer)
    }

    // An alert can outlive the installation it described. Never dismiss or
    // move a replacement, even when the edition and folder name are unchanged.
    private func acceptanceBlocker(_ offer: GameMoveSuggestion) -> MoveSuggestionResult? {
        let id = offer.gameID
        guard localGameRecordsRead.contains(id) else { return .unavailable }
        guard let installation = MoveSuggestionHistory.Installation(gameRecords[id]),
            installation.identity == offer.key.installIdentity, installation.path == offer.installPath else { return .stale }
        guard let pending = moveSuggestion(for: id) else { return .unavailable }
        guard pending.host == offer.host else {
            clearMoveSuggestion(id)
            return .stale
        }
        guard offer.destination == installRoot else { return .busy }
        return moveBlocker(id)
    }

    /// Pass the displayed offer to bind acceptance to the user's original choice.
    func acceptMoveSuggestion(_ offer: GameMoveSuggestion) async -> MoveSuggestionResult {
        let id = offer.gameID
        if let blocker = acceptanceBlocker(offer) { return blocker }
        guard let game = GameDefinition.find(id), let installation = moveSuggestionHistory.pending[id] else { return .unavailable }
        let current: GameRecord?
        do { current = try await gameServices.record(id) }
        catch { return .unavailable }
        if let blocker = acceptanceBlocker(offer) { return blocker }
        guard MoveSuggestionHistory.Installation(current) == installation else {
            clearMoveSuggestion(id)
            return .stale
        }
        guard current == gameRecords[id] else { return .busy }
        enum Preflight: Sendable { case ready(URL), destinationExists, stale }
        let records = Array(gameRecords.values)
        let result: Preflight
        do {
            result = try await BlockingIO.run { [home, paths, moveDestinationProbe] in
                guard try AdoptionHost.classify(installation.path, home: home) == offer.host else { return .stale }
                // Even a missing tail can sit behind a link to a disconnected
                // volume. Probe and move through the same resolved parent.
                let root = try GameRecordRules.resolvedInstallLocation(offer.destination)
                try moveDestinationProbe.requireAvailable(at: root)
                let fs = try ContainedFileSystem(root: root)
                let name = try SafeRelativePath(game.defaultInstallDirectoryName)
                guard try fs.itemType(at: name, allowingLeafSymlink: true) == nil else { return .destinationExists }
                // Move pins an existing parent. A first adoption may precede the
                // first install, so the default games folder may not exist yet.
                try GameRecordRules.checkLocation(name.resolved(against: root), others: records, reserved: [paths.root, paths.runtimes])
                if root.path != "/" {
                    let parent = root.deletingLastPathComponent()
                    try ContainedFileSystem(root: parent).createDirectory(at: SafeRelativePath(root.lastPathComponent))
                }
                return .ready(root)
            }
        } catch { return .unavailable }
        if let blocker = acceptanceBlocker(offer) { return blocker }
        switch result {
        case .stale:
            clearMoveSuggestion(id)
            return .stale
        case .destinationExists: return .destinationExists
        case .ready(let root):
            guard !Task.isCancelled else { return .busy }
            guard moveGame(id, to: root) else { return .busy }
            clearMoveSuggestion(id)
            return .started
        }
    }
}
