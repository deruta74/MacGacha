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
    let chooseFolder: () -> Void
    let use: (InstallationCandidate) -> Void

    var body: some View {
        Section {
            if model.installationScan == .scanning {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    if let folder = model.installationScanFolder {
                        Text("Searching \(folder.lastPathComponent)…", comment: "The argument is the name of a folder.")
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(folder.path(percentEncoded: false))
                    } else {
                        Text("Searching this Mac…")
                    }
                    Spacer()
                    Button("Stop") { model.cancelInstallationScan() }
                }
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    if model.installationScan == .idle {
                        Text("Already have \(game.name) in CrossOver, Whisky or another folder?",
                            comment: "The argument is the game's name. CrossOver and Whisky are app names")
                            .foregroundStyle(.secondary)
                    }
                    ViewThatFits(in: .horizontal) {
                        HStack { searchButtons }
                        VStack(alignment: .leading) { searchButtons }
                    }
                }
                if let folder = model.installationScanFolder {
                    let path = folder.path(percentEncoded: false)
                    HStack {
                        Label(path, systemImage: "folder")
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(path)
                        Spacer()
                        Button("Search Again") { model.scanForInstalledGames(in: folder) }
                    }
                }
                if case .failed(let message) = model.installationScan {
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.secondary)
                }
                if case .finished(let result) = model.installationScan {
                    let matches = result.candidates.filter { $0.gameID == game.id }
                    if matches.isEmpty {
                        Text("No other copies of \(game.name) found.", comment: "The argument is the game's name")
                            .foregroundStyle(.secondary)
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
                }
            }
        } header: {
            Text("Existing Installations")
        } footer: {
            Text("The search only reads folders and changes nothing. MacGacha checks a copy's files before using it.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var searchButtons: some View {
        Button("Find on This Mac") { model.scanForInstalledGames() }
        Button("Search Folder…", action: chooseFolder)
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
