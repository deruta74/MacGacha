// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore
import RuntimeManager

extension LaunchOptions {
    private static let advertisedNames: Set<String> = ["WINEMSYNC", "D3DM_MTL4", "D3DM_ENABLE_METALFX", "D3DM_SUPPORT_DXR"]

    /// A runtime opts into each variable individually. Older wrappers replace these values.
    public static func runtimeVariables(at graphicsRoot: URL) -> Set<String> {
        struct Capabilities: Decodable {
            let schema: Int
            let variables: [String]
        }
        guard let fs = try? ContainedFileSystem(root: graphicsRoot),
            let data = try? fs.readFile(at: D3DMetalGraphics.launchOptionsPath, maxBytes: D3DMetalGraphics.launchOptionsLimit),
            let capabilities = try? JSONDecoder().decode(Capabilities.self, from: data),
            capabilities.schema == 1 else { return [] }
        return advertisedNames.intersection(capabilities.variables)
    }

    public static func rows(recipe: LaunchRecipe, settings: LaunchSettings, runtimeVariables: Set<String> = []) -> [LaunchOptionRow] {
        let dxmt = settings.backend == .dxmt, dx12 = !dxmt && settings.directX12 && recipe.supportsDirectX12
        return Row.allCases.compactMap { row in
            let choices: [String]
            var capability: String?
            switch row {
            case .sync:
                if !dxmt { capability = "WINEMSYNC" }
                choices = ["off"]
            case .avx: choices = ["on"]
            case .timeoutFix where recipe.timeoutFix: choices = ["off"]
            case .metal4 where dx12: capability = "D3DM_MTL4"; choices = ["off"]
            case .metalFX where !dxmt: capability = "D3DM_ENABLE_METALFX"; choices = ["off"]
            case .rayTracing where dx12: capability = "D3DM_SUPPORT_DXR"; choices = ["off"]
            case .fsr where dx12 && GameDefinition.find(recipe.game)?.family == .zzz: choices = ["original"]
            case .upscaling where dxmt: choices = ["x1.5", "x2"]
            case .gpu where dxmt: choices = ["amd", "nvidia", "apple"]
            case .shaderCache where dxmt: choices = ["off"]
            case .nanFix, .fmaFix:
                guard dxmt else { return nil }
                choices = ["on"]
            default: return nil
            }
            return LaunchOptionRow(row: row, choices: ["automatic"] + choices,
                needsNewerRuntime: capability.map { !runtimeVariables.contains($0) } ?? false)
        }
    }
}

struct LaunchOptionSkip: Codable, Equatable, Sendable {
    enum Reason: String, Codable, Sendable {
        case previewUnavailable
        case needsNewerRuntime, ownedByRow, unsupportedBackend, refusedName, refusedArgument, unknownName, configTooLong, syntax, limit

        init(_ problem: LaunchOptionProblem) {
            switch problem {
            case .ownedByRow: self = .ownedByRow
            case .otherBackend: self = .unsupportedBackend
            case .refusedName: self = .refusedName
            case .refusedArgument: self = .refusedArgument
            case .unknownName: self = .unknownName
            case .configTooLong: self = .configTooLong
            case .syntax: self = .syntax
            case .tooLong, .tooMany: self = .limit
            }
        }

        var explanation: String {
            switch self {
            case .previewUnavailable: "test component missing, damaged or incompatible"
            case .needsNewerRuntime: "requires a newer D3DMetal runtime"
            case .ownedByRow: "owned by a row"
            case .unsupportedBackend: "unavailable on this backend"
            case .refusedName: "reserved variable"
            case .refusedArgument: "reserved argument"
            case .unknownName: "unrecognized variable name"
            case .configTooLong: "merged configuration exceeds 259 bytes"
            case .syntax: "invalid value or syntax"
            case .limit: "input limit exceeded"
            }
        }
    }

    let name: String
    let reason: Reason
}

struct LaunchOptionResolution {
    let arguments: [String]
    let environment: [String: String]
    let frameLimit: ResolvedFrameLimit
    let changes: [LaunchOptionChange]
    let skips: [LaunchOptionSkip]
    let argumentProblem: LaunchOptionProblem?
    let variableProblem: LaunchOptionProblem?

    init(_ options: LaunchOptions, recipe: LaunchRecipe, settings: LaunchSettings, runtimeVariables: Set<String>,
        defaults: [String: String], frameLimit: ResolvedFrameLimit) {
        var skips: [LaunchOptionSkip] = []
        do {
            arguments = try LaunchOptions.parsedArguments(options.arguments)
            argumentProblem = nil
        } catch {
            arguments = []
            argumentProblem = error
            skips.append(LaunchOptionSkip(name: "arguments", reason: .init(error)))
        }
        var firstVariableProblem: LaunchOptionProblem?
        func skip(_ name: String, _ problem: LaunchOptionProblem) {
            if firstVariableProblem == nil { firstVariableProblem = problem }
            skips.append(LaunchOptionSkip(name: name, reason: .init(problem)))
        }
        var environment = defaults
        var config = defaults["DXMT_CONFIG"].flatMap(DXMTLaunchConfig.init) ?? DXMTLaunchConfig()

        for row in LaunchOptions.rows(recipe: recipe, settings: settings, runtimeVariables: runtimeVariables) {
            guard let choice = options.choice(row.row, for: settings.backend), row.choices.contains(choice) else { continue }
            if row.needsNewerRuntime {
                skips.append(LaunchOptionSkip(name: row.row.rawValue, reason: .needsNewerRuntime))
                continue
            }
            switch row.row {
            case .sync: environment["WINEMSYNC"] = "0"
            case .avx: environment["ROSETTA_ADVERTISE_AVX"] = "1"
            case .timeoutFix: environment["WINE_ENABLE_TIMEOUT_FIX"] = "0"
            case .metal4: environment["D3DM_MTL4"] = "0"
            case .metalFX: environment["D3DM_ENABLE_METALFX"] = "0"
            case .rayTracing: environment["D3DM_SUPPORT_DXR"] = "0"
            case .fsr: environment["MACGACHA_FSR_UPSCALER"] = "native"
            case .upscaling:
                environment["DXMT_METALFX_SPATIAL_SWAPCHAIN"] = "1"
                config.set("d3d11.metalSpatialUpscaleFactor", choice == "x1.5" ? "1.5" : "2")
            case .gpu:
                let vendor: String, device: String, description: String
                switch choice {
                case "amd": (vendor, device, description) = ("1002", "7340", "AMD Radeon Pro 5300M")
                case "nvidia": (vendor, device, description) = ("10de", "2684", "NVIDIA GeForce RTX 4090")
                default: (vendor, device, description) = ("106b", "0000", "Apple GPU")
                }
                environment["DXMT_ENABLE_NVEXT"] = choice == "nvidia" ? "1" : nil
                config.set("dxgi.customVendorId", vendor)
                config.set("dxgi.customDeviceId", device)
                config.set("dxgi.customDeviceDesc", "\"" + description + "\"")
            case .shaderCache: environment["DXMT_SHADER_CACHE"] = "0"
            case .nanFix: config.set("d3d11.sampleNaNToZero", "true")
            case .fmaFix: config.set("d3d11.defuseFma", "true")
            }
        }

        let dxmt = settings.backend == .dxmt
        let configCapKey = "d3d11.preferredMaxFrameRate"
        var resolvedFrameLimit = frameLimit
        for line in LaunchOptions.variableLines(options.variables) {
            guard let variable = line.assignment else {
                if let problem = line.problem { skip(line.name, problem) }
                continue
            }
            let name = variable.name.uppercased()
            if let problem = LaunchOptions.variableProblem(variable.name, backend: settings.backend) {
                skip(line.name, problem)
                continue
            }
            if (dxmt && name.hasPrefix("D3DM_")) || (!dxmt && name.hasPrefix("DXMT_")) {
                skip(line.name, .otherBackend(line.name))
                continue
            }
            if name == "DXMT_CONFIG" {
                guard let user = DXMTLaunchConfig(variable.value) else {
                    skip(line.name, .syntax(line: variable.line))
                    continue
                }
                let rawCap = user[configCapKey]
                let limit = rawCap.flatMap { Self.frameLimit(Self.dxmtValue($0)) }
                guard rawCap == nil || limit != nil else {
                    skip(line.name, .syntax(line: variable.line))
                    continue
                }
                var merged = config
                merged.merge(user)
                guard merged.text.utf8.count <= 259 else {
                    skip(line.name, .configTooLong)
                    continue
                }
                resolvedFrameLimit = limit ?? resolvedFrameLimit
                config = merged
            } else {
                if dxmt, name.hasPrefix("DXMT_"), variable.value.utf8.count > 259 {
                    skip(line.name, .tooLong(line: variable.line))
                    continue
                }
                if name == "D3DM_MAX_FPS" {
                    guard let limit = Self.frameLimit(variable.value) else {
                        skip(line.name, .syntax(line: variable.line))
                        continue
                    }
                    resolvedFrameLimit = limit
                }
                environment[name] = variable.value
            }
        }
        if !config.text.isEmpty { environment["DXMT_CONFIG"] = config.text }

        self.skips = skips
        self.variableProblem = firstVariableProblem
        self.environment = environment
        self.frameLimit = resolvedFrameLimit
        var changes = Set(defaults.keys).union(environment.keys).sorted().compactMap { key -> LaunchOptionChange? in
            guard defaults[key] != environment[key] else { return nil }
            if LogSanitizer.containsPrivateOption(key + "=") {
                return LaunchOptionChange(name: key, value: environment[key].map { _ in "<redacted>" },
                    replaced: defaults[key].map { _ in "<redacted>" })
            }
            return LaunchOptionChange(name: key, value: environment[key], replaced: defaults[key])
        }
        if !arguments.isEmpty {
            let value = Self.recordedArguments(options.arguments, parsed: arguments)
            changes.append(LaunchOptionChange(name: "arguments", value: value, replaced: nil))
        }
        self.changes = changes
    }

    /// Use the same token boundaries as spawn, including for pre-upgrade manifests.
    /// Keep the user's original spelling only if every argument can be shown.
    static func recordedArguments(_ raw: String, parsed: [String]? = nil) -> String {
        guard let argv = parsed ?? (try? LaunchOptions.parsedArguments(raw)),
            !LogSanitizer.containsPrivateOption(argv.joined(separator: " ")) else { return "<redacted>" }
        return raw
    }

    private static func frameLimit(_ value: String) -> ResolvedFrameLimit? {
        guard value.utf8.allSatisfy({ (48...57).contains($0) }), let cap = Int32(value) else { return nil }
        return cap == 0 ? .off : .backend(Int(cap))
    }

    /// DXMT strips double quotes and stops reading at the first unquoted space or tab.
    private static func dxmtValue(_ text: String) -> String {
        var quoted = false
        var value = ""
        for character in text {
            if character == "\"" { quoted.toggle() }
            else if !quoted && (character == " " || character == "\t") { break }
            else { value.append(character) }
        }
        return value
    }
}
