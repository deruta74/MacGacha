// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Launch
import LauncherCore
import SwiftUI

/// The download has its own pause button. Cancelling here revokes only Play.
struct UpdatePlayControl: View {
    @Environment(AppModel.self) private var model
    let game: LauncherGame

    @ViewBuilder var body: some View {
        if let request = model.updatePlay, request.phase != .armed,
            let target = LauncherGame.all.first(where: { $0.id == request.gameID }) {
            HStack(spacing: 10) {
                Image(systemName: request.isReady ? "checkmark.circle" : "play.circle")
                    .font(.title3)
                    .accessibilityHidden(true)
                if request.isReady && target.id != game.id {
                    Button { model.revealUpdatedGame(request) } label: {
                        status(request, game: target)
                        Image(systemName: "chevron.right").accessibilityHidden(true)
                    }
                    .buttonStyle(.plain)
                } else {
                    status(request, game: target)
                }
                Button { model.setPlayAfterUpdate(false, for: target.id) } label: {
                    Image(systemName: "xmark").font(.caption.bold()).frame(width: 25, height: 25)
                }
                .buttonStyle(.plain)
                .help(request.isReady ? String(localized: "Dismiss") : String(localized: "Cancel automatic launch"))
                .accessibilityLabel(request.isReady ? String(localized: "Dismiss") : String(localized: "Cancel automatic launch"))
            }
            .font(.callout)
            .padding(.leading, 14).padding(.trailing, 8).padding(.vertical, 8)
            .launcherGlass(in: .rect(cornerRadius: 18))
            .frame(maxWidth: 410, alignment: .trailing)
            .foregroundStyle(.white)
        }
        if model.canOfferPlayAfterUpdate(game.id) {
            Toggle("Play after update", isOn: Binding(
                get: { model.updatePlay?.gameID == game.id && model.updatePlay?.phase == .armed },
                set: { model.setPlayAfterUpdate($0, for: game.id) }
            ))
            .toggleStyle(.checkbox)
            .font(.callout)
            .padding(.horizontal, 12)
            .frame(height: 30)
            .launcherGlass(in: .capsule)
            .foregroundStyle(.white)
            .help("In the background or on a locked Mac, you’ll get a notification instead.")
        }
    }

    private func status(_ request: UpdatePlayRequest, game target: LauncherGame) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if request.isReady {
                Text("Ready to Play").fontWeight(.medium)
            } else {
                Text("Play after update").fontWeight(.medium)
            }
            let profile = model.profileLabel(target.id, request.profile)
            let edition = editionName(target)
            Text("\(edition) · \(profile)", comment: "Joins two parts of a status line")
                .font(.caption).lineLimit(2).foregroundStyle(.white.opacity(0.85))
        }
        .accessibilityElement(children: .combine)
    }

    private func editionName(_ game: LauncherGame) -> String {
        if HonkaiImpactServer(rawValue: game.id) != nil { return model.editionDisplayName(game) }
        let region = game.region == .global ? String(localized: "Global") : String(localized: "Mainland China")
        return String(localized: "\(game.name) (\(region))", comment: "Game title followed by its HoYoPlay server or region")
    }
}
