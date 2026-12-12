// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import GameLibrary
import LauncherCore

enum InstallationScanState: Equatable {
    case idle, scanning, finished(InstallationScanResult), failed(String)
}

extension AppModel {
    func scanForInstalledGames(in folder: URL? = nil) {
        installationScanTask?.cancel()
        installationScanFolder = folder
        installationScan = .scanning
        let services = gameServices
        installationScanTask = Task { [weak self] in
            let state: InstallationScanState
            do {
                state = .finished(try await services.scanInstallations(in: folder))
            } catch {
                let failure = launcherError(error)
                state = failure == .cancelled ? .idle : .failed(failure.userMessage)
            }
            guard !Task.isCancelled, let self else { return }
            self.installationScanTask = nil
            if state == .idle { self.installationScanFolder = nil }
            self.installationScan = state
        }
    }

    func cancelInstallationScan() {
        installationScanTask?.cancel()
        installationScanTask = nil
        installationScanFolder = nil
        installationScan = .idle
    }

    /// A candidate is only a suggestion. The normal adoption flow rechecks it
    /// before creating a record or modifying files.
    func adoptGame(_ candidate: InstallationCandidate, voices: Set<String>? = nil) {
        guard let game = GameDefinition.find(candidate.gameID) else { return }
        let initialVoice = game.voices.first { $0.code == "en-us" } ?? game.voices.first
        adoptGame(candidate.gameID, folder: candidate.folder, voices: voices ?? initialVoice.map { [$0.code] } ?? [])
    }
}
