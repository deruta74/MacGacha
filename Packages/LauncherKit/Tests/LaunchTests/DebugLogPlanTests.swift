// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import Launch
import LauncherCore
import RuntimeManager
import Testing

@Suite struct DebugLogPlanTests {
    private static let standard = "fixme-all,+timestamp,+pid,err+all,+seh,+loaddll,+process"

    @Test func disabledHasNoPlanEvenWithLowSpace() {
        #expect(DebugLogPlan(settings: DebugModeSettings(), lowSpace: false) == nil)
        #expect(DebugLogPlan(settings: DebugModeSettings(), lowSpace: true) == nil)
    }

    @Test(arguments: [
        (DebugModeSettings.Profile.standard, standard),
        (.graphics, standard + ",warn+d3d,warn+dxgi,warn+macdrv"),
        (.sound, standard + ",+mmdevapi,+coreaudio"),
        (.login, standard + ",+module,+ntoskrnl,+service,+wininet"),
        (.network, standard + ",+winsock,+winhttp,+wininet"),
        (.custom, "fixme-all,+timestamp,+pid,+dinput,+rawinput,+xinput,+winsock,+winhttp,+wininet,+module,+ntoskrnl,+service,+relay")
    ])
    func profileChannels(profile: DebugModeSettings.Profile, expected: String) throws {
        let settings = DebugModeSettings(enabled: true, profile: profile,
            topics: [.services, .input, .network], extraChannels: "+wininet,+relay,+relay")
        let plan = try #require(DebugLogPlan(settings: settings, lowSpace: false))
        let original = try resolve()
        let result = plan.apply(to: original, backend: .d3dmetal, dxmtLogDirectory: nil)
        var environment = original.environment
        environment["WINEDEBUG"] = expected
        if profile == .graphics {
            environment["MTL_HUD_ENABLED"] = "1"
            environment["MTL_HUD_LOG_ENABLED"] = "1"
        }
        #expect(result.environment == environment)
    }

    @Test func lowSpaceDiscardsCustomTopicsAndChannels() throws {
        let settings = DebugModeSettings(enabled: true, profile: .custom, topics: [.graphics, .metalHUD], extraChannels: "+relay")
        let plan = try #require(DebugLogPlan(settings: settings, lowSpace: true))
        let original = try resolve(backend: .dxmt)
        let result = plan.apply(to: original, backend: .dxmt, dxmtLogDirectory: URL(fileURLWithPath: "/logs/dxmt"))
        var environment = original.environment
        environment["WINEDEBUG"] = Self.standard
        #expect(plan.topics == [.errors, .libraries, .processes])
        #expect(result.environment == environment)
    }

    @Test func invalidExtraChannelsAreIgnored() throws {
        let settings = DebugModeSettings(enabled: true, profile: .custom, topics: [.errors], extraChannels: "+relay, bad")
        let plan = try #require(DebugLogPlan(settings: settings, lowSpace: false))
        let result = plan.apply(to: try resolve(), backend: .d3dmetal, dxmtLogDirectory: nil)
        #expect(result.environment["WINEDEBUG"] == "fixme-all,+timestamp,+pid,err+all,+seh")
    }

    @Test(arguments: [RuntimeBackend.dxmt, .d3dmetal])
    func graphicsPreservesHUDLayoutAndScopesDXMTVariables(backend: RuntimeBackend) throws {
        let settings = DebugModeSettings(enabled: true, profile: .graphics)
        let plan = try #require(DebugLogPlan(settings: settings, lowSpace: false))
        let original = try resolve(backend: backend, hud: true)
        let result = plan.apply(to: original, backend: backend,
            dxmtLogDirectory: URL(fileURLWithPath: "/My Logs/dxmt", isDirectory: true))
        var expected = original.environment
        expected["WINEDEBUG"] = Self.standard + ",warn+d3d,warn+dxgi,warn+macdrv"
        expected["MTL_HUD_LOG_ENABLED"] = "1"
        if backend == .dxmt {
            expected["DXMT_LOG_LEVEL"] = "debug"
            expected["DXMT_LOG_PATH"] = #"Z:\My Logs\dxmt"#
        }
        #expect(result.environment == expected)
    }

    @Test func DXMTFallsBackToConsoleWhenTheFilenameWouldExceedWin32Limit() throws {
        let plan = try #require(DebugLogPlan(settings: DebugModeSettings(enabled: true, profile: .graphics), lowSpace: false))
        let directory = URL(fileURLWithPath: "/" + String(repeating: "a", count: 230), isDirectory: true)
        let launch = plan.apply(to: try resolve(backend: .dxmt), backend: .dxmt, dxmtLogDirectory: directory)
        #expect(launch.environment["DXMT_LOG_LEVEL"] == "debug")
        #expect(launch.environment["DXMT_LOG_PATH"] == "none")
    }

    @Test func fpsInjectorReceivesTheSameEnvironment() throws {
        let settings = DebugModeSettings(enabled: true, profile: .graphics)
        let plan = try #require(DebugLogPlan(settings: settings, lowSpace: false))
        let original = try resolve(fps: true)
        let result = plan.apply(to: original, backend: .d3dmetal, dxmtLogDirectory: nil)
        let before = try #require(original.fpsInjector)
        let after = try #require(result.fpsInjector)
        #expect(after.environment == result.environment)
        #expect(after.executable == before.executable)
        #expect(after.arguments == before.arguments)
        #expect(after.currentDirectory == before.currentDirectory)
        #expect(result.arguments == original.arguments)
        #expect(result.preparation == original.preparation)
    }

    private func resolve(backend: RuntimeBackend = .d3dmetal, hud: Bool = false, fps: Bool = false) throws -> ResolvedLaunch {
        var settings = LaunchSettings.defaults(for: "genshin")
        settings.backend = backend
        settings.compatibilityPatches = false
        settings.unlockFPS = fps
        settings.metalHUD = hud
        settings.metalHUDPosition = .bottomLeft
        settings.metalHUDSize = .small
        settings.metalHUDContents = .fpsOnly
        return try LaunchResolver.resolve(recipe: #require(Recipes.recipe(for: "genshin")), settings: settings,
            installRoot: URL(fileURLWithPath: "/Game"), prefix: URL(fileURLWithPath: "/Prefix"),
            wineBinary: URL(fileURLWithPath: "/Wine/bin/wine"), proxyPort: 12345,
            componentRoots: [.genshinFps: URL(fileURLWithPath: "/FPS")], baseEnvironment: ["HOME": "/Example"],
            genshinFpsRiskAcknowledged: fps)
    }
}
