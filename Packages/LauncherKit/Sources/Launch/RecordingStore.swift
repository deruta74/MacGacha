// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import DownloadEngine
import Foundation
import LauncherCore

package struct RecordingManifest: Codable, Sendable {
    package var schema = 1
    package let game: String
    package let startedAt: Date
    package let bootSessionUUID: String
    package let uptimeOffset: Double
    package let profile: String
    package let topics: [String]
    package let reducedForSpace: Bool
    package var endedAt: Date?
    package var stopReason: String?
}

/// Blocking, best-effort management of private, manifest-owned recording folders.
package struct RecordingStore: Sendable {
    static let root = try! SafeRelativePath("Logs/Recordings")
    static let manifestPath = try! SafeRelativePath("manifest.json")
    static let wine = try! SafeRelativePath("wine.log")
    static let wineMerge = try! SafeRelativePath("wine.log.tail-state")
    static let timeline = try! SafeRelativePath("timeline.log")
    static let hud = try! SafeRelativePath("metal-hud.csv")
    static let lock = try! SafeRelativePath(".recording.lock")

    package struct Entry: Sendable {
        package let name: String
        package let manifest: RecordingManifest
        package let bytes: Int64
    }

    let paths: AppPaths
    package init(paths: AppPaths) { self.paths = paths }

    func create(game: String, at date: Date) throws -> (ContainedFileSystem, InstallLock, URL) {
        _ = try SafeIdentifier(game)
        let fs = try ContainedFileSystem(root: paths.root)
        try fs.createRootDurably()
        let app = try fs.pinRoot()
        let logs = try app.pinOrCreateChildDirectory(at: SafeRelativePath("Logs")).directory
        let recordings = try logs.pinOrCreateChildDirectory(at: SafeRelativePath("Recordings")).directory
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(secondsFromGMT: 0)
        format.calendar = Calendar(identifier: .gregorian)
        format.dateFormat = "yyyyMMdd-HHmmss"
        let stem = "\(game)-\(format.string(from: date))"
        for ordinal in 1...4096 {
            let name = try SafeRelativePath(stem + (ordinal == 1 ? "" : "-\(ordinal)"))
            let result = try recordings.pinOrCreateChildDirectory(at: name)
            if result.created {
                return (result.directory, try InstallLock(fs: result.directory, path: Self.lock),
                    name.resolved(against: Self.root.resolved(against: paths.root)))
            }
        }
        throw LauncherError.io("Cannot allocate recording directory")
    }

    package func list() throws -> [Entry] {
        guard let root = try ContainedFileSystem(root: paths.root).pinDirectoryIfPresent(at: Self.root) else { return [] }
        return try root.contentsOfRootDirectory(maximumEntries: 8192).compactMap { path -> Entry? in
            guard let folder = try? root.pinDirectoryIfPresent(at: path),
                let manifest = try? Self.read(folder), manifest.game == Self.game(for: path.description),
                let bytes = try? folder.allocatedBytes(maximumEntries: 8192) else { return nil }
            return Entry(name: path.description, manifest: manifest, bytes: bytes)
        }.sorted {
            ($0.manifest.startedAt, $0.name) < ($1.manifest.startedAt, $1.name)
        }
    }

    package func prune(keepingPerGame: Int = 5, totalBytes: Int64 = 5 << 30, running: Set<String>,
        excludingGames: Set<String> = []) throws {
        let entries = try list()
        var sizes: [String: Int64] = [:]
        var counts: [String: Int] = [:]
        for entry in entries {
            sizes[entry.name] = entry.bytes
            counts[entry.manifest.game, default: 0] += 1
        }
        var total = sizes.values.reduce(0, +)
        let candidates = entries.filter {
            $0.manifest.endedAt != nil && !running.contains($0.name) && !excludingGames.contains($0.manifest.game)
        }
        for entry in candidates where counts[entry.manifest.game, default: 0] > keepingPerGame {
            if try remove(entry) {
                counts[entry.manifest.game, default: 0] -= 1
                total -= sizes.removeValue(forKey: entry.name) ?? 0
            }
        }
        for entry in candidates where total > totalBytes && sizes[entry.name] != nil {
            if try remove(entry) { total -= sizes.removeValue(forKey: entry.name) ?? 0 }
        }
    }

    package func finalizeInterrupted(running: Set<String>, excludingGames: Set<String> = [], now: Date = Date()) throws {
        var firstFailure: (any Error)?
        for entry in try list() where !running.contains(entry.name) && !excludingGames.contains(entry.manifest.game) {
            do {
                guard let (folder, lock, manifest) = try claim(entry.name),
                    try manifest.endedAt == nil || folder.itemType(at: Self.wineMerge) == .regularFile else { continue }
                try withExtendedLifetime(lock) {
                    guard journalAllowsMaintenance(entry) else { return }
                    try RecordingLog.finalize(fs: folder, name: Self.wine, durable: false)
                    if manifest.endedAt == nil { try Self.end(folder, manifest: manifest, reason: "interrupted", at: now) }
                }
            } catch { if firstFailure == nil { firstFailure = error } }
        }
        if let firstFailure { throw firstFailure }
    }

    func claim(_ name: String) throws -> (ContainedFileSystem, InstallLock, RecordingManifest)? {
        guard let game = Self.game(for: name), let folder = try ContainedFileSystem(root: paths.root)
            .pinDirectoryIfPresent(at: SafeRelativePath("\(Self.root)/\(name)")),
            let manifest = try? Self.read(folder), manifest.game == game,
            let lock = try? InstallLock(fs: folder, path: Self.lock) else { return nil }
        let current = try Self.read(folder)
        guard current.game == game else { return nil }
        return (folder, lock, current)
    }

    private func remove(_ entry: Entry) throws -> Bool {
        guard let (folder, lock, info) = try claim(entry.name), info.endedAt == entry.manifest.endedAt,
            info.startedAt == entry.manifest.startedAt else { return false }
        return try withExtendedLifetime(lock) {
            guard journalAllowsMaintenance(entry) else { return false }
            try folder.removePinnedRoot(onlyIfEmpty: false)
            return true
        }
    }

    /// Recheck after acquiring the recording lock. A launcher may have published
    /// the journal and then quit since the maintenance scan began.
    private func journalAllowsMaintenance(_ entry: Entry) -> Bool {
        do { return try LaunchJournal(paths: paths).read(game: entry.manifest.game)?.recording != entry.name }
        catch { return false }
    }

    static func game(for name: String) -> String? {
        guard name.utf8.count <= 180, let parsed = LaunchLogFiles.parseName(name + ".log"),
            GameDefinition.find(parsed.game) != nil else { return nil }
        return parsed.game
    }

    static func read(_ fs: ContainedFileSystem) throws -> RecordingManifest {
        guard try fs.size(at: manifestPath, requiringSingleLink: true) != nil else {
            throw LauncherError.io("Missing recording manifest")
        }
        let manifest = try JSONDecoder().decode(RecordingManifest.self, from: fs.readFile(at: manifestPath, maxBytes: 8192))
        guard manifest.schema == 1, UUID(uuidString: manifest.bootSessionUUID) != nil, manifest.uptimeOffset.isFinite,
            manifest.startedAt.timeIntervalSince1970.isFinite, manifest.endedAt?.timeIntervalSince1970.isFinite != false,
            DebugModeSettings.Profile(rawValue: manifest.profile) != nil,
            manifest.topics.allSatisfy({ DebugModeSettings.Topic(rawValue: $0) != nil }),
            (manifest.endedAt == nil) == (manifest.stopReason == nil) else { throw LauncherError.io("Invalid recording manifest") }
        return manifest
    }

    static func end(_ fs: ContainedFileSystem, manifest: RecordingManifest, reason: String, at date: Date) throws {
        var finished = manifest
        finished.endedAt = date
        finished.stopReason = reason
        try write(finished, fs: fs)
    }

    static func write(_ manifest: RecordingManifest, fs: ContainedFileSystem) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try fs.writeLaunchAtomically(encoder.encode(manifest), to: manifestPath)
    }
}
