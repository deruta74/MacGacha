// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import GameLibrary
import LauncherCore
import SwiftUI

/// The install sheet's search for copies of this game that other launchers or folders already hold.
struct FoundInstallations: View {
    @Environment(AppModel.self) private var model
    let game: LauncherGame
    let disabled: Bool
    let use: (InstallationCandidate) -> Void

    var body: some View {
        Section {
            switch model.installationScan {
            case .idle:
                HStack {
                    Text("Already have \(game.name) in CrossOver, Whisky or another folder?",
                        comment: "The argument is the game's name. CrossOver and Whisky are app names")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Find on This Mac") { model.scanForInstalledGames() }
                }
            case .scanning:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Searching this Mac…").foregroundStyle(.secondary)
                    Spacer()
                    Button("Stop") { model.cancelInstallationScan() }
                }
            case .finished(let result):
                let matches = result.candidates.filter { $0.gameID == game.id }
                if matches.isEmpty {
                    HStack {
                        Text("No other copies of \(game.name) found.", comment: "The argument is the game's name")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Search Again") { model.scanForInstalledGames() }
                    }
                } else {
                    ForEach(matches, id: \.folder) { candidate in
                        row(candidate)
                    }
                }
                if result.truncated {
                    Text("The search stopped early, so some folders weren't checked.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            case .failed(let message):
                HStack {
                    Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.secondary)
                    Spacer()
                    Button("Try Again") { model.scanForInstalledGames() }
                }
            }
        } header: {
            Text("Existing Installations")
        } footer: {
            Text("The search only reads folders and changes nothing. MacGacha checks a copy's files before using it.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .onDisappear {
            if model.installationScan == .scanning { model.cancelInstallationScan() }
        }
    }

    private func row(_ candidate: InstallationCandidate) -> some View {
        let path = candidate.folder.path(percentEncoded: false)
        return HStack(alignment: .firstTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(path)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(path)
                Text(details(candidate))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Button("Use") { use(candidate) }
                .disabled(disabled)
        }
    }

    private func details(_ candidate: InstallationCandidate) -> String {
        let source: String? = switch candidate.source {
        case .crossOver: "CrossOver"
        case .whisky: "Whisky"
        case .yaagl: "Yaagl"
        case .folder: nil
        }
        return switch (source, candidate.version) {
        case let (source?, version?):
            String(localized: "\(source) · version \(version)", comment: "App the game was found in, then the game version")
        case let (source?, nil): source
        case let (nil, version?): String(localized: "Version \(version)")
        case (nil, nil): String(localized: "Folder", comment: "A game found in an ordinary folder")
        }
    }
}
