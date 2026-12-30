// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore
import RuntimeManager
import TestSupport
import Testing
@testable import Launch

@Suite struct LaunchOptionResolverTests {
    static let capabilities: Set<String> = ["WINEMSYNC", "D3DM_MTL4", "D3DM_ENABLE_METALFX", "D3DM_SUPPORT_DXR"]

    @Test(arguments: [#"--pass"word" RoseGarden!"#, "--password\u{00A0}RoseGarden!", #"--pass\word RoseGarden!"#])
    func recordsOnlySafeArguments(_ raw: String) throws {
        let launch = try resolve("starrail", backend: .d3dmetal, options: LaunchOptions(arguments: raw))
        #expect(launch.arguments.suffix(2) == ["--password", "RoseGarden!"])
        #expect(launch.launchOptionChanges.first?.value == "<redacted>")
    }

    @Test func privateVariablesReachTheGameButStayOutOfRecordedChanges() throws {
        let launch = try resolve("starrail", backend: .d3dmetal,
            options: LaunchOptions(variables: "GST_AUTH_TOKEN=Sample Secret\nWINE_TEST=safe"))
        #expect(launch.environment["GST_AUTH_TOKEN"] == "Sample Secret")
        #expect(launch.launchOptionChanges.first { $0.name == "GST_AUTH_TOKEN" }?.value == "<redacted>")
        #expect(launch.launchOptionChanges.first { $0.name == "WINE_TEST" }?.value == "safe")
    }

    struct RowCase: Sendable {
        let row: LaunchOptions.Row
        let choice: String
        let dxmt: [String: String]
        let d3dmetal: [String: String]

        init(_ row: LaunchOptions.Row, _ choice: String, dxmt: [String: String] = [:], d3dmetal: [String: String] = [:]) {
            self.row = row
            self.choice = choice
            self.dxmt = dxmt
            self.d3dmetal = d3dmetal
        }
    }
    static let rows: [RowCase] = [
        RowCase(.sync, "off", dxmt: ["WINEMSYNC": "0"], d3dmetal: ["WINEMSYNC": "0"]),
        RowCase(.avx, "on", dxmt: ["ROSETTA_ADVERTISE_AVX": "1"], d3dmetal: ["ROSETTA_ADVERTISE_AVX": "1"]),
        RowCase(.timeoutFix, "off", dxmt: ["WINE_ENABLE_TIMEOUT_FIX": "0"], d3dmetal: ["WINE_ENABLE_TIMEOUT_FIX": "0"]),
        RowCase(.metal4, "off", d3dmetal: ["D3DM_MTL4": "0"]),
        RowCase(.metalFX, "off", d3dmetal: ["D3DM_ENABLE_METALFX": "0"]),
        RowCase(.rayTracing, "off", d3dmetal: ["D3DM_SUPPORT_DXR": "0"]),
        RowCase(.fsr, "original", d3dmetal: ["MACGACHA_FSR_UPSCALER": "native"]),
        RowCase(.upscaling, "x1.5", dxmt: ["DXMT_METALFX_SPATIAL_SWAPCHAIN": "1", "DXMT_CONFIG": "d3d11.metalSpatialUpscaleFactor=1.5"]),
        RowCase(.upscaling, "x2", dxmt: ["DXMT_METALFX_SPATIAL_SWAPCHAIN": "1", "DXMT_CONFIG": "d3d11.metalSpatialUpscaleFactor=2"]),
        RowCase(.gpu, "amd", dxmt: ["DXMT_CONFIG": #"dxgi.customVendorId=1002;dxgi.customDeviceId=7340;dxgi.customDeviceDesc="AMD Radeon Pro 5300M""#]),
        RowCase(.gpu, "nvidia", dxmt: ["DXMT_ENABLE_NVEXT": "1", "DXMT_CONFIG": #"dxgi.customVendorId=10de;dxgi.customDeviceId=2684;dxgi.customDeviceDesc="NVIDIA GeForce RTX 4090""#]),
        RowCase(.gpu, "apple", dxmt: ["DXMT_CONFIG": #"dxgi.customVendorId=106b;dxgi.customDeviceId=0000;dxgi.customDeviceDesc="Apple GPU""#]),
        RowCase(.shaderCache, "off", dxmt: ["DXMT_SHADER_CACHE": "0"]),
        RowCase(.nanFix, "on", dxmt: ["DXMT_CONFIG": "d3d11.sampleNaNToZero=true"]),
        RowCase(.fmaFix, "on", dxmt: ["DXMT_CONFIG": "d3d11.defuseFma=true"]),
    ]

    @Test func trialChoiceIsOptInAndSurvivesOldAndNewSettings() throws {
        let old = try JSONDecoder().decode(LaunchOptions.self, from: Data("{}".utf8))
        #expect(old.isDefault && !old.surroundPreview)
        let new = LaunchOptions(surroundPreview: true)
        #expect(!new.isDefault)
        #expect(try JSONDecoder().decode(LaunchOptions.self, from: JSONEncoder().encode(new)) == new)
    }

    @Test func cannotOverrideSurroundPolicy() throws {
        let variables = "MACGACHA_SURROUND_LOW_LATENCY=1\nmacgacha_surround_lead_focused_ms=10\nMACGACHA_SURROUND_SAFE_FOCUSED=1"
        let resolved = try resolve(backend: .d3dmetal, options: LaunchOptions(variables: variables))
        #expect(resolved.launchOptionChanges.isEmpty)
        #expect(resolved.launchOptionSkips.map(\.reason) == [.refusedName, .refusedName, .refusedName])
        #expect(!resolved.environment.keys.contains { $0.hasPrefix("MACGACHA_SURROUND") })
    }

    @Test func unavailableLaunchRowsAreReported() throws {
        let options = LaunchOptions(d3dmetal: ["sync": "off", "metalFX": "off", "rayTracing": "automatic"])
        let resolved = try resolve(backend: .d3dmetal, options: options, capabilities: [])
        #expect(resolved.launchOptionChanges.isEmpty)
        #expect(resolved.launchOptionSkips.map(\.name) == ["sync", "metalFX"])
        #expect(resolved.launchOptionSkips.allSatisfy { $0.reason.explanation.contains("newer D3DMetal") })
    }

    @Test(arguments: rows, [RuntimeBackend.dxmt, .d3dmetal])
    func everyChoiceMatchesBackend(row: RowCase, backend: RuntimeBackend) throws {
        var options = LaunchOptions()
        options.setChoice(row.choice, for: row.row, backend: backend)
        let expected = backend == .dxmt ? row.dxmt : row.d3dmetal
        let value = try resolve(backend: backend, options: options)
        #expect(Dictionary(uniqueKeysWithValues: value.launchOptionChanges.compactMap { change in
            change.value.map { (change.name, $0) }
        }) == expected)
        #expect(!value.preparation.nvidiaKeys)
        #expect(value.preparation.dxmtExtras.contains("nvngx.dll") == value.preparation.nvidiaKeys)
        for (key, expected) in expected { #expect(value.environment[key] == expected) }
        let automatic = try resolve(backend: backend, options: LaunchOptions())
        #expect(automatic.launchOptionChanges.isEmpty)
    }

    @Test(arguments: GameDefinition.all.map(\.id), [RuntimeBackend.dxmt, .d3dmetal])
    func rowsFollowEditionDirectXAndCapabilities(game: String, backend: RuntimeBackend) throws {
        let recipe = try #require(Recipes.recipe(for: game))
        let family = try #require(GameDefinition.find(game)?.family)
        for directX12 in [false, true] {
            var settings = LaunchSettings.defaults(for: game)
            settings.backend = backend
            settings.directX12 = directX12
            let rows = LaunchOptions.rows(recipe: recipe, settings: settings)
            let dx12 = backend == .d3dmetal && directX12 && recipe.supportsDirectX12
            #expect(rows.contains { $0.row == .fsr } == (dx12 && family == .zzz))
            #expect(rows.contains { $0.row == .timeoutFix } == (family == .genshin || family == .zzz))
            #expect(rows.contains { $0.row == .metal4 } == dx12)
            #expect(rows.contains { $0.row == .rayTracing } == dx12)
            #expect(rows.contains { $0.row == .metalFX } == (backend == .d3dmetal))
            #expect(rows.contains { $0.row == .sync && $0.needsNewerRuntime } == (backend == .d3dmetal))
            #expect(rows.allSatisfy { $0.choices.first == "automatic" })
        }
    }

    @Test func missingCapabilityAndUnknownChoiceStayInert() throws {
        let options = LaunchOptions(d3dmetal: ["sync": "off", "metal4": "off", "metalFX": "off", "rayTracing": "off", "avx": "future"])
        let value = try resolve(backend: .d3dmetal, options: options, capabilities: ["D3DM_ENABLE_METALFX"])
        #expect(value.launchOptionChanges.map(\.name) == ["D3DM_ENABLE_METALFX"])
        #expect(value.environment["WINEMSYNC"] == nil)
        #expect(value.environment["ROSETTA_ADVERTISE_AVX"] == nil)
    }

    @Test func capabilityFileMustAdvertiseExactVersionAndNames() throws {
        let temp = try TempDir()
        let fs = try ContainedFileSystem(root: temp.url)
        let path = try SafeRelativePath("share/macgacha/launch-options.json")
        #expect(LaunchOptions.runtimeVariables(at: temp.url).isEmpty)
        try fs.writeAtomically(Data(#"{"schema":1,"variables":["WINEMSYNC","D3DM_MTL4","UNKNOWN","d3dm_support_dxr"]}"#.utf8), to: path)
        #expect(LaunchOptions.runtimeVariables(at: temp.url) == ["WINEMSYNC", "D3DM_MTL4"])
        try fs.writeAtomically(Data(#"{"schema":2,"variables":["WINEMSYNC"]}"#.utf8), to: path)
        #expect(LaunchOptions.runtimeVariables(at: temp.url).isEmpty)
    }

    @Test func configurationMergesDefaultsRowsAndLastUserEntryByKey() throws {
        let options = LaunchOptions(dxmt: ["gpu": "amd", "nanFix": "on", "fmaFix": "on"], variables:
            "dxmt_config=d3d11.defuseFma=false;d3d11.preferredMaxFrameRate=144;example=first\nDXMT_CONFIG=example=last")
        let launch = try resolve("starrail", backend: .dxmt, options: options, frameLimit: 60)
        let config = try #require(launch.environment["DXMT_CONFIG"].flatMap(DXMTLaunchConfig.init))
        #expect(config["d3d11.preferredMaxFrameRate"] == "144")
        #expect(config["d3d11.sampleNaNToZero"] == "true")
        #expect(config["d3d11.defuseFma"] == "false")
        #expect(config["dxgi.customDeviceId"] == "7340")
        #expect(config["example"] == "last")
        #expect(launch.environment["DXMT_ENABLE_NVEXT"] == nil)
        #expect(launch.launchOptionChanges.contains(LaunchOptionChange(name: "DXMT_ENABLE_NVEXT", value: nil, replaced: "1")))
        #expect(launch.preparation.nvidiaKeys)
        #expect(launch.preparation.dxmtExtras.contains("nvngx.dll"))
        #expect(launch.frameLimit == .backend(144))
    }

    @Test func frameLimitFollowsTheLastEffectiveAssignment() throws {
        let dxmt = try resolve(backend: .dxmt, options: LaunchOptions(variables:
            "DXMT_CONFIG=d3d11.preferredMaxFrameRate=old\n" + #"dxmt_config=d3d11.preferredMaxFrameRate="144""#))
        #expect(dxmt.frameLimit == .backend(144))
        let metal = try resolve(backend: .d3dmetal, options: LaunchOptions(variables: "D3DM_MAX_FPS=old\nd3dm_max_fps=144"))
        #expect(metal.frameLimit == .backend(144))
    }

    @Test func mergedConfigurationCannotExceed259Bytes() throws {
        let defaults = "d3d11.preferredMaxFrameRate=60;"
        let text = "example=" + String(repeating: "a", count: 259 - defaults.utf8.count - 8)
        let options = LaunchOptions(variables: "DXMT_CONFIG=" + text)
        let value = try resolve(backend: .dxmt, options: options, frameLimit: 60)
        #expect(value.environment["DXMT_CONFIG"] == defaults + text)
        let overflow = try resolve(backend: .dxmt, options: LaunchOptions(dxmt: ["shaderCache": "off"],
            arguments: "-label overflow", variables: options.variables + "b\nWINE_TEST=survives"), frameLimit: 60)
        #expect(overflow.environment["DXMT_CONFIG"] == "d3d11.preferredMaxFrameRate=60")
        #expect(overflow.environment["DXMT_SHADER_CACHE"] == "0")
        #expect(overflow.environment["WINE_TEST"] == "survives")
        #expect(overflow.arguments.suffix(2) == ["-label", "overflow"])

    }

    @Test(arguments: [
        ("wInEmSyNc", RuntimeBackend.dxmt), ("wInEmSyNc", .d3dmetal), ("wInE_eNaBlE_tImEoUt_FiX", .dxmt),
        ("wInE_eNaBlE_tImEoUt_FiX", .d3dmetal), ("d3Dm_MtL4", .d3dmetal), ("d3Dm_eNaBlE_mEtAlFx", .d3dmetal),
        ("d3Dm_sUpPoRt_dXr", .d3dmetal), ("dXmT_mEtAlFx_sPaTiAl_sWaPcHaIn", .dxmt),
        ("dXmT_eNaBlE_nVeXt", .dxmt), ("dXmT_sHaDeR_cAcHe", .dxmt)
    ])
    func rowOwnershipIsCaseInsensitive(name: String, backend: RuntimeBackend) throws {
        let launch = try resolve(backend: backend, options: LaunchOptions(variables: "\(name)=not-applied\nWINE_TEST=applied"))
        #expect(launch.environment[name.uppercased()] != "not-applied")
        #expect(launch.environment["WINE_TEST"] == "applied")

    }

    @Test func savedTextRemainsUsableAcrossBackendAndFrameLimitChanges() throws {
        let temp = try TempDir()
        let store = LaunchOptionsStore(paths: AppPaths(root: temp.url))
        let config = "example=" + String(repeating: "a", count: 240)
        let written = LaunchOptions(d3dmetal: ["avx": "on"], dxmt: ["shaderCache": "off"],
            arguments: "-popupwindow", variables: "DXMT_CONFIG=\(config)\nD3DM_MAX_FPS=144\nWINE_TEST=ok")
        try store.save(written, for: "zzz")
        let options = try store.load("zzz")
        let metal = try resolve(backend: .d3dmetal, options: options)
        #expect(metal.environment["DXMT_CONFIG"] == nil)
        #expect(metal.environment["D3DM_MAX_FPS"] == "144")
        #expect(metal.environment["ROSETTA_ADVERTISE_AVX"] == "1")
        let uncapped = try resolve(backend: .dxmt, options: options)
        #expect(uncapped.environment["DXMT_CONFIG"] == config)
        #expect(uncapped.environment["D3DM_MAX_FPS"] == nil)
        let capped = try resolve(backend: .dxmt, options: options, frameLimit: 60)
        #expect(capped.environment["DXMT_CONFIG"] == "d3d11.preferredMaxFrameRate=60")
        #expect(capped.environment["DXMT_SHADER_CACHE"] == "0")
        #expect(capped.environment["WINE_TEST"] == "ok")
        #expect(capped.arguments.last == "-popupwindow")
        let display = ConnectedDisplay(id: "screen", name: "Screen", isMain: true, refreshHz: 144)
        let leftToGame = try resolve(backend: .dxmt, options: options, frameLimit: 60, displays: [display])
        #expect(leftToGame.environment["DXMT_CONFIG"] == config)
        #expect(try store.load("zzz") == written)
    }

    @Test(arguments: ["-1", "1.5", "NaN", "2147483648"], [RuntimeBackend.dxmt, .d3dmetal])
    func unusableFrameOverrideSkipsOnlyItsLine(value: String, backend: RuntimeBackend) throws {
        let assignment = backend == .dxmt ? "DXMT_CONFIG=d3d11.preferredMaxFrameRate=\(value);example=skipped" : "D3DM_MAX_FPS=\(value)"
        let resolved = try resolve(backend: backend, options: LaunchOptions(variables: assignment + "\nWINE_TEST=ok"), frameLimit: 60)
        #expect(resolved.frameLimit == .backend(60))
        #expect(resolved.environment["WINE_TEST"] == "ok")
        #expect(resolved.environment["DXMT_CONFIG"]?.contains("example") != true)
    }

    @Test func oversizedOrMalformedConfigDoesNotUndoEarlierLines() throws {
        let tooLong = "DXMT_CONFIG=example=" + String(repeating: "a", count: 240)
        let options = LaunchOptions(variables: [
            "DXMT_CONFIG=kept=true",
            tooLong + ";d3d11.preferredMaxFrameRate=40.5",
            tooLong + ";d3d11.preferredMaxFrameRate=40",
            "WINE_TEST=ok",
        ].joined(separator: "\n"))
        let resolved = try resolve(backend: .dxmt, options: options, frameLimit: 60)
        #expect(resolved.environment["DXMT_CONFIG"] == "d3d11.preferredMaxFrameRate=60;kept=true")
        #expect(resolved.frameLimit == .backend(60))
        #expect(resolved.environment["WINE_TEST"] == "ok")
        #expect(resolved.launchOptionSkips.map(\.reason) == [.syntax, .configTooLong])
    }

    @Test(arguments: [RuntimeBackend.dxmt, .d3dmetal])
    func timeoutFixOffRetainsTheExplicitBaseValue(backend: RuntimeBackend) throws {
        let value = try resolve("genshin", backend: backend, options: LaunchOptions(), compatibilityPatches: false)
        #expect(value.environment["WINE_ENABLE_TIMEOUT_FIX"] == "0")
        var options = LaunchOptions()
        options.setChoice("off", for: .timeoutFix, backend: backend)
        let alreadyOff = try resolve("genshin", backend: backend, options: options, compatibilityPatches: false)
        #expect(alreadyOff.launchOptionChanges.isEmpty)
    }

    @Test func optionsReachJadeiteAndTheInjectorAndOverrideFrameNotes() throws {
        let starRail = try resolve("starrail", backend: .d3dmetal, options: LaunchOptions(arguments: #"-label "two words""#))
        #expect(Array(starRail.arguments.dropFirst(2)) == ["--", "-label", "two words"])
        #expect(starRail.launchOptionChanges.first?.name == "arguments")

        let options = LaunchOptions(d3dmetal: ["avx": "on"], variables: "d3dm_max_fps=144\nWine_test=1")
        let value = try resolve("genshin", backend: .d3dmetal, options: options, frameLimit: 60, unlock: true)
        #expect(value.frameLimit == .backend(144))
        #expect(value.fpsInjector?.environment == value.environment)
        #expect(value.environment["WINE_TEST"] == "1")
        #expect(value.launchOptionChanges.contains(LaunchOptionChange(name: "D3DM_MAX_FPS", value: "144", replaced: "60")))
        let zero = try resolve("genshin", backend: .d3dmetal, options: LaunchOptions(variables: "D3DM_MAX_FPS=0"), frameLimit: 60)
        #expect(zero.frameLimit == .off)
    }

    private func resolve(_ game: String = "zzz", backend: RuntimeBackend, options: LaunchOptions, frameLimit: Int? = nil,
        capabilities: Set<String> = capabilities, unlock: Bool = false, displays: [ConnectedDisplay] = [],
        compatibilityPatches: Bool = true) throws -> ResolvedLaunch {
        var settings = LaunchSettings.defaults(for: game)
        settings.backend = backend
        settings.directX12 = true
        settings.frameLimit = frameLimit
        settings.unlockFPS = unlock
        settings.compatibilityPatches = compatibilityPatches
        return try LaunchResolver.resolve(recipe: #require(Recipes.recipe(for: game)), settings: settings,
            installRoot: URL(fileURLWithPath: "/Test/Game"), prefix: URL(fileURLWithPath: "/Test/Prefix"),
            wineBinary: URL(fileURLWithPath: "/Test/Wine/bin/wine"), proxyPort: 0,
            componentRoots: [.jadeite: URL(fileURLWithPath: "/Test/Jadeite"), .steamShim: URL(fileURLWithPath: "/Test/Steam"),
                .genshinFps: URL(fileURLWithPath: "/Test/FPS")],
            baseEnvironment: [:], displays: displays, genshinFpsRiskAcknowledged: true, launchOptions: options, launchOptionRuntimeVariables: capabilities)
    }
}
