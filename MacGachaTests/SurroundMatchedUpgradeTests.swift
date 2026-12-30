// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import Synchronization
import Testing
import Launch
import LauncherCore
import RuntimeManager
@testable import MacGacha

@Suite(.timeLimit(.minutes(1))) @MainActor struct SurroundMatchedUpgradeTests {
    @Test(arguments: [15, 26])
    func trialIsPerEditionAndNeverActivatesOrChangesTheSetupPlan(major: Int) async throws {
        let f = try await MatchedSurroundFixture.make(operatingSystemVersion: .init(majorVersion: major, minorVersion: 4, patchVersion: 0))
        let model = f.model
        let current = try #require(model.runtimeCatalog)
        let target = try current.selectingBundle(id: SafeIdentifier(f.new), pinned: false)
        model.applyRuntimeCatalog(target)
        #expect(!model.offersSurroundPreview(for: "genshin"))
        model.debugMode = .init(enabled: true)
        await model.launchOptionState.loadTask?.value
        #expect(model.offersSurroundPreview(for: "genshin") == (major >= 26))
        #expect(!model.offersSurroundPreview(for: "petit-planet-cn"))
        let before = model.runtimeSetupRequirements(for: "genshin")?.map(\.item.id)
        try model.saveLaunchOptions(.init(surroundPreview: true), for: "genshin")
        try await model.flushLaunchSettings()
        #expect(!model.offersSurroundSystemSpatial(for: "genshin"))
        #expect(!model.hasChangedLaunchOptions("genshin"))
        let preview = SurroundPreview.component
        let receipt = try InstalledComponent(kind: .surroundAudio, version: preview.version.rawValue, installedAt: .now,
            source: .download, archiveDigest: preview.sha256, isLocalDraft: true)
        f.services.state.withLock { $0.components.append(receipt) }
        try await model.scanAndApply()
        #expect(model.offersSurroundSystemSpatial(for: "genshin") == (major >= 26))
        #expect(model.hasChangedLaunchOptions("genshin") == (major >= 26))
        #expect(!model.offersSurroundSystemSpatial(for: "genshin-cn"))
        #expect(model.runtimeCatalog?.selections == target.selections)
        #expect(model.runtimeSetupRequirements(for: "genshin")?.map(\.item.id) == before)
        model.debugMode = .init(enabled: false)
        #expect(!model.offersSurroundSystemSpatial(for: "genshin"))
        #expect(!model.hasChangedLaunchOptions("genshin"))
        #expect(model.runtimeCatalog?.selections == target.selections)
        #expect(try LaunchOptionsStore(paths: f.paths).load("genshin").surroundPreview)
    }

    @Test(arguments: ["success", "failure", "cancel", "unverified", "debugOff", "reset"])
    func enablingThePreviewDownloadsOnceAndSelectsOnlyAfterVerification(_ result: String) async throws {
        let f = try await MatchedSurroundFixture.make(), model = f.model
        let target = try #require(model.runtimeCatalog).selectingBundle(id: SafeIdentifier(f.new), pinned: false)
        model.applyRuntimeCatalog(target)
        model.setSurroundPreview(true, for: "genshin")
        #expect(!model.isRuntimeOperationRunning)
        model.debugMode = .init(enabled: true)
        await model.launchOptionState.loadTask?.value
        var events = f.services.installEvents.stream.makeAsyncIterator()
        model.setSurroundPreview(true, for: "genshin")
        try #require(model.isRuntimeOperationRunning)
        #expect(model.installingSurroundPreview)
        model.setSurroundPreview(true, for: "genshin")
        #expect(await events.next() == SurroundPreview.id)
        #expect(f.services.snapshot.installs.count == 1)
        let request = try #require(f.services.snapshot.installs.first)
        #expect(request.candidate == nil)
        #expect(request.component.url?.absoluteString == "https://github.com/deruta74/MacGacha/releases/download/surround-audio-wine-11.22-3/surround-audio-wine-11.22-3.zip")
        #expect(request.component.sha256?.hex == "dbd99f47021f1857f90872366f24690a24074b09b38bc0a4fb9ee6a3d4a0e9ee")
        #expect(!model.launchOptions(for: "genshin").surroundPreview)
        if result == "debugOff" { model.debugMode = .init(enabled: false) }
        if result == "reset" { model.resetLaunchOptions(for: "genshin") }
        switch result {
        case "unverified": f.services.emit(.phase(.completed))
        case "cancel": model.cancel(SurroundPreview.id)
        case "failure": f.services.emit(.failed(.io("Preview unavailable")))
        default:
            let component = SurroundPreview.component
            let receipt = try InstalledComponent(kind: component.kind, version: component.version.rawValue, installedAt: .now,
                source: .download, archiveDigest: component.sha256, isLocalDraft: true)
            f.services.state.withLock { $0.components.append(receipt) }
            f.services.emit(.phase(.completed))
        }
        try await waitForCatalogModel { !model.isRuntimeOperationRunning }
        #expect(!model.installingSurroundPreview)
        #expect(model.surroundPreviewInstalled == ["success", "reset", "debugOff"].contains(result))
        #expect((model.lastError != nil) == ["failure", "unverified"].contains(result))
        try await model.flushLaunchSettings()
        #expect(model.launchOptions(for: "genshin").surroundPreview == (result == "success"))
        #expect(try LaunchOptionsStore(paths: f.paths).load("genshin").surroundPreview == (result == "success"))
        #expect(!model.launchOptions(for: "genshin-cn").surroundPreview)
        if result == "success" {
            model.setSurroundPreview(false, for: "genshin")
            #expect(!model.launchOptions(for: "genshin").surroundPreview)
            model.setSurroundPreview(true, for: "genshin")
            #expect(model.launchOptions(for: "genshin").surroundPreview)
            #expect(f.services.snapshot.installs.count == 1)
            try await model.flushLaunchSettings()
            await model.remove(SurroundPreview.id)
            #expect(!model.surroundPreviewInstalled)
            #expect(f.services.snapshot.calls.contains("remove"))
        }
        #expect(f.services.snapshot.components.contains { $0.version == SurroundAudio.version })
        #expect(model.runtimeCatalog?.selections == target.selections)
    }

    @Test func ordinaryDependenciesExcludeUnpublishedSurround() async throws {
        let manifest = try await BundledRuntimeManifest.load(arguments: [])
        let id = try SafeIdentifier(SurroundAudio.wine1122Revision3ComponentID)
        #expect(manifest.component(id: id) == nil)
    }

    @Test func leavingDraftQualificationRestoresOrdinaryDependencies() async throws {
        let bytes = Mutex<Data?>(nil)
        let store = RuntimeCatalogStore(read: { bytes.withLock { $0 } }, write: { data in bytes.withLock { $0 = data } })
        let draft = try await BundledRuntimeManifest.load(arguments: ["-MacGachaDebugDraftComponents"])
        let service = RuntimeCatalogService(baseline: draft, store: store)
        let id = try SafeIdentifier(SurroundAudio.wine1122Revision3ComponentID)
        _ = try await service.selectHelper(id: id, pinned: true, installedComponentIDs: [id])
        let ordinary = try await BundledRuntimeManifest.load(arguments: [])
        let reopened = RuntimeCatalogService(baseline: ordinary, store: store)
        let snapshot = try await reopened.snapshot()
        #expect(snapshot.catalog.manifest.component(id: id) == nil)
        #expect(snapshot.selectedHelper(for: .surroundAudio)?.id == snapshot.recommendedHelper(for: .surroundAudio)?.id)
        #expect(snapshot.selections.helpers[.surroundAudio]?.pinned == false)
    }

    @Test func staleDraftRequiresReinstallationBeforeActivation() async throws {
        let f = try await MatchedSurroundFixture.make()
        try f.publishBundle(f.new)
        let access = try #require(f.model.catalogAccess)
        let current = try await access.snapshot()
        let newer = try current.selectingBundle(id: SafeIdentifier(f.new), pinned: false)
        let id = try SafeIdentifier(SurroundAudio.wine1122Revision3ComponentID)
        let draft = try #require(newer.catalog.manifest.component(id: id))
        var selections = newer.selections
        selections.helpers[.surroundAudio] = .init(id: id, pinned: true)
        f.model.applyRuntimeCatalog(try newer.replacingSelections(selections))
        let stale = try Digest(algorithm: .sha256, hex: String(repeating: "0", count: 64))
        for digest in [stale, draft.sha256] {
            let receipt = try InstalledComponent(kind: .surroundAudio, version: draft.version.rawValue,
                installedAt: Date(timeIntervalSince1970: 1), source: .download, archiveDigest: digest)
            f.services.state.withLock { $0.components = [receipt] }
            try await f.model.scanAndApply()
            let missing = try #require(f.model.runtimeSetupRequirements(for: "genshin"))
            let row = try #require(f.model.rows.first { $0.id == id.rawValue })
            if digest == stale {
                #expect(missing.contains { $0.item.id == id.rawValue })
                #expect(row.state == .notInstalled)
                guard case .idle = f.model.runtimeSetupItemState(id.rawValue) else { Issue.record("Stale draft marked ready"); return }
                await #expect(throws: LauncherError.self) { try await access.activate(selections) }
            } else {
                #expect(!missing.contains { $0.item.id == id.rawValue })
                #expect(row.state == .installed(source: .download))
                let activated = try await access.activate(selections)
                #expect(activated.selectedHelper(for: .surroundAudio)?.id == id)
            }
        }
    }

    @Test(arguments: [15, 26])
    func systemSpatialOfferTracksSelectedHelperAndProfile(major: Int) async throws {
        let f = try await MatchedSurroundFixture.make(operatingSystemVersion: .init(majorVersion: major, minorVersion: 4, patchVersion: 0))
        let current = try #require(f.model.runtimeCatalog)
        #expect(!f.model.offersSurroundSystemSpatial(for: "genshin"))
        let newer = try current.selectingBundle(id: SafeIdentifier(f.new), pinned: false)
        f.model.applyRuntimeCatalog(newer)
        #expect(!f.model.offersSurroundSystemSpatial(for: "genshin"))
        var selections = newer.selections
        selections.helpers[.surroundAudio] = .init(id: try SafeIdentifier(SurroundAudio.wine1122Revision3ComponentID), pinned: true)
        f.model.applyRuntimeCatalog(try newer.replacingSelections(selections))
        #expect(f.model.offersSurroundSystemSpatial(for: "genshin") == (major >= 26))
        #expect(f.model.offersSurroundSystemSpatial(for: "zzz-cn") == (major >= 26))
        #expect(!f.model.offersSurroundSystemSpatial(for: "starrail"))
        f.model.applyRuntimeCatalog(newer)
        #expect(!f.model.offersSurroundSystemSpatial(for: "genshin"))
    }

    @Test func sequoiaSetupSkipsThePairedSurroundInstallAndKeepsTheOptIn() async throws {
        let f = try await MatchedSurroundFixture.make(operatingSystemVersion: .init(majorVersion: 15, minorVersion: 4, patchVersion: 0))
        let game = "genshin"
        var settings = f.model.launchSettings(for: game)
        settings.compatibilityPatches = false
        try f.model.saveLaunchSettings(settings, for: game)
        try await f.model.flushLaunchSettings()
        #expect(!f.model.offersSurround(for: game) && f.model.surroundSound(for: game))
        #expect(f.model.runtimeSetupRequirements(for: game)?.isEmpty == true)

        f.services.state.withLock { $0.accepted = false }
        try await f.model.scanAndApply()
        f.model.autoUpdateDependencies = true
        await f.model.dependencyAutoUpdateTask?.value
        let plan = try #require(f.model.runtimeSetupPlan(for: game))
        #expect(plan.items.map(\.id) == [f.new])
        var events = f.services.installEvents.stream.makeAsyncIterator()
        f.model.installRecommended(for: game)
        try await waitForCatalogModel { f.model.consentRequest != nil }
        f.model.respondToConsent(accept: true)
        #expect(await events.next() == f.new)
        try f.publishBundle(f.new); f.services.emit(.phase(.completed))
        try await waitForCatalogModel { f.model.runtimeCatalogMutationID == nil }
        let persisted = try await f.model.catalogAccess?.snapshot()
        #expect(persisted?.selectedBundle(for: .d3dmetal)?.id.rawValue == f.new)
        #expect(f.services.snapshot.bundleInstalls == [f.new] && f.services.snapshot.installs.isEmpty)
        #expect(f.model.lastError == nil)
        #expect(f.model.surroundSound(for: game))
    }

    @Test(arguments: ["starrail", "genshin", "genshin-cn", "zzz", "zzz-cn"], ["success", "failure", "cancel"])
    func consentDrivenSetupIncludesPairedHelperWithoutGameOptIn(game: String, outcome: String) async throws {
        let f = try await MatchedSurroundFixture.make()
        var settings = f.model.launchSettings(for: game)
        settings.backend = .d3dmetal; settings.surroundSound = false; settings.compatibilityPatches = false
        f.model.launchSettingsCache[game] = settings
        f.services.state.withLock { $0.accepted = false }
        try await f.model.scanAndApply()
        f.model.autoUpdateDependencies = true
        await f.model.dependencyAutoUpdateTask?.value
        let previous = try #require(f.model.runtimeCatalog)
        let target = try #require(f.model.dependencySetupTarget(for: game))
        // Neither the retired crypt32 correction nor the disabled FPS option
        // changes selection with this Wine upgrade.
        for kind in [ComponentKind.crypt32Fix, .genshinFps] {
            #expect(target.selections.helpers[kind] == previous.selections.helpers[kind])
        }
        let plan = try #require(f.model.runtimeSetupPlan(for: game))
        try #require(plan.items.map(\.id) == [f.new, SurroundAudio.wine1122ComponentID])
        #expect(plan.needsAppleTerms)
        let helper = try #require(f.manifest.components.first { $0.id.rawValue == SurroundAudio.wine1122ComponentID })
        #expect(plan.items.last?.size == helper.size)
        var events = f.services.installEvents.stream.makeAsyncIterator()
        f.model.installRecommended(for: game)
        try await waitForCatalogModel { f.model.consentRequest != nil }
        f.model.respondToConsent(accept: true)
        #expect(await events.next() == f.new)
        try f.publishBundle(f.new); f.services.emit(.phase(.completed))
        #expect(await events.next() == SurroundAudio.wine1122ComponentID)
        #expect(f.model.runtimeCatalog?.selections == previous.selections)
        if outcome == "success" {
            try f.publishHelper(SurroundAudio.wine1122ComponentID); f.services.emit(.phase(.completed))
        } else if outcome == "failure" { f.services.fail(.io("Synthetic helper failure")) }
        else { f.model.cancelRuntimeSetup(for: game); f.services.emit(.phase(.cancelled)) }
        try await waitForCatalogModel { f.model.runtimeCatalogMutationID == nil }
        let persisted = try await f.model.catalogAccess?.snapshot()
        #expect(persisted?.selections == (outcome == "success" ? target.selections : previous.selections))
        #expect(f.services.snapshot.installs.count == 1)
        if outcome == "success" { #expect(f.model.lastError == nil) }
    }

    @Test(arguments: [false, true])
    func consentDrivenSetupDeduplicatesAndOmitsVerifiedPairedHelper(alreadyInstalled: Bool) async throws {
        let f = try await MatchedSurroundFixture.make()
        if alreadyInstalled { try f.publishHelper(SurroundAudio.wine1122ComponentID) }
        f.services.state.withLock { $0.accepted = false }
        try await f.model.scanAndApply()
        f.model.autoUpdateDependencies = true
        await f.model.dependencyAutoUpdateTask?.value
        let plan = try #require(f.model.runtimeSetupPlan(for: "genshin"))
        let helperItems = plan.items.filter { $0.id == SurroundAudio.wine1122ComponentID }
        #expect(helperItems.count == (alreadyInstalled ? 0 : 1))
    }

    @Test func consentDrivenSetupDoesNotInstallUnusedHelperPreferences() async throws {
        let f = try await MatchedSurroundFixture.make()
        var settings = f.model.launchSettings(for: "starrail")
        settings.backend = .d3dmetal; settings.compatibilityPatches = false
        f.model.launchSettingsCache["starrail"] = settings
        f.services.state.withLock { $0.accepted = false; $0.components = [] }
        try await f.model.scanAndApply()
        f.model.autoUpdateDependencies = true
        await f.model.dependencyAutoUpdateTask?.value
        let target = try #require(f.model.dependencySetupTarget(for: "starrail"))
        #expect(target.selectedHelper(for: .surroundAudio)?.id.rawValue == SurroundAudio.wine1122ComponentID)
        #expect(f.model.runtimeSetupPlan(for: "starrail")?.items.map(\.id) == [f.new])
    }

    @Test(arguments: ["genshin", "genshin-cn", "zzz", "zzz-cn"])
    func enabledSurroundUpgradesWithMatchedModule(game: String) async throws {
        let f = try await MatchedSurroundFixture.make(game: game)
        var events = f.services.installEvents.stream.makeAsyncIterator()
        f.model.autoUpdateDependencies = true
        #expect(await events.next() == f.new)
        try f.publishBundle(f.new); f.services.emit(.phase(.completed))
        #expect(await events.next() == SurroundAudio.wine1122ComponentID)
        #expect(f.model.runtimeCatalog?.selectedBundle(for: .d3dmetal)?.id.rawValue == f.old)
        try f.publishHelper(SurroundAudio.wine1122ComponentID); f.services.emit(.phase(.completed))
        await f.model.dependencyAutoUpdateTask?.value
        #expect(f.model.runtimeCatalog?.selectedBundle(for: .d3dmetal)?.id.rawValue == f.new)
        #expect(f.model.runtimeCatalog?.selectedHelper(for: .surroundAudio)?.id.rawValue == SurroundAudio.wine1122ComponentID)
        #expect(f.model.offersSurround(for: game) && f.model.surroundSound(for: game))
        let retained = try await BlockingIO.run { try RuntimeAutomaticUpdateStore(paths: f.paths).load() }
        #expect(Set(retained.replacements.map(\.previousID)) == [f.old, SurroundAudio.componentID])
        f.model.autoUpdateDependencies = false
        f.model.useRuntimeVersion(f.old)
        try await waitForCatalogModel { f.model.runtimeCatalogMutationID == nil }
        #expect(f.model.runtimeIsPinned(f.old))
        #expect(f.model.runtimeCatalog?.selectedHelper(for: .surroundAudio)?.id.rawValue == SurroundAudio.componentID)
        #expect(f.model.offersSurround(for: game))
    }

    @Test(arguments: ["failure", "cancel", "missing-receipt"])
    func unfinishedHelperNeverActivatesBundle(outcome: String) async throws {
        let f = try await MatchedSurroundFixture.make()
        var events = f.services.installEvents.stream.makeAsyncIterator()
        f.model.autoUpdateDependencies = true
        #expect(await events.next() == f.new)
        try f.publishBundle(f.new); f.services.emit(.phase(.completed))
        #expect(await events.next() == SurroundAudio.wine1122ComponentID)
        if outcome == "failure" { f.services.fail(.io("Synthetic helper failure")) }
        else if outcome == "cancel" { f.model.dependencyAutoUpdateTask?.cancel(); f.services.emit(.phase(.cancelled)) }
        else { f.services.emit(.phase(.completed)) }
        await f.model.dependencyAutoUpdateTask?.value
        let persisted = try await f.model.catalogAccess?.snapshot()
        #expect(persisted?.selectedBundle(for: .d3dmetal)?.id.rawValue == f.old)
        #expect(persisted?.selectedHelper(for: .surroundAudio)?.id.rawValue == SurroundAudio.componentID)
        #expect(f.model.runtimeCatalogMutationID == nil)
    }

    @Test func installedBundleStillInstallsMissingPairedHelperBeforeManualActivation() async throws {
        let f = try await MatchedSurroundFixture.make()
        try f.publishBundle(f.new); try await f.model.scanAndApply()
        var events = f.services.installEvents.stream.makeAsyncIterator()
        f.model.useRuntimeVersion(f.new)
        #expect(await events.next() == SurroundAudio.wine1122ComponentID)
        #expect(f.services.snapshot.bundleInstalls.isEmpty)
        #expect(f.model.runtimeCatalog?.selectedBundle(for: .d3dmetal)?.id.rawValue == f.old)
        try f.publishHelper(SurroundAudio.wine1122ComponentID); f.services.emit(.phase(.completed))
        try await waitForCatalogModel { f.model.runtimeCatalogMutationID == nil }
        #expect(f.model.runtimeCatalog?.selectedBundle(for: .d3dmetal)?.id.rawValue == f.new)
        #expect(f.model.runtimeCatalog?.selectedHelper(for: .surroundAudio)?.id.rawValue == SurroundAudio.wine1122ComponentID)
    }

    @Test(arguments: [false, true])
    func cancellingPairedSetupKeepsPreviousSelection(afterReceipt: Bool) async throws {
        let f = try await MatchedSurroundFixture.make()
        try f.publishBundle(f.new); try await f.model.scanAndApply()
        var events = f.services.installEvents.stream.makeAsyncIterator()
        f.model.useRuntimeVersion(f.new)
        #expect(await events.next() == SurroundAudio.wine1122ComponentID)
        if afterReceipt {
            try f.publishHelper(SurroundAudio.wine1122ComponentID)
            f.services.state.withLock { $0.holdNextScan = true }
            var scans = f.services.heldScanEvents.stream.makeAsyncIterator()
            f.services.emit(.phase(.completed))
            _ = await scans.next()
            f.model.cancel(SurroundAudio.wine1122ComponentID)
            f.services.releaseScan()
        } else {
            f.model.cancel(SurroundAudio.wine1122ComponentID)
            f.services.emit(.phase(.cancelled))
        }
        try await waitForCatalogModel { f.model.runtimeCatalogMutationID == nil }
        #expect(try await f.model.catalogAccess?.snapshot().selectedBundle(for: .d3dmetal)?.id.rawValue == f.old)
        #expect(f.model.runtimeCatalog?.selectedHelper(for: .surroundAudio)?.id.rawValue == SurroundAudio.componentID)
    }

    @Test func importedBundleSetupCapturesMatchedHelperAndCanDecline() async throws {
        let f = try await MatchedSurroundFixture.make()
        f.services.state.withLock { $0.accepted = false }
        f.model.importGPTK(f.new)
        #expect(f.model.runtimeSetupChains["catalog-" + f.new]?.plan.items.map(\.id) == [f.new, SurroundAudio.wine1122ComponentID])
        try await waitForCatalogModel { f.model.consentRequest != nil }
        f.model.respondToConsent(accept: false)
        try await waitForCatalogModel { f.model.runtimeCatalogMutationID == nil }
        #expect(f.model.runtimeCatalog?.selectedBundle(for: .d3dmetal)?.id.rawValue == f.old)
    }

    @Test func pairedStagingFailureDiscardsPreparedBundle() async throws {
        let f = try await MatchedSurroundFixture.make()
        let current = try #require(f.model.runtimeCatalog)
        let update = try #require(RuntimeAutomaticUpdate.candidates(in: current,
            installedBundleIDs: [try SafeIdentifier(f.old)], installedComponentIDs: [try SafeIdentifier(SurroundAudio.componentID)]).first)
        let discarded = Mutex<[String]>([])
        await #expect(throws: (any Error).self) {
            _ = try await DependencyStagingHandle.staging(update) { item in
                if item.kind == .surroundAudio { throw LauncherError.io("Synthetic helper failure") }
                return DependencyStagingHandle(publish: {}, discard: { discarded.withLock { $0.append(item.targetID.rawValue) } })
            }
        }
        #expect(discarded.withLock { $0 } == [f.new])
    }

    @Test func cancellationDuringPairedStagingDiscardsAllPreparedItems() async throws {
        let f = try await MatchedSurroundFixture.make()
        let current = try #require(f.model.runtimeCatalog)
        let update = try #require(RuntimeAutomaticUpdate.candidates(in: current,
            installedBundleIDs: [try SafeIdentifier(f.old)], installedComponentIDs: [try SafeIdentifier(SurroundAudio.componentID)]).first)
        let entered = AsyncStream<Void>.makeStream(), release = AsyncStream<Void>.makeStream()
        let discarded = Mutex<[String]>([])
        let task = Task {
            try await DependencyStagingHandle.staging(update) { item in
                if item.kind == .surroundAudio {
                    entered.continuation.yield(())
                    for await _ in release.stream { break }
                }
                return DependencyStagingHandle(publish: {}, discard: {
                    #expect(!Task.isCancelled)
                    discarded.withLock { $0.append(item.targetID.rawValue) }
                })
            }
        }
        for await _ in entered.stream { break }
        task.cancel(); release.continuation.finish()
        await #expect(throws: (any Error).self) { try await task.value }
        #expect(discarded.withLock { $0 } == [f.new, SurroundAudio.wine1122ComponentID])
    }
}

@MainActor private struct MatchedSurroundFixture {
    let paths: AppPaths
    let model: AppModel
    let services: FakeRuntimeServices
    let manifest: RuntimeManifest
    let old = "d3dmetal-wine11.20mg1.0-gptk4.0b3"
    let new = SurroundAudio.wine1122BundleID

    static func make(game: String = "genshin",
        operatingSystemVersion: OperatingSystemVersion = .init(majorVersion: 26, minorVersion: 0, patchVersion: 0)) async throws -> Self {
        let baseline = try await BundledRuntimeManifest.load(arguments: ["-MacGachaDebugDraftComponents"])
        let paths = AppPaths(root: FileManager.default.temporaryDirectory.appendingPathComponent("surround-matched-\(UUID().uuidString)"))
        let services = FakeRuntimeServices()
        services.state.withLock { $0.accepted = true }
        let store = RuntimeCatalogStore(root: paths.root)
        let service = RuntimeCatalogService(baseline: baseline, store: store)
        let old = try SafeIdentifier("d3dmetal-wine11.20mg1.0-gptk4.0b3")
        _ = try await service.selectBundle(id: old, pinned: false, installedBundleIDs: [old])
        let metadata = try JSONEncoder().encode(RuntimeCatalog.bundled(baseline))
        let access = LiveRuntimeCatalogAccess(signatureVerifier: nil, paths: paths, services: services, baseline: baseline,
            store: store, fetch: { metadata }, operatingSystemVersion: operatingSystemVersion)
        let model = AppModel(paths: paths, manifest: baseline, services: services, catalogAccess: access,
            defaults: nil, rosettaProbe: UnknownRosettaProbe(), operatingSystemVersion: operatingSystemVersion)
        model.autoUpdateDependencies = false
        var settings = model.launchSettings(for: game)
        settings.backend = .d3dmetal; settings.surroundSound = true
        try model.saveLaunchSettings(settings, for: game)
        try await model.flushLaunchSettings()
        let result = Self(paths: paths, model: model, services: services, manifest: baseline)
        try result.publishBundle(result.old); try result.publishHelper(SurroundAudio.componentID)
        await model.start(); await model.catalogRefreshTask?.value
        return result
    }

    func publishHelper(_ id: String) throws {
        let component = try #require(manifest.components.first { $0.id.rawValue == id })
        let installed = try InstalledComponent(kind: component.kind, version: component.version.rawValue, installedAt: .now, source: .download)
        services.state.withLock { $0.components.append(installed) }
    }

    func publishBundle(_ id: String) throws {
        let root = paths.runtimes.appendingPathComponent("bundles/\(id)")
        let bundle = InstalledRuntimeBundle(id: try SafeIdentifier(id), root: root, wineBinary: root.appendingPathComponent("bin/wine"),
            digest: try Digest(algorithm: .sha256, hex: String(repeating: "1", count: 64)), source: .download)
        services.state.withLock { $0.bundles[id] = bundle }
    }
}
