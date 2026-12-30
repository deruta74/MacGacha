// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Darwin
import Foundation
import LauncherCore
import RuntimeManager
import Launch

/// A per-game app in ~/Applications that starts the game through MacGacha without
/// showing the launcher. The bundle holds only a shell script, a plist and an icon:
/// files created on this Mac carry no quarantine, so no signature is needed to run it.
enum GameShortcut {
    static let scheme = "macgacha"
    /// Passed only when the shortcut launches MacGacha. A running MacGacha ignores it.
    static let launchArgument = "--macgacha-shortcut"
    static let bundlePrefix = "com.lo7ted.macgacha.shortcut."
    static let gameIDKey = "MacGachaGameID"

    struct Target: Equatable {
        let id: String
        let slot: Int?
    }

    static func playURL(_ id: String, profile: AccountProfile? = nil) -> URL? {
        return URL(string: "\(scheme)://play/\(id)" + (profile.map { "?profile=\($0.rawValue)" } ?? ""))
    }

    /// A future numeric slot must reach the profile chooser, never ordinary Play.
    static func target(from url: URL) -> Target? {
        guard url.scheme?.lowercased() == scheme, url.host()?.lowercased() == "play",
            url.user() == nil, url.password() == nil, url.port == nil, url.fragment() == nil,
            let game = GameDefinition.find(String(url.path().dropFirst())), url.path() == "/" + game.id else { return nil }
        guard let query = url.query() else { return Target(id: game.id, slot: nil) }
        let prefix = "profile="
        guard query.hasPrefix(prefix) else { return nil }
        let value = query.dropFirst(prefix.count)
        guard !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return Target(id: game.id, slot: Int(value) ?? 0)
    }

    static func gameID(from url: URL) -> String? { target(from: url)?.id }

    private static func bundleID(_ id: String, _ profile: AccountProfile?) -> String {
        bundlePrefix + id + (profile.map { ".profile\($0.rawValue)" } ?? "")
    }

    /// Finder shows a POSIX colon as a slash, so "Honkai: Star Rail" becomes "Honkai Star Rail".
    static func appName(for name: String) -> String {
        let cleaned = name.replacingOccurrences(of: ":", with: "").replacingOccurrences(of: "/", with: " ")
            .split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
        return cleaned.isEmpty ? "MacGacha Game" : cleaned
    }

    /// MacGacha is activated (no `-g`), so it can hand focus to the game it starts.
    /// Opens the exact MacGacha that made the shortcut, so an older copy elsewhere can't take
    /// the request. If that copy was moved or deleted, any MacGacha with the bundle ID is used.
    private static func script(url: URL, hostBundleID: String, hostPath: String) -> String {
        let path = hostPath.replacingOccurrences(of: "'", with: "'\\''")
        return """
        #!/bin/sh
        # Created by MacGacha. Starts this game through MacGacha without opening its window.
        # Delete this app to remove the shortcut.
        url='\(url.absoluteString)'
        if [ -d '\(path)' ]; then
            exec /usr/bin/open -a '\(path)' "$url" --args \(launchArgument)
        fi
        exec /usr/bin/open -b '\(hostBundleID)' "$url" --args \(launchArgument)

        """
    }

    static func infoPlist(gameID: String, name: String, hasIcon: Bool, profile: AccountProfile? = nil) throws -> Data {
        var plist: [String: Any] = [
            "CFBundleExecutable": "launch", "CFBundleIdentifier": bundleID(gameID, profile),
            "CFBundleName": name, "CFBundleDisplayName": name, "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": "1.0", "CFBundleVersion": "1", "CFBundleInfoDictionaryVersion": "6.0",
            "LSApplicationCategoryType": "public.app-category.games",
            "LSUIElement": true, gameIDKey: gameID,
        ]
        if hasIcon { plist["CFBundleIconFile"] = "AppIcon" }
        return try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    }

    /// Writes `<name>.app` into `directory` through a temporary sibling and returns its URL.
    /// An earlier shortcut for the same game is replaced. Another app with that name is
    /// never touched: the shortcut then gets a "(MacGacha)" suffix. Call on BlockingIO.
    static func write(gameID: String, name: String, icns: Data?, hostBundleID: String, hostPath: String, in directory: URL, profile: AccountProfile? = nil) throws -> URL {
        guard GameDefinition.find(gameID) != nil, let url = playURL(gameID, profile: profile) else { throw LauncherError.io("Unknown game") }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fs = try ContainedFileSystem(root: directory)
        let displayName = appName(for: name)
        let suffix = profile.map { " (Profile \($0.rawValue))" } ?? ""
        let server = HonkaiImpactServer(rawValue: gameID)
        // Server descriptions and region labels can change with the interface language.
        let baseName: String
        if let server {
            baseName = "Honkai Impact 3rd (\(server.englishDescription))"
        } else if let game = GameDefinition.find(gameID), game.family == .petitPlanet {
            let region = game.region == .global ? "Global" : "CN"
            baseName = "\(game.gameApplicationName) (\(region))"
        } else if let game = GameDefinition.find(gameID), game.family == .honkaiImpact, game.region == .mainlandChina {
            baseName = "\(game.gameApplicationName) (CN)"
        } else { baseName = displayName }
        let base = baseName + suffix
        var destination = try SafeRelativePath("\(base).app")
        if profile == nil, server == .europeAmericas, try !isShortcut(destination, gameID: gameID, fs: fs, profile: profile),
            let legacy = try legacyHonkaiShortcut(in: fs, gameID: gameID) {
            destination = legacy
        }
        if try fs.itemType(at: destination) != nil, try !isShortcut(destination, gameID: gameID, fs: fs, profile: profile) {
            destination = try SafeRelativePath("\(base) (MacGacha).app")
            if try fs.itemType(at: destination) != nil, try !isShortcut(destination, gameID: gameID, fs: fs, profile: profile) {
                throw LauncherError.busy("Shortcut name in use")
            }
        }
        let temporary = try SafeRelativePath(".\(base).macgacha-shortcut-\(UUID().uuidString)")
        do {
            try fs.createDirectory(at: SafeRelativePath("\(temporary)/Contents/MacOS"))
            try fs.writeAtomically(infoPlist(gameID: gameID, name: displayName + suffix, hasIcon: icns != nil, profile: profile),
                to: SafeRelativePath("\(temporary)/Contents/Info.plist"))
            if let icns {
                try fs.createDirectory(at: SafeRelativePath("\(temporary)/Contents/Resources"))
                try fs.writeAtomically(icns, to: SafeRelativePath("\(temporary)/Contents/Resources/AppIcon.icns"))
            }
            let executable = try fs.openForWriting(at: SafeRelativePath("\(temporary)/Contents/MacOS/launch"), truncate: true)
            defer { try? executable.close() }
            try executable.write(contentsOf: Data(script(url: url, hostBundleID: hostBundleID, hostPath: hostPath).utf8))
            guard fchmod(executable.fileDescriptor, 0o755) == 0 else { throw LauncherError.io("Cannot make the shortcut executable") }
            // Swapped in atomically. An earlier shortcut ends up at the temporary name and is removed.
            if try fs.publishDirectory(at: temporary, to: destination) { try? fs.removeItem(at: temporary) }
        } catch {
            try? fs.removeItem(at: temporary)
            throw error
        }
        return destination.resolved(against: directory)
    }

    private static func legacyHonkaiShortcut(in fs: ContainedFileSystem, gameID: String) throws -> SafeRelativePath? {
        // Match only the filenames the launcher generated before it named servers.
        for name in ["Honkai Impact 3rd", "崩坏3", "崩壞3rd", "崩壊3rd", "붕괴3rd"] {
            for suffix in [".app", " (MacGacha).app"] {
                let path = try SafeRelativePath(name + suffix)
                if try isShortcut(path, gameID: gameID, fs: fs) { return path }
            }
        }
        return nil
    }

    /// Our earlier shortcut for this game, recognized by its bundle identifier.
    private static func isShortcut(_ app: SafeRelativePath, gameID: String, fs: ContainedFileSystem, profile: AccountProfile? = nil) throws -> Bool {
        guard let data = try? fs.readFile(at: SafeRelativePath("\(app)/Contents/Info.plist"), maxBytes: 64 << 10),
            let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return false }
        return plist["CFBundleIdentifier"] as? String == bundleID(gameID, profile)
    }
}

protocol GameShortcutWriting: Sendable {
    func write(gameID: String, name: String, profile: AccountProfile?) async throws -> URL
}

struct LiveGameShortcutWriter: GameShortcutWriting {
    let directory: URL
    let hostBundleID: String
    let hostPath: String
    let icons: any GameModeIconProviding

    func write(gameID: String, name: String, profile: AccountProfile?) async throws -> URL {
        guard let game = GameDefinition.find(gameID) else { throw LauncherError.io("Unknown game") }
        // The cached HoYoPlay icon, or MacGacha's own icon when none is cached yet.
        let icns = try? await icons.icon(for: game).icns
        let directory = directory, host = hostBundleID, path = hostPath
        return try await BlockingIO.run {
            try GameShortcut.write(gameID: gameID, name: name, icns: icns, hostBundleID: host, hostPath: path, in: directory, profile: profile)
        }
    }
}

struct UnavailableGameShortcutWriter: GameShortcutWriting {
    func write(gameID: String, name: String, profile: AccountProfile?) async throws -> URL { throw LauncherError.io("Shortcuts unavailable") }
}
