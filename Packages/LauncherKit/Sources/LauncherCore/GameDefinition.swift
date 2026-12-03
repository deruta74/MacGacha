// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation

public enum GameFamily: String, Sendable, Hashable, CaseIterable { case genshin, starrail, zzz, honkaiImpact, petitPlanet }

public struct VoiceOption: Sendable, Hashable {
    public let code: String
    public let name: String
    public init(code: String, name: String) { self.code = code; self.name = name }
}

public struct GameDefinition: Sendable, Hashable, Identifiable {
    public let id: String
    public let biz: String
    public let region: Region
    public let gameID: String
    public let voices: [VoiceOption]
    public let family: GameFamily
    public init(id: String, biz: String, region: Region = .global, gameID: String, voices: [VoiceOption], family: GameFamily? = nil) {
        self.id = id; self.biz = biz; self.region = region; self.gameID = gameID; self.voices = voices
        self.family = if let family { family }
            else if biz.hasPrefix("hkrpg_") { .starrail }
            else if biz.hasPrefix("nap_") { .zzz }
            else if biz.hasPrefix("bh3_") { .honkaiImpact }
            else if biz.hasPrefix("hyg_") { .petitPlanet }
            else { .genshin }
    }

    public static func find(_ id: String) -> Self? { all.first { $0.id == id } }
    public static func inRegion(_ region: Region) -> [Self] { all.filter { $0.region == region } }

    /// Pin HI3 and Petit Planet editions to their exact HoYoPlay records.
    package var requiredPublisherID: String? {
        switch family {
        case .honkaiImpact, .petitPlanet: gameID
        case .genshin, .starrail, .zzz: nil
        }
    }
    public var honkaiImpactServer: HonkaiImpactServer? {
        family == .honkaiImpact && region == .global ? HonkaiImpactServer(rawValue: id) : nil
    }

    public var executableName: String {
        switch family {
        case .genshin: region == .global ? "GenshinImpact.exe" : "YuanShen.exe"
        case .starrail: "StarRail.exe"
        case .zzz: "ZenlessZoneZero.exe"
        case .honkaiImpact: "BH3.exe"
        case .petitPlanet: "PetitPlanet.exe"
        }
    }
    public var dataDirectoryName: String { String(executableName.dropLast(4)) + "_Data" }
    /// In-game camera output, relative to the installation root.
    public var screenshotsPath: SafeRelativePath? {
        guard family != .petitPlanet else { return nil }
        // Fixed registry literals are validated once at their use boundary.
        return try! SafeRelativePath(family == .starrail ? "StarRail_Data/ScreenShots" : "ScreenShot")
    }
    /// Folder names are edition identities, independent of the interface language.
    public var defaultInstallDirectoryName: String {
        switch (family, region) {
        case (.genshin, .global): "Genshin Impact"
        case (.starrail, .global): "Honkai: Star Rail"
        case (.zzz, .global): "Zenless Zone Zero"
        case (.honkaiImpact, .global): (honkaiImpactServer ?? .europeAmericas).installDirectoryName
        case (.petitPlanet, .global): "Petit Planet Game"
        case (.genshin, .mainlandChina): "原神"
        case (.starrail, .mainlandChina): "崩坏星穹铁道"
        case (.zzz, .mainlandChina): "绝区零"
        case (.honkaiImpact, .mainlandChina): "崩坏3"
        case (.petitPlanet, .mainlandChina): "星布谷地"
        }
    }
    /// Canonical system app identity, independent of the interface language.
    public var gameApplicationName: String {
        if family == .petitPlanet && region == .global { return "Petit Planet" }
        return region == .mainlandChina ? unityLogProductName : defaultInstallDirectoryName
    }

    /// Unity's product name differs from the installation directory name.
    public var unityLogProductName: String {
        switch (family, region) {
        case (.genshin, .global): "Genshin Impact"
        case (.starrail, .global): "Star Rail"
        case (.zzz, .global): "ZenlessZoneZero"
        case (.honkaiImpact, .global): (honkaiImpactServer ?? .europeAmericas).unityLogProductName
        case (.petitPlanet, .global): "PetitPlanet"
        case (.genshin, .mainlandChina): "原神"
        case (.starrail, .mainlandChina): "崩坏：星穹铁道"
        case (.zzz, .mainlandChina): "绝区零"
        case (.honkaiImpact, .mainlandChina): "崩坏3"
        case (.petitPlanet, .mainlandChina): "星布谷地"
        }
    }

    public static let all: [GameDefinition] = {
        let voices = [VoiceOption(code: "zh-cn", name: "Chinese"), VoiceOption(code: "en-us", name: "English"),
            VoiceOption(code: "ja-jp", name: "Japanese"), VoiceOption(code: "ko-kr", name: "Korean")]
        return [GameDefinition(id: "genshin", biz: "hk4e_global", region: .global, gameID: "gopR6Cufr3", voices: voices, family: .genshin),
            GameDefinition(id: "starrail", biz: "hkrpg_global", region: .global, gameID: "4ziysqXOQ8", voices: voices, family: .starrail),
            GameDefinition(id: "zzz", biz: "nap_global", region: .global, gameID: "U5hbdsT9W7", voices: voices, family: .zzz)]
            + HonkaiImpactServer.allCases.map(\.definition)
            + [GameDefinition(id: "petit-planet", biz: "hyg_global", region: .global, gameID: "viiywh5G2H", voices: voices, family: .petitPlanet),
            GameDefinition(id: "genshin-cn", biz: "hk4e_cn", region: .mainlandChina, gameID: "1Z8W5NHUQb", voices: voices, family: .genshin),
            GameDefinition(id: "starrail-cn", biz: "hkrpg_cn", region: .mainlandChina, gameID: "64kMb5iAWu", voices: voices, family: .starrail),
            GameDefinition(id: "zzz-cn", biz: "nap_cn", region: .mainlandChina, gameID: "x6znKlJ0xK", voices: voices, family: .zzz),
            GameDefinition(id: "hi3-cn", biz: "bh3_cn", region: .mainlandChina, gameID: "osvnlOc0S8", voices: [], family: .honkaiImpact),
            GameDefinition(id: "petit-planet-cn", biz: "hyg_cn", region: .mainlandChina, gameID: "ERYDdvf0w8", voices: voices, family: .petitPlanet)]
    }()
}

/// HoYoPlay cards without an installable game edition.
public enum CatalogGame: String, CaseIterable, Sendable {
    case nexusAnima = "honkai-nexus-anima"
    case nexusAnimaCN = "honkai-nexus-anima-cn"

    public var region: Region {
        switch self {
        case .nexusAnima: .global
        case .nexusAnimaCN: .mainlandChina
        }
    }

    public var publisherID: String {
        switch self {
        case .nexusAnima: "yneO4yGc4x"
        case .nexusAnimaCN: "m8TGERqknS"
        }
    }

    public var website: URL {
        switch self {
        case .nexusAnima: URL(string: "https://hna.hoyoverse.com")!
        case .nexusAnimaCN: URL(string: "https://yyjl.mihoyo.com")!
        }
    }

    public static func artRegion(for id: String) -> Region? {
        Self(rawValue: id)?.region ?? GameDefinition.find(id)?.region
    }

    // The existing Global pre-registration card is art-only.
    package var includesEvents: Bool { self == .nexusAnimaCN }

    public static func eventsRegion(for id: String) -> Region? {
        if let card = Self(rawValue: id), card.includesEvents { return card.region }
        return GameDefinition.find(id)?.region
    }
}
