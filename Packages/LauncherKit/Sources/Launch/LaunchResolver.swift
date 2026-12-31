// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore
import RuntimeManager

public struct LaunchComponentCopy: Equatable, Sendable {
    public let root: URL
    public let source: SafeRelativePath
    public let toSystem32: String
}

public struct ResolvedFpsInjector: Equatable, Sendable {
    public let executable: URL
    public let arguments: [String]
    public let environment: [String: String]
    public let currentDirectory: URL
}

enum ResolvedFrameLimit: Equatable, Sendable {
    case off
    case backend(Int)
    case game(limit: Int, refreshHz: Int)

    init(limit: Int?, refreshHz: Double?) {
        guard let limit else { self = .off; return }
        if let refreshHz, !FrameLimitPolicy.backendCapApplies(limit: limit, refreshHz: refreshHz),
            let roundedHz = Int(exactly: refreshHz.rounded()) {
            self = .game(limit: limit, refreshHz: roundedHz)
        } else { self = .backend(limit) }
    }

    var backendLimit: Int? {
        if case .backend(let limit) = self { limit } else { nil }
    }
}

public struct ResolvedLaunch: Equatable, Sendable {
    public let executable: URL
    public let arguments: [String]
    public let environment: [String: String]
    public let currentDirectory: URL
    public let hidden: [SafeRelativePath]
    public let copyIfPresent: [(source: SafeRelativePath, toSystem32: String)]
    public let blockedHosts: [String]
    public let preparation: PreparationRequest

    func filesToHide(after outcome: PreparationOutcome) -> [SafeRelativePath] {
        guard preparation.petitPlanetBrowser == .preferNative, outcome.nativeBrowserVulkan else { return hidden }
        return hidden.filter { $0 != PetitPlanetBrowser.loader }
    }

    public let requiredComponents: [ComponentKind]
    public let componentCopies: [LaunchComponentCopy]
    public let displayFallback: Bool
    public let fpsInjector: ResolvedFpsInjector?
    let frameLimit: ResolvedFrameLimit
    public let launchOptionChanges: [LaunchOptionChange]
    let launchOptionSkips: [LaunchOptionSkip]

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.executable == rhs.executable && lhs.arguments == rhs.arguments && lhs.environment == rhs.environment
            && lhs.currentDirectory == rhs.currentDirectory && lhs.hidden == rhs.hidden
            && lhs.copyIfPresent.elementsEqual(rhs.copyIfPresent, by: { $0.source == $1.source && $0.toSystem32 == $1.toSystem32 })
            && lhs.blockedHosts == rhs.blockedHosts && lhs.preparation == rhs.preparation && lhs.requiredComponents == rhs.requiredComponents
            && lhs.componentCopies == rhs.componentCopies && lhs.displayFallback == rhs.displayFallback && lhs.fpsInjector == rhs.fpsInjector
            && lhs.frameLimit == rhs.frameLimit && lhs.launchOptionChanges == rhs.launchOptionChanges
            && lhs.launchOptionSkips == rhs.launchOptionSkips
    }
}

public enum LaunchResolver {
    /// Both editions store graphics settings under their own registry key (see `StarRailFrameRate`).
    public static func offersStarRailUnlock(_ game: String) -> Bool { GameDefinition.find(game)?.family == .starrail }

    public static func offersSurroundSound(_ game: String, backend: RuntimeBackend, runtimeBundleID: String?,
        operatingSystemVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion) -> Bool {
        SurroundAudio.isSupported(on: operatingSystemVersion)
            && SurroundAudio.applies(game: game, backend: backend, bundleID: runtimeBundleID)
    }

    /// Shared with setup availability; checking requirements never needs component files.
    public static func requiredComponents(recipe: LaunchRecipe, settings: LaunchSettings, runtimeBundleID: String?,
        operatingSystemVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion) -> [ComponentKind] {
        var required: [ComponentKind] = []
        if settings.compatibilityPatches {
            switch recipe.wrapper { case .none: break; case .jadeite: required.append(.jadeite); case .steamShim: required.append(.steamShim) }
        }
        if Crypt32Fix.applies(game: recipe.game, backend: settings.backend, bundleID: runtimeBundleID) { required.append(.crypt32Fix) }
        if settings.surroundSound && offersSurroundSound(recipe.game, backend: settings.backend, runtimeBundleID: runtimeBundleID,
            operatingSystemVersion: operatingSystemVersion) {
            required.append(.surroundAudio)
        }
        if settings.unlockFPS && GenshinFps.applies(to: recipe.game) { required.append(.genshinFps) }
        if RosettaCodeRegions.needsD3DMetalLibrary(game: recipe.game, backend: settings.backend) { required.append(.d3dmetal) }
        return required
    }
    public static func resolve(recipe: LaunchRecipe, settings: LaunchSettings, installRoot: URL, prefix: URL,
        wineBinary: URL, proxyPort: UInt16, componentRoots: [ComponentKind: URL], baseEnvironment: [String: String],
        runtimeBundleID: String? = nil, displays: [ConnectedDisplay] = [],
        gameModeRuntime: GameModeRuntime? = nil, gameModeEnabled: Bool = true, supportsSystemSpatial: Bool = false,
        genshinFpsRiskAcknowledged: Bool = false,
        operatingSystemVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion,
        launchOptions: LaunchOptions? = nil, launchOptionRuntimeVariables: Set<String> = []) throws -> ResolvedLaunch {
        guard Recipes.recipe(for: recipe.game) != nil else { throw LauncherError.io("Unknown launch game: \(recipe.game)") }
        try settings.validate(for: recipe.game)
        let profile = try settings.requireProfile()
        for url in [installRoot, prefix, wineBinary] { try validateLocalURL(url) }

        let requiredComponents = requiredComponents(recipe: recipe, settings: settings, runtimeBundleID: runtimeBundleID,
            operatingSystemVersion: operatingSystemVersion)
        let module = componentRoots[.surroundAudio].map { SurroundAudio.modulePath.resolved(against: $0) }
        let surroundActive = requiredComponents.contains(.surroundAudio) && module != nil && gameModeRuntime?.gameID == recipe.game && gameModeRuntime?.surroundModule == module
        let canUseHelper = gameModeRuntime?.surroundModule == nil || SurroundAudio.isSupported(on: operatingSystemVersion)
        let helper = canUseHelper && (gameModeEnabled || surroundActive) ? gameModeRuntime : nil
        if let helper {
            guard helper.gameID == recipe.game, helper.runtimeProfileID == nil || helper.runtimeProfileID == runtimeBundleID else {
                throw LauncherError.io("Game Mode compatibility profile does not match the selected runtime")
            }
            try validateLocalURL(helper.wineBinary)
            try validateLocalURL(helper.wineserver)
        }
        let gamePath = WinePath.windowsPath(for: recipe.executable.resolved(against: installRoot))
        var arguments = [gamePath]
        for kind in requiredComponents { _ = try requiredRoot(kind, in: componentRoots) }
        var componentCopies: [LaunchComponentCopy] = []
        var steamShim: URL?
        if settings.compatibilityPatches {
            switch recipe.wrapper {
            case .none: break
            case .jadeite:
                let root = try requiredRoot(.jadeite, in: componentRoots)
                arguments.insert(WinePath.windowsPath(for: root.appendingPathComponent("jadeite.exe")), at: 0)
            case .steamShim:
                steamShim = try requiredRoot(.steamShim, in: componentRoots)
                arguments.insert(#"C:\windows\system32\steam.exe"#, at: 0)
            }
        }
        let display = ConnectedDisplay.selection(in: displays, for: settings.display)
        if let display {
            arguments.append(contentsOf: ["-monitor", String(display.index + 1)])
        }
        var frameLimit = ResolvedFrameLimit(limit: settings.frameLimit, refreshHz: display.flatMap { displays[$0.index].refreshHz })
        if recipe.supportsDirectX12 && settings.directX12 && settings.backend == .d3dmetal {
            arguments.append("-use-d3d12")
        }

        let basics: Set<String> = ["HOME", "USER", "LOGNAME", "TMPDIR", "LANG"]
        var environment = baseEnvironment.filter { basics.contains($0.key) || $0.key.hasPrefix("LC_") }
        environment["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        environment["WINEPREFIX"] = prefix.path
        if settings.metalHUD {
            environment["MTL_HUD_ENABLED"] = "1"
            environment["MTL_HUD_ELEMENTS"] = settings.metalHUDContents.elementString(custom: settings.metalHUDElements)
            if settings.metalHUDPosition != .topRight {
                environment["MTL_HUD_ALIGNMENT"] = settings.metalHUDPosition.rawValue
            }
            environment["MTL_HUD_SCALE"] = settings.metalHUDSize.scaleString
        }
        if let helper {
            environment["WINELOADER"] = helper.loader.path
            // ntdll's default server search derives bin from lib, whereas this
            // application uses MacOS. Keep child/server routes in the same mirror.
            environment["WINESERVER"] = helper.wineserver.path
        }
        environment["WINEDLLOVERRIDES"] = ""
        if requiredComponents.contains(.d3dmetal) {
            environment[RosettaCodeRegions.variable] = RosettaCodeRegions.libraryPath
                .resolved(against: try requiredRoot(.d3dmetal, in: componentRoots)).path
        }
        if requiredComponents.contains(.crypt32Fix) {
            environment["WINEDLLOVERRIDES"] = "crypt32=n,b"
            componentCopies.append(LaunchComponentCopy(root: try requiredRoot(.crypt32Fix, in: componentRoots),
                source: try SafeRelativePath("x86_64-windows/crypt32.dll"), toSystem32: "crypt32.dll"))
        }
        if surroundActive {
            let system = settings.surroundSystemSpatial && supportsSystemSpatial && runtimeBundleID == SurroundAudio.wine1122BundleID
            environment["MACGACHA_SURROUND"] = system ? "system" : "1"
            let automaticReduction = gameModeEnabled
            let overrides = settings.surroundFocusedLeadMs != nil || settings.surroundUnfocusedLeadMs != nil
            if system && settings.surroundLowLatency && (automaticReduction || overrides) {
                if !automaticReduction && settings.surroundFocusedLeadMs == nil {
                    environment["MACGACHA_SURROUND_SAFE_FOCUSED"] = "1"
                }
                environment["MACGACHA_SURROUND_LOW_LATENCY"] = "1"
                environment["MACGACHA_SURROUND_LEAD_FOCUSED_MS"] = settings.surroundFocusedLeadMs.map(String.init)
                environment["MACGACHA_SURROUND_LEAD_UNFOCUSED_MS"] = settings.surroundUnfocusedLeadMs.map(String.init)
            }
        }
        environment["WINEDEBUG"] = "fixme-all"
        let proxy = "http://127.0.0.1:\(proxyPort)"
        for key in ["HTTP_PROXY", "HTTPS_PROXY", "http_proxy", "https_proxy"] { environment[key] = proxy }
        let definition = GameDefinition.find(recipe.game)
        let dxmt = settings.backend == .dxmt, starRail = definition?.family == .starrail
        let defaults = optionEnvironment(recipe: recipe, settings: settings, frameLimit: frameLimit)
        let nvidia = dxmt && starRail
        var launchOptionChanges: [LaunchOptionChange] = []
        var launchOptionSkips: [LaunchOptionSkip] = []
        if let launchOptions {
            let result = LaunchOptionResolution(launchOptions, recipe: recipe, settings: settings,
                runtimeVariables: launchOptionRuntimeVariables, defaults: defaults, frameLimit: frameLimit)
            environment.merge(result.environment) { _, override in override }
            arguments.append(contentsOf: result.arguments)
            frameLimit = result.frameLimit
            launchOptionChanges = result.changes
            launchOptionSkips = result.skips
        } else { environment.merge(defaults) { _, value in value } }
        if settings.compatibilityPatches, case .jadeite = recipe.wrapper, arguments.count > 2 {
            // Jadeite reserves argv[2] for a launcher. "--" selects explorer.exe
            // and forwards the remaining arguments to the game's command line.
            arguments.insert("--", at: 2)
        }
        let executable = helper?.wineBinary ?? wineBinary
        let fpsInjector: ResolvedFpsInjector?
        if settings.unlockFPS, GenshinFps.applies(to: recipe.game), genshinFpsRiskAcknowledged {
            let root = try requiredRoot(.genshinFps, in: componentRoots)
            fpsInjector = ResolvedFpsInjector(executable: executable,
                arguments: [WinePath.windowsPath(for: GenshinFps.injectorPath.resolved(against: root)), "--target", String(settings.unlockTarget)],
                environment: environment, currentDirectory: root)
        } else { fpsInjector = nil }
        return ResolvedLaunch(executable: executable, arguments: arguments, environment: environment,
            currentDirectory: installRoot, hidden: settings.compatibilityPatches ? recipe.hidden : [],
            copyIfPresent: settings.compatibilityPatches ? recipe.copyIfPresent : [],
            blockedHosts: settings.compatibilityPatches ? recipe.blockedHosts : [],
            preparation: PreparationRequest(retina: settings.retina, steamShim: steamShim,
                dxmtExtras: dxmt ? (["winemetal.dll"] + (nvidia ? ["nvngx.dll"] : [])) : [], nvidiaKeys: nvidia,
                crypt32Native: requiredComponents.contains(.crypt32Fix),
                starRailFrameRate: offersStarRailUnlock(recipe.game) ? (settings.unlockFPS ? .unlock120 : .restore) : nil,
                starRailRegion: starRail ? (definition?.region ?? .global) : .global,
                windowsVersion: definition.flatMap { [.genshin, .zzz, .honkaiImpact, .petitPlanet].contains($0.family) ? .win11 : nil },
                webViewRenderReset: definition.flatMap { $0.family == .zzz && $0.region == .mainlandChina ? $0.region : nil },
                petitPlanetBrowser: definition?.family == .petitPlanet
                    ? PetitPlanetBrowser.policy(patches: settings.compatibilityPatches, profile: runtimeBundleID) : .unchanged,
                wpfSoftwareRendering: definition?.family == .genshin,
                gameData: definition.map {
                    GameDataTransferRequest(gameID: profile.prefixNamespace(for: $0.id), product: $0.unityLogProductName, installRoot: installRoot,
                        albumDataDirectory: $0.family == .petitPlanet ? "PetitPlanet_Data/Persistent/PhData" : nil)
                }),
            requiredComponents: requiredComponents, componentCopies: componentCopies, displayFallback: display?.isFallback ?? false,
            fpsInjector: fpsInjector, frameLimit: frameLimit, launchOptionChanges: launchOptionChanges, launchOptionSkips: launchOptionSkips)
    }

    /// UI preview shares the final command's line-by-line validation.
    public static func launchOptionProblems(_ options: LaunchOptions, recipe: LaunchRecipe, settings: LaunchSettings,
        displays: [ConnectedDisplay] = [], runtimeVariables: Set<String> = []) -> (arguments: LaunchOptionProblem?, variables: LaunchOptionProblem?) {
        let result = previewOptions(options, recipe: recipe, settings: settings, displays: displays, runtimeVariables: runtimeVariables)
        return (result.argumentProblem, result.variableProblem)
    }

    public static func launchOptionChanges(_ options: LaunchOptions, recipe: LaunchRecipe, settings: LaunchSettings,
        displays: [ConnectedDisplay] = [], runtimeVariables: Set<String> = []) -> [LaunchOptionChange] {
        previewOptions(options, recipe: recipe, settings: settings, displays: displays, runtimeVariables: runtimeVariables).changes
    }

    private static func previewOptions(_ options: LaunchOptions, recipe: LaunchRecipe, settings: LaunchSettings,
        displays: [ConnectedDisplay], runtimeVariables: Set<String>) -> LaunchOptionResolution {
        let display = ConnectedDisplay.selection(in: displays, for: settings.display)
        let frameLimit = ResolvedFrameLimit(limit: settings.frameLimit, refreshHz: display.flatMap { displays[$0.index].refreshHz })
        return LaunchOptionResolution(options, recipe: recipe, settings: settings, runtimeVariables: runtimeVariables,
            defaults: optionEnvironment(recipe: recipe, settings: settings, frameLimit: frameLimit), frameLimit: frameLimit)
    }

    private static func optionEnvironment(recipe: LaunchRecipe, settings: LaunchSettings, frameLimit: ResolvedFrameLimit) -> [String: String] {
        var environment: [String: String] = [:]
        if recipe.timeoutFix { environment["WINE_ENABLE_TIMEOUT_FIX"] = settings.compatibilityPatches ? "1" : "0" }

        let family = GameDefinition.find(recipe.game)?.family
        switch settings.backend {
        case .d3dmetal:
            environment["WINEESYNC"] = "1"
            if family == .petitPlanet {
                environment["MACGACHA_D3DMETAL_NATIVE_DISPLAY_ROUTING"] = "1"
            }
            if let limit = frameLimit.backendLimit { environment["D3DM_MAX_FPS"] = String(limit) }
        case .dxmt:
            environment["WINEMSYNC"] = "1"
            environment["GST_PLUGIN_FEATURE_RANK"] = "atdec:MAX,avdec_h264:MAX"
            var config: [String] = []
            if let limit = frameLimit.backendLimit { config.append("d3d11.preferredMaxFrameRate=\(limit)") }
            if family == .starrail {
                config.append(contentsOf: ["dxgi.customVendorId=10de", "dxgi.customDeviceId=2684"])
                environment["DXMT_ENABLE_NVEXT"] = "1"
            }
            if !config.isEmpty { environment["DXMT_CONFIG"] = config.joined(separator: ";") }
        }
        return environment
    }

    private static func requiredRoot(_ kind: ComponentKind, in roots: [ComponentKind: URL]) throws -> URL {
        guard let root = roots[kind] else { throw LauncherError.io("Missing required component: \(kind.rawValue)") }
        try validateLocalURL(root)
        return root
    }

    private static func validateLocalURL(_ url: URL) throws {
        guard url.isFileURL, url.path.hasPrefix("/"), !url.path.utf8.contains(0),
            url.host == nil || url.host == "" || url.host == "localhost" else { throw LauncherError.unsafePath(url.absoluteString) }
    }
}
