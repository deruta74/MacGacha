// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import RuntimeManager

public struct LaunchOptions: Codable, Equatable, Sendable {
    public enum Row: String, CaseIterable, Sendable {
        case sync, avx, timeoutFix, metal4, metalFX, rayTracing, fsr, upscaling, gpu, shaderCache, nanFix, fmaFix
    }

    public var d3dmetal: [String: String]
    public var dxmt: [String: String]
    public var surroundPreview: Bool
    public var arguments: String
    public var variables: String

    public init(d3dmetal: [String: String] = [:], dxmt: [String: String] = [:], arguments: String = "", variables: String = "",
        surroundPreview: Bool = false) {
        self.surroundPreview = surroundPreview
        self.d3dmetal = d3dmetal
        self.dxmt = dxmt
        self.arguments = arguments
        self.variables = variables
    }

    private enum CodingKeys: String, CodingKey { case d3dmetal, dxmt, arguments, variables, surroundPreview }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        surroundPreview = (try? fields.decode(Bool.self, forKey: .surroundPreview)) ?? false
        d3dmetal = (try? fields.decode(Choices.self, forKey: .d3dmetal).values) ?? [:]
        dxmt = (try? fields.decode(Choices.self, forKey: .dxmt).values) ?? [:]
        arguments = (try? fields.decode(String.self, forKey: .arguments)) ?? ""
        variables = (try? fields.decode(String.self, forKey: .variables)) ?? ""
    }

    private struct Choices: Decodable {
        struct Key: CodingKey {
            let stringValue: String
            var intValue: Int? { nil }
            init(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { return nil }
        }

        let values: [String: String]

        init(from decoder: any Decoder) throws {
            let rows = try decoder.container(keyedBy: Key.self)
            values = Dictionary(uniqueKeysWithValues: rows.allKeys.compactMap { row in
                (try? rows.decode(String.self, forKey: row)).map { (row.stringValue, $0) }
            })
        }
    }

    public func choice(_ row: Row, for backend: RuntimeBackend) -> String? {
        let value = (backend == .dxmt ? dxmt : d3dmetal)[row.rawValue]
        return value == "automatic" ? nil : value
    }

    public mutating func setChoice(_ choice: String?, for row: Row, backend: RuntimeBackend) {
        let value = choice == "automatic" ? nil : choice
        switch backend {
        case .dxmt: dxmt[row.rawValue] = value
        case .d3dmetal: d3dmetal[row.rawValue] = value
        }
    }

    public var isDefault: Bool {
        !surroundPreview && d3dmetal.values.allSatisfy { $0 == "automatic" } && dxmt.values.allSatisfy { $0 == "automatic" }
            && arguments.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && variables.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public static func validateArguments(_ text: String) -> LaunchOptionProblem? {
        switch Result(catching: { () throws(LaunchOptionProblem) in try parsedArguments(text) }) {
        case .success: nil
        case .failure(let problem): problem
        }
    }

    /// Checks stored assignment syntax and bounds independently of the selected runtime.
    public static func validateVariables(_ text: String) -> LaunchOptionProblem? {
        variableLines(text).lazy.compactMap { $0.problem }.first
    }

    static func parsedArguments(_ text: String) throws(LaunchOptionProblem) -> [String] {
        guard text.utf8.count <= 512 else { throw .tooLong(line: 1) }
        guard isSingleLine(text) else { throw .syntax(line: 1) }
        var arguments: [String] = []
        var token: String?
        var quote: Character?
        var escaped = false
        for character in text {
            if escaped || (quote != nil && character != quote && (character != "\\" || quote == "'")) {
                token = (token ?? "") + String(character)
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if let open = quote, character == open {
                quote = nil
            } else if character == "'" || character == "\"" {
                quote = character
                token = token ?? ""
            } else if character.isWhitespace {
                if let token { arguments.append(token) }
                token = nil
            } else {
                token = (token ?? "") + String(character)
            }
        }
        guard quote == nil, !escaped else { throw .syntax(line: 1) }
        if let token { arguments.append(token) }
        guard arguments.count <= 16 else { throw .tooMany }
        for argument in arguments where refusedArgument(argument) { throw .refusedArgument(argument) }
        return arguments
    }

    private static func refusedArgument(_ argument: String) -> Bool {
        let lower = argument.lowercased()
        let flag = lower.split(whereSeparator: { $0 == "=" || $0 == ":" || $0.isWhitespace }).first
        if lower == "--" || ["-monitor", "--monitor", "-use-d3d12", "--use-d3d12", "-logfile", "--logfile"].contains(flag ?? "") {
            return true
        }
        // A free-form Windows argument cannot prove containment through Wine's drive mappings.
        return lower.contains("/") || lower.contains("\\") || lower.contains(":")
            || lower.contains("%") || lower.contains("..") || lower.contains(".exe")
            || lower.contains(".com") || lower.contains(".bat") || lower.contains(".cmd")
            || lower.hasPrefix("~") || lower.hasPrefix("@")
    }

    struct Variable {
        let name: String
        let value: String
        let line: Int
    }

    struct VariableLine {
        let name: String
        let assignment: Variable?
        let problem: LaunchOptionProblem?
    }

    static func variableLines(_ text: String) -> [VariableLine] {
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        var result: [VariableLine] = []
        for (index, line) in lines.enumerated() {
            if line.allSatisfy(\.isWhitespace) && isSingleLine(line) { continue }
            let number = index + 1
            guard result.count < 32 else {
                result.append(VariableLine(name: "line \(number)", assignment: nil, problem: .tooMany))
                break
            }
            result.append(variableLine(line, number: number))
        }
        return result
    }

    private static func variableLine(_ line: Substring, number: Int) -> VariableLine {
        let fallback = "line \(number)"
        guard let equals = line.firstIndex(of: "=") else {
            return VariableLine(name: fallback, assignment: nil, problem: .syntax(line: number))
        }
        let name = String(line[..<equals]), value = String(line[line.index(after: equals)...])
        guard isName(name) else { return VariableLine(name: fallback, assignment: nil, problem: .syntax(line: number)) }
        guard name.utf8.count <= 1_024, value.utf8.count <= 1_024 else {
            return VariableLine(name: name.utf8.count <= 1_024 ? name : fallback, assignment: nil, problem: .tooLong(line: number))
        }
        guard isSingleLine(value) else { return VariableLine(name: name, assignment: nil, problem: .syntax(line: number)) }
        return VariableLine(name: name, assignment: Variable(name: name, value: value, line: number), problem: nil)
    }

    static func variableProblem(_ name: String, backend: RuntimeBackend) -> LaunchOptionProblem? {
        let canonical = name.uppercased()
        if rowOwns(canonical, backend: backend) { return .ownedByRow(name) }
        if refusedNames.contains(canonical) || refusedPrefixes.contains(where: canonical.hasPrefix) { return .refusedName(name) }
        if !allowedPrefixes.contains(where: canonical.hasPrefix) { return .unknownName(name) }
        return nil
    }

    private static func isSingleLine(_ value: some StringProtocol) -> Bool {
        !value.unicodeScalars.contains {
            $0 != "\t" && (CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0))
        }
    }

    private static func isName(_ value: String) -> Bool {
        func letter(_ byte: UInt8) -> Bool { (65...90).contains(byte) || (97...122).contains(byte) || byte == 95 }
        guard let first = value.utf8.first, letter(first) else { return false }
        return value.utf8.dropFirst().allSatisfy { letter($0) || (48...57).contains($0) }
    }

    private static let allowedPrefixes = ["WINE", "D3DM_", "DXMT_", "MTL_", "MACGACHA_", "GST_"]
    private static let refusedNames: Set<String> = [
        "WINEDEBUG", "WINEPREFIX", "WINELOADER", "WINELOADERNOEXEC", "WINESERVER", "WINESERVERSOCKET",
        "WINEDLLOVERRIDES", "WINEDLLDIR", "WINEPRELOAD", "WINEBUILDDIR", "WINEDATADIR", "WINEHOMEDIR",
        "WINECONFIGDIR", "WINEARCH", "WINEUSERNAME", "WINEUSERLOCALE", "WINEUNIXCP", "WINEESYNC",
        "D3DM_NVNGX_PATH", "D3DM_EXE_OVERRIDE", "D3DM_NO_WINDOW", "D3DM_VENDOR_ID",
        "DXMT_CONFIG_FILE", "DXMT_SHADER_CACHE_PATH", "MACGACHA_SURROUND", "MACGACHA_D3DMETAL_NATIVE_DISPLAY_ROUTING",
        "GST_DEBUG_FILE",
    ]
    private static let refusedPrefixes = [
        "WINEDLLPATH", "WINE_MSYNC_TEST_", "D3DM_DEVICE_", "DXMT_CAPTURE_", "DXMT_LOG_",
        "MTL_HUD_", "MTL_CAPTURE_", "MACGACHA_FSR_", "MACGACHA_SURROUND_", "GST_PLUGIN_", "GST_REGISTRY",
    ]

    private static func rowOwns(_ name: String, backend: RuntimeBackend) -> Bool {
        if ["WINEMSYNC", "WINE_ENABLE_TIMEOUT_FIX", "ROSETTA_ADVERTISE_AVX"].contains(name) { return true }
        switch (backend, name) {
        case (.d3dmetal, "D3DM_MTL4"), (.d3dmetal, "D3DM_ENABLE_METALFX"), (.d3dmetal, "D3DM_SUPPORT_DXR"),
            (.d3dmetal, "MACGACHA_FSR_UPSCALER"): return true
        case (.dxmt, "DXMT_METALFX_SPATIAL_SWAPCHAIN"), (.dxmt, "DXMT_ENABLE_NVEXT"), (.dxmt, "DXMT_SHADER_CACHE"): return true
        default: return false
        }
    }
}

public enum LaunchOptionProblem: Error, Equatable, Sendable {
    case syntax(line: Int), refusedName(String), refusedArgument(String), tooLong(line: Int), tooMany
    case ownedByRow(String), otherBackend(String), unknownName(String), configTooLong
}

public struct LaunchOptionRow: Equatable, Sendable {
    public let row: LaunchOptions.Row
    public let choices: [String]
    public let needsNewerRuntime: Bool
}

public struct LaunchOptionChange: Codable, Equatable, Sendable {
    public let name: String
    public let value: String?
    public let replaced: String?
}

struct DXMTLaunchConfig {
    private var entries: [(key: String, value: String)] = []

    init() {}

    init?(_ text: String) {
        for field in text.split(separator: ";") {
            if field.allSatisfy(\.isWhitespace) { continue }
            guard let equals = field.firstIndex(of: "=") else { return nil }
            let key = field[..<equals].trimmingCharacters(in: .whitespaces)
            let value = field[field.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty, key.utf8.allSatisfy({
                (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0)
                    || $0 == 46 || $0 == 95
            }) else { return nil }
            set(key, value)
        }
    }

    subscript(key: String) -> String? { entries.first { $0.key == key }?.value }

    mutating func set(_ key: String, _ value: String) {
        if let index = entries.firstIndex(where: { $0.key == key }) { entries[index].value = value }
        else { entries.append((key, value)) }
    }

    mutating func merge(_ other: Self) {
        for entry in other.entries { set(entry.key, entry.value) }
    }

    var text: String { entries.map { "\($0.key)=\($0.value)" }.joined(separator: ";") }
}
