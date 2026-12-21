// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore

/// Reads catalog bytes whose signature the caller has verified.
///
/// A v1 catalog is all or nothing. In a v2 catalog every entry stands alone: the app
/// passes over what it does not support and takes the first supported recommendation.
/// Dependencies can then be published without waiting for users to update the app.
struct RuntimeCatalogReader: Sendable {
    /// Behavior a catalog entry can demand through `requires`. Add a name here together
    /// with the code that provides it. Never remove or redefine a published name.
    static let capabilities: Set<String> = []

    let contract: RuntimeCatalogContract
    var capabilities = Self.capabilities

    func read(_ metadata: Data) throws -> RuntimeCatalog {
        struct Header: Decodable { let clientContract: String }
        guard metadata.count <= RuntimeCatalog.metadataLimit else { throw catalogError("Metadata exceeds size limit") }
        let decoder = JSONDecoder()
        guard try decoder.decode(Header.self, from: metadata).clientContract == RuntimeCatalog.tolerantContract else {
            return try decoder.decode(RuntimeCatalog.self, from: metadata)
        }
        return try supported(decoder.decode(Wire.self, from: metadata))
    }

    private func supported(_ wire: Wire) throws -> RuntimeCatalog {
        guard wire.schemaVersion == 1 else { throw catalogError("Unsupported contract") }
        let baseline = contract.baseline
        let candidates = usable(wire.manifest.components).filter(contract.supports)
        let bundleBindings = try unique(wire.bundleBindings.compactMap(\.value), id: \.bundleID)
        let bundles = usable(wire.manifest.bundles).filter { bundle in
            guard let profile = bundleBindings[bundle.id]?.profileID else { return false }
            return (try? contract.validate(bundle, profileID: profile, components: candidates)) != nil
        }
        let helperBindings = try unique(wire.helperBindings.compactMap(\.value), id: \.componentID)
        var helpers: [RuntimeCatalogHelperBinding] = []
        let components = candidates.filter { component in
            guard catalogHelperKinds.contains(component.kind) else { return true }
            // Profiles only a newer app compiles are left out, the others still work.
            let profiles = (helperBindings[component.id]?.profileIDs ?? [])
                .filter { contract.supportsHelper(kind: component.kind, profile: $0) }
            guard !profiles.isEmpty else { return false }
            helpers.append(.init(componentID: component.id, profileIDs: profiles))
            return true
        }

        var update = RuntimeCatalogAppUpdate()
        var recommendedBundles: [RuntimeBackend: SafeIdentifier] = [:]
        for (backend, fallback) in baseline.recommendedBundles {
            let ranked = wire.recommendedBundles[backend.rawValue]?.ids ?? []
            let choice = ranked.first { id in bundles.contains { $0.id == id && $0.backend == backend } }
            recommendedBundles[backend] = choice ?? fallback
            if let first = ranked.first, first != choice { update.bundles.insert(backend) }
        }
        let profiles = recommendedBundles.values.compactMap { id in
            bundles.contains { $0.id == id } ? bundleBindings[id]?.profileID : baseline.bundleBindings.first { $0.bundleID == id }?.profileID
        }
        var recommendedHelpers: [ComponentKind: SafeIdentifier] = [:]
        for (kind, fallback) in baseline.recommendedHelpers {
            let ranked = wire.recommendedHelpers[kind.rawValue]?.ids ?? []
            // A helper must work with every recommended bundle that uses its kind.
            let choice = ranked.first { id in
                guard components.contains(where: { $0.id == id && $0.kind == kind }) else { return false }
                return contract.helper(id, kind: kind, serves: profiles, bindings: helpers)
            }
            // An older bundle can need an older helper than any listed one.
            recommendedHelpers[kind] = choice ?? ([fallback] + components.filter { $0.kind == kind }.map(\.id)
                + baseline.manifest.components.filter { $0.kind == kind }.map(\.id))
                .first { contract.helper($0, kind: kind, serves: profiles, bindings: helpers) } ?? fallback
            if let first = ranked.first, first != choice { update.helpers.insert(kind) }
        }

        // Fallback recommendations name entries the app ships, which the catalog may omit.
        let listed = Set(components.map(\.id)), listedBundles = Set(bundles.map(\.id))
        let ownBundles = baseline.manifest.bundles.filter { recommendedBundles.values.contains($0.id) && !listedBundles.contains($0.id) }
        let needed = Set(ownBundles.flatMap(\.components)).union(recommendedHelpers.values)
        let ownComponents = baseline.manifest.components.filter { needed.contains($0.id) && !listed.contains($0.id) }
        let allBundles = bundles + ownBundles
        var catalog = RuntimeCatalog(revision: wire.revision, clientContract: wire.clientContract,
            manifest: try RuntimeManifest(components: components + ownComponents, bundles: allBundles),
            bundleBindings: allBundles.compactMap { bundle in
                listedBundles.contains(bundle.id) ? bundleBindings[bundle.id] : baseline.bundleBindings.first { $0.bundleID == bundle.id }
            },
            helperBindings: helpers + baseline.helperBindings.filter { binding in ownComponents.contains { $0.id == binding.componentID } },
            recommendedBundles: recommendedBundles, recommendedHelpers: recommendedHelpers)
        catalog.needsAppUpdate = update
        return catalog
    }

    private func usable<Value>(_ entries: [Entry<Value>]) -> [Value] {
        entries.compactMap { entry in capabilities.isSuperset(of: entry.requires) ? entry.value : nil }
    }
    private func unique<Value>(_ values: [Value], id: (Value) -> SafeIdentifier) throws -> [SafeIdentifier: Value] {
        try Dictionary(values.map { (id($0), $0) }, uniquingKeysWith: { _, _ in throw catalogError("Invalid bindings or recommendations") })
    }
}

private struct Wire: Decodable {
    struct Manifest: Decodable {
        let components: [Entry<RuntimeComponent>]
        let bundles: [Entry<RuntimeBundle>]
    }
    let schemaVersion: Int
    let revision: UInt64
    let clientContract: String
    let manifest: Manifest
    let bundleBindings: [Entry<RuntimeCatalogBundleBinding>]
    let helperBindings: [Entry<RuntimeCatalogHelperBinding>]
    let recommendedBundles: [String: Ranked]
    let recommendedHelpers: [String: Ranked]
}

/// An entry this app cannot decode has no value and is passed over.
private struct Entry<Value: Decodable>: Decodable {
    let value: Value?
    let requires: Set<String>
    private enum CodingKeys: CodingKey { case requires }
    init(from decoder: any Decoder) throws {
        value = try? Value(from: decoder)
        requires = try decoder.container(keyedBy: CodingKeys.self).decodeIfPresent(Set<String>.self, forKey: .requires) ?? []
    }
}

/// One identity, or several from newest to oldest.
private struct Ranked: Decodable {
    let ids: [SafeIdentifier]
    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let one = try? container.decode(SafeIdentifier.self) { ids = [one] } else { ids = try container.decode([SafeIdentifier].self) }
    }
}
