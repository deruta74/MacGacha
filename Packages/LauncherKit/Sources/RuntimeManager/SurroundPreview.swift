// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore

/// One distribution pin, in a slot separate from both published and developer
/// builds. Downloading it cannot select a helper or replace a catalog version.
public enum SurroundPreview {
    public static let id = "surround-audio-wine-11.22-3-test"
    public static let component = try! RuntimeComponent(
        id: SafeIdentifier(id), kind: .surroundAudio, version: SafeIdentifier("wine-11.22-3-test"),
        sourceMode: .download,
        url: URL(string: "https://github.com/deruta74/MacGacha/releases/download/surround-audio-wine-11.22-3/surround-audio-wine-11.22-3.zip"),
        size: 310_011, installedSize: 1_181_008,
        sha256: Digest(algorithm: .sha256, hex: "dbd99f47021f1857f90872366f24690a24074b09b38bc0a4fb9ee6a3d4a0e9ee"),
        archive: .zip, license: ComponentLicense(name: "LGPL-2.1-or-later",
            url: URL(string: "https://github.com/deruta74/MacGacha/blob/main/compat/surround-audio/wine-11.22-rev3/NOTICE.md")!,
            redistributable: true, termsRevision: "surround-audio-wine-11.22-3")).asLocalDraft()
    private static let moduleDigest = try! Digest(algorithm: .sha256,
        hex: "b3dc946192b154f45a25d86a7e2d95a6c5ab23c8c537186cf99706053e8c52cf")

    /// Called on BlockingIO, including a second time with the session pin held.
    package static func verifiedRoot(in store: RuntimeStore) throws -> URL? {
        guard try store.installed().contains(where: { $0.isLocalDraft && component.matchesInstallation($0) }) else { return nil }
        return store.installURL(for: component)
    }

    /// RuntimeStore checks the same bytes for Settings, preflight and the pinned launch.
    static func verifies(_ record: InstalledComponent, at path: SafeRelativePath, in fs: ContainedFileSystem) throws -> Bool {
        guard record.isLocalDraft, component.matchesInstallation(record),
            let folder = try fs.pinDirectoryIfPresent(at: path),
            try folder.size(at: SurroundAudio.modulePath) == 135_072 else { return false }
        var hash = StreamingHasher(.sha256)
        hash.update(try folder.readFile(at: SurroundAudio.modulePath, maxBytes: 135_072))
        return hash.finalize() == moduleDigest
    }
}
