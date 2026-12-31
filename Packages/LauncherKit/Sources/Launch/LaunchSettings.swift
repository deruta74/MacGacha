// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore
import RuntimeManager

public enum MetalHUDContents: String, Codable, CaseIterable, Sendable {
    case standard, fpsOnly, full, custom

    public func elementString(custom: [MetalHUDElement]) -> String? {
        let elements: [MetalHUDElement]
        switch self {
        case .standard: return nil
        case .fpsOnly: elements = [.fps]
        case .full: elements = MetalHUDElement.allCases.filter { $0 != .fpsgraph && $0 != .rosetta }
        case .custom:
            let selected = Set(custom)
            elements = MetalHUDElement.allCases.filter { selected.contains($0) }
        }
        return elements.map(\.rawValue).joined(separator: ",")
    }
}

public enum MetalHUDElement: String, Codable, CaseIterable, Sendable {
    case device, rosetta, layersize, memory, refreshrate, thermal, gamemode
    case fps, fpsgraph, frameinterval, frameintervalgraph, gputime, presentdelay
}

public enum MetalHUDPosition: String, Codable, CaseIterable, Sendable {
    case topLeft = "topleft"
    case topCenter = "topcenter"
    case topRight = "topright"
    case centerLeft = "centerleft"
    case centered
    case centerRight = "centerright"
    case bottomLeft = "bottomleft"
    case bottomCenter = "bottomcenter"
    case bottomRight = "bottomright"
}

public enum MetalHUDSize: String, Codable, CaseIterable, Sendable {
    case small, standard, large

    public var scaleString: String? {
        switch self {
        case .small: "0.15"
        case .standard: nil
        case .large: "0.3"
        }
    }
}

/// Only fixed slot numbers enter prefix paths. Slot one preserves existing installations.
public enum AccountProfile: Int, Codable, CaseIterable, Sendable {
    case primary = 1, second, third, fourth, fifth, sixth, seventh, eighth

    func prefixNamespace(for game: String) -> String {
        self == .primary ? game : "\(game)-profile\(rawValue)"
    }
}

/// A shortcut can use a different prefix once. Automatic Play must still
/// match the selection persisted when the player requested the update.
public enum LaunchProfileChoice: Sendable, Equatable {
    case current
    case shortcut(AccountProfile)
    case afterUpdate(AccountProfile)
}

public struct LaunchSettings: Codable, Equatable, Sendable {
    // Preserve newer slot numbers across unrelated edits. Only known slots can form paths.
    public var profileSlot = AccountProfile.primary.rawValue
    public var accountProfile: AccountProfile? { AccountProfile(rawValue: profileSlot) }

    public func requireProfile() throws -> AccountProfile {
        guard let accountProfile else { throw LauncherError.io("Unsupported Wine profile") }
        return accountProfile
    }

    public var backend: RuntimeBackend
    public var retina: Bool
    public var frameLimit: Int?
    public var directX12: Bool
    public var compatibilityPatches: Bool
    public var display: DisplayChoice?
    public var surroundSound: Bool
    public var surroundSystemSpatial: Bool
    public var surroundLowLatency: Bool
    public static let surroundFocusedLeadRange = 60...500
    public static let surroundUnfocusedLeadRange = 60...1000
    public var surroundFocusedLeadMs: Int? {
        didSet { surroundFocusedLeadMs = Self.bound(surroundFocusedLeadMs, to: Self.surroundFocusedLeadRange) }
    }
    public var surroundUnfocusedLeadMs: Int? {
        didSet { surroundUnfocusedLeadMs = Self.bound(surroundUnfocusedLeadMs, to: Self.surroundUnfocusedLeadRange) }
    }

    private static func bound(_ ms: Int?, to range: ClosedRange<Int>) -> Int? {
        ms.map { min(range.upperBound, max(range.lowerBound, $0)) }
    }

    public var metalHUD: Bool
    public var metalHUDContents: MetalHUDContents
    public var metalHUDElements: [MetalHUDElement]
    public var metalHUDPosition: MetalHUDPosition
    public var metalHUDSize: MetalHUDSize
    public var unlockFPS: Bool
    public var unlockTarget: Int

    public init(backend: RuntimeBackend, retina: Bool, frameLimit: Int?, directX12: Bool, compatibilityPatches: Bool, display: DisplayChoice? = nil,
        unlockFPS: Bool = false, unlockTarget: Int = 120, surroundSound: Bool = false, surroundSystemSpatial: Bool = false,
        surroundLowLatency: Bool = false, surroundFocusedLeadMs: Int? = nil, surroundUnfocusedLeadMs: Int? = nil, metalHUD: Bool = false,
        metalHUDContents: MetalHUDContents = .standard, metalHUDElements: [MetalHUDElement] = [.fps, .frameinterval, .gputime],
        metalHUDPosition: MetalHUDPosition = .topRight, metalHUDSize: MetalHUDSize = .standard) {
        self.backend = backend; self.retina = retina; self.frameLimit = frameLimit
        self.directX12 = directX12; self.compatibilityPatches = compatibilityPatches; self.display = display
        self.unlockFPS = unlockFPS; self.unlockTarget = unlockTarget; self.surroundSound = surroundSound
        self.surroundSystemSpatial = surroundSystemSpatial
        self.surroundLowLatency = surroundLowLatency
        self.surroundFocusedLeadMs = Self.bound(surroundFocusedLeadMs, to: Self.surroundFocusedLeadRange)
        self.surroundUnfocusedLeadMs = Self.bound(surroundUnfocusedLeadMs, to: Self.surroundUnfocusedLeadRange)
        self.metalHUD = metalHUD
        self.metalHUDContents = metalHUDContents; self.metalHUDElements = metalHUDElements
        self.metalHUDPosition = metalHUDPosition; self.metalHUDSize = metalHUDSize
    }

    public static func defaults(for game: String) -> Self {
        Self(backend: .d3dmetal, retina: false, frameLimit: GameDefinition.find(game)?.family == .zzz ? nil : 60,
            directX12: GameDefinition.find(game)?.family == .zzz, compatibilityPatches: true)
    }

    private enum CodingKeys: CodingKey { case accountProfile, backend, retina, frameLimit, directX12, compatibilityPatches, display, unlockFPS, unlockTarget, surroundSound, surroundSystemSpatial,
        surroundLowLatency, surroundFocusedLeadMs, surroundUnfocusedLeadMs, metalHUD,
        metalHUDContents, metalHUDElements, metalHUDPosition, metalHUDSize }
    // The store supplies the game so absent fields get that game's defaults.
    // A standalone decoder uses the shared defaults (60 FPS, DirectX 12 off).
    static let gameKey = CodingUserInfoKey(rawValue: "MacGacha.launchSettings.game")!
    public init(from decoder: any Decoder) throws {
        let defaults = Self.defaults(for: decoder.userInfo[Self.gameKey] as? String ?? "")
        let c = try decoder.container(keyedBy: CodingKeys.self)
        backend = try c.decodeIfPresent(RuntimeBackend.self, forKey: .backend) ?? defaults.backend
        retina = try c.decodeIfPresent(Bool.self, forKey: .retina) ?? defaults.retina
        frameLimit = c.contains(.frameLimit) ? try c.decodeIfPresent(Int.self, forKey: .frameLimit) : defaults.frameLimit
        directX12 = try c.decodeIfPresent(Bool.self, forKey: .directX12) ?? defaults.directX12
        compatibilityPatches = try c.decodeIfPresent(Bool.self, forKey: .compatibilityPatches) ?? defaults.compatibilityPatches
        display = try c.decodeIfPresent(DisplayChoice.self, forKey: .display)
        surroundSound = try c.decodeIfPresent(Bool.self, forKey: .surroundSound) ?? false
        surroundLowLatency = try c.decodeIfPresent(Bool.self, forKey: .surroundLowLatency) ?? false
        surroundFocusedLeadMs = Self.bound(try c.decodeIfPresent(Int.self, forKey: .surroundFocusedLeadMs), to: Self.surroundFocusedLeadRange)
        surroundUnfocusedLeadMs = Self.bound(try c.decodeIfPresent(Int.self, forKey: .surroundUnfocusedLeadMs), to: Self.surroundUnfocusedLeadRange)
        surroundSystemSpatial = try c.decodeIfPresent(Bool.self, forKey: .surroundSystemSpatial) ?? false
        if c.contains(.accountProfile) {
            // Reserve zero for malformed selections so they cannot silently launch slot one.
            profileSlot = (try? c.decode(Int.self, forKey: .accountProfile)) ?? 0
        }
        metalHUD = try c.decodeIfPresent(Bool.self, forKey: .metalHUD) ?? false
        // Unknown HUD names in hand-edited files do not discard unrelated settings.
        metalHUDContents = MetalHUDContents(rawValue: try c.decodeIfPresent(String.self, forKey: .metalHUDContents) ?? "") ?? defaults.metalHUDContents
        // Hand-edited or newer files may repeat or name unknown elements. Keep the
        // first of each known one, and fall back to the defaults rather than an empty set.
        var seen = Set<MetalHUDElement>()
        let elements = try c.decodeIfPresent([String].self, forKey: .metalHUDElements)?
            .compactMap(MetalHUDElement.init(rawValue:)).filter { seen.insert($0).inserted } ?? []
        metalHUDElements = elements.isEmpty ? defaults.metalHUDElements : elements
        metalHUDPosition = MetalHUDPosition(rawValue: try c.decodeIfPresent(String.self, forKey: .metalHUDPosition) ?? "") ?? defaults.metalHUDPosition
        metalHUDSize = MetalHUDSize(rawValue: try c.decodeIfPresent(String.self, forKey: .metalHUDSize) ?? "") ?? defaults.metalHUDSize
        unlockFPS = try c.decodeIfPresent(Bool.self, forKey: .unlockFPS) ?? defaults.unlockFPS
        unlockTarget = try c.decodeIfPresent(Int.self, forKey: .unlockTarget) ?? defaults.unlockTarget
        try validate(for: decoder.userInfo[Self.gameKey] as? String)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(backend, forKey: .backend); try c.encode(retina, forKey: .retina)
        // Explicit null means Off; an absent key means use the game's default.
        try c.encode(frameLimit, forKey: .frameLimit)
        try c.encode(directX12, forKey: .directX12); try c.encode(compatibilityPatches, forKey: .compatibilityPatches)
        try c.encodeIfPresent(display, forKey: .display)
        try c.encode(surroundSound, forKey: .surroundSound)
        try c.encode(surroundLowLatency, forKey: .surroundLowLatency)
        try c.encode(surroundFocusedLeadMs, forKey: .surroundFocusedLeadMs)
        try c.encode(surroundUnfocusedLeadMs, forKey: .surroundUnfocusedLeadMs)
        try c.encode(surroundSystemSpatial, forKey: .surroundSystemSpatial)
        try c.encode(profileSlot, forKey: .accountProfile)
        try c.encode(metalHUD, forKey: .metalHUD)
        try c.encode(metalHUDContents, forKey: .metalHUDContents)
        try c.encode(metalHUDElements, forKey: .metalHUDElements)
        try c.encode(metalHUDPosition, forKey: .metalHUDPosition)
        try c.encode(metalHUDSize, forKey: .metalHUDSize)
        try c.encode(unlockFPS, forKey: .unlockFPS); try c.encode(unlockTarget, forKey: .unlockTarget)
    }

    public func validate(for game: String? = nil) throws {
        try display?.validate()
        if metalHUDContents == .custom, metalHUDElements.isEmpty {
            throw LauncherError.io("Custom Metal HUD must contain at least one element")
        }
        if let frameLimit, ![30, 60, 90, 120].contains(frameLimit) {
            throw LauncherError.io("Frame limit must be Off, 30, 60, 90 or 120")
        }
        guard (61...360).contains(unlockTarget) else { throw LauncherError.io("Unlock target must be between 61 and 360") }
        if let game, GameDefinition.find(game)?.family == .starrail, unlockTarget != 120 {
            throw LauncherError.io("Star Rail unlock target must be 120")
        }
    }
}
