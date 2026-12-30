// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import CryptoKit
import Foundation
import Synchronization
import Testing
import LauncherCore
import TestSupport
@testable import RuntimeManager

@Suite struct RuntimeCatalogReaderTests {
    private let current = "d3dmetal-wine11.22mg1.4-gptk4.0b3-macgacha0.1.2"

    @Test func aNewPatchHelperNeedsNoAppUpdate() throws {
        let f = try WireCatalog()
        let next = f.addD3DMetal()
        let catalog = try f.read()
        #expect(catalog.recommendedBundles[.d3dmetal]?.rawValue == next)
        #expect(catalog.needsAppUpdate == RuntimeCatalogAppUpdate())
        try f.contract.validate(catalog)
    }

    @Test(arguments: ["requires", "kind", "sourceMode", "profile", "environment", "layout"])
    func anUnsupportedVersionFallsBackToTheNextRecommendation(reason: String) throws {
        let f = try WireCatalog()
        let next = f.addD3DMetal()
        switch reason {
        case "requires": f.edit("components", last: true) { $0["requires"] = ["patch-arguments-2"] }
        case "kind": f.edit("components", last: true) { $0["kind"] = "futureRuntime" }
        case "sourceMode": f.edit("components", last: true) { $0["sourceMode"] = "futureMode" }
        case "profile": f.setProfile("d3dmetal-future-profile", for: next)
        case "environment": f.edit("bundles", last: true) { $0["environment"] = ["FUTURE": "1"] }
        default: f.edit("components", last: true) { $0["wineBinary"] = "elsewhere/wine" }
        }
        let catalog = try f.read()
        #expect(catalog.recommendedBundles[.d3dmetal]?.rawValue == current)
        #expect(!catalog.manifest.bundles.contains { $0.id.rawValue == next })
        #expect(catalog.needsAppUpdate == RuntimeCatalogAppUpdate(bundles: [.d3dmetal]))
        try f.contract.validate(catalog)
    }

    @Test func aProvidedCapabilityAdmitsItsEntry() throws {
        let f = try WireCatalog()
        let next = f.addD3DMetal()
        f.edit("components", last: true) { $0["requires"] = ["patch-arguments-2"] }
        let catalog = try f.read(capabilities: ["patch-arguments-2"])
        #expect(catalog.recommendedBundles[.d3dmetal]?.rawValue == next)
    }

    @Test func anUnknownDependencyFamilyIsPassedOver() throws {
        let f = try WireCatalog()
        f.object["recommendedHelpers"] = (f.object["recommendedHelpers"] as! [String: Any]).merging(["futureHelper": ["future-1"]]) { $1 }
        f.object["recommendedBundles"] = (f.object["recommendedBundles"] as! [String: Any]).merging(["futureBackend": "future-1"]) { $1 }
        let catalog = try f.read()
        #expect(catalog.recommendedBundles.count == 2)
        #expect(catalog.needsAppUpdate == RuntimeCatalogAppUpdate())
    }

    @Test func aHelperForAFutureWineKeepsItsKnownProfilesAndOtherwiseFallsBack() throws {
        let f = try WireCatalog()
        let surround = "surround-audio-wine-11.22-2"
        f.setHelperProfiles(["d3dmetal-future-profile"], for: surround)
        f.recommendHelper("surroundAudio", [surround, "surround-audio-wine-11.22-1"])
        var catalog = try f.read()
        #expect(catalog.recommendedHelpers[.surroundAudio]?.rawValue == "surround-audio-wine-11.22-1")
        #expect(catalog.needsAppUpdate == RuntimeCatalogAppUpdate(helpers: [.surroundAudio]))
        try f.contract.validate(catalog)
        f.setHelperProfiles(["d3dmetal-future-profile", "d3dmetal-wine11.22mg1.0-gptk4.0b3"], for: surround)
        catalog = try f.read()
        #expect(catalog.recommendedHelpers[.surroundAudio]?.rawValue == surround)
        #expect(catalog.helperBindings.first { $0.componentID.rawValue == surround }?.profileIDs.count == 1)
    }

    @Test func withoutAnySupportedRecommendationTheBundledVersionStays() throws {
        let f = try WireCatalog()
        f.recommendBundle("d3dmetal", ["d3dmetal-future"])
        let catalog = try f.read()
        #expect(catalog.recommendedBundles[.d3dmetal] == f.contract.baseline.recommendedBundles[.d3dmetal])
        #expect(catalog.needsAppUpdate.bundles == [.d3dmetal])
        try f.contract.validate(catalog)
    }

    @Test func aCatalogThatOmitsBundledEntriesStillWorks() throws {
        let f = try WireCatalog()
        f.object["manifest"] = ["schemaVersion": 3, "components": [Any](), "bundles": [Any]()]
        for key in ["bundleBindings", "helperBindings"] { f.object[key] = [Any]() }
        for key in ["recommendedBundles", "recommendedHelpers"] { f.object[key] = [String: Any]() }
        let catalog = try f.read()
        try f.contract.validate(catalog)
        #expect(catalog.recommendedBundles == f.contract.baseline.recommendedBundles)
    }

    @Test func malformedOrAmbiguousCatalogsAreRejected() throws {
        for change in ["schema", "contract", "binding"] {
            let f = try WireCatalog()
            switch change {
            case "schema": f.object["schemaVersion"] = 2
            case "contract": f.object["clientContract"] = "macgacha-runtime-v3"
            default: f.object["bundleBindings"] = (f.object["bundleBindings"] as! [Any]) + [(f.object["bundleBindings"] as! [Any])[0]]
            }
            #expect(throws: (any Error).self) { try f.contract.validate(f.read()) }
        }
    }

    @Test func theFirstRunTakesChoicesFromTheEarlierAppAndLeavesItsFileAlone() async throws {
        let temp = try TempDir(), f = try WireCatalog()
        let legacy = temp.url.appendingPathComponent("runtime-catalog-state.json")
        let pinned = try SafeIdentifier("dxmt-wine11.22mg1.2-dxmt0.80")
        let old = RuntimeCatalogService(baseline: f.baseline, store: RuntimeCatalogStore(root: temp.url, path: RuntimeCatalogStore.legacyPath))
        _ = try await old.accept(metadata: Data(contentsOf: WireCatalog.published))
        _ = try await old.selectBundle(id: pinned, pinned: true, installedBundleIDs: [pinned])
        let before = try Data(contentsOf: legacy)

        let next = f.addD3DMetal()
        // The new file is created even while the catalog is out of reach.
        _ = try await RuntimeCatalogService(baseline: f.baseline, store: RuntimeCatalogStore(root: temp.url)).persistSelection()
        #expect(FileManager.default.fileExists(atPath: temp.url.appendingPathComponent("runtime-catalog-state-v2.json").path))
        let service = RuntimeCatalogService(baseline: f.baseline, store: RuntimeCatalogStore(root: temp.url))
        let snapshot = try await service.accept(metadata: f.data())
        #expect(snapshot.catalog.revision == 9)
        #expect(snapshot.recommendedBundle(for: .d3dmetal)?.id.rawValue == next)
        #expect(snapshot.selections.bundles[.dxmt] == RuntimeCatalogSelection(id: pinned, pinned: true))
        #expect(try Data(contentsOf: legacy) == before)
        let reopened = RuntimeCatalogService(baseline: f.baseline, store: RuntimeCatalogStore(root: temp.url))
        #expect(try await reopened.snapshot().catalog.revision == 9)
    }

    @Test func aChoiceThisAppCannotUseReturnsToAutomaticAndKeepsTheOthers() throws {
        let f = try WireCatalog()
        let next = try SafeIdentifier(f.addD3DMetal()), pinned = try SafeIdentifier("dxmt-wine11.22mg1.2-dxmt0.80")
        var selections = try RuntimeCatalogSnapshot(catalog: f.read(), selections: f.recommended(f.read()), contract: f.contract).selections
        selections.bundles = [.d3dmetal: .init(id: next, pinned: true), .dxmt: .init(id: pinned, pinned: true)]
        f.edit("components", last: true) { $0["requires"] = ["patch-arguments-2"] }
        let snapshot = try f.contract.restoring(RuntimeCatalogStoredState(catalog: f.read(), selections: selections, signedMetadata: nil))
        #expect(snapshot.selections.bundles[.d3dmetal]?.id.rawValue == current)
        #expect(snapshot.selections.bundles[.d3dmetal]?.pinned == false)
        #expect(snapshot.selections.bundles[.dxmt] == .init(id: pinned, pinned: true))
    }

    @Test func replacingASkippedHelperKeepsPinnedBundles() throws {
        let f = try WireCatalog(), catalog = try f.read()
        let metal = try SafeIdentifier("d3dmetal-wine11.20mg1.0-gptk4.0b3"), dxmt = try SafeIdentifier("dxmt-wine11.22mg1.2-dxmt0.80")
        var selections = f.recommended(catalog)
        selections.bundles = [.d3dmetal: .init(id: metal, pinned: true), .dxmt: .init(id: dxmt, pinned: true)]
        selections.helpers[.surroundAudio] = .init(id: try SafeIdentifier("surround-audio-wine-11.20-99"), pinned: true)
        let snapshot = try f.contract.restoring(RuntimeCatalogStoredState(catalog: catalog, selections: selections, signedMetadata: nil))
        #expect(snapshot.selections.bundles == selections.bundles)
        #expect(snapshot.selections.helpers[.surroundAudio]?.id.rawValue.hasPrefix("surround-audio-wine-11.20-") == true)
        #expect(snapshot.selections.helpers[.surroundAudio]?.pinned == false)
    }

    @Test func stateFromANewerAppKeepsTheChoicesThisOneKnows() async throws {
        let f = try WireCatalog(), key = Curve25519.Signing.PrivateKey(), bytes = Mutex<Data?>(nil)
        _ = f.addD3DMetal()
        f.edit("components", last: true) { $0["sourceMode"] = "futureMode" }
        let pinned = try SafeIdentifier("dxmt-wine11.22mg1.2-dxmt0.80"), body = try f.data()
        var selections = try f.recommended(f.read())
        selections.bundles[.dxmt] = .init(id: pinned, pinned: true)
        let proof = RuntimeSignedCatalog(body: body, signature: try key.signature(for: body))
        let state = try RuntimeCatalogStoredState(catalog: f.read(), selections: selections, signedMetadata: proof)
        var object = try #require(JSONSerialization.jsonObject(with: catalogBytes(state)) as? [String: Any])
        object["catalog"] = f.object
        var stored = try #require(object["selections"] as? [String: Any])
        stored["helpers"] = try #require(stored["helpers"] as? [Any]) + ["futureHelper", ["id": "future-1", "pinned": true]]
        object["selections"] = stored
        let written = try JSONSerialization.data(withJSONObject: object)
        bytes.withLock { $0 = written }
        let service = RuntimeCatalogService(baseline: f.baseline, store: RuntimeCatalogStore(read: { bytes.withLock { $0 } }, write: { data in bytes.withLock { $0 = data } }),
            signatureVerifier: RuntimeCatalogSignatureVerifier(publicKeys: [key.publicKey.rawRepresentation]))
        let snapshot = try await service.snapshot()
        #expect(snapshot.catalog.revision == 9)
        #expect(snapshot.selections.bundles[.dxmt] == .init(id: pinned, pinned: true))
        #expect(snapshot.catalog.needsAppUpdate.bundles == [.d3dmetal])
    }

    @Test func aFailedFirstWriteKeepsTheProofForTheRetry() async throws {
        let temp = try TempDir(), f = try WireCatalog(), key = Curve25519.Signing.PrivateKey(), root = temp.url
        let verifier = RuntimeCatalogSignatureVerifier(publicKeys: [key.publicKey.rawRepresentation])
        let body = try Data(contentsOf: WireCatalog.published), pinned = try SafeIdentifier("dxmt-wine11.22mg1.2-dxmt0.80")
        let old = RuntimeCatalogService(baseline: f.baseline, store: RuntimeCatalogStore(root: root, path: RuntimeCatalogStore.legacyPath), signatureVerifier: verifier)
        _ = try await old.accept(metadata: body, signature: key.signature(for: body))
        _ = try await old.selectBundle(id: pinned, pinned: true, installedBundleIDs: [pinned])
        // A read-only folder makes the write fail before publication.
        let target = root.appendingPathComponent("runtime-catalog-state-v2.json")
        let service = RuntimeCatalogService(baseline: f.baseline, store: RuntimeCatalogStore(root: root), signatureVerifier: verifier)
        #expect(try await service.snapshot().selections.bundles[.dxmt]?.id == pinned)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: root.path)
        await #expect(throws: RuntimeCatalogPublicationFailure.self) { try await service.persistSelection() }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        _ = try await service.persistSelection()
        #expect(FileManager.default.fileExists(atPath: target.path))
        let reopened = RuntimeCatalogService(baseline: f.baseline, store: RuntimeCatalogStore(root: root), signatureVerifier: verifier)
        #expect(try await reopened.snapshot().selections.bundles[.dxmt] == .init(id: pinned, pinned: true))
    }

    @Test func aFamilyAddedByThisAppStartsWithItsOwnVersion() throws {
        let f = try WireCatalog()
        var manifest = f.object["manifest"] as! [String: Any]
        manifest["components"] = f.entries("components").filter { $0["kind"] as? String != "genshinFps" }
        f.object["manifest"] = manifest
        f.object["clientContract"] = RuntimeCatalog.clientContract
        f.object["helperBindings"] = (f.object["helperBindings"] as! [[String: Any]]).filter { !($0["componentID"] as! String).hasPrefix("genshin") }
        var recommended = f.object["recommendedHelpers"] as! [String: Any]
        recommended["genshinFps"] = nil; f.object["recommendedHelpers"] = recommended
        let catalog = try f.read()
        let snapshot = try f.contract.restoring(RuntimeCatalogStoredState(catalog: catalog, selections: f.recommended(catalog), signedMetadata: nil))
        #expect(snapshot.selections.helpers[.genshinFps]?.id == f.contract.baseline.recommendedHelpers[.genshinFps])
        #expect(snapshot.catalog.recommendedBundles == catalog.recommendedBundles)
    }

    @Test func aVersionTheAppShipsCanBePublishedLaterWithAnotherProfile() async throws {
        let f = try WireCatalog()
        let old = try #require(f.baseline.bundles.first { $0.backend == .dxmt })
        let shipped = try RuntimeBundle(id: SafeIdentifier("dxmt-shipped"), displayName: old.displayName, backend: .dxmt,
            components: old.components, environment: old.environment)
        let baseline = try RuntimeManifest(components: f.baseline.components, bundles: f.baseline.bundles + [shipped])
        let bytes = Mutex<Data?>(nil)
        let store = RuntimeCatalogStore(read: { bytes.withLock { $0 } }, write: { data in bytes.withLock { $0 = data } })
        _ = try await RuntimeCatalogService(baseline: f.baseline, store: store).accept(metadata: f.data())
        let upgraded = RuntimeCatalogService(baseline: baseline, store: store)
        #expect(try await upgraded.snapshot().profile(for: shipped.id) == shipped.id)
        f.object["revision"] = 10
        let entry = try #require(JSONSerialization.jsonObject(with: catalogBytes(shipped)) as? [String: Any])
        f.setEntries("bundles", f.entries("bundles") + [entry])
        f.object["bundleBindings"] = (f.object["bundleBindings"] as! [Any]) + [["bundleID": "dxmt-shipped", "profileID": old.id.rawValue]]
        #expect(try await upgraded.accept(metadata: f.data()).profile(for: shipped.id) == old.id)
        let reopened = RuntimeCatalogService(baseline: baseline, store: store)
        #expect(try await reopened.snapshot().catalog.revision == 10)
        // Once published, the binding is final.
        f.object["revision"] = 11
        f.setProfile("dxmt-wine11.20mg1.0-dxmt0.80", for: "dxmt-shipped")
        await #expect(throws: (any Error).self) { try await reopened.accept(metadata: f.data()) }
    }

    @Test func anOlderFallbackBundleBringsAHelperThatFits() throws {
        let f = try WireCatalog(), older = "d3dmetal-wine11.20mg1.0-gptk4.0b3"
        f.recommendBundle("d3dmetal", ["d3dmetal-future", older])
        f.recommendHelper("surroundAudio", ["surround-audio-wine-11.22-2", "surround-audio-wine-11.20-future"])
        let catalog = try f.read()
        try f.contract.validate(catalog)
        #expect(catalog.recommendedBundles[.d3dmetal]?.rawValue == older)
        #expect(catalog.recommendedHelpers[.surroundAudio]?.rawValue.hasPrefix("surround-audio-wine-11.20-") == true)
    }

    @Test func bundlesFromANewerAppAreNoticedBeforeComponentsAreRemoved() async throws {
        let temp = try TempDir(), f = try WireCatalog(), root = temp.url, paths = AppPaths(root: temp.url)
        try await BlockingIO.run {
            let fs = try ContainedFileSystem(root: root)
            #expect(try !RuntimeBundleManager.hasUnlistedBundles(paths: paths, manifest: f.baseline))
            for name in [f.baseline.bundles[0].id.rawValue, ".removing-1"] {
                try fs.writeAtomically(Data(), to: SafeRelativePath("Runtimes/bundles/\(name)/.macgacha-bundle.json"))
            }
            #expect(try !RuntimeBundleManager.hasUnlistedBundles(paths: paths, manifest: f.baseline))
            try fs.writeAtomically(Data(), to: SafeRelativePath("Runtimes/bundles/dxmt-future/.macgacha-bundle.json"))
            #expect(try RuntimeBundleManager.hasUnlistedBundles(paths: paths, manifest: f.baseline))
        }
    }

    @Test func aFirstInstallTakesTheRecommendedVersionAndStaysAutomatic() async throws {
        let f = try WireCatalog(), service = RuntimeCatalogService(baseline: f.baseline)
        let before = try await service.accept(metadata: f.data())
        let shipped = try #require(before.selections.bundles[.d3dmetal]?.id)
        #expect(shipped != before.catalog.recommendedBundles[.d3dmetal])
        #expect(before.followingRecommendedVersions(installedBundleIDs: Set(before.selections.bundles.values.map(\.id)),
            installedComponentIDs: Set(before.selections.helpers.values.map(\.id))) == nil)
        let pinned = try before.selectingBundle(id: shipped, pinned: true)
        #expect(pinned.followingRecommendedVersions(installedBundleIDs: [], installedComponentIDs: [])?.selections.bundles[.d3dmetal]
            == .init(id: shipped, pinned: true))
        let after = try await service.followRecommendedVersions(installedBundleIDs: [], installedComponentIDs: [])
        #expect(after.selections.bundles.mapValues(\.id) == after.catalog.recommendedBundles)
        #expect(after.selections.bundles.values.allSatisfy { !$0.pinned })
        #expect(after.followingRecommendedVersions(installedBundleIDs: [], installedComponentIDs: []) == nil)
    }

    /// The catalog repository runs this from the source of every supported app
    /// version, so a publication shows who gets it before users do.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MACGACHA_CATALOG"] != nil))
    func publishedCatalogServesThisAppVersion() throws {
        let path = try #require(ProcessInfo.processInfo.environment["MACGACHA_CATALOG"])
        let f = try WireCatalog()
        let catalog = try RuntimeCatalogReader(contract: f.contract).read(Data(contentsOf: URL(fileURLWithPath: path)))
        try f.contract.validate(catalog)
        for (backend, id) in catalog.recommendedBundles.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            print("catalog-r\(catalog.revision) \(backend.rawValue) \(id.rawValue)\(catalog.needsAppUpdate.bundles.contains(backend) ? " older" : "")")
        }
        for (kind, id) in catalog.recommendedHelpers.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            print("catalog-r\(catalog.revision) \(kind.rawValue) \(id.rawValue)\(catalog.needsAppUpdate.helpers.contains(kind) ? " older" : "")")
        }
    }
}

/// The repository's published catalog, rewritten to the entry-by-entry contract.
private final class WireCatalog: @unchecked Sendable {
    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static let published = root.appendingPathComponent("RuntimeCatalog/runtime-catalog.json")
    let baseline: RuntimeManifest
    let contract: RuntimeCatalogContract
    var object: [String: Any]

    init() throws {
        baseline = try RuntimeManifest.load(from: Self.root.appendingPathComponent("App/Resources/runtime-manifest.json"))
        contract = RuntimeCatalogContract(baseline)
        object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: Self.published)) as? [String: Any])
        object["clientContract"] = RuntimeCatalog.tolerantContract
        object["revision"] = 9
    }
    func data() throws -> Data { try JSONSerialization.data(withJSONObject: object) }
    func read(capabilities: Set<String> = []) throws -> RuntimeCatalog {
        try RuntimeCatalogReader(contract: contract, capabilities: capabilities).read(data())
    }
    func recommended(_ catalog: RuntimeCatalog) -> RuntimeCatalogSelections {
        RuntimeCatalogSelections(bundles: catalog.recommendedBundles.mapValues { .init(id: $0) },
            helpers: catalog.recommendedHelpers.mapValues { .init(id: $0) })
    }
    func entries(_ key: String) -> [[String: Any]] { (object["manifest"] as! [String: Any])[key] as! [[String: Any]] }
    func setEntries(_ key: String, _ value: [[String: Any]]) {
        var manifest = object["manifest"] as! [String: Any]
        manifest[key] = value; object["manifest"] = manifest
    }
    func edit(_ key: String, last: Bool, _ change: (inout [String: Any]) -> Void) {
        var all = entries(key); change(&all[last ? all.count - 1 : 0]); setEntries(key, all)
    }
    /// A D3DMetal release with its own patch helper, recommended before the current one.
    func addD3DMetal() -> String {
        let old = "d3dmetal-wine11.22mg1.4-gptk4.0b3-macgacha0.1.2", new = "d3dmetal-wine11.22mg1.4-gptk4.0b3-macgacha0.1.3"
        var component = entries("components").first { $0["id"] as? String == "d3dmetal-4.0b3-macgacha-0.1.2" }!
        component["id"] = "d3dmetal-4.0b3-macgacha-0.1.3"; component["version"] = "4.0b3-macgacha-0.1.3"
        var patch = component["patch"] as! [String: Any]
        patch["helperSha256"] = ["algorithm": "sha256", "hex": String(repeating: "b", count: 64)]
        component["patch"] = patch
        setEntries("components", entries("components") + [component])
        var bundle = entries("bundles").first { $0["id"] as? String == old }!
        bundle["id"] = new
        bundle["components"] = (bundle["components"] as! [String]).map { $0 == "d3dmetal-4.0b3-macgacha-0.1.2" ? "d3dmetal-4.0b3-macgacha-0.1.3" : $0 }
        setEntries("bundles", entries("bundles") + [bundle])
        var bindings = object["bundleBindings"] as! [[String: Any]]
        var binding = bindings.first { $0["bundleID"] as? String == old }!
        binding["bundleID"] = new; bindings.append(binding); object["bundleBindings"] = bindings
        recommendBundle("d3dmetal", [new, old])
        return new
    }
    func setProfile(_ profile: String, for id: String) {
        object["bundleBindings"] = (object["bundleBindings"] as! [[String: Any]]).map { binding in
            binding["bundleID"] as? String == id ? binding.merging(["profileID": profile]) { $1 } : binding
        }
    }
    func setHelperProfiles(_ profiles: [String], for id: String) {
        object["helperBindings"] = (object["helperBindings"] as! [[String: Any]]).map { binding in
            binding["componentID"] as? String == id ? binding.merging(["profileIDs": profiles]) { $1 } : binding
        }
    }
    func recommendBundle(_ key: String, _ ids: [String]) {
        var all = object["recommendedBundles"] as! [String: Any]; all[key] = ids; object["recommendedBundles"] = all
    }
    func recommendHelper(_ key: String, _ ids: [String]) {
        var all = object["recommendedHelpers"] as! [String: Any]; all[key] = ids; object["recommendedHelpers"] = all
    }
}
