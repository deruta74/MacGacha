// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore

/// Windows versions explicitly supported by launch preparation.
public enum WineWindowsVersion: String, Sendable {
    case win11
}

public struct GameDataTransferRequest: Equatable, Sendable {
    public let gameID: String
    public let product: String
    public let installRoot: URL
    public let albumDataDirectory: String?

    public init(gameID: String, product: String, installRoot: URL, albumDataDirectory: String?) {
        self.gameID = gameID
        self.product = product
        self.installRoot = installRoot
        self.albumDataDirectory = albumDataDirectory
    }
}

/// Only Petit Planet prefixes participate in the browser workaround.
public enum PetitPlanetBrowserPolicy: Equatable, Sendable {
    case unchanged, restore, preferNative
}

/// Per-launch prefix state applied by LaunchPreparation.
public struct PreparationRequest: Equatable, Sendable {
    public let windowsVersion: WineWindowsVersion?
    public let retina: Bool
    public let steamShim: URL?
    public let dxmtExtras: [String]
    public let nvidiaKeys: Bool
    public let crypt32Native: Bool
    public let starRailFrameRate: StarRailFrameRate?
    public let starRailRegion: Region
    /// The ZZZ edition whose saved WebView render method is cleared, if any.
    public let webViewRenderReset: Region?
    public let petitPlanetBrowser: PetitPlanetBrowserPolicy
    public let wpfSoftwareRendering: Bool
    public let gameData: GameDataTransferRequest?

    public init(retina: Bool, steamShim: URL?, dxmtExtras: [String], nvidiaKeys: Bool, crypt32Native: Bool = false,
        starRailFrameRate: StarRailFrameRate? = nil, starRailRegion: Region = .global, windowsVersion: WineWindowsVersion? = nil,
        webViewRenderReset: Region? = nil, petitPlanetBrowser: PetitPlanetBrowserPolicy = .unchanged, wpfSoftwareRendering: Bool = false,
        gameData: GameDataTransferRequest? = nil) {
        self.windowsVersion = windowsVersion
        self.retina = retina; self.steamShim = steamShim
        self.dxmtExtras = dxmtExtras; self.nvidiaKeys = nvidiaKeys
        self.crypt32Native = crypt32Native
        self.starRailFrameRate = starRailFrameRate; self.starRailRegion = starRailRegion
        self.webViewRenderReset = webViewRenderReset
        self.petitPlanetBrowser = petitPlanetBrowser
        self.wpfSoftwareRendering = wpfSoftwareRendering
        self.gameData = gameData
    }
}
