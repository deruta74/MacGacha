// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import Testing
import LauncherCore
import RuntimeManager
@testable import Launch

@Suite struct SurroundResolverTests {
    @Test(arguments: [false, true], [false, true])
    func environmentOnlyOptsInWithTheRequestedModule(gameMode: Bool, audio: Bool) throws {
        let game = GameDefinition.find("genshin")!, recipe = try #require(Recipes.recipe(for: game.id))
        var settings = LaunchSettings.defaults(for: game.id); settings.compatibilityPatches = false; settings.surroundSound = audio
        let root = URL(fileURLWithPath: "/Runtimes/GameMode/helper/Contents"), component = URL(fileURLWithPath: "/Runtimes/surroundAudio/wine-11.20-2")
        let module = SurroundAudio.modulePath.resolved(against: component)
        for actual in [Optional<URL>.none, module, URL(fileURLWithPath: "/foreign/module.so")] {
            let helper = GameModeRuntime(game: game, root: root, wineBinary: root.appendingPathComponent("MacOS/wine-wrapper"),
                wineserver: root.appendingPathComponent("bin/wineserver"), gameModeEnabled: gameMode, surroundModule: actual)
            let result = try LaunchResolver.resolve(recipe: recipe, settings: settings, installRoot: URL(fileURLWithPath: "/game"),
                prefix: URL(fileURLWithPath: "/prefix"), wineBinary: URL(fileURLWithPath: "/runtime/wine"), proxyPort: 1,
                componentRoots: [.surroundAudio: component], baseEnvironment: ["MACGACHA_SURROUND": "1"], runtimeBundleID: SurroundAudio.bundleID,
                gameModeRuntime: helper, gameModeEnabled: gameMode, operatingSystemVersion: macOS26)
            let active = audio && actual == module
            #expect(result.environment["MACGACHA_SURROUND"] == (active ? "1" : nil))
            #expect(result.executable == ((gameMode || active) ? helper.wineBinary : URL(fileURLWithPath: "/runtime/wine")))
        }
        if audio {
            #expect(throws: (any Error).self) {
                try LaunchResolver.resolve(recipe: recipe, settings: settings, installRoot: URL(fileURLWithPath: "/game"), prefix: URL(fileURLWithPath: "/prefix"),
                    wineBinary: URL(fileURLWithPath: "/runtime/wine"), proxyPort: 1, componentRoots: [:], baseEnvironment: [:], runtimeBundleID: SurroundAudio.bundleID,
                    operatingSystemVersion: macOS26)
            }
        }
    }

    @Test(arguments: [false, true], [false, true])
    func systemModeNeedsBothPreferencesAndMatchingOverlay(audio: Bool, system: Bool) throws {
        let game = try #require(GameDefinition.find("genshin"))
        let recipe = try #require(Recipes.recipe(for: game.id))
        let root = URL(fileURLWithPath: "/Runtimes/helper")
        var settings = LaunchSettings.defaults(for: game.id)
        settings.compatibilityPatches = false
        settings.surroundSound = audio
        settings.surroundSystemSpatial = system
        let cases: [(Bool, Bool, Int?, Int?, Bool)] = [
            // Game Mode, beta, focused override, background override, enable focus handling
            (true, false, 140, 240, false), (true, true, nil, nil, true), (false, true, nil, nil, false),
            (false, true, 140, 240, true), (false, true, nil, 240, true), (false, true, 140, nil, true)
        ]
        for (gameMode, beta, focused, background, enabled) in cases {
            settings.surroundLowLatency = beta
            settings.surroundFocusedLeadMs = focused
            settings.surroundUnfocusedLeadMs = background
            for capable in [false, true] {
                for overlay in [false, true] {
                    let helper = GameModeRuntime(game: game, root: root, wineBinary: root.appendingPathComponent("wine"),
                        wineserver: root.appendingPathComponent("wineserver"), gameModeEnabled: gameMode,
                        surroundModule: overlay ? SurroundAudio.modulePath.resolved(against: root) : nil)
                    let result = try LaunchResolver.resolve(recipe: recipe, settings: settings, installRoot: root, prefix: root,
                        wineBinary: root.appendingPathComponent("wine"), proxyPort: 1, componentRoots: [.surroundAudio: root],
                        baseEnvironment: ["MACGACHA_SURROUND": "system", "MACGACHA_SURROUND_ADAPTIVE": "1",
                            "MACGACHA_SURROUND_LOW_LATENCY": "1", "MACGACHA_SURROUND_LEAD_FOCUSED_MS": "90",
                            "MACGACHA_SURROUND_LEAD_UNFOCUSED_MS": "300"], runtimeBundleID: SurroundAudio.wine1122BundleID,
                        gameModeRuntime: helper, gameModeEnabled: gameMode, supportsSystemSpatial: capable, operatingSystemVersion: macOS26)
                    let expected = audio && overlay ? (system && capable ? "system" : "1") : nil
                    #expect(result.environment["MACGACHA_SURROUND"] == expected)
                    let low = expected == "system" && enabled
                    #expect(result.environment["MACGACHA_SURROUND_LOW_LATENCY"] == (low ? "1" : nil))
                    #expect(result.environment["MACGACHA_SURROUND_LEAD_FOCUSED_MS"] == (low && focused != nil ? "140" : nil))
                    #expect(result.environment["MACGACHA_SURROUND_LEAD_UNFOCUSED_MS"] == (low && background != nil ? "240" : nil))
                    #expect(result.environment["MACGACHA_SURROUND_SAFE_FOCUSED"] == (low && !gameMode && focused == nil ? "1" : nil))
                    #expect(result.environment["MACGACHA_SURROUND_ADAPTIVE"] == nil)
                }
            }
        }
    }

    @Test(arguments: [15, 26])
    func minimumOSControlsOfferAndRequirements(major: Int) throws {
        let recipe = try #require(Recipes.recipe(for: "genshin"))
        var settings = LaunchSettings.defaults(for: recipe.game)
        settings.compatibilityPatches = false
        settings.surroundSound = true
        let os = OperatingSystemVersion(majorVersion: major, minorVersion: 4, patchVersion: 0)
        #expect(LaunchResolver.offersSurroundSound(recipe.game, backend: settings.backend,
            runtimeBundleID: SurroundAudio.wine1122BundleID, operatingSystemVersion: os) == (major == 26))
        #expect(LaunchResolver.requiredComponents(recipe: recipe, settings: settings,
            runtimeBundleID: SurroundAudio.wine1122BundleID, operatingSystemVersion: os) == (major == 26 ? [.surroundAudio] : []))
    }

    @Test func olderOSRejectsAnOverlayRouteEvenWithGameModeEnabled() throws {
        let game = try #require(GameDefinition.find("genshin")), recipe = try #require(Recipes.recipe(for: game.id))
        var settings = LaunchSettings.defaults(for: game.id)
        settings.compatibilityPatches = false
        settings.surroundSound = true
        let os = OperatingSystemVersion(majorVersion: 15, minorVersion: 4, patchVersion: 0)
        let root = URL(fileURLWithPath: "/Runtimes/helper"), component = URL(fileURLWithPath: "/Runtimes/audio")
        let helper = GameModeRuntime(game: game, root: root, wineBinary: root.appendingPathComponent("wine"),
            wineserver: root.appendingPathComponent("wineserver"), gameModeEnabled: true,
            surroundModule: SurroundAudio.modulePath.resolved(against: component))
        let wine = URL(fileURLWithPath: "/runtime/wine")
        let launch = try LaunchResolver.resolve(recipe: recipe, settings: settings, installRoot: URL(fileURLWithPath: "/game"),
            prefix: URL(fileURLWithPath: "/prefix"), wineBinary: wine, proxyPort: 1, componentRoots: [:], baseEnvironment: [:],
            runtimeBundleID: SurroundAudio.wine1122BundleID, gameModeRuntime: helper, operatingSystemVersion: os)
        #expect(launch.executable == wine)
        #expect(launch.environment["MACGACHA_SURROUND"] == nil && launch.environment["WINELOADER"] == nil)
    }
}

let macOS26 = OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0)
