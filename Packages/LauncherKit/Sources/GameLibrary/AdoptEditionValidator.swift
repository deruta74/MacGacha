// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore

/// Read-only, contained edition checks before adoption creates records or plans.
/// A version number alone cannot distinguish editions sharing the same image name.
enum AdoptEditionValidator {
    static func validate(_ game: GameDefinition, in fs: ContainedFileSystem) throws {
        var files = FileNames()
        if try fs.needsCaseInsensitiveLookup() {
            var remaining = 200_000
            try fs.visitRootEntries { name, _ in
                guard remaining > 0 else { throw LauncherError.gameEditionUnknown }
                remaining -= 1
                if let name { files.observe(name) }
            }
        }
        try validate(game, in: fs, evidence: readEvidence(in: fs, files: files))
    }

    /// Only retain names used by the edition check. Two spellings on a case-sensitive
    /// volume are distinct files, so neither can safely take precedence.
    struct FileNames {
        private static let editions = Dictionary(grouping: GameDefinition.all) { $0.executableName.lowercased() }
        private(set) var candidates: [GameDefinition]?
        private var paths: [String: SafeRelativePath] = [:]
        fileprivate var ambiguous = false

        mutating func observe(_ path: SafeRelativePath) {
            let key = path.description.lowercased()
            if let games = Self.editions[key] { candidates = games }
            else if key != "config.ini", key != "game_version", key != "pkg_area_name" { return }
            if paths.updateValue(path, forKey: key) != nil { ambiguous = true }
        }

        fileprivate func path(_ name: String) throws -> SafeRelativePath {
            if let path = paths[name.lowercased()] { return path }
            return try SafeRelativePath(name)
        }
    }

    struct Evidence {
        fileprivate let files: FileNames
        fileprivate let entries: [(String, String)]
        fileprivate let versions: Set<String>
        var version: String? { versions.count == 1 ? versions.first : nil }
    }

    static func readEvidence(in fs: ContainedFileSystem, files: FileNames) throws -> Evidence {
        guard !files.ambiguous else { throw LauncherError.gameEditionUnknown }
        guard !Task.isCancelled else { throw LauncherError.cancelled }
        var entries: [(String, String)] = [], versions: Set<String> = []
        for name in ["config.ini", "game_version"] {
            let path = try files.path(name)
            guard let type = try fs.itemType(at: path) else { continue }
            guard type == .regularFile else { throw LauncherError.unsafePath("Unsafe game metadata") }
            let data = try fs.readFile(at: path, maxBytes: 64 << 10)
            guard let text = String(data: data, encoding: .utf8) else { throw LauncherError.gameEditionUnknown }
            let fields = try metadata(text)
            entries += fields
            for (key, value) in fields where key == "game_version" || (name == "game_version" && key == "version") {
                if let version = displayVersion(value) { versions.insert(version) }
            }
            if name == "game_version", let version = displayVersion(text) { versions.insert(version) }
        }
        let uapcEntries = entries.filter { $0.0 == "uapc" }.flatMap { uapcBusinesses($0.1).map { ("biz", $0) } }
        entries += uapcEntries
        for (key, value) in entries {
            if ["channel", "channel_id"].contains(key), value == "14" {
                throw LauncherError.gameDistributionUnsupported
            }
            // Bilibili builds use cps=bilibili, bilibili_PC and similar variants.
            if key == "cps", value.lowercased().hasPrefix("bilibili") { throw LauncherError.gameDistributionUnsupported }
            if ["game_biz", "biz"].contains(key), bilibiliBusinesses.contains(value) {
                throw LauncherError.gameDistributionUnsupported
            }
        }
        return Evidence(files: files, entries: entries, versions: versions)
    }

    static func validate(_ game: GameDefinition, in fs: ContainedFileSystem, evidence: Evidence) throws {
        guard !Task.isCancelled else { throw LauncherError.cancelled }
        var entries = evidence.entries
        let executable = try evidence.files.path(game.executableName)
        let present = try fs.itemType(at: executable) == .regularFile
        for other in Set(GameDefinition.all.map(\.executableName)) where other != game.executableName {
            if try fs.itemType(at: evidence.files.path(other)) != nil { throw LauncherError.gameEditionMismatch }
        }
        guard present else { throw LauncherError.gameEditionUnknown }
        if game.family == .honkaiImpact {
            let path = try evidence.files.path("pkg_area_name")
            if let type = try fs.itemType(at: path) {
                guard type == .regularFile else { throw LauncherError.unsafePath("Unsafe game metadata") }
                if let size = try fs.size(at: path), size <= 256,
                    let name = String(data: try fs.readFile(at: path, maxBytes: 256), encoding: .utf8) {
                    entries.append(("package_name", name.trimmingCharacters(in: .whitespacesAndNewlines)))
                }
            }
        }
        for (key, value) in entries where !value.isEmpty {
            let conflicts: Bool
            switch key {
            case "game_biz", "biz":
                conflicts = value != game.biz && GameDefinition.all.contains { $0.biz == value }
            case "game_id":
                conflicts = GameDefinition.all.contains { $0.gameID == value && $0.id != game.id }
            case "package_name", "pkg_area_name":
                conflicts = game.family == .honkaiImpact && game.honkaiImpactServer?.packageName != value
                    && HonkaiImpactServer.allCases.contains { $0.packageName == value }
            case "launcher_id":
                conflicts = Region.allCases.contains { $0.launcherID == value && $0 != game.region }
            default: continue
            }
            if conflicts { throw LauncherError.gameEditionMismatch }
        }
        // Sophon installs need not have launcher metadata. With no positive conflict,
        // accept the selected edition; normal Sophon verification still checks its files.
    }

    private static func displayVersion(_ text: String) -> String? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{feff}")))
        let bytes = value.utf8
        guard (1...32).contains(bytes.count),
            bytes.split(separator: 0x2e, omittingEmptySubsequences: false)
                .allSatisfy({ !$0.isEmpty && $0.allSatisfy { (0x30...0x39).contains($0) } }) else { return nil }
        return value
    }

    private static let bilibiliBusinesses = Set(GameDefinition.all.map {
        String($0.biz.split(separator: "_")[0]) + "_bilibili"
    })

    private static func uapcBusinesses(_ text: String) -> [String] {
        guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { return [] }
        // HoYoPlay's uapc is a map keyed by business ID. Device IDs and arbitrary
        // string contents aren't edition evidence; only known, exact map keys count.
        return Set(GameDefinition.all.map(\.biz)).union(bilibiliBusinesses).filter { object[$0] is [String: Any] }
    }

    private static func metadata(_ text: String) throws -> [(String, String)] {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{feff}")))
        if text.first == "{" {
            guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
                throw LauncherError.gameEditionUnknown
            }
            func fields(_ object: [String: Any], depth: Int) -> [(String, String)] {
                guard depth <= 4 else { return [] }
                return object.flatMap { key, value -> [(String, String)] in
                    if key.lowercased() == "uapc", let nested = value as? [String: Any],
                        let data = try? JSONSerialization.data(withJSONObject: nested),
                        let text = String(data: data, encoding: .utf8) { return [("uapc", text)] }
                    if let nested = value as? [String: Any] { return fields(nested, depth: depth + 1) }
                    if let value = value as? String { return [(key.lowercased(), value)] }
                    if let value = value as? NSNumber { return [(key.lowercased(), value.stringValue)] }
                    return []
                }
            }
            return fields(object, depth: 0)
        }
        return text.split(whereSeparator: \.isNewline).compactMap { raw in
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") && line.hasSuffix("]") { return nil }
            guard !line.hasPrefix(";"), !line.hasPrefix("#"),
                let separator = line.firstIndex(of: "=") else { return nil }
            let key = line[..<separator].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: separator)...].trimmingCharacters(in: .whitespaces)
            return (key, value.trimmingCharacters(in: CharacterSet(charactersIn: "\"'")))
        }
    }
}
