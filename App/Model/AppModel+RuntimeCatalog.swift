// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore
import RuntimeManager

struct RuntimeInstallContext: Sendable {
    let component: RuntimeComponent
    let bundle: RuntimeBundle?
    let manifest: RuntimeManifest
}

@MainActor extension AppModel {
    var effectiveRuntimeManifest: RuntimeManifest? {
        guard !runtimeCatalogUnavailable else { return nil }
        return catalogAccess == nil ? manifest : runtimeCatalog?.manifest
    }
    func applyRuntimeCatalog(_ snapshot: RuntimeCatalogSnapshot) {
        if let current = runtimeCatalog, current.catalog.revision > snapshot.catalog.revision { return }
        runtimeCatalog = snapshot; manifest = snapshot.catalog.manifest
        runtimeCatalogUnavailable = false; rebuildRows()
    }
    func scheduleRuntimeCatalogRefresh() {
        guard catalogAccess != nil, catalogRefreshTask == nil else { return }
        catalogRefreshTask = Task { [weak self] in
            await self?.refreshRuntimeCatalog(force: false)
            self?.catalogRefreshTask = nil
        }
    }
    func refreshRuntimeCatalog(force: Bool) async {
        guard let catalogAccess, !runtimeCatalogRefreshing else { return }
        runtimeCatalogRefreshing = true
        let selectionGeneration = catalogSelectionGeneration
        defer { runtimeCatalogRefreshing = false; scheduleDependencyAutoUpdates(retry: true) }
        do {
            let result = try await catalogAccess.refresh(force: force)
            guard catalogSelectionGeneration == selectionGeneration else { return }
            applyRuntimeCatalog(result)
            try await scanAndApply()
            await followRecommendedRuntimeVersions(withinRefresh: true)
        } catch {
            guard catalogSelectionGeneration == selectionGeneration else { return }
            // A rename may have published before an fsync error. Re-read the
            // shared authority before releasing any mutation reservation.
            await reconcileRuntimeCatalog()
            if force && !Task.isCancelled { show(error) }
        }
    }
    /// A choice with no installed copy follows the catalog recommendation,
    /// so a first install takes the current version. The
    /// catalog reservation keeps setup from installing the old one meanwhile.
    func followRecommendedRuntimeVersions(withinRefresh: Bool = false) async {
        // A concurrent refresh could apply its older result over this one.
        guard let catalogAccess, let current = runtimeCatalog, canChangeRuntimeCatalog,
            withinRefresh || !runtimeCatalogRefreshing else { return }
        let installedIDs = Set(installed.compactMap { try? SafeIdentifier("\($0.kind.idPrefix)-\($0.version)") })
        guard current.followingRecommendedVersions(installedBundleIDs: Set(installedBundles.keys.compactMap { try? SafeIdentifier($0) }),
            installedComponentIDs: installedIDs) != nil else { return }
        let id = "follow-recommended-versions"
        runtimeCatalogMutationID = id; catalogSelectionGeneration = UUID()
        defer { if runtimeCatalogMutationID == id { runtimeCatalogMutationID = nil } }
        do { applyRuntimeCatalog(try await catalogAccess.followRecommendedVersions()) }
        catch {
            if let publication = error as? RuntimeCatalogPublicationFailure, let actual = publication.persistedSnapshot {
                applyRuntimeCatalog(actual)
            } else { await reconcileRuntimeCatalog() }
        }
    }
    func reconcileRuntimeCatalog() async {
        guard let catalogAccess else { return }
        let selectionGeneration = catalogSelectionGeneration
        do {
            let snapshot = try await Task.detached { try await catalogAccess.snapshot() }.value
            guard catalogSelectionGeneration == selectionGeneration else { return }
            catalogSelectionGeneration = UUID()
            applyRuntimeCatalog(snapshot)
        }
        catch {
            guard catalogSelectionGeneration == selectionGeneration else { return }
            catalogSelectionGeneration = UUID()
            runtimeCatalogUnavailable = true; rebuildRows()
        }
    }
    func persistRuntimeCatalogSelection() async throws {
        guard let catalogAccess else { return }
        do {
            let actual = try await catalogAccess.persistSelection()
            applyRuntimeCatalog(actual)
        } catch {
            if let publication = error as? RuntimeCatalogPublicationFailure, let actual = publication.persistedSnapshot {
                catalogSelectionGeneration = UUID()
                applyRuntimeCatalog(actual)
            } else { await reconcileRuntimeCatalog() }
            throw error
        }
    }
    func runtimeProfile(for backend: RuntimeBackend) -> String? {
        guard let bundle = effectiveRuntimeManifest?.defaultBundle(for: backend) else { return nil }
        return runtimeCatalog?.profile(for: bundle.id)?.rawValue ?? bundle.id.rawValue
    }
    /// Automatic selections preserve saved opt-ins even when the destination
    /// profile has no Surround binding, which makes helper pins inapplicable.
    func runtimeSelectionPreservesSurround(from current: RuntimeCatalogSnapshot, to target: RuntimeCatalogSnapshot) -> Bool {
        !supportsSurroundAudio || GameDefinition.all.allSatisfy { game in
            let settings = launchSettings(for: game.id)
            guard settings.surroundSound, let previous = current.selectedBundle(for: settings.backend),
                SurroundAudio.applies(game: game.id, backend: settings.backend,
                    bundleID: current.profile(for: previous.id)?.rawValue) else { return true }
            guard let next = target.selectedBundle(for: settings.backend) else { return false }
            return SurroundAudio.applies(game: game.id, backend: settings.backend,
                bundleID: target.profile(for: next.id)?.rawValue) && target.helper(kind: .surroundAudio, for: next.id) != nil
        }
    }
    func automaticRuntimeSelections(for update: RuntimeAutomaticUpdate, in current: RuntimeCatalogSnapshot) throws -> RuntimeCatalogSelections {
        let selections = try update.selections(in: current)
        let target = try current.replacingSelections(selections)
        guard runtimeSelectionPreservesSurround(from: current, to: target) else { throw LauncherError.cancelled }
        return selections
    }
    func captureRuntimeInstallContext(_ id: String, manifest captured: RuntimeManifest? = nil) {
        if captured == nil, runtimeInstallContexts[id] != nil { return }
        guard let captured = captured ?? manifest else { return }
        let bundle = captured.bundles.first { $0.id.rawValue == id }
        guard let component = captured.components.first(where: { component in
            if let bundle { return bundle.components.contains(component.id) && (bundle.backend == .d3dmetal ? component.kind == .d3dmetal : component.kind == .wine) }
            return component.id.rawValue == id
        }) else { return }
        runtimeInstallContexts[id] = RuntimeInstallContext(component: component, bundle: bundle, manifest: captured)
    }
    var canChangeRuntimeCatalog: Bool {
        !storageCleanupInProgress && prefixResetGame == nil && !isStarting && !runtimeCatalogUnavailable && runtimeCatalogMutationID == nil &&
            launchSlotOwner == nil && liveLaunchGames.isEmpty && launchStartupError == nil &&
            !launchStates.values.contains { if case .recoveryNeeded = $0 { true } else { false } } &&
            !isRuntimeOperationRunning && !isGameOperationRunning && consentRequest == nil && importState == nil &&
            runtimeSetupChains.isEmpty && runtimeSetupRosettaChecks.isEmpty && languageRestart == nil && !updater.isInstallingUpdate
    }
    func runtimeIsSelected(_ id: String) -> Bool {
        guard let runtimeCatalog else { return false }
        return runtimeCatalog.selections.bundles.values.contains { $0.id.rawValue == id } ||
            runtimeCatalog.selections.helpers.values.contains { $0.id.rawValue == id }
    }
    func runtimeIsPinned(_ id: String) -> Bool {
        guard let runtimeCatalog else { return false }
        return (Array(runtimeCatalog.selections.bundles.values) + Array(runtimeCatalog.selections.helpers.values))
            .contains { $0.id.rawValue == id && $0.pinned }
    }
    func runtimeIsRecommended(_ id: String) -> Bool {
        guard let runtimeCatalog else { return false }
        return runtimeCatalog.catalog.recommendedBundles.values.contains { $0.rawValue == id } ||
            runtimeCatalog.catalog.recommendedHelpers.values.contains { $0.rawValue == id }
    }
    func canRemoveRuntime(_ id: String) -> Bool {
        // Keep the preference and pin when an idle user confirms removal. A
        // later Set Up reinstalls that exact version instead of switching it.
        prefixResetGame == nil && !dependencyAutoUpdateReservation && (catalogAccess == nil || canChangeRuntimeCatalog)
    }
    func runtimeVersionTarget(_ id: String, pinned: Bool? = nil) throws -> RuntimeCatalogSnapshot {
        guard let current = runtimeCatalog else { throw LauncherError.io("Runtime catalog unavailable") }
        var selections = current.selections
        let value = RuntimeCatalogSelection(id: try SafeIdentifier(id), pinned: pinned ?? !runtimeIsRecommended(id))
        if let bundle = current.catalog.manifest.bundles.first(where: { $0.id.rawValue == id }) {
            return try current.selectingBundle(id: bundle.id, pinned: value.pinned)
        } else if let helper = current.catalog.manifest.components.first(where: { $0.id.rawValue == id }),
            selections.helpers[helper.kind] != nil {
            guard helper.kind != .surroundAudio || supportsSurroundAudio else {
                throw LauncherError.io("Surround audio requires macOS 26 or later")
            }
            selections.helpers[helper.kind] = value
        } else { throw LauncherError.io("Unknown runtime selection") }
        return try current.replacingSelections(selections)
    }
    func canUseRuntimeVersion(_ id: String) -> Bool {
        canChangeRuntimeCatalog && (try? runtimeVersionTarget(id)) != nil
    }
    var unavailableSurroundPin: String? {
        guard !supportsSurroundAudio, let selection = runtimeCatalog?.selections.helpers[.surroundAudio],
            selection.pinned else { return nil }
        return selection.id.rawValue
    }

    func canUnpinUnavailableSurround(_ id: String) -> Bool {
        unavailableSurroundPin == id && !dependencyAutoUpdateReservation && canChangeRuntimeCatalog &&
            canBeginGameOrRuntimeOperation(reportBusy: false)
    }

    /// Release a pin inherited from a supported OS, even if the helper was removed.
    func unpinUnavailableSurround(_ id: String) {
        guard canUnpinUnavailableSurround(id), let current = runtimeCatalog else { return }
        do {
            var selections = current.selections
            selections.helpers[.surroundAudio] = RuntimeCatalogSelection(id: try SafeIdentifier(id), pinned: false)
            let target = try current.replacingSelections(selections)
            runtimeCatalogMutationID = id
            catalogSelectionGeneration = UUID()
            beginRuntimeCatalogActivation(target, id: id)
        } catch { show(error) }
    }

    func pairedRuntimeHelperIDs(for target: RuntimeCatalogSnapshot) -> [String] {
        target.selections.helpers.compactMap { kind, selection in
            guard kind != .surroundAudio || supportsSurroundAudio,
                runtimeCatalog?.selections.helpers[kind]?.id != selection.id else { return nil }
            return selection.id.rawValue
        }.sorted()
    }
    /// The row owns one captured target. Unrelated backend/helper pins survive.
    func useRuntimeVersion(_ id: String, pinned: Bool? = nil) {
        if let task = dependencyAutoUpdateTask {
            task.cancel()
            Task { [weak self] in await task.value; self?.useRuntimeVersion(id, pinned: pinned) }
            return
        }
        guard canChangeRuntimeCatalog, canBeginGameOrRuntimeOperation() else { return }
        do {
            let target = try runtimeVersionTarget(id, pinned: pinned)
            let helpers = pairedRuntimeHelperIDs(for: target)
            let ids = [id] + helpers.filter { $0 != id }
            for id in ids { captureRuntimeInstallContext(id, manifest: target.catalog.manifest) }
            runtimeCatalogMutationID = id; catalogSelectionGeneration = UUID()
            let missing = ids.filter { if case .installed = runtimeSetupItemState($0) { false } else { true } }
            if missing.isEmpty {
                beginRuntimeCatalogActivation(target, id: id)
                return
            }
            let requirements = try missing.map { id -> RuntimeSetupRequirement in
                guard let context = runtimeInstallContexts[id] else { throw LauncherError.io("Unknown runtime installation") }
                let components = context.bundle.map { bundle in context.manifest.components.filter { bundle.components.contains($0.id) } } ?? [context.component]
                return RuntimeSetupRequirement(item: .init(id: id,
                    name: context.bundle?.displayName ?? Self.kindName(context.component.kind), size: RuntimeSetupPlan.total(components.map(\.size))),
                    components: components)
            }
            let key = "catalog-" + id
            let plan = RuntimeSetupPlan(gameID: key, items: requirements.map(\.item),
                needsAppleTerms: requirements.flatMap(\.components).contains { $0.consent != nil && runtimeConsentAccepted[$0.id.rawValue] != true })
            catalogActivationTargets[key] = target
            runtimeSetupChains[key] = RuntimeSetupChain(plan: plan)
            advanceRuntimeSetups()
        } catch { runtimeCatalogMutationID = nil; show(error) }
    }
    func beginRuntimeCatalogActivation(_ target: RuntimeCatalogSnapshot, id: String, preservingSurround: Bool = false,
        notificationGameID: String? = nil) {
        guard let catalogAccess else { runtimeCatalogMutationID = nil; return }
        let previous = runtimeCatalog
        catalogMutationTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.catalogSelectionGeneration = UUID()
                self.runtimeCatalogMutationID = nil; self.catalogMutationTask = nil
            }
            do {
                try await self.cancelAutomaticCleanupForPinnedSelection(target, id: id)
                if preservingSurround, let previous,
                    !self.runtimeSelectionPreservesSurround(from: previous, to: target) { return }
                let actual: RuntimeCatalogSnapshot
                do { actual = try await catalogAccess.activate(target.selections) }
                catch {
                    guard preservingSurround, let previous,
                        !self.runtimeSelectionPreservesSurround(from: previous, to: target) else { throw error }
                    actual = try await Task.detached { try await catalogAccess.snapshot() }.value
                }
                if preservingSurround, let previous,
                    !self.runtimeSelectionPreservesSurround(from: previous, to: actual) {
                    let selections = previous.selections
                    let restored = try await Task.detached { try await catalogAccess.activate(selections) }.value
                    self.applyRuntimeCatalog(restored)
                    return
                }
                self.catalogSelectionGeneration = UUID()
                self.applyRuntimeCatalog(actual)
                self.clearResolvedDependencyOffers()
                try await self.scanAndApply()
                if let previous {
                    try await self.retainPreviousRuntimeOnAutomaticReturn(from: previous, to: actual, id: id)
                }
                if let notificationGameID { self.notify(.dependencySetupFinished, gameID: notificationGameID) }
            } catch {
                if let publication = error as? RuntimeCatalogPublicationFailure, let actual = publication.persistedSnapshot {
                    self.catalogSelectionGeneration = UUID()
                    self.applyRuntimeCatalog(actual)
                } else { await self.reconcileRuntimeCatalog() }
                self.show(error)
            }
        }
    }
    func revokeCatalogSetupActivation(_ id: String) {
        guard runtimeCatalogMutationID != nil else { return }
        for key in catalogActivationTargets.keys {
            guard runtimeSetupChains[key]?.plan.items.contains(where: { $0.id == id }) == true else { continue }
            cancelledCatalogSetups.insert(key)
        }
    }
    func finishCatalogSetup(_ key: String, succeeded: Bool) {
        guard let target = catalogActivationTargets.removeValue(forKey: key), let id = runtimeCatalogMutationID else {
            if succeeded { notify(.dependencySetupFinished, gameID: key) }
            return
        }
        let cancelled = cancelledCatalogSetups.remove(key) != nil
        if succeeded && !cancelled {
            beginRuntimeCatalogActivation(target, id: id, preservingSurround: GameDefinition.find(key) != nil,
                notificationGameID: key)
        }
        else { runtimeCatalogMutationID = nil }
    }
}
