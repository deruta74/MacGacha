// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import AppKit
import SwiftUI
import LauncherCore

// MARK: - Images

/// Decodes a cached image file off the main actor and fades it in when ready.
/// It always fills the space it's offered and never changes layout: an image's own size
/// must not push the window's controls around while art loads or games switch.
struct LocalImage: View {
    let url: URL
    @State private var image: NSImage?

    var body: some View {
        Color.clear
            .overlay {
                if let image {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFill()
                        .transition(.opacity)
                }
            }
            .clipped()
            .animation(.easeOut(duration: 0.25), value: image != nil)
            .task(id: url) {
                let decoded = await CachedArtDecoder.load(url, edge: 256)
                if !Task.isCancelled { image = decoded }
            }
    }
}

// MARK: - Rail

struct GameRail: View {
    @Environment(AppModel.self) private var model
    @Binding var selectedID: String
    @Binding var panel: Panel?

    var body: some View {
        VStack(spacing: 8) {
            ScrollView(.vertical) {
                VStack(spacing: 8) {
                    ForEach(model.launcherCards) { game in
                        Button {
                            model.rememberHonkaiServer(for: game.id)
                            selectedID = game.id
                        } label: {
                            GameIcon(game: game, art: model.launcherArt(for: game.id), selected: game.id == selectedID)
                        }
                        .buttonStyle(.plain)
                        .help(game.name)
                        .accessibilityLabel(game.name)
                        .accessibilityAddTraits(game.id == selectedID ? .isSelected : [])
                    }
                }
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollIndicators(.hidden)
            RailButton(title: "Dependencies", symbol: "shippingbox", marked: model.hasUnansweredDependencyOffer) { panel = .dependencies }
            RailButton(title: "Storage", symbol: "internaldrive") { panel = .storage }
            RailButton(title: "Diagnostics", symbol: "stethoscope") { panel = .diagnostics }
            SettingsLink {
                Image(systemName: "gearshape")
                    .font(.title3)
                    .frame(width: 40, height: 40)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .help("Settings")
            .accessibilityLabel("Settings")
        }
        .padding(.vertical, 14)
        .frame(width: 64)
        .foregroundStyle(.white)
        .launcherGlass(in: .rect(cornerRadius: 18, style: .continuous))
        .snowCap()
    }
}

private struct GameIcon: View {
    let game: LauncherGame
    let art: GameArt?
    let selected: Bool

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(game.tint.gradient)
            if let url = art?.icon {
                LocalImage(url: url)
            } else {
                Text(game.name.prefix(1))
                    .font(.title2.weight(.bold))
                    .foregroundStyle(game.deepTint)
            }
        }
        .frame(width: 42, height: 42)
        .clipShape(.rect(cornerRadius: 11, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .strokeBorder(.white, lineWidth: selected ? 2 : 0)
                .padding(-3)
        }
        .opacity(selected ? 1 : 0.72)
        .scaleEffect(selected ? 1 : 0.94)
        .animation(.spring(response: 0.3, dampingFraction: 1), value: selected)
        .contentShape(.rect)
    }
}

private struct RailButton: View {
    let title: LocalizedStringKey
    let symbol: String
    /// A small dot for something inside that waits for an answer. It never blocks anything.
    var marked = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.title3)
                .frame(width: 40, height: 40)
                .overlay(alignment: .topTrailing) {
                    if marked {
                        Circle()
                            .fill(.tint)
                            .frame(width: 7, height: 7)
                            .padding(7)
                            .transition(.opacity)
                    }
                }
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(Text(title))
        .accessibilityLabel(Text(title))
        .accessibilityValue(marked ? Text("Update available") : Text(verbatim: ""))
    }
}
