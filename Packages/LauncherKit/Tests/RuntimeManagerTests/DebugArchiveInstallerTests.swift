// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import Testing
import LauncherCore
import DownloadEngine
import TestSupport
@testable import RuntimeManager

@Suite struct DebugArchiveInstallerTests {
    @Test func matchingArchiveUsesLocalBytesOnlyInDebug() async throws {
        let f = try DebugArchiveFixture()
        try f.bytes.write(to: f.archive)
        for try await _ in f.installer.install(f.component) { }
        #expect(try f.store.installed().count == 1)
        #if DEBUG
        #expect(f.cdn.requestLog.isEmpty)
        #else
        #expect(f.cdn.requestLog.count == 1)
        #endif
    }

    #if DEBUG
    @Test(.timeLimit(.minutes(10)))
    func splitReleaseInstallsAndPatchesLocally() async throws {
        guard let directoryPath = ProcessInfo.processInfo.environment["MACGACHA_SPLIT_RELEASE_DIR"] else { return }
        let root = try TempDir()
        let directory = URL(fileURLWithPath: directoryPath, isDirectory: true)
        let baseName = "D3DMetal-4.0b3-pristine.tar.xz"
        let patchName = "D3DMetal-4.0b3-local-patch.tar.gz"
        let base = directory.appendingPathComponent(baseName)
        let patchArchive = directory.appendingPathComponent(patchName)
        let baseSize = try #require((try FileManager.default.attributesOfItem(atPath: base.path)[.size] as? NSNumber)?.int64Value)
        let patchSize = try #require((try FileManager.default.attributesOfItem(atPath: patchArchive.path)[.size] as? NSNumber)?.int64Value)
        let patch = try RuntimePatchArchive(url: URL(string: "https://fixtures.invalid/\(patchName)")!,
            size: patchSize, installedSize: 1 << 20,
            sha256: Digest(algorithm: .sha256, hex: "5e3da115229e4e13bd4b2d7d3b01f7ddb62760e6154ada8735b1e2dd12779cd4"),
            archive: .tarGZ, helperSha256: Digest(algorithm: .sha256, hex: String(repeating: "a", count: 64)))
        let component = try RuntimeComponent(id: SafeIdentifier("d3dmetal-4.0b3-macgacha-0.1.2"), kind: .d3dmetal,
            version: SafeIdentifier("4.0b3-macgacha-0.1.2"), sourceMode: .patchedDownload,
            url: URL(string: "https://fixtures.invalid/\(baseName)")!, size: baseSize, installedSize: 2 << 30,
            sha256: Digest(algorithm: .sha256, hex: "792d8d7948b9b9e4fad3c19893d181f42f646a2cc380d95f9a90572d2ef3d0ee"),
            archive: .tarXZ, patch: patch,
            license: ComponentLicense(name: "Apple Game Porting Toolkit", url: URL(string: "https://fixtures.invalid/License.rtf")!,
                redistributable: false, termsRevision: "5abb2d059be217663b00e8fd37e14411d374e11d17e3b744eebd49b8d17118c8"),
            consent: .appleGPTK, rootPath: SafeRelativePath("wine"), wineBinary: SafeRelativePath("bin/wine"))
        let paths = AppPaths(root: root.url.appendingPathComponent("app"))
        let consent = ConsentStore(url: paths.consent, root: paths.root)
        try await consent.accept(.appleGPTK, version: component.version.rawValue, termsRevision: component.license.termsRevision)
        let cdn = MockCDN()
        let store = RuntimeStore(paths: paths)
        let installer = ComponentInstaller(store: store, consent: consent,
            fetcher: ChunkFetcher(http: cdn, retry: RetryPolicy(maxAttempts: 1), sleeper: InstantSleeper()),
            extractor: ArchiveExtractor(runner: SystemProcessRunner()), disk: FixedDiskSpace(bytes: 10 << 30),
            debugArchiveDirectory: directory)
        var completed = false
        for try await event in installer.install(component) { if event == .phase(.completed) { completed = true } }
        #expect(completed)
        #expect(cdn.requestLog.isEmpty)
        let framework = store.installURL(for: component).appendingPathComponent("lib/external/D3DMetal.framework")
        let verification = try await SystemProcessRunner().run(URL(fileURLWithPath: "/usr/bin/codesign"),
            arguments: ["--verify", "--deep", "--strict", framework.path], environment: [:], currentDirectory: nil)
        #expect(verification.exitCode == 0)
        #expect(FileManager.default.fileExists(atPath: framework.appendingPathComponent("Versions/A/Resources/libD3DMetalSidecar.dylib").path))
    }

    @Test(arguments: ["digest", "size"])
    func mismatchedLocalArchiveFailsWithoutNetworkFallback(mismatch: String) async throws {
        let f = try DebugArchiveFixture()
        let invalid = mismatch == "size" ? Data(f.bytes.dropLast()) : Data(repeating: 0, count: f.bytes.count)
        try invalid.write(to: f.archive)
        do {
            for try await _ in f.installer.install(f.component) { }
            Issue.record("Mismatched local archive was installed")
        } catch {
            #expect((error as? LauncherError)?.logCase == (mismatch == "size" ? "sizeMismatch" : "digestMismatch"))
        }
        #expect(f.cdn.requestLog.isEmpty)
        #expect(try f.store.installed().isEmpty)
    }

    @Test func stagingRelocationRetainsLocalArchiveSource() async throws {
        let f = try DebugArchiveFixture()
        try f.bytes.write(to: f.archive)
        let stage = RuntimeStore(paths: AppPaths(root: f.root.url.appendingPathComponent("stage")))
        for try await _ in f.installer.relocated(to: stage).install(f.component) { }
        #expect(try stage.installed().count == 1)
        #expect(try f.store.installed().isEmpty)
        #expect(f.cdn.requestLog.isEmpty)
    }
    #endif

    @Test(arguments: ["missing", "different-name", "directory"])
    func absentRegularArchiveUsesNormalDownload(source: String) async throws {
        let f = try DebugArchiveFixture()
        if source == "different-name" { try f.bytes.write(to: f.archive.deletingLastPathComponent().appendingPathComponent("other.zip")) }
        if source == "directory" { try FileManager.default.createDirectory(at: f.archive, withIntermediateDirectories: false) }
        for try await _ in f.installer.install(f.component) { }
        #expect(f.cdn.requestLog.count == 1)
        #expect(try f.store.installed().count == 1)
    }
}

private final class DebugArchiveFixture {
    let root: TempDir
    let archive: URL
    let bytes: Data
    let component: RuntimeComponent
    let cdn: MockCDN
    let store: RuntimeStore
    let installer: ComponentInstaller

    init() throws {
        root = try TempDir()
        let directory = root.url.appendingPathComponent("archives")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        archive = directory.appendingPathComponent("surround.zip")
        bytes = archiveTestData([ArchiveTestEntry("x86_64-unix/winecoreaudio.so", body: "local audio module")], format: .zip)
        var hash = StreamingHasher(.sha256); hash.update(bytes)
        component = try RuntimeComponent(id: SafeIdentifier("surround-audio-test"), kind: .surroundAudio,
            version: SafeIdentifier("test"), sourceMode: .download, url: URL(string: "https://fixtures.invalid/surround.zip"),
            size: Int64(bytes.count), installedSize: 1024, sha256: hash.finalize(), archive: .zip,
            license: ComponentLicense(name: "Fixture", url: URL(string: "https://fixtures.invalid/license")!, redistributable: true, termsRevision: "1"))
        cdn = MockCDN(); cdn.serve("surround.zip", data: bytes)
        let paths = AppPaths(root: root.url.appendingPathComponent("app"))
        store = RuntimeStore(paths: paths)
        installer = ComponentInstaller(store: store, consent: ConsentStore(url: paths.consent, root: paths.root),
            fetcher: ChunkFetcher(http: cdn, retry: RetryPolicy(maxAttempts: 1), sleeper: InstantSleeper()),
            extractor: ArchiveExtractor(runner: SystemProcessRunner()), disk: FixedDiskSpace(bytes: 4 << 30),
            debugArchiveDirectory: directory)
    }
}
