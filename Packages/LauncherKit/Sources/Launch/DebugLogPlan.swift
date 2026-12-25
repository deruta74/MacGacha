// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore
import RuntimeManager

package struct DebugLogPlan {
    package let topics: Set<DebugModeSettings.Topic>
    let limitsRepeatedWineLines: Bool
    private let wineDebug: String

    package init?(settings: DebugModeSettings, lowSpace: Bool) {
        guard settings.enabled else { return nil }
        topics = lowSpace ? DebugModeSettings().activeTopics : settings.activeTopics
        var channels = ["fixme-all", "+timestamp", "+pid"]
        for topic in DebugModeSettings.Topic.allCases where topics.contains(topic) {
            channels.append(contentsOf: Self.channels(for: topic))
        }
        let hasExtraChannels = !lowSpace && settings.profile == .custom && !settings.extraChannels.isEmpty
            && DebugModeSettings.validChannels(settings.extraChannels)
        limitsRepeatedWineLines = !hasExtraChannels
        if hasExtraChannels {
            channels.append(contentsOf: settings.extraChannels.split(separator: ",").map(String.init))
        }
        var seen: Set<String> = []
        wineDebug = channels.filter { seen.insert($0).inserted }.joined(separator: ",")
    }

    package func apply(to launch: ResolvedLaunch, backend: RuntimeBackend) -> ResolvedLaunch {
        var environment = launch.environment
        environment["WINEDEBUG"] = wineDebug
        if topics.contains(.metalHUD) {
            environment["MTL_HUD_LOG_ENABLED"] = "1"
            environment["MTL_HUD_ENABLED"] = environment["MTL_HUD_ENABLED"] ?? "1"
        }
        if backend == .dxmt, topics.contains(.graphics) {
            environment["DXMT_LOG_LEVEL"] = "debug"
            environment["DXMT_LOG_PATH"] = "none"
        }
        let injector = launch.fpsInjector.map {
            ResolvedFpsInjector(executable: $0.executable, arguments: $0.arguments,
                environment: environment, currentDirectory: $0.currentDirectory)
        }
        return ResolvedLaunch(executable: launch.executable, arguments: launch.arguments, environment: environment,
            currentDirectory: launch.currentDirectory, hidden: launch.hidden, copyIfPresent: launch.copyIfPresent,
            blockedHosts: launch.blockedHosts, preparation: launch.preparation, requiredComponents: launch.requiredComponents,
            componentCopies: launch.componentCopies, displayFallback: launch.displayFallback, fpsInjector: injector,
            frameLimit: launch.frameLimit, launchOptionChanges: launch.launchOptionChanges, launchOptionSkips: launch.launchOptionSkips)
    }

    private static func channels(for topic: DebugModeSettings.Topic) -> [String] {
        switch topic {
        case .errors: return ["err+all", "+seh"]
        case .libraries: return ["+loaddll"]
        case .processes: return ["+process"]
        case .graphics: return ["warn+d3d", "warn+dxgi", "warn+macdrv"]
        case .sound: return ["+mmdevapi", "+coreaudio"]
        case .input: return ["+dinput", "+rawinput", "+xinput"]
        case .network: return ["+winsock", "+winhttp", "+wininet"]
        case .services: return ["+module", "+ntoskrnl", "+service", "+wininet"]
        case .metalHUD, .systemLog: return []
        }
    }
}
