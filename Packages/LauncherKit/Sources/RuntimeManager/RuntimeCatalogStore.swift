// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore

/// A failed atomic write may already have replaced the file. This value exposes
/// the reconciled visible state; nil means reads must recover before further use.
public struct RuntimeCatalogPublicationFailure: Error, Sendable {
    public let persistedSnapshot: RuntimeCatalogSnapshot?
}

/// Synchronous persistence, invoked only through BlockingIO by the service.
/// Writers may throw after replacement (e.g. parent-directory fsync failure).
/// The service always rereads after a failed write before exposing more state.
public struct RuntimeCatalogStore: Sendable {
    public static let stateLimit = 4 << 20
    private let reader: @Sendable () throws -> Data?
    private let writer: @Sendable (Data) throws -> Void
    private let legacyReader: @Sendable () throws -> Data?

    /// Apps up to 0.5.1 fail closed on a catalog contract they do not know. They keep
    /// their own state file, which supplies the first choices and is never written here.
    public static let legacyPath = try! SafeRelativePath("runtime-catalog-state.json")
    public init(root: URL, path: SafeRelativePath = try! SafeRelativePath("runtime-catalog-state-v2.json")) {
        reader = {
            let fs = try ContainedFileSystem(root: root)
            return try RuntimeJSONFile.read(path, in: fs, limit: Self.stateLimit)
        }
        legacyReader = {
            guard path != Self.legacyPath else { return nil }
            return try RuntimeJSONFile.read(Self.legacyPath, in: ContainedFileSystem(root: root), limit: Self.stateLimit)
        }
        writer = { bytes in
            guard bytes.count <= Self.stateLimit else { throw catalogError("State exceeds size limit") }
            let fs = try ContainedFileSystem(root: root)
            try fs.writeAtomically(bytes, to: path)
        }
    }
    public init(read: @escaping @Sendable () throws -> Data?, write: @escaping @Sendable (Data) throws -> Void) {
        reader = read; writer = write; legacyReader = { nil }
    }
    func load() throws -> RuntimeCatalogStoredState? { try decode(reader()) }
    /// Not this app's own state yet: callers must still persist it.
    func loadLegacy() throws -> RuntimeCatalogStoredState? { try decode(legacyReader()) }
    private func decode(_ bytes: Data?) throws -> RuntimeCatalogStoredState? {
        guard let bytes else { return nil }
        guard bytes.count <= Self.stateLimit else { throw catalogError("State exceeds size limit") }
        let state = try JSONDecoder().decode(RuntimeCatalogStoredState.self, from: bytes)
        guard state.schemaVersion == 1 else { throw catalogError("Unsupported state schema") }
        return state
    }
    func save(_ state: RuntimeCatalogStoredState) throws {
        let bytes = try catalogBytes(state)
        guard bytes.count <= Self.stateLimit else { throw catalogError("State exceeds size limit") }
        try writer(bytes)
    }
}

struct RuntimeCatalogStoredState: Codable, Sendable {
    let schemaVersion: Int
    /// Nil when a newer app stored an entry this one cannot decode. The signed bytes are read again instead.
    let catalog: RuntimeCatalog?
    let selections: RuntimeCatalogSelections
    let signedMetadata: RuntimeSignedCatalog?
    init(_ snapshot: RuntimeCatalogSnapshot, signedMetadata: RuntimeSignedCatalog? = nil) {
        self.init(catalog: snapshot.catalog, selections: snapshot.selections, signedMetadata: signedMetadata)
    }
    init(catalog: RuntimeCatalog, selections: RuntimeCatalogSelections, signedMetadata: RuntimeSignedCatalog?) {
        schemaVersion = 1; self.catalog = catalog; self.selections = selections; self.signedMetadata = signedMetadata
    }
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decode(Int.self, forKey: .schemaVersion)
        selections = try c.decode(RuntimeCatalogSelections.self, forKey: .selections)
        signedMetadata = try c.decodeIfPresent(RuntimeSignedCatalog.self, forKey: .signedMetadata)
        do { catalog = try c.decode(RuntimeCatalog.self, forKey: .catalog) }
        catch {
            guard signedMetadata != nil else { throw error }
            catalog = nil
        }
    }
    var revision: UInt64? {
        struct Header: Decodable { let revision: UInt64 }
        return catalog?.revision ?? signedMetadata.flatMap { try? JSONDecoder().decode(Header.self, from: $0.body).revision }
    }
}

/// Share one instance between app setup and launch. Mutations are serialized
/// across filesystem awaits, and publish memory only after atomic persistence.
public actor RuntimeCatalogService {
    private let contract: RuntimeCatalogContract
    private let store: RuntimeCatalogStore?
    private let installedBundleIDs: Set<SafeIdentifier>
    private let installedComponentIDs: Set<SafeIdentifier>
    private var current: RuntimeCatalogSnapshot?
    private var hasPersistedState = false
    private var recoveryRequired = false
    private var recoveryFallback: RuntimeCatalogSnapshot?
    private var mutating = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private let signatureVerifier: RuntimeCatalogSignatureVerifier?
    private var signedMetadata: RuntimeSignedCatalog?

    public init(baseline: RuntimeManifest, store: RuntimeCatalogStore? = nil,
        installedBundleIDs: Set<SafeIdentifier> = [], installedComponentIDs: Set<SafeIdentifier> = [],
        signatureVerifier: RuntimeCatalogSignatureVerifier? = nil) {
        contract = RuntimeCatalogContract(baseline); self.store = store
        self.installedBundleIDs = installedBundleIDs; self.installedComponentIDs = installedComponentIDs
        self.signatureVerifier = signatureVerifier
    }

    public func snapshot() async throws -> RuntimeCatalogSnapshot {
        await acquire(); defer { release() }
        try Task.checkCancellation()
        return try await loaded()
    }

    /// Establishes the current migrated choice before any caller changes the
    /// installed receipts that future startup migration would otherwise use.
    /// Read-only snapshot loading remains available when storage is unwritable.
    @discardableResult public func persistSelection() async throws -> RuntimeCatalogSnapshot {
        await acquire(); defer { release() }
        try Task.checkCancellation()
        let previous = try await loaded()
        guard store != nil, !hasPersistedState else { return previous }
        return try await publish(previous)
    }

    /// Validation/refresh only. Existing choices, including unpinned choices,
    /// remain active until an explicit successful installation or rollback.
    /// `followRecommendedVersions` separately moves choices with no installed copy.
    @discardableResult public func accept(metadata: Data, signature: Data? = nil) async throws -> RuntimeCatalogSnapshot {
        guard metadata.count <= RuntimeCatalog.metadataLimit else { throw catalogError("Metadata exceeds size limit") }
        try signatureVerifier?.verify(body: metadata, signature: signature)
        let update = try RuntimeCatalogReader(contract: contract).read(metadata)
        await acquire(); defer { release() }
        try Task.checkCancellation()
        let previous: RuntimeCatalogSnapshot
        do { previous = try await loaded() }
        catch is RuntimeCatalogSignatureError {
            // A freshly authenticated revision can recover a cache signed by a
            // retired key. Keep only preferences validated against that revision.
            guard signatureVerifier != nil, let signature, let store,
                let rejected = try await BlockingIO.run({ try store.load() ?? store.loadLegacy() }), let rejectedRevision = rejected.revision,
                update.revision > rejectedRevision || (update.revision == rejectedRevision && rejected.signedMetadata?.body == metadata) else {
                throw RuntimeCatalogSignatureError.rejected
            }
            let proof = RuntimeSignedCatalog(body: metadata, signature: signature)
            previous = try contract.restoring(RuntimeCatalogStoredState(catalog: update, selections: rejected.selections, signedMetadata: proof),
                authenticated: true)
            hasPersistedState = true; signedMetadata = nil
        }
        if update.revision == previous.catalog.revision, let signedMetadata, signedMetadata.body != metadata {
            throw catalogError("Changed signed bytes at the same revision")
        }
        let catalog = try contract.merging(update, into: previous.catalog, authenticated: signatureVerifier != nil)
        let next = try RuntimeCatalogSnapshot(catalog: catalog, selections: previous.selections, contract: contract)
        return try await publish(next, proof: signature.map { RuntimeSignedCatalog(body: metadata, signature: $0) })
    }

    /// Moves absent, unpinned choices to the catalog recommendation.
    /// The caller scans installed versions just before calling.
    @discardableResult public func followRecommendedVersions(installedBundleIDs: Set<SafeIdentifier>,
        installedComponentIDs: Set<SafeIdentifier>) async throws -> RuntimeCatalogSnapshot {
        await acquire(); defer { release() }
        try Task.checkCancellation()
        let previous = try await loaded()
        guard let next = previous.followingRecommendedVersions(installedBundleIDs: installedBundleIDs, installedComponentIDs: installedComponentIDs) else { return previous }
        return try await publish(next)
    }

    /// The caller must verify these installed IDs through the runtime stores.
    /// IDs are evidence of a completed install, never merely a download plan.
    @discardableResult public func selectBundle(id: SafeIdentifier, pinned: Bool,
        installedBundleIDs: Set<SafeIdentifier>) async throws -> RuntimeCatalogSnapshot {
        await acquire(); defer { release() }
        try Task.checkCancellation()
        let previous = try await loaded()
        guard installedBundleIDs.contains(id) else {
            throw catalogError("Selected bundle is not verified installed")
        }
        return try await publish(previous.selectingBundle(id: id, pinned: pinned))
    }

    @discardableResult public func selectHelper(id: SafeIdentifier, pinned: Bool,
        installedComponentIDs: Set<SafeIdentifier>) async throws -> RuntimeCatalogSnapshot {
        await acquire(); defer { release() }
        try Task.checkCancellation()
        let previous = try await loaded()
        guard installedComponentIDs.contains(id), let helper = previous.catalog.manifest.component(id: id), catalogHelperKinds.contains(helper.kind) else {
            throw catalogError("Selected helper is not verified installed")
        }
        var selections = previous.selections
        selections.helpers[helper.kind] = RuntimeCatalogSelection(id: id, pinned: pinned)
        return try await publish(RuntimeCatalogSnapshot(catalog: previous.catalog, selections: selections, contract: contract))
    }

    /// Commits a captured setup plan as one transaction. Unchanged selections
    /// need not be installed (e.g. an opt-in FPS helper that was never enabled).
    /// Changed runtimes require verified receipts. Absent or unavailable, unpinned helper
    /// preferences may follow a bundle switch without installing optional code.
    @discardableResult public func activate(selections: RuntimeCatalogSelections,
        installedBundleIDs: Set<SafeIdentifier>, installedComponentIDs: Set<SafeIdentifier>,
        unavailableOptionalHelpers: Set<ComponentKind> = []) async throws -> RuntimeCatalogSnapshot {
        await acquire(); defer { release() }
        try Task.checkCancellation()
        let previous = try await loaded()
        for (backend, selected) in selections.bundles where previous.selections.bundles[backend]?.id != selected.id {
            guard installedBundleIDs.contains(selected.id) else { throw catalogError("Activation bundle is not verified installed") }
        }
        for (kind, selected) in selections.helpers where previous.selections.helpers[kind]?.id != selected.id {
            let old = previous.selections.helpers[kind]
            let optionalPreference = old.map { !$0.pinned && !selected.pinned
                && (!installedComponentIDs.contains($0.id) || unavailableOptionalHelpers.contains(kind)) } == true
                && selections.bundles != previous.selections.bundles
            guard installedComponentIDs.contains(selected.id) || optionalPreference else { throw catalogError("Activation helper is not verified installed") }
        }
        return try await publish(RuntimeCatalogSnapshot(catalog: previous.catalog, selections: selections, contract: contract))
    }

    private func loaded() async throws -> RuntimeCatalogSnapshot {
        if recoveryRequired { return try await reconcilePersistedState() }
        if let current { return current }
        try Task.checkCancellation()
        try contract.validate(contract.baseline)
        if let store {
            let state: RuntimeCatalogStoredState?, own: Bool
            do {
                (state, own) = try await BlockingIO.run {
                    if let state = try store.load() { return (state, true) }
                    return (try store.loadLegacy(), false)
                }
            } catch {
                if error is CancellationError || (error as? LauncherError) == .cancelled || Task.isCancelled { throw error }
                // Only unreadable/malformed startup bytes can use defaults.
                state = nil; own = false
            }
            try Task.checkCancellation()
            if let state {
                // A decoded state that cannot migrate is not corrupt JSON.
                // Fail closed rather than replacing its valid history/pins.
                let restored = try Self.restore(state, contract: contract, verifier: signatureVerifier)
                try Task.checkCancellation()
                hasPersistedState = own && restored.selections == state.selections
                signedMetadata = state.signedMetadata
                current = restored; return restored
            }
        }
        try Task.checkCancellation()
        var selections = RuntimeCatalogSelections(
            bundles: contract.baseline.recommendedBundles.mapValues { RuntimeCatalogSelection(id: $0) },
            helpers: contract.baseline.recommendedHelpers.mapValues { RuntimeCatalogSelection(id: $0) })
        for backend in selections.bundles.keys {
            if let recommended = selections.bundles[backend], !installedBundleIDs.contains(recommended.id),
                let working = contract.baseline.manifest.bundles.first(where: { $0.backend == backend && installedBundleIDs.contains($0.id) }) {
                let current = try RuntimeCatalogSnapshot(catalog: contract.baseline, selections: selections, contract: contract)
                selections = try current.selectingBundle(id: working.id, pinned: false).selections
            }
        }
        for kind in selections.helpers.keys {
            if let recommended = selections.helpers[kind], !installedComponentIDs.contains(recommended.id),
                let working = contract.baseline.manifest.components.first(where: { $0.kind == kind && installedComponentIDs.contains($0.id) }) {
                var proposed = selections
                proposed.helpers[kind] = RuntimeCatalogSelection(id: working.id)
                // A leftover ABI helper alone must not invalidate a newly
                // recommended backend. Preserve it only with compatible selections.
                if (try? contract.validate(proposed, in: contract.baseline)) != nil { selections = proposed }
            }
        }
        let initial = try RuntimeCatalogSnapshot(catalog: contract.baseline, selections: selections, contract: contract)
        try Task.checkCancellation()
        current = initial; return initial
    }

    private func publish(_ snapshot: RuntimeCatalogSnapshot, proof: RuntimeSignedCatalog? = nil) async throws -> RuntimeCatalogSnapshot {
        try Task.checkCancellation()
        let retainedProof = proof ?? signedMetadata
        if let store {
            do {
                try await BlockingIO.run { try store.save(RuntimeCatalogStoredState(snapshot, signedMetadata: retainedProof)) }
                hasPersistedState = true
            } catch {
                recoveryFallback = hasPersistedState ? nil : current
                recoveryRequired = true
                current = nil
                // A failed write can already be visible. Reconcile even when
                // the caller was cancelled, retaining the mutation gate.
                let recovered = try? await reconcilePersistedState()
                throw RuntimeCatalogPublicationFailure(persistedSnapshot: recovered)
            }
        }
        // A cancellation after durable publication cannot roll the disk back:
        // memory must reflect the same completed atomic transaction.
        current = snapshot
        signedMetadata = retainedProof
        return snapshot
    }

    private func reconcilePersistedState() async throws -> RuntimeCatalogSnapshot {
        guard let store else { throw RuntimeCatalogPublicationFailure(persistedSnapshot: nil) }
        let contract = self.contract
        let verifier = signatureVerifier
        let fallback = recoveryFallback
        // The fallback can hold versions only its signed catalog describes.
        let fallbackProof = signedMetadata
        let worker = Task.detached {
            try await BlockingIO.run {
                if let state = try store.load() {
                    let restored = try Self.restore(state, contract: contract, verifier: verifier)
                    return (restored, restored.selections == state.selections, state.signedMetadata)
                }
                // A first write that failed before publication may still have
                // no state file; only that previously observed absence permits
                // keeping its bundled initial snapshot.
                if let fallback { return (fallback, false, fallbackProof) }
                throw catalogError("Published state is unavailable")
            }
        }
        do {
            let (restored, persisted, proof) = try await worker.value
            current = restored; hasPersistedState = persisted
            signedMetadata = proof
            recoveryRequired = false; recoveryFallback = nil
            return restored
        } catch {
            current = nil
            throw RuntimeCatalogPublicationFailure(persistedSnapshot: nil)
        }
    }

    private static func restore(_ state: RuntimeCatalogStoredState, contract: RuntimeCatalogContract,
        verifier: RuntimeCatalogSignatureVerifier?) throws -> RuntimeCatalogSnapshot {
        guard let verifier else {
            // An unsigned local store can also contain the draft in its merged history.
            let draft = try SafeIdentifier(SurroundAudio.wine1122Revision3ComponentID)
            guard let history = state.catalog else { throw catalogError("Stored catalog is unreadable") }
            guard contract.baseline.manifest.component(id: draft) == nil, history.manifest.component(id: draft) != nil else {
                return try contract.restoring(state)
            }
            try contract.validate(history)
            let manifest = try RuntimeManifest(components: history.manifest.components.filter { $0.id != draft },
                bundles: history.manifest.bundles)
            let published = RuntimeCatalog(revision: history.revision, clientContract: history.clientContract, manifest: manifest, bundleBindings: history.bundleBindings,
                helperBindings: history.helperBindings.filter { $0.componentID != draft },
                recommendedBundles: history.recommendedBundles, recommendedHelpers: history.recommendedHelpers)
            return try contract.restoring(RuntimeCatalogStoredState(catalog: published, selections: state.selections, signedMetadata: nil))
        }
        guard let proof = state.signedMetadata else {
            // Unsigned 0.2.x caches can retain only selections already trusted
            // by the compiled baseline. Their recommendations never authorize installs.
            return try contract.restoredSnapshot(contract.baseline, selections: state.selections)
        }
        try verifier.verify(body: proof.body, signature: proof.signature)
        let catalog = try RuntimeCatalogReader(contract: contract).read(proof.body)
        return try contract.restoring(RuntimeCatalogStoredState(catalog: catalog, selections: state.selections, signedMetadata: proof),
            authenticated: true)
    }

    private func acquire() async {
        if !mutating { mutating = true; return }
        await withCheckedContinuation { waiters.append($0) }
    }
    private func release() {
        if waiters.isEmpty { mutating = false } else { waiters.removeFirst().resume() }
    }
}
