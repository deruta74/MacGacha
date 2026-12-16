// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import GameLibrary
import LauncherCore

struct GameMoveSuggestion: Equatable, Identifiable, Sendable {
    let gameID: String
    let host: AdoptionHost
    let installPath: URL
    let destination: URL
    var id: String { gameID }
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
        return GameMoveSuggestion(gameID: id, host: host, installPath: installation.path, destination: installRoot)
    }

    /// The view also defers presentation while it owns a sheet.
    var presentableMoveSuggestion: GameMoveSuggestion? {
        guard consentRequest == nil, importState == nil, canBeginGameOrRuntimeOperation(reportBusy: false) else { return nil }
        for game in GameDefinition.inRegion(region) {
            if let offer = moveSuggestion(for: game.id), canMoveGame(game.id) { return offer }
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
        guard let game = GameDefinition.find(id), let offer = moveSuggestion(for: id),
            let installation = moveSuggestionHistory.pending[id] else { return .stale }
        if let blocker = moveBlocker(id) { return blocker }
        let current: GameRecord?
        do { current = try await gameServices.record(id) }
        catch { return .unavailable }
        guard moveSuggestionHistory.pending[id] == installation else { return .stale }
        guard MoveSuggestionHistory.Installation(current) == installation else {
            clearMoveSuggestion(id)
            return .stale
        }
        guard current == gameRecords[id], offer.destination == installRoot else { return .busy }
        if let blocker = moveBlocker(id) { return blocker }
        let root = offer.destination, records = Array(gameRecords.values)
        let result: MoveSuggestionResult?
        do {
            result = try await BlockingIO.run { [home, paths] in
                guard try AdoptionHost.classify(installation.path, home: home) == offer.host else { return .stale }
                try SystemGameLocationProbe().requireAvailable(at: root)
                let fs = try ContainedFileSystem(root: root)
                let name = try SafeRelativePath(game.defaultInstallDirectoryName)
                guard try fs.itemType(at: name, allowingLeafSymlink: true) == nil else { return .destinationExists }
                // Move pins an existing parent. A first adoption may precede the
                // first install, so the default games folder may not exist yet.
                try GameRecordRules.checkLocation(name.resolved(against: root), others: records, reserved: [paths.root, paths.runtimes])
                if root.path != "/" {
                    let parent = root.deletingLastPathComponent().resolvingSymlinksInPath()
                    try ContainedFileSystem(root: parent).createDirectory(at: SafeRelativePath(root.lastPathComponent))
                }
                return nil
            }
        } catch { return .unavailable }
        guard moveSuggestionHistory.pending[id] == installation else { return .stale }
        if result == .stale {
            reconcileMoveSuggestion(id, record: gameRecords[id])
            return .stale
        }
        if let result { return result }
        guard !Task.isCancelled, moveSuggestion(for: id) == offer else { return .busy }
        if let blocker = moveBlocker(id) { return blocker }
        guard moveGame(id, to: root) else { return .busy }
        clearMoveSuggestion(id)
        return .started
    }
}
