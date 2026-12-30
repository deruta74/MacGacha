// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import Launch
import LauncherCore

/// Personal labels never become part of LaunchSettings, prefix names, URLs or diagnostics.
struct WineProfileLabels {
    private static let key = "wineProfileLabels"
    private var names: [String: String] = [:]
    var used: Set<String> = []

    init(defaults: UserDefaults?) {
        guard let values = defaults?.dictionary(forKey: Self.key) else { return }
        for game in GameDefinition.all {
            for profile in AccountProfile.allCases {
                let key = Self.key(game.id, profile)
                if let value = values[key] as? String {
                    let name = Self.clean(value)
                    if !name.isEmpty { names[key] = name }
                }
            }
        }
    }

    private static func key(_ game: String, _ profile: AccountProfile) -> String { "\(game).\(profile.rawValue)" }

    static func clean(_ value: String) -> String {
        // Bound both composed characters and bytes, including combining sequences.
        let single = value.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        let trimmed = String(single).trimmingCharacters(in: .whitespacesAndNewlines)
        var result = ""
        for character in trimmed.prefix(32) {
            guard result.utf8.count + character.utf8.count <= 128 else { break }
            result.append(character)
        }
        return result
    }

    func name(_ game: String, _ profile: AccountProfile) -> String { names[Self.key(game, profile)] ?? "" }

    mutating func rename(_ game: String, _ profile: AccountProfile, _ value: String, defaults: UserDefaults?) {
        guard GameDefinition.find(game) != nil else { return }
        let name = Self.clean(value)
        names[Self.key(game, profile)] = name.isEmpty ? nil : name
        defaults?.set(names, forKey: Self.key)
    }

    /// Include existing users who have switched back to profile one. Never walk a prefix.
    static func existingProfiles(_ paths: AppPaths) -> Set<String> {
        guard let fs = try? ContainedFileSystem(root: paths.root),
            let entries = try? fs.contentsOfDirectory(at: SafeRelativePath("Prefixes")) else { return [] }
        var result: Set<String> = []
        for entry in entries {
            guard let name = entry.components.last, let range = name.range(of: "-profile", options: .backwards),
                let game = GameDefinition.find(String(name[..<range.lowerBound])),
                let dash = name[range.upperBound...].firstIndex(of: "-"),
                let number = Int(name[range.upperBound..<dash]), number > 1,
                (try? fs.itemType(at: entry, allowingLeafSymlink: true)) == .directory else { continue }
            result.insert(game.id)
        }
        return result
    }
}

@MainActor extension AppModel {
    func profileName(_ game: String, _ profile: AccountProfile) -> String { profileLabels.name(game, profile) }

    func profileLabel(_ game: String, _ profile: AccountProfile) -> String {
        let number = String(localized: "Profile \(profile.rawValue)")
        let name = profileName(game, profile)
        return name.isEmpty ? number : String(localized: "\(number) · \(name)")
    }

    func renameProfile(_ game: String, _ profile: AccountProfile, name: String) {
        profileLabels.rename(game, profile, name, defaults: defaults)
    }

    func showsProfileMenu(_ game: String) -> Bool {
        launchSettings(for: game).accountProfile != .primary || profileLabels.used.contains(game) ||
            AccountProfile.allCases.contains { !profileName(game, $0).isEmpty }
    }

    func selectProfile(_ profile: AccountProfile, for game: String) {
        var settings = launchSettings(for: game)
        settings.profileSlot = profile.rawValue
        do { try saveLaunchSettings(settings, for: game) } catch { show(error) }
    }
}
