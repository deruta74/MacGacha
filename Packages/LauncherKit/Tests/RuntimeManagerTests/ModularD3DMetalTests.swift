// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import Synchronization
import Testing
import LauncherCore
import DownloadEngine
@testable import RuntimeManager
import TestSupport

@Suite struct ModularD3DMetalTests {
    @Test func interruptedReplacementOfExistingTargetReclaimsIntactIncomingTree() async throws {
        let f = try BundleFixture()
        _ = try await f.manager.install(f.bundle)
        let before = try #require(try await f.manager.installed(f.bundle))
        let staged = try await f.manager.stage(f.bundle)
        let fs = try ContainedFileSystem(root: f.store.paths.root)
        let marker = try SafeRelativePath("Runtimes/bundles/\(f.bundle.id)/.macgacha-bundle.json")
        let original = try fs.readFile(at: marker, maxBytes: 65_536)
        // Distinct receipt bytes represent an intact preexisting target.
        try fs.writeAtomically(original + Data("\n".utf8), to: marker)
        let failing = f.makeManager(failurePoint: { if $0 == .beforePublish { throw LauncherError.cancelled } })
        await #expect(throws: LauncherError.cancelled) { try await failing.publish(staged) }
        try await failing.discard(staged)
        #expect(try fs.contentsOfDirectory(at: SafeRelativePath("Runtimes/.automatic-staging")).isEmpty)
        #expect(try fs.readFile(at: marker, maxBytes: 65_536) == original + Data("\n".utf8))
        #expect(try await f.manager.installed(f.bundle)?.digest == before.digest)
    }

    @Test(arguments: [0, 1, 2, 3], [false, true])
    func interruptedAutomaticPublicationCanReclaimStaging(publishedCount: Int, discard: Bool) async throws {
        let f = try BundleFixture(), count = Mutex(0)
        func interrupt() async throws {
            let staged = try await f.manager.stage(f.bundle)
            let failing = f.makeManager(failurePoint: { point in
                if point == .beforePublish && publishedCount == 0 { throw LauncherError.cancelled }
                if point == .afterPublish {
                    let total = count.withLock { $0 += 1; return $0 }
                    if total == publishedCount { throw LauncherError.io("Interrupted publication") }
                }
            })
            await #expect(throws: (any Error).self) { try await failing.publish(staged) }
            if discard { try await failing.discard(staged) }
        }
        try await interrupt()
        try await RuntimeBundleManager.sweepAutomaticStaging(paths: f.store.paths)
        let fs = try ContainedFileSystem(root: f.store.paths.root)
        #expect(try fs.contentsOfDirectory(at: SafeRelativePath("Runtimes/.automatic-staging")).isEmpty)
        #expect(try f.store.installed().count == min(publishedCount, 2))
        let retry = try await f.manager.stage(f.bundle)
        try await f.manager.publish(retry)
        #expect(try await f.manager.installed(f.bundle) != nil)
    }

    @Test func stageCloneBudgetFailureKeepsActiveComponentsAndCleansItsRoot() async throws {
        let f = try await MetalFixture.make(), before = try f.store.installed()
        let manager = f.manager(for: f.manifest, disk: FixedDiskSpace(bytes: 0))
        await #expect(throws: (any Error).self) { try await manager.stage(f.bundle) }
        #expect(try f.store.installed() == before)
        let fs = try ContainedFileSystem(root: f.store.paths.root)
        #expect(try fs.contentsOfDirectory(at: SafeRelativePath("Runtimes/.automatic-staging")).isEmpty)
    }
    @Test func publicationRechecksSourceReceiptsBeforeMovingStagedTrees() async throws {
        let f = try await MetalFixture.make()
        let staged = try await f.manager.stage(f.bundle)
        let component = f.manifest.components[0]
        let fs = try ContainedFileSystem(root: f.store.paths.root)
        try RuntimePublication.prepare(component, fs: fs,
            incoming: RuntimeJSONFile.relativePath(f.store.installURL(for: component), root: f.store.paths.root))
        await #expect(throws: LauncherError.busy("Automatic source changed")) { try await f.manager.publish(staged) }
        try await f.manager.discard(staged)
        #expect(try await f.manager.installed(f.bundle) == nil)
        #expect(try f.store.installed().count == 2)
    }
    @Test func backgroundStagingLeavesActiveStoreAndSharedGraphicsAvailable() async throws {
        let f = try await MetalFixture.make(), store = f.store
        let staged = try await f.manager.stage(f.bundle) { event in
            if event == .phase(.staging) {
                #expect(throws: Never.self) {
                    let lease = try RuntimeStoreLease(store: store)
                    let readers = try RuntimeStore.componentLocks(paths: store.paths, componentIDs: ["wine-1", "d3dmetal-1"], mode: .shared)
                    withExtendedLifetime((lease, readers)) {}
                }
            }
        }
        #expect(try await f.manager.installed(f.bundle) == nil)
        try await RuntimeBundleManager.sweepAutomaticStaging(paths: store.paths)
        try await f.manager.publish(staged)
        try await f.manager.discard(staged)
        #expect(try await f.manager.installed(f.bundle) != nil)
        #expect(try f.store.installed().count == 2)
    }
    @Test func componentCancellationBetweenPullsJoinsStageCleanup() async throws {
        let f = try BundleFixture(), manager = f.manager, component = f.manifest.components[0]
        let worker = Task {
            try await manager.stage(component) { event in
                if event == .phase(.checkingSpace) { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        await #expect(throws: LauncherError.cancelled) { try await worker.value }
        let fs = try ContainedFileSystem(root: f.store.paths.root)
        #expect(try fs.contentsOfDirectory(at: SafeRelativePath("Runtimes/.automatic-staging")).isEmpty)
        let lease = try RuntimeStoreLease(store: f.store)
        withExtendedLifetime(lease) {}
    }
    @Test func wineOnlyUpdateCarriesImportedFrameworkAndKeepsItsProvenance() async throws {
        let f = try await MetalFixture.make(), source = try TempDir()
        let framework = source.url.appendingPathComponent("D3DMetal.framework")
        try FileManager.default.createDirectory(at: framework, withIntermediateDirectories: true)
        try Data("imported-graphics".utf8).write(to: framework.appendingPathComponent("D3DMetal"))
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleVersion": "1"], format: .xml, options: 0).write(to: framework.appendingPathComponent("Info.plist"))
        _ = try await f.manager.install(f.bundle, from: GPTKCandidate(root: source.url, d3dmetalFramework: framework, version: "untrusted-label"))
        let next = try RuntimeBundle(id: SafeIdentifier("next-metal"), displayName: "Next", backend: .d3dmetal, components: f.bundle.components)
        let manifest = try RuntimeManifest(components: f.manifest.components, bundles: [f.bundle, next])
        let manager = f.manager(for: manifest)
        let result = try await manager.install(next, carryingImportedFrameworkFrom: f.bundle)
        #expect(result.source == .importFromGPTK)
        #expect(result.importedFramework?.version == "1")
        #expect(try String(contentsOf: result.root.appendingPathComponent("lib/external/D3DMetal.framework/D3DMetal"), encoding: .utf8) == "imported-graphics")
        #expect(try String(contentsOf: result.root.appendingPathComponent("bin/wine.real"), encoding: .utf8) == "wine")
        #expect(try String(contentsOf: result.root.appendingPathComponent("bin/wine"), encoding: .utf8) == "graphics")
    }
    @Test func twoComponentD3DMetalAssemblesWineThenGraphics() async throws {
        let f = try await MetalFixture.make()
        #expect(try await f.manager.installed(f.bundle) == nil)
        let result = try await f.manager.install(f.bundle)
        for path in MetalFixture.files {
            #expect(try String(contentsOf: result.root.appendingPathComponent(path), encoding: .utf8) == "graphics")
        }
        #expect(try String(contentsOf: result.root.appendingPathComponent("bin/wine.real"), encoding: .utf8) == "wine")
        #expect(try String(contentsOf: result.root.appendingPathComponent("lib/core"), encoding: .utf8) == "wine")
        #expect(!FileManager.default.fileExists(atPath: result.root.appendingPathComponent("graphics-only-secret").path))
        #expect(result.root != f.store.installURL(for: f.manifest.components[0]))
        #expect(try await f.manager.installed(f.bundle)?.root == result.root)
    }

    @Test func graphicsCapabilityStaysInTheInstalledComponent() async throws {
        let f = try await MetalFixture.make()
        let fs = try ContainedFileSystem(root: f.store.installURL(for: f.manifest.components[1]))
        let marker = try SafeRelativePath("share/macgacha/launch-options.json")
        let data = Data(#"{"schema":1,"variables":["WINEMSYNC"]}"#.utf8)
        try fs.writeAtomically(data, to: marker)
        try fs.writeAtomically(Data([0]), to: SafeRelativePath("share/macgacha/unrelated.json"))
        let installed = try await f.manager.install(f.bundle)
        let result = try ContainedFileSystem(root: installed.root)
        #expect(try result.itemType(at: marker) == nil)
        #expect(try fs.readFile(at: marker, maxBytes: 4 << 10) == data)
        #expect(try result.itemType(at: SafeRelativePath("share/macgacha/unrelated.json")) == nil)
    }

    @Test func missingGraphicsPathFails() async throws {
        let f = try await MetalFixture.make()
        try FileManager.default.removeItem(at: f.store.installURL(for: f.manifest.components[1]).appendingPathComponent("lib/wine/x86_64-windows/d3d11.dll"))
        await #expect(throws: (any Error).self) { try await f.manager.install(f.bundle) }
        #expect(try await f.manager.installed(f.bundle) == nil)
    }

    @Test func gptkImportReplacesOnlyFrameworkOnTwoComponentBundle() async throws {
        let f = try await MetalFixture.make(), source = try TempDir()
        let framework = source.url.appendingPathComponent("D3DMetal.framework")
        try FileManager.default.createDirectory(at: framework, withIntermediateDirectories: true)
        try Data("import".utf8).write(to: framework.appendingPathComponent("D3DMetal"))
        let candidate = GPTKCandidate(root: source.url, d3dmetalFramework: framework, version: "1")
        let result = try await f.manager.install(f.bundle, from: candidate)
        #expect(result.source == .importFromGPTK)
        #expect(try String(contentsOf: result.root.appendingPathComponent("lib/external/D3DMetal.framework/D3DMetal"), encoding: .utf8) == "import")
        #expect(try String(contentsOf: result.root.appendingPathComponent("bin/wine"), encoding: .utf8) == "graphics")
        #expect(try String(contentsOf: result.root.appendingPathComponent("lib/core"), encoding: .utf8) == "wine")
    }

    @Test func removalOfTwoComponentBundleKeepsSharedComponents() async throws {
        let f = try await MetalFixture.make()
        let other = try RuntimeBundle(id: SafeIdentifier("other-metal"), displayName: "Other", backend: .d3dmetal, components: f.bundle.components)
        let manifest = try RuntimeManifest(components: f.manifest.components, bundles: [f.bundle, other])
        let manager = f.manager(for: manifest)
        _ = try await manager.install(f.bundle)
        try await manager.remove(f.bundle)
        #expect(try f.store.installed().count == 2)
        #expect(try await manager.installed(f.bundle) == nil)
    }
}

private final class MetalFixture {
    let temp: TempDir
    let manifest: RuntimeManifest
    let store: RuntimeStore
    let consent: ConsentStore
    let installer: ComponentInstaller
    init(temp: consuming TempDir, manifest: RuntimeManifest, store: RuntimeStore, consent: ConsentStore, installer: ComponentInstaller) {
        self.temp = temp; self.manifest = manifest; self.store = store; self.consent = consent; self.installer = installer
    }
    var bundle: RuntimeBundle { manifest.bundles[0] }
    var manager: RuntimeBundleManager { manager(for: manifest) }
    static let files = ["bin/wine", "lib/external/D3DMetal.framework/D3DMetal", "lib/external/libd3dshared.dylib", "lib/wine/x86_64-windows/nvngx.dll", "yaagl-d3dmetal-runtime.json"]
        + ["d3d10", "d3d11", "d3d12", "d3d12core", "dxgi", "nvapi64", "nvngx-on-metalfx", "amd_fidelityfx_framegeneration_dx12_native"].map { "lib/wine/x86_64-windows/\($0).dll" }
        + ["d3d10", "d3d11", "d3d12", "d3d12core", "dxgi", "nvapi64", "nvngx-on-metalfx", "nvngx"].map { "lib/wine/x86_64-unix/\($0).so" }
    func manager(for manifest: RuntimeManifest, disk: any DiskSpaceProbe = FixedDiskSpace(bytes: 10 << 30)) -> RuntimeBundleManager {
        RuntimeBundleManager(manifest: manifest, store: store, consent: consent, installer: installer,
            runner: FakeProcessRunner(), disk: disk)
    }
    static func make() async throws -> MetalFixture {
        let temp = try TempDir(), paths = AppPaths(root: temp.url)
        let manifest = try JSONDecoder().decode(RuntimeManifest.self, from: twoComponentMetalData())
        let store = RuntimeStore(paths: paths), consent = ConsentStore(url: paths.consent, root: temp.url)
        try await consent.accept(.appleGPTK, version: "1", termsRevision: "1")
        let fs = try ContainedFileSystem(root: temp.url)
        for (index, c) in manifest.components.enumerated() {
            let root = store.installURL(for: c)
            for name in index == 0 ? ["bin/wine", "bin/wine.real", "lib/core"] : files + ["graphics-only-secret"] {
                let path = root.appendingPathComponent(name)
                try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data((index == 0 ? "wine" : "graphics").utf8).write(to: path)
            }
            if index == 1 {
                for name in files where name.hasSuffix(".so") || name.hasSuffix("/nvngx.dll") {
                    let path = root.appendingPathComponent(name)
                    try FileManager.default.removeItem(at: path)
                    let target = name.hasSuffix(".dll") ? "nvngx-on-metalfx.dll" : (name.hasSuffix("/nvngx.so") ? "nvngx-on-metalfx.so" : "../../external/libd3dshared.dylib")
                    try FileManager.default.createSymbolicLink(atPath: path.path, withDestinationPath: target)
                }
            }
            try RuntimePublication.prepare(c, fs: fs, incoming: RuntimeJSONFile.relativePath(root, root: temp.url))
        }
        let installer = ComponentInstaller(store: store, consent: consent,
            fetcher: ChunkFetcher(http: MockCDN(), retry: RetryPolicy(maxAttempts: 1), sleeper: InstantSleeper()), extractor: ArchiveExtractor(runner: FakeProcessRunner()), disk: FixedDiskSpace(bytes: 10 << 30))
        return MetalFixture(temp: temp, manifest: manifest, store: store, consent: consent, installer: installer)
    }
}
