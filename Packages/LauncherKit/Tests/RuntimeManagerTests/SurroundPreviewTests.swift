// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore
import RuntimeManager
import TestSupport
import Testing

struct SurroundPreviewTests {
    @Test func previewNeverOccupiesAPublishedSlotOrTrustsAnOldReceipt() throws {
        let component = SurroundPreview.component
        #expect(component.id.rawValue != SurroundAudio.wine1122Revision3ComponentID)
        #expect(component.supportsSystemSpatial)
        #expect(SurroundAudio.profiles(for: component.id.rawValue) == [SurroundAudio.wine1122BundleID])
        let receipt = try InstalledComponent(kind: .surroundAudio, version: component.version.rawValue,
            installedAt: .now, source: .download)
        #expect(!component.matchesInstallation(receipt))
        let temp = try TempDir()
        let store = RuntimeStore(paths: AppPaths(root: temp.url))
        #expect(try SurroundPreview.verifiedRoot(in: store) == nil)
    }

    @Test(arguments: ["missing", "short", "wrong", "offline"])
    func rejectsInvalidDownloadsWithoutPublishing(_ kind: String) async throws {
        let temp = try TempDir(), paths = AppPaths(root: temp.url), store = RuntimeStore(paths: paths)
        let http = MockCDN()
        let url = try #require(SurroundPreview.component.url)
        #expect(RuntimeArchivePolicy.allows(url))
        if kind != "missing" { http.serve(url.path, data: Data(repeating: 7, count: kind == "short" ? 20 : 310011)) }
        if kind == "offline" { http.enqueueFault(url.path, .transportError) }
        await #expect(throws: LauncherError.self) {
            for try await event in installSurroundFixture(paths: paths, http: http) {
                if case .failed(let error) = event { throw error }
            }
        }
        // The engine retries a size or digest mismatch once, even without transport retries.
        let attempts = kind == "short" || kind == "wrong" ? 2 : 1
        #expect(http.requestLog.map(\.path) == Array(repeating: String(url.path.dropFirst()), count: attempts))
        #expect(try store.installed().isEmpty)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MACGACHA_SURROUND_AUDIO_1122_REV3_BUILD"] != nil))
    func verifiedPreviewInstallsChecksModuleAndRemovesSeparately() async throws {
        let build = try #require(ProcessInfo.processInfo.environment["MACGACHA_SURROUND_AUDIO_1122_REV3_BUILD"])
        let source = URL(fileURLWithPath: build).appendingPathComponent("surround-audio-wine-11.22-3.zip")
        let temp = try TempDir(), paths = AppPaths(root: temp.url), store = RuntimeStore(paths: paths)
        let http = MockCDN()
        http.serve(try #require(SurroundPreview.component.url).path, data: try Data(contentsOf: source))
        var completed = false
        for try await event in installSurroundFixture(paths: paths, http: http) {
            if case .phase(.completed) = event { completed = true }
        }
        #expect(completed)
        let installed = try #require(store.installed().first)
        #expect(installed.isLocalDraft && SurroundPreview.component.matchesInstallation(installed))
        let root = try #require(try SurroundPreview.verifiedRoot(in: store))
        #expect(root == store.installURL(for: SurroundPreview.component))
        let fs = try ContainedFileSystem(root: root)
        var changed = try fs.readFile(at: SurroundAudio.modulePath, maxBytes: 200_000)
        changed[0] ^= 1
        try fs.writeLaunchAtomically(changed, to: SurroundAudio.modulePath)
        #expect(try SurroundPreview.verifiedRoot(in: store) == nil)
        let scan = try store.scan()
        #expect(scan.components.isEmpty)
        let damaged = try #require(scan.invalid.first)
        #expect(damaged.kind == .surroundAudio && damaged.rawName == installed.version && damaged.removable)
        for try await event in installSurroundFixture(paths: paths, http: http) {
            if case .failed(let error) = event { throw error }
        }
        #expect(try SurroundPreview.verifiedRoot(in: store) == root)
        #expect(try store.scan().invalid.isEmpty)
        try store.remove(try #require(store.installed().first))
        #expect(try store.installed().isEmpty)
    }
}
