// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Launch
import RuntimeManager

@MainActor extension AppModel {
    var supportsSurroundAudio: Bool { SurroundAudio.isSupported(on: operatingSystemVersion) }

    func surroundSound(for gameID: String) -> Bool { launchSettings(for: gameID).surroundSound }

    func setSurroundSound(_ enabled: Bool, for gameID: String) throws {
        var settings = launchSettings(for: gameID)
        settings.surroundSound = enabled
        try saveLaunchSettings(settings, for: gameID)
    }

    func surroundSystemSpatial(for gameID: String) -> Bool { launchSettings(for: gameID).surroundSystemSpatial }

    func setSurroundSystemSpatial(_ enabled: Bool, for gameID: String) throws {
        var settings = launchSettings(for: gameID)
        settings.surroundSystemSpatial = enabled
        try saveLaunchSettings(settings, for: gameID)
    }

    static let surroundFocusedLeadRange = LaunchSettings.surroundFocusedLeadRange
    static let surroundUnfocusedLeadRange = LaunchSettings.surroundUnfocusedLeadRange

    func surroundLowLatency(for gameID: String) -> Bool { launchSettings(for: gameID).surroundLowLatency }

    func setSurroundLowLatency(_ value: Bool, for gameID: String) throws {
        var settings = launchSettings(for: gameID)
        settings.surroundLowLatency = value
        try saveLaunchSettings(settings, for: gameID)
    }

    func surroundFocusedLeadMs(for gameID: String) -> Int? { launchSettings(for: gameID).surroundFocusedLeadMs }

    func setSurroundFocusedLeadMs(_ value: Int?, for gameID: String) throws {
        var settings = launchSettings(for: gameID)
        settings.surroundFocusedLeadMs = value
        try saveLaunchSettings(settings, for: gameID)
    }

    func surroundUnfocusedLeadMs(for gameID: String) -> Int? { launchSettings(for: gameID).surroundUnfocusedLeadMs }

    func setSurroundUnfocusedLeadMs(_ value: Int?, for gameID: String) throws {
        var settings = launchSettings(for: gameID)
        settings.surroundUnfocusedLeadMs = value
        try saveLaunchSettings(settings, for: gameID)
    }

    func offersSurroundPreview(for gameID: String) -> Bool {
        debugMode.enabled && offersSurround(for: gameID) && runtimeProfile(for: .d3dmetal) == SurroundAudio.wine1122BundleID
    }

    func usesSurroundPreview(for gameID: String) -> Bool {
        offersSurroundPreview(for: gameID) && surroundPreviewInstalled && surroundSound(for: gameID)
            && launchOptions(for: gameID).surroundPreview
    }

    func offersSurroundSystemSpatial(for gameID: String) -> Bool {
        if usesSurroundPreview(for: gameID) { return true }
        let backend = launchSettings(for: gameID).backend
        guard offersSurround(for: gameID), runtimeProfile(for: backend) == SurroundAudio.wine1122BundleID,
            let manifest = effectiveRuntimeManifest, let bundle = manifest.defaultBundle(for: backend) else { return false }
        if let runtimeCatalog {
            return runtimeCatalog.helper(kind: .surroundAudio, for: bundle.id)?.supportsSystemSpatial == true
        }
        let recommended = SurroundAudio.recommendedComponentID(for: bundle.id.rawValue)
        return manifest.components.first { $0.id.rawValue == recommended }?.supportsSystemSpatial == true
    }

    func offersSurround(for gameID: String) -> Bool {
        let settings = launchSettings(for: gameID)
        return LaunchResolver.offersSurroundSound(gameID, backend: settings.backend,
            runtimeBundleID: runtimeProfile(for: settings.backend), operatingSystemVersion: operatingSystemVersion)
    }
}
