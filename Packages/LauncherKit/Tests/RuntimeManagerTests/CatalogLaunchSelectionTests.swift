// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import Testing
import LauncherCore
import Launch
@testable import RuntimeManager

@Suite(.timeLimit(.minutes(1))) struct CatalogLaunchSelectionTests {
    @Test func liveSelectionUsesSharedSnapshotAndPinsActualInstalledVersions() async throws {
        let f = try BundleFixture()
        _ = try await f.manager.install(f.bundle)
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(f.bundle)) as? [String: Any])
        object["id"] = "dxmt-catalog-revision3"
        let alternative = try JSONDecoder().decode(RuntimeBundle.self, from: JSONSerialization.data(withJSONObject: object))
        let manifest = try RuntimeManifest(components: f.manifest.components, bundles: [f.bundle, alternative])
        let baseline = RuntimeCatalog.bundled(f.manifest)
        let catalog = RuntimeCatalog(revision: 1, manifest: manifest,
            bundleBindings: baseline.bundleBindings + [.init(bundleID: alternative.id, profileID: f.bundle.id)],
            helperBindings: [], recommendedBundles: [.dxmt: alternative.id], recommendedHelpers: [:])
        let service = RuntimeCatalogService(baseline: f.manifest, store: RuntimeCatalogStore(root: f.temp.url), installedBundleIDs: [f.bundle.id])
        let runtimes = LiveLaunchRuntimes(paths: f.store.paths, manager: f.manager, store: f.store, snapshot: { try await service.snapshot() })
        _ = try await service.accept(metadata: JSONEncoder().encode(catalog))
        let previous = try await runtimes.selection(for: LaunchSettings(backend: .dxmt, retina: true, frameLimit: nil, directX12: false, compatibilityPatches: false))
        #expect(previous.bundle.id == f.bundle.id)
        let manager = RuntimeBundleManager(manifest: manifest, store: f.store, consent: f.consent, installer: f.installer)
        _ = try await manager.install(alternative)
        _ = try await service.selectBundle(id: alternative.id, pinned: true, installedBundleIDs: [f.bundle.id, alternative.id])
        let selected = try await runtimes.selection(for: LaunchSettings(backend: .dxmt, retina: true, frameLimit: nil, directX12: false, compatibilityPatches: false))
        #expect(selected.bundle.id == alternative.id)
        #expect(selected.runtimeProfileID == f.bundle.id.rawValue)
        #expect(selected.componentIDs == alternative.components.map(\.rawValue))
        #expect(try await f.manager.installed(f.bundle) != nil)
        let prefixes = PrefixManager(paths: f.store.paths, runner: SystemProcessRunner())
        let prefix = try await prefixes.prefixURL(game: "genshin", bundle: selected.bundle)
        #expect(prefix.lastPathComponent == "genshin-\(alternative.id)")
        let pin = try RuntimePin.pin(paths: f.store.paths, componentIDs: selected.componentIDs)
        #expect(throws: (any Error).self) { try f.store.remove(try #require(f.store.installed().first)) }
        withExtendedLifetime(pin) {}
    }

    @Test func dxmtSelectionOffersInstalledD3DMetalForItsLibrary() async throws {
        let f = try BundleFixture()
        let bytes = archiveTestData([ArchiveTestEntry("wine/lib/external/libd3dshared.dylib", body: "library")], format: .tarGZ)
        var hash = StreamingHasher(.sha256); hash.update(bytes)
        let metal = try RuntimeComponent(id: SafeIdentifier("d3dmetal-1"), kind: .d3dmetal, version: SafeIdentifier("1"), sourceMode: .download,
            url: URL(string: "https://fixtures.invalid/metal")!, size: Int64(bytes.count), installedSize: 1000, sha256: hash.finalize(), archive: .tarGZ,
            license: ComponentLicense(name: "Apple", url: AppleNotice.termsURL, redistributable: false, termsRevision: "pinned"),
            consent: .appleGPTK, rootPath: SafeRelativePath("wine"))
        let bundle = try RuntimeBundle(id: SafeIdentifier("metal-test"), displayName: "D3DMetal", backend: .d3dmetal,
            components: [f.manifest.components[0].id, metal.id])
        let manifest = try RuntimeManifest(components: f.manifest.components + [metal], bundles: [f.bundle, bundle])
        let manager = RuntimeBundleManager(manifest: manifest, store: f.store, consent: f.consent, installer: f.installer)
        _ = try await manager.install(f.bundle)
        let runtimes = LiveLaunchRuntimes(manifest: manifest, manager: manager, store: f.store)
        let settings = LaunchSettings(backend: .dxmt, retina: false, frameLimit: nil, directX12: false, compatibilityPatches: false)
        let without = try await runtimes.selection(for: settings)
        #expect(without.componentRoots[.d3dmetal] == nil && without.compatibilityComponentIDs[.d3dmetal] == nil)

        try await f.consent.accept(.appleGPTK, version: "1", termsRevision: "pinned")
        f.cdn.serve("metal", data: bytes)
        for try await _ in f.installer.install(metal) {}
        let selected = try await runtimes.selection(for: settings)
        #expect(selected.componentRoots[.d3dmetal] == f.store.installURL(for: metal))
        #expect(selected.compatibilityComponentIDs[.d3dmetal] == "d3dmetal-1")
        #expect(selected.componentIDs == f.bundle.components.map(\.rawValue))
    }
}
