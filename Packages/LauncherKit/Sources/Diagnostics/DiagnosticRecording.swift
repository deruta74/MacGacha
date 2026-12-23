// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import LauncherCore

/// Locally discovered, manifest-owned recording excerpts for ordinary Diagnostics.
public struct DiagnosticRecording: Sendable {
    package let game: String
    package let folder: String
    package let wine: ContainedFileSystem.OwnedFileIdentity?
    package let timeline: ContainedFileSystem.OwnedFileIdentity?
    package let digests: Set<String>
    package let summarySanitized: Bool

    package init(game: String, folder: String, wine: ContainedFileSystem.OwnedFileIdentity?,
        timeline: ContainedFileSystem.OwnedFileIdentity?, digests: Set<String>, summarySanitized: Bool = false) {
        self.game = game
        self.folder = folder
        self.wine = wine
        self.timeline = timeline
        self.digests = digests
        self.summarySanitized = summarySanitized
    }
}
