// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import Synchronization
import Testing
import LauncherCore
@testable import RuntimeManager

@Suite struct RuntimeCatalogCompatibilityTests {
    private func fixture(_ name: String) throws -> Data {
        try Data(contentsOf: #require(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures")))
    }
    private var root: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }
    @Test func oldBaselineAcceptsRevision2() throws {
        let baseline = try JSONDecoder().decode(RuntimeManifest.self, from: fixture("manifest-0.2.6"))
        let catalog = try JSONDecoder().decode(RuntimeCatalog.self, from: fixture("catalog-r2"))
        try RuntimeCatalogContract(baseline).validate(catalog)
        #expect(catalog.revision == 2)
    }
    @Test func oldBaselineRejectsRevision3() throws {
        let baseline = try JSONDecoder().decode(RuntimeManifest.self, from: fixture("manifest-0.2.6"))
        let catalog = try JSONDecoder().decode(RuntimeCatalog.self, from: fixture("catalog-r3"))
        #expect(throws: (any Error).self) { try RuntimeCatalogContract(baseline).validate(catalog) }
    }
    @Test func serviceWithOldBaselineKeepsRevision2AndSelectionsAfterRejectingRevision3() async throws {
        let baseline = try JSONDecoder().decode(RuntimeManifest.self, from: fixture("manifest-0.2.6"))
        let bytes = Mutex<Data?>(nil)
        let store = RuntimeCatalogStore(read: { bytes.withLock { $0 } }, write: { data in bytes.withLock { $0 = data } })
        let service = RuntimeCatalogService(baseline: baseline, store: store)
        _ = try await service.accept(metadata: fixture("catalog-r2"))
        let old = try SafeIdentifier("dxmt-wine11.0cx-dxmt0.80")
        let pinned = try await service.selectBundle(id: old, pinned: true, installedBundleIDs: [old])
        let saved = bytes.withLock { $0 }
        let newer = try fixture("catalog-r3")
        await #expect(throws: (any Error).self) { try await service.accept(metadata: newer) }
        #expect(bytes.withLock { $0 } == saved)
        let reopened = RuntimeCatalogService(baseline: baseline, store: store)
        #expect(try await reopened.snapshot().catalog.revision == 2)
        #expect(try await reopened.snapshot().selections == pinned.selections)
    }
    @Test func newBaselineAcceptsTheRepositoryRevision() async throws {
        let baseline = try RuntimeManifest.load(from: root.appendingPathComponent("App/Resources/runtime-manifest.json"))
        let service = RuntimeCatalogService(baseline: baseline)
        let catalog = try await service.accept(metadata: Data(contentsOf: root.appendingPathComponent("RuntimeCatalog/runtime-catalog.json")))
        #expect(catalog.catalog.revision == 6)
        #expect(catalog.recommendedBundle(for: .d3dmetal)?.components.count == 2)
    }
    @Test func compiledD3DMetalProfileAcceptsOnlyPinnedSplitHelper() throws {
        let baseline = try RuntimeManifest.load(from: root.appendingPathComponent("App/Resources/runtime-manifest.json"))
        var object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf:
            root.appendingPathComponent("RuntimeCatalog/runtime-catalog.json"))) as? [String: Any])
        var manifest = try #require(object["manifest"] as? [String: Any])
        var components = try #require(manifest["components"] as? [[String: Any]])
        let catalog = try JSONDecoder().decode(RuntimeCatalog.self, from: JSONSerialization.data(withJSONObject: object))
        try RuntimeCatalogContract(baseline).validate(catalog)
        let index = try #require(components.firstIndex { $0["id"] as? String == "d3dmetal-4.0b3-macgacha-0.1.2" })
        var component = components[index]
        var patch = try #require(component["patch"] as? [String: Any])
        patch["helperSha256"] = ["algorithm": "sha256", "hex": String(repeating: "b", count: 64)]
        component["patch"] = patch; components[index] = component
        manifest["components"] = components; object["manifest"] = manifest
        let untrusted = try JSONDecoder().decode(RuntimeCatalog.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(throws: (any Error).self) { try RuntimeCatalogContract(baseline).validate(untrusted) }
    }
}
