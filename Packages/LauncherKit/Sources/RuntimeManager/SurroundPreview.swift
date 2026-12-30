// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import DownloadEngine
import LauncherCore
import Synchronization

/// One distribution pin, in a slot separate from both published and developer
/// builds. Importing it cannot select a helper or replace a catalog version.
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

    public static func install(archive: URL, paths: AppPaths) -> ComponentInstallStream {
        let fetcher = ChunkFetcher(http: PreviewArchive(file: archive), retry: RetryPolicy(maxAttempts: 1),
            sleeper: ContinuousSleeper())
        return ComponentInstaller(store: RuntimeStore(paths: paths), consent: ConsentStore(url: paths.consent, root: paths.root),
            fetcher: fetcher, extractor: ArchiveExtractor(runner: SystemProcessRunner()), disk: SystemDiskSpaceProbe())
            .install(component)
    }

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

    /// Feed only the selected regular file into the ordinary size, SHA-256,
    /// extraction and publication pipeline. No HTTP fallback or local catalog.
    private struct PreviewArchive: HTTPClient {
        let file: URL

        func post(_ url: URL) async throws -> (HTTPResponseHead, HTTPBody) {
            throw LauncherError.io("Unexpected preview operation")
        }

        func get(_ url: URL, byteRangeFrom offset: Int64?) async throws -> (HTTPResponseHead, HTTPBody) {
            guard file.isFileURL, url == component.url, let length = component.size else {
                throw LauncherError.io("Invalid preview source")
            }
            let data = try await BlockingIO.run {
                let fs = try ContainedFileSystem(root: file.deletingLastPathComponent())
                let name = try SafeRelativePath(file.lastPathComponent)
                guard name.components.count == 1, try fs.size(at: name) == length else {
                    throw LauncherError.io("Invalid preview archive")
                }
                return try fs.readFile(at: name, maxBytes: Int(length))
            }
            let pending = Mutex<Data?>(data)
            return (HTTPResponseHead(status: 200, contentLength: length),
                HTTPBody(next: { pending.withLock { value in defer { value = nil }; return value } }))
        }
    }
}
