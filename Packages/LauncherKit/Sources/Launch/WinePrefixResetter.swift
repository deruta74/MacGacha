// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore
import RuntimeManager

public protocol WinePrefixResetting: Sendable {
    func preview(game: String) async throws -> WinePrefixResetPreview
    func reset(game: String, preview: WinePrefixResetPreview?) async throws
    func requestGameDataCopy(game: String, profile: AccountProfile) async throws -> Int
    /// Read-only count of this profile's prefixes with a registry, the current one included.
    func gameDataPrefixCount(game: String, profile: AccountProfile) async throws -> Int
}

public struct WinePrefixResetter: WinePrefixResetting {
    private let paths: AppPaths
    private let prefixes: PrefixManager
    private let log: EventLog
    private let beforeReset: @Sendable () throws -> Void
    public init(paths: AppPaths, inspector: any ProcessInspector = SystemProcessInspector(), wineServerRoot: URL? = nil, log: EventLog? = nil) {
        self.paths = paths
        self.beforeReset = {}
        self.prefixes = PrefixManager(paths: paths, runner: SystemProcessRunner(), inspector: inspector, wineServerRoot: wineServerRoot)
        self.log = log ?? EventLog(directory: paths.logs)
    }

    package init(paths: AppPaths, inspector: any ProcessInspector, beforeReset: @escaping @Sendable () throws -> Void) {
        self.paths = paths; self.beforeReset = beforeReset
        self.prefixes = PrefixManager(paths: paths, runner: SystemProcessRunner(), inspector: inspector)
        self.log = EventLog(directory: paths.logs)
    }

    public func preview(game: String) async throws -> WinePrefixResetPreview {
        try await BlockingIO.run { try prefixes.resetPreview(game: game) }
    }

    public func reset(game: String, preview: WinePrefixResetPreview? = nil) async throws {
        let count = try await BlockingIO.run {
            guard GameDefinition.find(game) != nil else { throw LauncherError.io("Unknown game edition") }
            let session = try SessionLock.acquire(paths: paths, game: game)
            defer { withExtendedLifetime(session) {} }
            try LaunchMutationBarrier.requireNoJournal(paths: paths, game: game)
            let components = try RuntimeStore(paths: paths).installed().map { "\($0.kind.idPrefix)-\($0.version)" }
            let pins = try RuntimePin.pin(paths: paths, componentIDs: components)
            defer { withExtendedLifetime(pins) {} }
            try LaunchMutationBarrier.requireNoJournal(paths: paths, game: game)
            try beforeReset()
            return try prefixes.resetPrefixes(game: game, preview: preview)
        }
        log.post(.info, "launch", "Wine prefixes reset", metadata: ["game": game, "count": String(count)])
    }

    public func requestGameDataCopy(game: String, profile: AccountProfile) async throws -> Int {
        let count = try await BlockingIO.run {
            guard GameDefinition.find(game) != nil else { throw LauncherError.io("Unknown game edition") }
            let session = try SessionLock.acquire(paths: paths, game: game)
            defer { withExtendedLifetime(session) {} }
            try LaunchMutationBarrier.requireNoJournal(paths: paths, game: game)
            guard let scan = try scanPrefixes(game: game, profile: profile) else { return 0 }
            for marker in scan.markers { try scan.fs.removeFile(at: marker) }
            // Only the count is returned, so excluding the newest registry needs no sort.
            return max(0, scan.registries - 1)
        }
        log.post(.info, "gameData", "requested",
            metadata: ["outcome": "requested", "sources": String(count), "values": "0", "albumEntries": "0"])
        return count
    }

    public func gameDataPrefixCount(game: String, profile: AccountProfile) async throws -> Int {
        try await BlockingIO.run {
            guard GameDefinition.find(game) != nil else { throw LauncherError.io("Unknown game edition") }
            return try scanPrefixes(game: game, profile: profile)?.registries ?? 0
        }
    }

    private func scanPrefixes(game: String, profile: AccountProfile) throws -> (fs: ContainedFileSystem, registries: Int, markers: [SafeRelativePath])? {
        let app = try ContainedFileSystem(root: paths.root)
        guard let fs = try app.pinDirectoryIfPresent(at: SafeRelativePath("Prefixes")) else { return nil }
        let namespace = profile.prefixNamespace(for: game)
        var registries = 0
        var markers: [SafeRelativePath] = []
        for prefix in try fs.contentsOfRootDirectory() {
            try Task.checkCancellation()
            guard GameDataTransfer.isSourcePrefixName(prefix.description, gameID: namespace),
                  try fs.itemType(at: prefix, allowingLeafSymlink: true) == .directory else { continue }
            let registry = try SafeRelativePath("\(prefix)/user.reg")
            if try fs.modificationDate(at: registry) != nil { registries += 1 }
            let marker = try SafeRelativePath("\(prefix)/\(GameDataTransfer.markerName)")
            if let type = try fs.itemType(at: marker, allowingLeafSymlink: true) {
                guard type == .regularFile else { throw LauncherError.unsafePath(marker.description) }
                markers.append(marker)
            }
        }
        return (fs, registries, markers)
    }
}
