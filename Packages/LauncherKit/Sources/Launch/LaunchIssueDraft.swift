// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore
import RuntimeManager

public struct LaunchIssueContext: Sendable {
    public enum Problem: Sendable {
        case failure(LaunchStage, LaunchFailureReason)
        case freeze(FreezeStage)
    }
    public let game: GameDefinition
    public let configuration: LaunchConfiguration?
    public let gameVersion: String?
    public let previous: LaunchConfiguration?
    public let problem: Problem?

    public init(game: GameDefinition, configuration: LaunchConfiguration?, gameVersion: String? = nil,
        previous: LaunchConfiguration? = nil, problem: Problem? = nil) {
        self.game = game
        self.configuration = configuration
        self.gameVersion = gameVersion
        self.previous = previous
        self.problem = problem
    }
}

/// This is the whole export allowlist. Never serialize configuration, view text,
/// logs or errors into a URL. GitHub accepts text inputs and textareas by ID.
/// Its dropdowns require manual selection, so show their exact labels separately.
public struct LaunchIssueDraft: Sendable {
    public struct Field: Identifiable, Sendable {
        public let id: String
        public let label: String
        public let value: String
    }
    public private(set) var fields: [Field] = []
    public private(set) var choices: [Field] = []

    public var text: String {
        (fields + choices).map { "### \($0.label)\n\n\($0.value)" }.joined(separator: "\n\n")
    }

    public var url: URL? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "github.com"
        components.path = "/deruta74/MacGacha/issues/new"
        components.queryItems = [URLQueryItem(name: "template", value: "bug_report.yml")] +
            fields.map { URLQueryItem(name: $0.id, value: $0.value) }
        guard let url = components.url, url.absoluteString.utf8.count < 2_000 else { return nil }
        return url
    }

    public init(hardwareModel: String, chip: String, memoryBytes: UInt64, current: LaunchEnvironment,
        context: LaunchIssueContext? = nil) {
        let configuration = context?.configuration
        let environment = configuration == nil ? current : configuration?.environment
        if let context, let problem = context.problem {
            let name = Self.name(context.game)
            fields.append(Field(id: "title", label: "Title", value: "\(name) \(problem.title)"))
        }
        add("mac", "Mac model", Self.hardware(hardwareModel, chip: chip, memoryBytes: memoryBytes))
        add("macos", "macOS version", Self.os(environment))
        add("version", "MacGacha version", Self.launcher(environment))
        guard let context else { return }
        choices.append(Field(id: "game", label: "Game", value: Self.name(context.game)))
        let tag = Self.version(configuration?.gameBuild ?? context.gameVersion)
        if let server = context.game.honkaiImpactServer {
            add("game-version", "Game version", tag.map { "\($0) (\(server.englishDescription))" } ?? server.englishDescription)
        } else {
            add("game-version", "Game version", tag)
        }
        if let configuration {
            choices.append(Field(id: "backend", label: "Graphics backend", value: Self.backend(configuration)))
            add("wine", "Wine version", Self.wine(configuration))
        }
        if let problem = context.problem {
            choices.append(Field(id: "area", label: "Where does it happen?", value: problem.area))
            add("what", "What happened?", problem.summary)
        }
        if let configuration {
            var lines = [Self.settings(configuration)]
            if let previous = context.previous {
                let facts = [Self.version(previous.gameBuild).map { "game \($0)" },
                    Self.os(previous.environment).map { "macOS \($0)" },
                    Self.launcher(previous.environment).map { "MacGacha \($0)" },
                    Self.backend(previous), Self.wine(previous)].compactMap { $0 }
                lines.append("Last successful launch — " + facts.joined(separator: ", ") + ".")
            }
            add("settings", "Settings you changed", lines.joined(separator: "\n"))
        }
    }

    private mutating func add(_ id: String, _ label: String, _ value: String?) {
        guard let value, !value.isEmpty else { return }
        fields.append(Field(id: id, label: label, value: value))
    }

    static func version(_ value: String?) -> String? {
        guard let value, value.wholeMatch(of: /[0-9]{1,3}(\.[0-9]{1,3}){1,3}/) != nil else { return nil }
        return value
    }

    private static func hardware(_ model: String, chip: String, memoryBytes: UInt64) -> String {
        var parts: [String] = []
        if model.wholeMatch(of: /(?:Mac|MacBookAir|MacBookPro|Macmini|iMac|MacPro)[0-9]{1,2},[0-9]{1,2}/) != nil {
            parts.append(model)
        }
        if chip.wholeMatch(of: /Apple [MA][0-9]{1,2}(?: Pro| Max| Ultra| Fusion)?/) != nil { parts.append(chip) }
        let memory = memoryBytes >> 30
        if (1...4096).contains(memory) { parts.append("\(memory) GB") }
        return parts.joined(separator: ", ")
    }

    private static func os(_ environment: LaunchEnvironment?) -> String? {
        guard let version = version(environment?.macOSVersion) else { return nil }
        guard let build = environment?.macOSBuild, build.wholeMatch(of: /[0-9]{1,3}[A-Z][0-9]{1,5}[a-z]?/) != nil else { return version }
        return "\(version) (\(build))"
    }

    private static func launcher(_ environment: LaunchEnvironment?) -> String? {
        guard let environment, let version = version(environment.appVersion) else { return nil }
        return environment.legacy ? "\(version) (legacy)" : version
    }

    private static func name(_ game: GameDefinition) -> String {
        switch (game.family, game.region) {
        case (.genshin, .global): "Genshin Impact (Global)"
        case (.genshin, .mainlandChina): "原神 (Mainland China)"
        case (.starrail, .global): "Honkai: Star Rail (Global)"
        case (.starrail, .mainlandChina): "崩坏：星穹铁道 (Mainland China)"
        case (.zzz, .global): "Zenless Zone Zero (Global)"
        case (.zzz, .mainlandChina): "绝区零 (Mainland China)"
        case (.honkaiImpact, .global): "Honkai Impact 3rd (Global, any server)"
        case (.honkaiImpact, .mainlandChina): "崩坏3 (Mainland China)"
        case (.petitPlanet, .global): "Petit Planet (Global)"
        case (.petitPlanet, .mainlandChina): "星布谷地 (Mainland China)"
        }
    }

    private static func backend(_ configuration: LaunchConfiguration) -> String {
        configuration.settings.backend == .dxmt ? "DXMT" : "D3DMetal"
    }

    private static func wine(_ configuration: LaunchConfiguration) -> String? {
        let ids = configuration.componentIDs.filter { $0.hasPrefix("wine-") }
        guard ids.count == 1, let id = ids.first else { return nil }
        if let match = id.wholeMatch(of: /wine-([0-9]{1,2}\.[0-9]{1,2})-macgacha-([0-9]{1,3}\.[0-9]{1,3})/) {
            return "MacGacha Wine \(match.1), version \(match.2)"
        }
        if id == "wine-11.0-yaagl" { return "Yaagl Wine 11.0" }
        if id == "wine-11.0-1-crossover" { return "CrossOver Wine 11.0-1" }
        return nil
    }

    /// Emit only recognized component families and strictly numeric versions.
    private static func component(_ id: String) -> String? {
        if let m = id.wholeMatch(of: /(d3dmetal|dxmt|jadeite)-([0-9]{1,3}(?:\.[0-9]{1,3}){1,2}(?:b[0-9]{1,2})?)(?:-macgacha-([0-9]{1,3}(?:\.[0-9]{1,3}){1,2}))?/) {
            let name = switch m.1 {
            case "d3dmetal": "D3DMetal"
            case "dxmt": "DXMT"
            default: "Jadeite"
            }
            return "\(name) \(m.2)" + (m.3.map { " (MacGacha \($0))" } ?? "")
        }
        if let m = id.wholeMatch(of: /(surround-audio-wine|crypt32-fix-wine|steam-shim-proton)-([0-9]{1,2}\.[0-9]{1,2}-[0-9]{1,3})/) {
            let name = switch m.1 {
            case "surround-audio-wine": "Surround"
            case "crypt32-fix-wine": "crypt32 fix"
            default: "Steam shim"
            }
            return "\(name) \(m.2)"
        }
        if let m = id.wholeMatch(of: /genshin-fps-unlock-([0-9]{1,3})/) { return "FPS unlock helper \(m.1)" }
        return nil
    }

    private static func settings(_ configuration: LaunchConfiguration) -> String {
        let settings = configuration.settings
        let ids = Set(configuration.componentIDs + configuration.compatibilityComponentIDs.values)
        var facts = Array(ids.sorted().compactMap(component).prefix(8))
        let graphics = backend(configuration)
        if !facts.contains(where: { $0.hasPrefix(graphics + " ") }) { facts.insert(graphics, at: 0) }
        if let gameMode = configuration.gameModeEnabled { facts.append(gameMode ? "Game Mode on" : "Game Mode off") }
        if settings.surroundSound { facts.append("Surround requested") }
        if settings.retina { facts.append("Retina on") }
        if settings.directX12 { facts.append("DirectX 12 on") }
        if settings.metalHUD { facts.append("Metal HUD on") }
        if settings.compatibilityPatches { facts.append("compatibility patches on") }
        if let limit = settings.frameLimit, (1...999).contains(limit) { facts.append("frame limit \(limit)") }
        if settings.unlockFPS, (1...999).contains(settings.unlockTarget) { facts.append("FPS unlock \(settings.unlockTarget)") }
        return "Launch configuration — " + facts.joined(separator: ", ") + "."
    }
}

private extension LaunchIssueContext.Problem {
    var title: String {
        switch self {
        case .failure(.preflight, _): "failed the pre-launch checks"
        case .failure(.lock, _): "could not reserve the launch session"
        case .failure(.snapshot, _): "failed to save the pre-launch state"
        case .failure(.prepare, _): "failed during launch preparation"
        case .failure(.proxy, _): "failed to set up the session proxy"
        case .failure(.spawn, _): "failed to start the game process"
        case .failure(.watch, _): "reported a game process error"
        case .failure(.restore, _): "failed to restore the session"
        case .failure(.report, _): "failed to record the launch result"
        case .freeze(.login): "freezes at login"
        case .freeze(.worldLoading): "freezes while loading the world"
        case .freeze(.playing): "freezes during gameplay"
        case .freeze(.exit): "freezes on exit"
        }
    }

    var area: String {
        switch self {
        case .failure(.restore, _), .failure(.report, _): "Something else"
        case .failure: "The game doesn't start or closes before its window appears"
        case .freeze(.login): "In the game: login, captcha or network"
        case .freeze: "The game crashes or freezes while playing"
        }
    }

    var summary: String {
        switch self {
        case .freeze: return "The game \(title)."
        case .failure(let stage, let reason):
            let detail = switch reason {
            case .unknown: ""
            case .busy: " The launch slot was busy."
            case .location: " The install location was unavailable."
            case .network: " MacGacha detected a network problem."
            case .process: " The process failed."
            case .rosetta: " Rosetta was unavailable."
            case .runtime: " The runtime was unavailable."
            case .gameFiles: " Game files were missing."
            }
            return "MacGacha reported a failure at the \(stage.rawValue) stage.\(detail)"
        }
    }
}
