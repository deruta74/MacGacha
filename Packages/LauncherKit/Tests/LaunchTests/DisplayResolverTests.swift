// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import Testing
import LauncherCore
import RuntimeManager
import Launch

private let mainDisplay = ConnectedDisplay(id: "00000000-0000-0000-0000-000000000001", name: "Main", isMain: true, refreshHz: 120)
private let secondDisplay = ConnectedDisplay(id: "00000000-0000-0000-0000-00000000000A", name: "Second", isMain: false, refreshHz: 143.98)

@Suite struct DisplayResolverTests {
    @Test func resolverSelectsMainChosenFallbackAndUnknownProbe() throws {
        var settings = LaunchSettings.defaults(for: "genshin")
        let main = try resolve("genshin", settings, displays: [mainDisplay, secondDisplay])
        #expect(Array(main.arguments.suffix(2)) == ["-monitor", "1"])
        #expect(!main.displayFallback)
        settings.display = DisplayChoice(id: secondDisplay.id.lowercased(), name: "Remembered screen")
        let chosen = try resolve("genshin", settings, displays: [mainDisplay, secondDisplay])
        #expect(Array(chosen.arguments.suffix(2)) == ["-monitor", "2"])
        #expect(!chosen.displayFallback)
        let fallback = try resolve("genshin", settings, displays: [mainDisplay])
        #expect(Array(fallback.arguments.suffix(2)) == ["-monitor", "1"])
        #expect(fallback.displayFallback)
        let unknown = try resolve("genshin", settings, displays: [])
        #expect(!unknown.arguments.contains("-monitor"))
        #expect(!unknown.displayFallback)
    }

    @Test(arguments: [RuntimeBackend.d3dmetal, .dxmt])
    func frameCapUsesTheSameDisplayAsTheMonitorArgument(backend: RuntimeBackend) throws {
        let mainAt144 = ConnectedDisplay(id: mainDisplay.id, name: mainDisplay.name, isMain: true, refreshHz: 144)
        let unknownSecond = ConnectedDisplay(id: secondDisplay.id, name: secondDisplay.name, isMain: false)
        let choice = DisplayChoice(id: secondDisplay.id.lowercased(), name: secondDisplay.name)
        let scenarios: [(choice: DisplayChoice?, displays: [ConnectedDisplay], requested: Int?, expected: Int?, monitor: String?)] = [
            (nil, [mainDisplay, secondDisplay], 60, 60, "1"),
            (nil, [mainAt144, secondDisplay], 60, nil, "1"),
            (choice, [mainDisplay, secondDisplay], 60, nil, "2"),
            (choice, [mainAt144, unknownSecond], 60, 60, "2"),
            (choice, [mainDisplay], 60, 60, "1"),
            (choice, [mainAt144], 60, nil, "1"),
            (choice, [], 60, 60, nil),
            (choice, [mainDisplay, secondDisplay], nil, nil, "2")
        ]
        for scenario in scenarios {
            var settings = LaunchSettings.defaults(for: "genshin")
            settings.backend = backend
            settings.display = scenario.choice
            settings.frameLimit = scenario.requested
            let launch = try resolve("genshin", settings, displays: scenario.displays)
            if let monitor = scenario.monitor {
                #expect(Array(launch.arguments.suffix(2)) == ["-monitor", monitor])
            } else {
                #expect(!launch.arguments.contains("-monitor"))
            }
            #expect(launch.environment["D3DM_MAX_FPS"] == (backend == .d3dmetal ? scenario.expected.map(String.init) : nil))
            #expect(launch.environment["DXMT_CONFIG"] == (backend == .dxmt ? scenario.expected.map { "d3d11.preferredMaxFrameRate=\($0)" } : nil))
        }
    }

    @Test(arguments: ["starrail", "starrail-cn"])
    func starRailDXMTKeepsVendorEntriesWhenBackendCapIsOmitted(game: String) throws {
        var settings = LaunchSettings.defaults(for: game)
        settings.backend = .dxmt
        settings.display = DisplayChoice(id: secondDisplay.id, name: secondDisplay.name)
        let launch = try resolve(game, settings, displays: [mainDisplay, secondDisplay])
        #expect(launch.environment["DXMT_CONFIG"] == "dxgi.customVendorId=10de;dxgi.customDeviceId=2684")
        #expect(launch.environment["DXMT_ENABLE_NVEXT"] == "1")
    }

    @Test(arguments: GameDefinition.all.map(\.id)) func exactArgumentsKeepGameBeforeUnityOptions(game: String) throws {
        let recipe = try #require(Recipes.recipe(for: game))
        var settings = LaunchSettings.defaults(for: game)
        settings.display = DisplayChoice(id: secondDisplay.id, name: "Screen")
        let gamePath = WinePath.windowsPath(for: recipe.executable.resolved(against: URL(fileURLWithPath: "/games")))
        var expected: [String]
        switch recipe.wrapper {
        case .none: expected = [gamePath]
        case .jadeite: expected = [#"Z:\components\jadeite\jadeite.exe"#, gamePath, "--"]
        case .steamShim: expected = [#"C:\windows\system32\steam.exe"#, gamePath]
        }
        expected += ["-monitor", "2"]
        if recipe.supportsDirectX12 && settings.directX12 { expected += ["-use-d3d12"] }
        #expect(try resolve(game, settings, displays: [mainDisplay, secondDisplay]).arguments == expected)
        settings.compatibilityPatches = false
        #expect(try resolve(game, settings, displays: [mainDisplay, secondDisplay]).arguments == [gamePath, "-monitor", "2"]
            + (recipe.supportsDirectX12 && settings.directX12 ? ["-use-d3d12"] : []))
    }

    private func resolve(_ game: String, _ settings: LaunchSettings, displays: [ConnectedDisplay]) throws -> ResolvedLaunch {
        try LaunchResolver.resolve(recipe: #require(Recipes.recipe(for: game)), settings: settings,
            installRoot: URL(fileURLWithPath: "/games"), prefix: URL(fileURLWithPath: "/prefix"),
            wineBinary: URL(fileURLWithPath: "/runtime/wine"), proxyPort: 1,
            componentRoots: [.jadeite: URL(fileURLWithPath: "/components/jadeite"), .steamShim: URL(fileURLWithPath: "/components/steam")],
            baseEnvironment: [:], displays: displays)
    }
}
