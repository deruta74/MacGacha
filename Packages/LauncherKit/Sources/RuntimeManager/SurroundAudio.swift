// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore

/// Unix module ABI-scoped to one Wine bundle. Installing it never enables it;
/// launch integration opts in through a verified per-game runtime helper.
public enum SurroundAudio {
    /// The distributed Wine module requires macOS 26 or later.
    public static func isSupported(on version: OperatingSystemVersion) -> Bool { version.majorVersion >= 26 }

    public static let bundleID = "d3dmetal-wine11.20-gptk4.0b3"
    public static let wine1122BundleID = "d3dmetal-wine11.22mg1.0-gptk4.0b3"
    public static let bundleIDs: Set<String> = [bundleID, "d3dmetal-wine11.20mg1.0-gptk4.0b3", wine1122BundleID]
    public static let componentID = "surround-audio-wine-11.20-3"
    public static let wine1122ComponentID = "surround-audio-wine-11.22-1"
    public static let wine1122Revision2ComponentID = "surround-audio-wine-11.22-2"
    public static let wine1122Revision3ComponentID = "surround-audio-wine-11.22-3"
    public static func recommendedComponentID(for bundleID: String?) -> String? {
        guard let bundleID, bundleIDs.contains(bundleID) else { return nil }
        return bundleID == wine1122BundleID ? wine1122ComponentID : componentID
    }
    public static func profiles(for componentID: String) -> Set<String> {
        if componentID == wine1122ComponentID || componentID == wine1122Revision2ComponentID || componentID == wine1122Revision3ComponentID || componentID == SurroundPreview.id {
            return [wine1122BundleID]
        }
        if componentID == Self.componentID { return bundleIDs.subtracting([wine1122BundleID]) }
        return [bundleID]
    }
    public static func applies(game: String, backend: RuntimeBackend, bundleID: String?) -> Bool {
        guard backend == .d3dmetal, bundleID.map(Self.bundleIDs.contains) == true, let family = GameDefinition.find(game)?.family else { return false }
        return family == .genshin || family == .zzz
    }
    public static let version = String(componentID.dropFirst(ComponentKind.surroundAudio.idPrefix.count + 1))
    /// Accept historical revisions only at the exact contained module location.
    package static func moduleVersion(_ module: SafeRelativePath, runtimes: SafeRelativePath) throws -> SafeIdentifier {
        let prefix = runtimes.components + [ComponentKind.surroundAudio.rawValue]
        guard module.components.starts(with: prefix),
            module.components.count == prefix.count + 1 + modulePath.components.count,
            Array(module.components.suffix(modulePath.components.count)) == modulePath.components else {
            throw LauncherError.io("Invalid surround component location")
        }
        return try SafeIdentifier(module.components[prefix.count])
    }

    public static let modulePath = try! SafeRelativePath("x86_64-unix/winecoreaudio.so")
}

extension RuntimeComponent {
    /// Revisions are scoped to their Wine ABI. Wine 11.20 revision 3 is unrelated.
    public var supportsSystemSpatial: Bool {
        if id.rawValue == SurroundPreview.id { return isLocalDraft && sha256 == SurroundPreview.component.sha256 }
        let prefix = "wine-11.22-"
        guard kind == .surroundAudio, version.rawValue.hasPrefix(prefix) else { return false }
        let suffix = version.rawValue.dropFirst(prefix.count)
        guard let revision = UInt(suffix), String(revision) == suffix else { return false }
        return revision >= 3
    }
}
