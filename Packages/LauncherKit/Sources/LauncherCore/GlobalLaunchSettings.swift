// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation

/// Global preferences, separate from each game's launch recipe settings.
public struct GlobalLaunchSettings: Codable, Equatable, Sendable {
    public var wishHistoryEnabled: Bool
    public var downloadSpeedLimit: Int64?
    public var downloadWhilePlaying: Bool
    public var playingDownloadSpeedLimit: Int64
    public var sessionLogsEnabled: Bool
    public var gameModeEnabled: Bool
    public var autoUpdateDependencies: Bool
    public var notificationsEnabled: Bool
    public var genshinFpsRiskAcknowledged: Bool
    public var batteryFrameLimit: Int? {
        didSet { batteryFrameLimit = batteryFrameLimit.flatMap(Self.validBatteryFrameLimit) }
    }

    public static func validBatteryFrameLimit(_ value: Int) -> Int? {
        value == 30 || value == 60 ? value : nil
    }

    public init(sessionLogsEnabled: Bool = true, gameModeEnabled: Bool = true, genshinFpsRiskAcknowledged: Bool = false,
        autoUpdateDependencies: Bool = true, wishHistoryEnabled: Bool = false, notificationsEnabled: Bool = true, downloadSpeedLimit: Int64? = nil,
        downloadWhilePlaying: Bool = false, playingDownloadSpeedLimit: Int64 = 10_000_000, batteryFrameLimit: Int? = nil) {
        self.downloadSpeedLimit = downloadSpeedLimit
        self.downloadWhilePlaying = downloadWhilePlaying
        self.playingDownloadSpeedLimit = playingDownloadSpeedLimit
        self.sessionLogsEnabled = sessionLogsEnabled; self.gameModeEnabled = gameModeEnabled
        self.genshinFpsRiskAcknowledged = genshinFpsRiskAcknowledged
        self.autoUpdateDependencies = autoUpdateDependencies
        self.wishHistoryEnabled = wishHistoryEnabled
        self.notificationsEnabled = notificationsEnabled
        self.batteryFrameLimit = batteryFrameLimit.flatMap(Self.validBatteryFrameLimit)
    }
    private enum CodingKeys: CodingKey { case sessionLogsEnabled, gameModeEnabled, genshinFpsRiskAcknowledged, autoUpdateDependencies, wishHistoryEnabled, notificationsEnabled, downloadSpeedLimit, downloadWhilePlaying, playingDownloadSpeedLimit, batteryFrameLimit }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        wishHistoryEnabled = try values.decodeIfPresent(Bool.self, forKey: .wishHistoryEnabled) ?? false
        downloadSpeedLimit = try values.decodeIfPresent(Int64.self, forKey: .downloadSpeedLimit)
        downloadWhilePlaying = try values.decodeIfPresent(Bool.self, forKey: .downloadWhilePlaying) ?? false
        playingDownloadSpeedLimit = try values.decodeIfPresent(Int64.self, forKey: .playingDownloadSpeedLimit) ?? 10_000_000
        sessionLogsEnabled = try values.decodeIfPresent(Bool.self, forKey: .sessionLogsEnabled) ?? true
        gameModeEnabled = try values.decodeIfPresent(Bool.self, forKey: .gameModeEnabled) ?? true
        autoUpdateDependencies = try values.decodeIfPresent(Bool.self, forKey: .autoUpdateDependencies) ?? true
        notificationsEnabled = try values.decodeIfPresent(Bool.self, forKey: .notificationsEnabled) ?? true
        genshinFpsRiskAcknowledged = try values.decodeIfPresent(Bool.self, forKey: .genshinFpsRiskAcknowledged) ?? false
        batteryFrameLimit = try values.decodeIfPresent(Int.self, forKey: .batteryFrameLimit).flatMap(Self.validBatteryFrameLimit)
    }
}

/// Blocking filesystem I/O; async callers use BlockingIO.run.
public struct GlobalLaunchSettingsStore: Sendable {
    private let paths: AppPaths
    public init(paths: AppPaths) { self.paths = paths }
    public func load() throws -> GlobalLaunchSettings {
        let fs = try ContainedFileSystem(root: paths.root)
        let path = try SafeRelativePath("launch-settings.json")
        guard try fs.itemType(at: path) != nil else { return GlobalLaunchSettings() }
        let bytes = try fs.readFile(at: path, maxBytes: 65_536)
        do { return try JSONDecoder().decode(GlobalLaunchSettings.self, from: bytes) }
        catch { throw LauncherError.io("Invalid global launch settings") }
    }
    public func save(_ settings: GlobalLaunchSettings) throws {
        let fs = try ContainedFileSystem(root: paths.root)
        try fs.createRootDurably()
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try fs.writeAtomically(encoder.encode(settings), to: SafeRelativePath("launch-settings.json"))
    }
}
