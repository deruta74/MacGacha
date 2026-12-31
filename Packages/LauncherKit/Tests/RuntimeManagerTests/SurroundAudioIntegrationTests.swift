// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import Testing
import LauncherCore
import DownloadEngine
import RuntimeManager
import TestSupport

struct SurroundAudioIntegrationTests {
    @Test(.timeLimit(.minutes(3)), .enabled(if: ProcessInfo.processInfo.environment["MACGACHA_SURROUND_AUDIO_BUILD"] != nil))
    func verifiesInstallsAndLoadsBuiltModuleWithoutWine() async throws {
        try await verify(variable: "MACGACHA_SURROUND_AUDIO_BUILD", id: SurroundAudio.componentID,
            archive: "surround-audio-wine-11.20-2.zip", checker: "check-surround-audio.py")
    }

    @Test(.timeLimit(.minutes(3)), .enabled(if: ProcessInfo.processInfo.environment["MACGACHA_SURROUND_AUDIO_1122_BUILD"] != nil))
    func verifiesInstallsAndLoads1122ModuleWithoutWine() async throws {
        try await verify(variable: "MACGACHA_SURROUND_AUDIO_1122_BUILD", id: SurroundAudio.wine1122ComponentID,
            archive: "surround-audio-wine-11.22-1.zip", checker: "check-surround-audio-1122.py")
    }

    @Test func revision3IsPinnedLocallyWithoutChangingPublishedDefaults() throws {
        let url = Self.repository.appendingPathComponent("App/Resources/runtime-manifest.json")
        let local = try RuntimeManifest.load(from: url, includeDraftComponents: true)
        let fs = try ContainedFileSystem(root: Self.repository)
        let published = try JSONDecoder().decode(RuntimeManifest.self,
            from: fs.readFile(at: SafeRelativePath("App/Resources/runtime-manifest.json"), maxBytes: 1 << 20))
        let descriptor = try JSONDecoder().decode(RuntimeComponent.self,
            from: fs.readFile(at: SafeRelativePath("compat/surround-audio/wine-11.22-rev3/test-component.json"), maxBytes: 4096))
        #expect(descriptor.id.rawValue == SurroundAudio.wine1122Revision3ComponentID)
        #expect(try RuntimeManifest.load(from: url).component(id: descriptor.id) == nil)
        #expect(published.component(id: descriptor.id) == nil)
        #if DEBUG
        let bundled = try #require(local.component(id: descriptor.id))
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        #expect(try encoder.encode(bundled) == encoder.encode(descriptor))
        #else
        #expect(local.component(id: descriptor.id) == nil)
        #endif
        #expect(descriptor.supportsSystemSpatial)
        #expect(SurroundAudio.profiles(for: descriptor.id.rawValue) == [SurroundAudio.wine1122BundleID])
        #expect(RuntimeCatalog.bundled(local).recommendedHelpers == RuntimeCatalog.bundled(published).recommendedHelpers)
    }

    @Test func localDraftCannotReplacePublishedComponents() throws {
        let temp = try TempDir()
        let bytes = try ContainedFileSystem(root: Self.repository).readFile(
            at: SafeRelativePath("compat/surround-audio/wine-11.22-rev3/test-component.json"), maxBytes: 4096)
        let item = try JSONSerialization.jsonObject(with: bytes)
        let data = try JSONSerialization.data(withJSONObject: ["schemaVersion": 3, "components": [item], "draftComponents": [item]])
        let file = temp.url.appendingPathComponent("manifest.json")
        try data.write(to: file)
        #if DEBUG
        #expect(throws: LauncherError.io("Duplicate runtime component ID")) { try RuntimeManifest.load(from: file, includeDraftComponents: true) }
        #else
        #expect(try RuntimeManifest.load(from: file, includeDraftComponents: true).components.count == 1)
        #endif
    }

    @Test func revision2UsesTheWine1122ProfileWithoutChangingTheBaseline() {
        #expect(SurroundAudio.profiles(for: SurroundAudio.wine1122Revision2ComponentID) == [SurroundAudio.wine1122BundleID])
        #expect(SurroundAudio.recommendedComponentID(for: SurroundAudio.wine1122BundleID) == SurroundAudio.wine1122ComponentID)
    }

    @Test(.timeLimit(.minutes(3)), .enabled(if: ProcessInfo.processInfo.environment["MACGACHA_SURROUND_AUDIO_1122_REV2_BUILD"] != nil))
    func verifiesInstallsAndLoads1122Revision2ModuleWithoutWine() async throws {
        let path = try SafeRelativePath("compat/surround-audio/wine-11.22-rev2/test-component.json")
        let repositoryFS = try ContainedFileSystem(root: Self.repository)
        let component = try JSONDecoder().decode(RuntimeComponent.self, from: repositoryFS.readFile(at: path, maxBytes: 4096))
        #expect(component.id.rawValue == SurroundAudio.wine1122Revision2ComponentID)
        try await verify(variable: "MACGACHA_SURROUND_AUDIO_1122_REV2_BUILD",
            archive: "surround-audio-wine-11.22-2.zip", checker: "check-surround-audio-1122-rev2.py", component: component)
    }

    @Test(.timeLimit(.minutes(3)), .enabled(if: ProcessInfo.processInfo.environment["MACGACHA_SURROUND_AUDIO_1122_REV3_BUILD"] != nil))
    func verifiesInstallsAndLoads1122Revision3ModuleWithoutWine() async throws {
        let bytes = try ContainedFileSystem(root: Self.repository).readFile(
            at: SafeRelativePath("compat/surround-audio/wine-11.22-rev3/test-component.json"), maxBytes: 4096)
        let component = try JSONDecoder().decode(RuntimeComponent.self, from: bytes)
        #expect(component.id.rawValue == SurroundAudio.wine1122Revision3ComponentID)
        try await verify(variable: "MACGACHA_SURROUND_AUDIO_1122_REV3_BUILD",
            archive: "surround-audio-wine-11.22-3.zip", checker: "check-surround-audio-1122-rev3.py", component: component)
    }

    private static var repository: URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url.deleteLastPathComponent() }
        return url
    }

    private func verify(variable: String, id: String, archive: String, checker: String) async throws {
        let manifest = try RuntimeManifest.load(from: Self.repository.appendingPathComponent("App/Resources/runtime-manifest.json"))
        let component = try #require(manifest.components.first { $0.id.rawValue == id })
        try await verify(variable: variable, archive: archive, checker: checker, component: component)
    }

    private func verify(variable: String, archive: String, checker: String, component: RuntimeComponent) async throws {
        let built = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment[variable]))
        let buildFS = try ContainedFileSystem(root: built)
        let bytes = try buildFS.readFile(at: SafeRelativePath(archive),
            maxBytes: Int(try #require(component.size)))
        var hash = StreamingHasher(.sha256); hash.update(bytes)
        #expect(Int64(bytes.count) == component.size && hash.finalize() == component.sha256)
        let temp = try TempDir(); let paths = AppPaths(root: temp.url); let store = RuntimeStore(paths: paths)
        let cdn = MockCDN()
        cdn.serve(try #require(component.url).path, data: bytes)
        let installer = ComponentInstaller(store: store, consent: ConsentStore(url: paths.consent, root: paths.root),
            fetcher: ChunkFetcher(http: cdn, retry: RetryPolicy(maxAttempts: 1), sleeper: InstantSleeper()),
            extractor: ArchiveExtractor(runner: SystemProcessRunner()), disk: FixedDiskSpace(bytes: 4 << 30))
        for try await _ in installer.install(component) { }
        let installedFS = try ContainedFileSystem(root: store.installURL(for: component))
        let original = try buildFS.readFile(at: SurroundAudio.modulePath, maxBytes: 16 << 20)
        #expect(try installedFS.readFile(at: SurroundAudio.modulePath, maxBytes: 16 << 20) == original)
        // This script checks exports and dlopen with abort-only ntdll stubs.
        // It never loads ntdll or invokes a Wine entry point, game or audio device.
        let result = try await SystemProcessRunner().run(URL(fileURLWithPath: "/usr/bin/python3"),
            arguments: ["-I", Self.repository.appendingPathComponent("scripts/\(checker)").path, built.path],
            environment: [:], currentDirectory: nil)
        #expect(result.exitCode == 0, "\(String(decoding: result.stdout + result.stderr, as: UTF8.self))")
        try store.remove(try #require(store.installed().first))
        #expect(try store.installed().isEmpty)
    }
}
