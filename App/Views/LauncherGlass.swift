// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import SwiftUI

/// Liquid Glass needs macOS 26. Earlier systems get a frosted material with a thin edge
/// and standard bordered buttons, so the launcher stays legible over the game art.
enum LauncherGlass {
    case regular, interactive, tinted(Color)

    /// Debug builds can force the fallback (`-MacGachaDebugLegacyGlass YES`) to check
    /// how the launcher looks on macOS 15 without that system.
    static let forcesFallback: Bool = {
        #if DEBUG
        UserDefaults.standard.bool(forKey: "MacGachaDebugLegacyGlass")
        #else
        false
        #endif
    }()
}

extension View {
    func launcherGlass(_ style: LauncherGlass = .regular, in shape: some Shape) -> some View {
        glassSurface(style, in: shape).frostedEdge(in: shape)
    }

    @ViewBuilder private func glassSurface(_ style: LauncherGlass, in shape: some Shape) -> some View {
        if #available(macOS 26, *), !LauncherGlass.forcesFallback {
            switch style {
            case .regular: glassEffect(.regular, in: shape)
            case .interactive: glassEffect(.regular.interactive(), in: shape)
            case .tinted(let color): glassEffect(.regular.tint(color), in: shape)
            }
        } else {
            background {
                ZStack {
                    shape.fill(.ultraThinMaterial)
                    if case .tinted(let color) = style { shape.fill(color) }
                    shape.stroke(.white.opacity(0.18), lineWidth: 1)
                }
                .environment(\.colorScheme, .dark)
            }
        }
    }

    @ViewBuilder func launcherGlassButton(prominent: Bool = false) -> some View {
        if #available(macOS 26, *), !LauncherGlass.forcesFallback {
            if prominent { buttonStyle(.glassProminent) } else { buttonStyle(.glass) }
        } else {
            if prominent { buttonStyle(.borderedProminent) } else { buttonStyle(.bordered) }
        }
    }
}
