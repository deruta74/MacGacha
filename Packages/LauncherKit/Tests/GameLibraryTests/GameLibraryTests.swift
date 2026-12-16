// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Darwin
import Foundation
import Synchronization
import Testing
import LauncherCore
@testable import DownloadEngine
import Sophon
import RuntimeManager
import TestSupport
@testable import GameLibrary

extension SandboxArchiveExtractor: SandboxPackageExtracting {}

@Suite(.serialized, .timeLimit(.minutes(1))) struct GameLibraryTests {
    @Test func scheduledDeliveryRechecksTheExpectedRecordUnderTheOperationLease() async throws {
        let f = try LibraryFixture()
        try f.advertise(1)
        try await f.installGame()
        let before = f.cdn.requestLog
        let scheduled = await f.library.install(game, voices: ["en-us"], at: f.install,
            approved: false, profile: .quiet, expectation: .init(record: nil))
        await #expect(throws: LauncherError.busy("Expected game record changed")) { _ = try await libraryCollect(scheduled) }
        #expect(f.cdn.requestLog.count == before.count)
        #expect(try await f.store.load(game.id)?.installed?.tag == "1.0")
    }

    @Test func quietInstallAndUpdateUseBackgroundDeliveryWithSmallPipeline() async throws {
        let f = try LibraryFixture()
        let settings = Mutex<[(Int, PipelineConfiguration)]>([])
        let ioQualities = Mutex<[BlockingIO.Quality]>([])
        let assemblyQualities = Mutex<[BlockingIO.Quality]>([])
        try f.advertise(1)
        try await OperationWork.$pipelineObserver.withValue({ limit, pipeline in
            settings.withLock { $0.append((limit, pipeline)) }
        }) {
            try await BlockingIO.$executorObserver.withValue({ quality in
                ioQualities.withLock { $0.append(quality) }
            }) {
                try await OperationWork.$observer.withValue({ work in
                    if work == .assemblyStarted { assemblyQualities.withLock { $0.append(BlockingIO.quality) } }
                }) {
                    let installed = try await libraryCollect(await f.library.install(game, voices: ["en-us"],
                        at: f.install, approved: true, profile: .quiet))
                    #expect(installed.last == .phase(.completed))
                    try f.advertise(2)
                    let updated = try await libraryCollect(await f.library.update(game, approved: true, profile: .quiet))
                    #expect(updated.last == .phase(.completed))
                    #expect(!ioQualities.withLock { $0.isEmpty })
                    #expect(ioQualities.withLock { $0.contains(.background) })
                    #expect(!assemblyQualities.withLock { $0.isEmpty })
                    #expect(assemblyQualities.withLock { $0.allSatisfy { $0 == .background } })
                    ioQualities.withLock { $0.removeAll() }
                    assemblyQualities.withLock { $0.removeAll() }

                    try f.advertise(3)
                    let manual = try await libraryCollect(await f.library.update(game, approved: true))
                    #expect(manual.last == .phase(.completed))
                }
            }
        }
        let observed = settings.withLock { $0 }
        #expect(observed.map { $0.0 } == [2, 2, SpaceBudget.defaultMaxConcurrentObjects])
        let quiet = PipelineConfiguration(prefetchBytes: 64 << 20, prefetchObjects: 32, assemblies: 1)
        #expect(observed.map { $0.1 } == [quiet, quiet, .default])
        #expect(!ioQualities.withLock { $0.isEmpty })
        #expect(ioQualities.withLock { $0.allSatisfy { $0 == .standard } })
        #expect(!assemblyQualities.withLock { $0.isEmpty })
        #expect(assemblyQualities.withLock { $0.allSatisfy { $0 == .standard } })
    }

    @Test(arguments: ["hi3", "hi3-cn", "petit-planet", "petit-planet-cn"])
    func publisherPinnedEditionsUseTheirExactRecordAcrossTheGameLifecycle(id: String) async throws {
        let game = try #require(GameDefinition.find(id))
        let host = switch id {
        case "hi3-cn": "autopatchcn.bh3.com"
        case "petit-planet": "autopatchos.hygxbgd.com"
        case "petit-planet-cn": "autopatchcn.hygxbgd.com"
        default: "cdn.hoyoverse.com"
        }
        let f = try LibraryFixture(region: game.region, pinnedDeliveryHost: host)
        let executable = try SafeRelativePath(game.executableName)
        let voices: Set<String> = game.voices.isEmpty ? [] : ["en-us"]
        try f.advertisePublisherPinnedEdition(game, host: host, version: "1.0.0")
        let estimate = try await f.library.estimate(game, voices: voices, at: f.install)
        #expect(estimate.download > 0)
        let installed = try await libraryCollect(await f.library.install(game, voices: voices, at: f.install, approved: true))
        #expect(installed.last == .phase(.completed))
        #expect(try await f.store.load(id)?.executable == executable)
        #expect(try await f.store.load(id)?.installed?.voices == voices)
        #expect(try f.fs.readFile(at: executable, maxBytes: 100) == Data("1.0.0".utf8))
        if !voices.isEmpty {
            #expect(try f.fs.readFile(at: SafeRelativePath("audio/en-us"), maxBytes: 100) == Data("synthetic voice".utf8))
        }

        try f.advertisePublisherPinnedEdition(game, host: host, version: "1.1.0", diffTags: ["1.0.0"])
        #expect(try await f.library.checkForUpdate(game) == .updateAvailable(from: "1.0.0", to: "1.1.0"))
        let start = f.cdn.requestLog.count
        let updated = try await libraryCollect(await f.library.update(game, approved: true))
        #expect(updated.last == .phase(.completed))
        let requests = f.cdn.requestLog.dropFirst(start).map(\.path)
        #expect(requests.contains { $0.hasPrefix("pinned-chunks/") })
        #expect(requests.contains { $0.hasSuffix("getGameConfigs") })
        #expect(!requests.contains { $0.hasSuffix("getPatchBuild") })
        #expect(try f.fs.readFile(at: executable, maxBytes: 100) == Data("1.1.0".utf8))

        try f.fs.writeAtomically(Data("wrong".utf8), to: executable)
        let verified = try await libraryCollect(await f.library.verify(game, mode: .full))
        #expect(verified.last == .phase(.completed))
        #expect(try f.fs.readFile(at: executable, maxBytes: 100) == Data("1.1.0".utf8))
        try await f.library.uninstall(game)
        #expect(try await f.store.load(id) == nil)

        let config = try SafeRelativePath("config.ini")
        let ini = Data(#"""
            [General]
            cps=hyp_hoyoverse
            channel=1
            uapc={"\#(game.biz)":{"uapc":""}}
            """#.utf8)
        try f.fs.createRootDurably()
        try f.fs.writeAtomically(Data("1.1.0".utf8), to: executable)
        try f.fs.writeAtomically(ini, to: config)
        let adopted = try await libraryCollect(await f.library.adopt(game, folder: f.install, voices: voices))
        #expect(adopted.last == .phase(.completed))
        #expect(try await f.store.load(id)?.ownership == .adopted)
        try await f.library.uninstall(game)
        #expect(try f.fs.readFile(at: config, maxBytes: 100) == ini)
    }

    @Test func localVolumeStatusUsesCachedBranchWithoutNetwork() async throws {
        let f = try LibraryFixture(); try f.advertise(1); try await f.installGame()
        try f.advertise(2)
        #expect(await f.library.status(game) == .updateAvailable(from: "1.0", to: "2.0"))
        let offline = MockCDN(), probe = LibraryLocationProbe()
        let library = f.restarted(http: offline, locationProbe: probe)
        #expect(try await library.locationStatus(game) == .updateAvailable(from: "1.0", to: "2.0"))
        probe.available.withLock { $0 = false }
        #expect(try await library.locationStatus(game) == .locationUnavailable(f.install))
        probe.available.withLock { $0 = true }
        #expect(try await library.locationStatus(game) == .updateAvailable(from: "1.0", to: "2.0"))
        #expect(offline.requestLog.isEmpty)
    }

    @Test(arguments: ["update", "verify", "uninstall", "voices", "preDownload"])
    func missingVolumeGuardsLibraryBeforePlanOrFileMutation(action: String) async throws {
        let f = try LibraryFixture(); try f.advertise(1); try await f.installGame()
        let original = try await f.store.load(game.id)
        let probe = LibraryLocationProbe(); probe.available.withLock { $0 = false }
        let offline = MockCDN(), library = f.restarted(http: offline, locationProbe: probe)
        await #expect(throws: LauncherError.installVolumeUnavailable) {
            switch action {
            case "update": _ = try await libraryCollect(await library.update(game, approved: true))
            case "verify": _ = try await libraryCollect(await library.verify(game, mode: .full))
            case "voices": _ = try await libraryCollect(await library.setVoices(game, ["en-us"]))
            case "preDownload": _ = try await libraryCollect(await library.preDownload(game))
            default: try await library.uninstall(game)
            }
        }
        #expect(try await f.store.load(game.id) == original)
        #expect(try await f.store.loadPlan(for: game.id) == nil)
        #expect(offline.requestLog.isEmpty)
        try f.assertFiles(1)
    }

    @Test(arguments: ["patch-2", "release-day-patch"])
    func normalUpdateUsesGameAndInstalledVoicePatchRecipes(patchID: String) async throws {
        let f = try LibraryFixture(); try f.advertise(1); try await f.installGame()
        try f.advertise(2, enableLdiff: true, diffTags: ["1.0"], changedVoices: true)
        try f.advertisePatches(changedVoices: true, patchID: patchID)
        let start = f.cdn.requestLog.count
        #expect(try await libraryCollect(await f.library.update(game, approved: true)).last == .phase(.completed))
        let requests = f.cdn.requestLog.dropFirst(start).map(\.path)
        #expect(requests.contains("downloader/sophon_chunk/api/getPatchBuild"))
        #expect(Set(requests.filter { $0.hasPrefix("patch-manifests/") }) == ["patch-manifests/base", "patch-manifests/extra", "patch-manifests/voice"])
        #expect(Set(requests.filter { $0.hasPrefix("diffs/") }) == ["diffs/base", "diffs/voice"])
        #expect(!requests.contains { $0.hasPrefix("chunks/") })
        for (path, body) in syntheticFiles(2, changedVoices: true) {
            #expect(try f.fs.readFile(at: SafeRelativePath(path), maxBytes: 100) == Data(body.utf8))
        }
        #expect(try await f.store.load(game.id)?.installed?.tag == "2.0")
    }

    @Test(arguments: [false, true]) func normalUpdateRequiresBothLdiffGates(enableLdiff: Bool) async throws {
        let f = try LibraryFixture(); try f.advertise(1); try await f.installGame()
        try f.advertise(2, enableLdiff: enableLdiff, diffTags: enableLdiff ? ["0.9"] : ["1.0"])
        let start = f.cdn.requestLog.count
        #expect(try await libraryCollect(await f.library.update(game, approved: true)).last == .phase(.completed))
        #expect(!f.cdn.requestLog.dropFirst(start).contains { $0.path.hasSuffix("getPatchBuild") })
        try f.assertFiles(2)
    }

    @Test(arguments: ["build", "voice", "tag", "build-id", "missing-voice"])
    func unavailablePatchMetadataUsesChunkUpdate(failure: String) async throws {
        let f = try LibraryFixture(); try f.advertise(1); try await f.installGame()
        try f.advertise(2, enableLdiff: true, diffTags: ["1.0"])
        try f.advertisePatches(tag: failure == "tag" ? "other" : "2.0", buildID: failure == "build-id" ? "other" : "build-2",
            omitVoice: failure == "missing-voice")
        if failure == "build" { f.cdn.enqueueFault("downloader/sophon_chunk/api/getPatchBuild", .status(503)) }
        if failure == "voice" { f.cdn.enqueueFault("patch-manifests/voice", .status(503)) }
        let start = f.cdn.requestLog.count
        #expect(try await libraryCollect(await f.library.update(game, approved: true)).last == .phase(.completed))
        let requests = f.cdn.requestLog.dropFirst(start).map(\.path)
        #expect(requests.contains { $0.hasSuffix("getPatchBuild") })
        #expect(requests.contains { $0.hasPrefix("chunks/") })
        #expect(!requests.contains { $0.hasPrefix("diffs/") })
        try f.assertFiles(2)
    }

    @Test func patchUpdateResumeUsesSavedRecipesWithoutMetadata() async throws {
        let disk = LibraryDisk(), f = try LibraryFixture(disk: disk)
        try f.advertise(1); try await f.installGame()
        try f.advertise(2, enableLdiff: true, diffTags: ["1.0"]); try f.advertisePatches()
        disk.bytes.withLock { $0 = 0 }
        await #expect(throws: LauncherError.self) { _ = try await libraryCollect(await f.library.update(game, approved: true)) }
        let plan = try #require(try await f.store.loadPlan(for: game.id))
        #expect(plan.files.filter { $0.recipe != nil }.count == 2)
        // A failed source on resume must select the immutable chunk recipe.
        try f.fs.writeAtomically(Data("modified".utf8), to: SafeRelativePath("GenshinImpact.exe"))
        disk.bytes.withLock { $0 = Int64.max }
        let start = f.cdn.requestLog.count
        let restarted = f.restarted()
        #expect(try await libraryCollect(await restarted.resume(game, approved: true)).last == .phase(.completed))
        let requests = f.cdn.requestLog.dropFirst(start).map(\.path)
        #expect(!requests.contains { $0.contains("api/") || $0.hasPrefix("patch-manifests/") || $0.hasPrefix("manifests/") })
        #expect(requests.contains { $0.hasPrefix("chunks/") })
        try f.assertFiles(2)
    }

    @Test func cancellationDuringPatchDiscoveryDoesNotPublishOrFallBack() async throws {
        let gate = LibraryRequestGate(pathSuffix: "getPatchBuild"), f = try LibraryFixture(requestGate: gate)
        try f.advertise(1); try await f.installGame()
        try f.advertise(2, enableLdiff: true, diffTags: ["1.0"]); try f.advertisePatches()
        let start = f.cdn.requestLog.count
        let update = Task { try await libraryCollect(await f.library.update(game, approved: true)) }
        defer { update.cancel(); gate.release() }
        try await gate.waitUntilEntered()
        update.cancel(); gate.release()
        await #expect(throws: LauncherError.cancelled) { try await update.value }
        let record = try #require(try await f.store.load(game.id))
        #expect(record.pending == nil && record.installed?.tag == "1.0")
        #expect(!f.cdn.requestLog.dropFirst(start).contains { $0.path.hasPrefix("chunks/") || $0.path.hasPrefix("diffs/") })
    }

    @Test func unavailableLdiffConfigUsesChunkUpdate() async throws {
        let f = try LibraryFixture(); try f.advertise(1); try await f.installGame()
        try f.advertise(2, enableLdiff: true, diffTags: ["1.0"])
        f.cdn.enqueueFault("hyp/hyp-connect/api/getGameConfigs", .status(503))
        let start = f.cdn.requestLog.count
        #expect(try await libraryCollect(await f.library.update(game, approved: true)).last == .phase(.completed))
        #expect(!f.cdn.requestLog.dropFirst(start).contains { $0.path.hasSuffix("getPatchBuild") })
        try f.assertFiles(2)
    }

    @Test func voiceChangesUseChunkRouteEvenWhenLdiffIsEligible() async throws {
        let f = try LibraryFixture(); try f.advertise(1); try await f.installGame()
        try f.advertise(1, enableLdiff: true, diffTags: ["1.0"])
        let start = f.cdn.requestLog.count
        #expect(try await libraryCollect(await f.library.setVoices(game, [])).last == .phase(.completed))
        #expect(!f.cdn.requestLog.dropFirst(start).contains { $0.path.hasSuffix("getPatchBuild") })
        #expect(try await f.store.load(game.id)?.installed?.voices.isEmpty == true)
    }

    @Test func fullVerifyEmitsMonotonicByteProgressInsideVerifyingPhase() async throws {
        let f = try LibraryFixture(); try f.advertise(1); try await f.installGame()
        try f.fs.writeAtomically(Data("not part of the manifest".utf8), to: SafeRelativePath("unmanaged.bin"))
        let events = try await libraryCollect(await f.library.verify(game, mode: .full))
        let total = Int64(syntheticFiles(1).values.reduce(0) { $0 + $1.utf8.count })
        var verifying = false, values: [Int64] = []
        for event in events {
            if case .phase(let phase) = event { verifying = phase == .verifying }
            if case .progress(let downloaded, let network, let bytes, let expected) = event {
                #expect(verifying)
                #expect(downloaded == 0 && network == 0 && expected == total)
                #expect(values.last.map { bytes >= $0 } ?? true)
                values.append(bytes)
            }
        }
        #expect(!values.isEmpty && values.last == total)
    }

    @Test func quickVerifyDoesNotPretendMetadataChecksReadBytes() async throws {
        let f = try LibraryFixture(); try f.advertise(1); try await f.installGame()
        let events = try await libraryCollect(await f.library.verify(game, mode: .quick))
        #expect(events.contains(.phase(.verifying)))
        #expect(!events.contains { if case .progress = $0 { true } else { false } })
    }
    @Test(arguments: ["verify", "update", "uninstall", "startup"])
    func crashedLaunchBetweenGuardAndExclusionRefusesMutation(operation: String) async throws {
        let f = try LibraryFixture(); try f.advertise(1); try await f.installGame()
        let before = try await f.store.load(game.id)
        let paths = f.paths, install = f.install
        let guardClaim = CrashedSessionLibraryGuard(paths: paths, install: install)
        let library = f.restarted(operationGuard: guardClaim)
        if operation == "startup" { await library.start() }
        else {
            await #expect(throws: LauncherError.self) {
                if operation == "uninstall" { try await library.uninstall(game) }
                else if operation == "update" { _ = try await libraryCollect(await library.update(game, approved: true)) }
                else { _ = try await libraryCollect(await library.verify(game, mode: .full)) }
            }
        }
        #expect(try await f.store.load(game.id) == before)
        #expect(try f.fs.itemType(at: SafeRelativePath("GenshinImpact.exe.macgacha-hidden-test")) == .regularFile)
        #expect(try ContainedFileSystem(root: paths.root).readFile(at: SafeRelativePath("Games/\(game.id)/launch-session.json"), maxBytes: 100) == Data("unfinished launch".utf8))
    }
    @Test(arguments: ["install", "adopt", "update", "resume", "verify", "voices", "uninstall"])
    func verifyRefusedWhileGuardThrows(operation: String) async throws {
        let f = try LibraryFixture(); try f.advertise(1); try await f.installGame()
        let blocker = LibraryOperationGuard(blocked: game.id)
        let library = f.restarted(operationGuard: blocker)
        // A held lease must not mask the guard's refusal or allow state cleanup.
        let lease = try await f.store.acquireOperationLease()
        defer { withExtendedLifetime(lease) {} }
        let before = try libraryStateFiles(at: f.paths.games)
        let installed = try libraryStateFiles(at: f.install)
        do {
            if operation == "uninstall" { try await library.uninstall(game) }
            else {
                let stream = switch operation {
                case "install": await library.install(game, voices: ["en-us"], at: f.install, approved: true)
                case "adopt": await library.adopt(game, folder: f.install, voices: ["en-us"])
                case "update": await library.update(game, approved: true)
                case "resume": await library.resume(game, approved: true)
                case "verify": await library.verify(game, mode: .full)
                default: await library.setVoices(game, ["en-us"])
                }
                _ = try await libraryCollect(stream)
            }
            Issue.record("Guarded operation proceeded")
        } catch { #expect(error as? LauncherError == .busy("guard denied operation")) }
        #expect(blocker.calls.withLock { $0 } == [game.id])
        #expect(try libraryStateFiles(at: f.paths.games) == before)
        #expect(try libraryStateFiles(at: f.install) == installed)
    }

    @Test(arguments: ["install", "adopt", "update", "resume", "verify", "voices", "uninstall"])
    func heldSessionLockBlocksEveryOperationBeforeMutation(operation: String) async throws {
        let f = try LibraryFixture(); try f.advertise(1); try await f.installGame()
        let fs = try ContainedFileSystem(root: f.paths.games)
        let lock = try InstallLock(fs: fs, path: SafeRelativePath("\(game.id)/.session.lock"))
        defer { withExtendedLifetime(lock) {} }
        let before = try libraryStateFiles(at: f.paths.games)
        let installed = try libraryStateFiles(at: f.install)
        do {
            if operation == "uninstall" { try await f.library.uninstall(game) }
            else {
                let stream = switch operation {
                case "install": await f.library.install(game, voices: ["en-us"], at: f.install, approved: true)
                case "adopt": await f.library.adopt(game, folder: f.install, voices: ["en-us"])
                case "update": await f.library.update(game, approved: true)
                case "resume": await f.library.resume(game, approved: true)
                case "verify": await f.library.verify(game, mode: .full)
                default: await f.library.setVoices(game, ["en-us"])
                }
                _ = try await libraryCollect(stream)
            }
            Issue.record("Operation ignored live session ownership")
        } catch LauncherError.busy { }
        #expect(try libraryStateFiles(at: f.paths.games) == before)
        #expect(try libraryStateFiles(at: f.install) == installed)
    }

    @Test func sessionClaimedBetweenGuardAndOperationLeaseRefusesMutation() async throws {
        let f = try LibraryFixture(); try f.advertise(1); try await f.installGame()
        let before = try libraryStateFiles(at: f.paths.games)
        let guardClaim = SessionClaimingLibraryGuard(paths: f.paths)
        let library = f.restarted(operationGuard: guardClaim)
        do {
            _ = try await libraryCollect(await library.verify(game, mode: .full))
            Issue.record("Operation crossed a session claimed after its guard check")
        } catch LauncherError.busy { }
        #expect(try libraryStateFiles(at: f.paths.games) == before)
    }

    @Test func otherGameStillInstalls() async throws {
        let f = try LibraryFixture()
        let other = GameDefinition.all.first { $0.id == "zzz" }!
        try f.advertise(1, games: [other])
        let blocker = LibraryOperationGuard(blocked: "starrail")
        let library = f.restarted(operationGuard: blocker)
        _ = try await libraryCollect(await library.install(other, voices: ["en-us"], at: f.install, approved: true))
        #expect(try await f.store.load(other.id)?.installed != nil)
        #expect(blocker.calls.withLock { $0 } == [other.id])
    }

    @Test(arguments: [false, true])
    func branchCacheWriteSurvivesAnotherStoresOperationSweep(expired: Bool) async throws {
        let gate = BranchWriteGate(), f = try LibraryFixture(fileOps: gate)
        try f.advertise(1)
        let library = f.library, location = f.install
        let estimate = Task { try await library.estimate(game, voices: ["en-us"], at: location) }
        defer { gate.release() }
        try await gate.waitUntilPaused()
        let fs = try ContainedFileSystem(root: f.paths.games)
        let files = try fs.contentsOfDirectory(at: SafeRelativePath(game.id))
        let temporary = try #require(files.first { $0.components.last!.hasPrefix(".macgacha-") })
        if expired {
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -7200)],
                ofItemAtPath: temporary.resolved(against: f.paths.games).path)
        }
        let other = GameRecordStore(directory: f.paths.games)
        let runner = OperationRunner(store: other, fetcher: ChunkFetcher(http: f.cdn,
            retry: RetryPolicy(maxAttempts: 1), sleeper: InstantSleeper()), disk: FixedDiskSpace(bytes: Int64.max), log: nil)
        #expect(try await runner.reconcile(game.id) == nil)
        #expect(try fs.itemType(at: temporary) == (expired ? nil : .regularFile))
        gate.release()
        #expect(try await estimate.value.download > 0)
        #expect(try fs.itemType(at: temporary) == nil)
        #expect((try await other.readState("branch.json", for: game.id, maxBytes: 2 << 20) != nil) == !expired)
        // A swept writer returns its fresh branch; a later request repairs the cache.
        #expect(try await library.estimate(game, voices: ["en-us"], at: location).download > 0)
        #expect(try await other.readState("branch.json", for: game.id, maxBytes: 2 << 20) != nil)
        #expect(try await other.load(game.id) == nil)
    }

    @Test(arguments: [false, true])
    func manifestCacheFailureDoesNotPreventEstimateOrInstall(unavailable: Bool) async throws {
        let f = try LibraryFixture(); try f.advertise(1)
        let cacheURL = try await f.store.manifestCache(for: game.id)
        if unavailable {
            try FileManager.default.removeItem(at: cacheURL)
            try Data("not a directory".utf8).write(to: cacheURL)
        } else {
            // A directory where a cache leaf belongs prevents its atomic replacement.
            try FileManager.default.createDirectory(at: cacheURL.appendingPathComponent("v1-base.zst"), withIntermediateDirectories: false)
        }
        #expect(try await f.library.estimate(game, voices: ["en-us"], at: f.install).download > 0)
        #expect(try await f.store.load(game.id) == nil)
        try await f.installGame()
        try f.assertFiles(1)
    }

    @Test(arguments: ["branch.json", ".zst"])
    func cacheRenameFailureReturnsVerifiedDataAndCleansTemporary(suffix: String) async throws {
        let logs = try TempDir(), log = EventLog(directory: logs.url)
        let gate = BranchWriteGate(failingSuffix: suffix)
        let f = try LibraryFixture(fileOps: gate, log: log); try f.advertise(1)
        #expect(try await f.library.estimate(game, voices: ["en-us"], at: f.install).download > 0)
        let cache = try ContainedFileSystem(root: f.paths.games)
        let directory = try SafeRelativePath(suffix == "branch.json" ? game.id : "\(game.id)/manifests")
        #expect(try cache.contentsOfDirectory(at: directory).isEmpty == (suffix == ".zst"))
        let leaves = try cache.contentsOfDirectory(at: directory)
        #expect(!leaves.contains { $0.components.last!.hasPrefix(".macgacha-") })
        let destination = try SafeRelativePath(suffix == "branch.json" ? "\(game.id)/branch.json" : "\(game.id)/manifests/v1-base.zst")
        #expect(try cache.itemType(at: destination) == nil)
        let text = try String(contentsOf: logs.url.appendingPathComponent("macgacha.log"), encoding: .utf8)
        #expect(text.contains("game-library"))
        #expect(!text.contains("secret") && !text.contains("https://") && !text.contains(f.base.path))
        gate.release()
        #expect(try await f.library.estimate(game, voices: ["en-us"], at: f.install).download > 0)
        #expect(try cache.itemType(at: destination) == .regularFile)
        #expect(try await f.store.load(game.id) == nil)
    }

    @Test func freshInstallThenInstalledStatus() async throws {
        let f = try LibraryFixture(); try f.advertise(1)
        #expect(await f.library.status(game) == .notInstalled)
        let events = try await libraryCollect(await f.library.install(game, voices: ["en-us"], at: f.install, approved: true))
        #expect(events.last == .phase(.completed))
        #expect(await f.library.status(game) == .installed(tag: "1.0"))
        try f.assertFiles(1)
        let pending = try await f.store.loadPlan(for: game.id)
        #expect(pending == nil)
    }

    @Test func updateReusesLocalChunks() async throws {
        let f = try LibraryFixture(); try f.advertise(1); try await f.installGame()
        try f.advertise(2); let before = f.cdn.requestLog.count
        #expect(await f.library.status(game) == .updateAvailable(from: "1.0", to: "2.0"))
        _ = try await libraryCollect(await f.library.update(game, approved: true))
        let downloads = f.cdn.requestLog.dropFirst(before).filter { $0.path.hasPrefix("chunks/") }
        #expect(downloads.count == 2)
        #expect(await f.library.status(game) == .installed(tag: "2.0"))
        try f.assertFiles(2)
    }

    @Test func verifyRepairsCorruptedFile() async throws {
        let f = try LibraryFixture(); try f.advertise(1); try await f.installGame()
        try f.fs.writeAtomically(Data("bad".utf8), to: SafeRelativePath("GenshinImpact.exe"))
        _ = try await libraryCollect(await f.library.verify(game, mode: .full))
        try f.assertFiles(1)
    }

    @Test func adoptionEditionRefusalPrecedesNetworkAndRecordMutation() async throws {
        let f = try LibraryFixture(); try f.seedExisting()
        try f.fs.writeAtomically(Data("[General]\ngame_biz=hk4e_cn\n".utf8), to: SafeRelativePath("config.ini"))
        let original = try libraryStateFiles(at: f.install)
        await #expect(throws: LauncherError.gameEditionMismatch) {
            _ = try await libraryCollect(await f.library.adopt(game, folder: f.install, voices: ["en-us"]))
        }
        #expect(f.cdn.requestLog.isEmpty)
        #expect(try await f.store.load(game.id) == nil)
        #expect(try await f.store.loadPlan(for: game.id) == nil)
        #expect(try libraryStateFiles(at: f.install) == original)
    }

    @Test func discoveredMixedCaseExecutablePassesNormalAdoption() async throws {
        let tree = try DiscoveryTree()
        defer { tree.remove() }
        let folder = try tree.game("Games/Test", "genshinimpact.exe")
        let result = try await tree.scanner().scan()
        let match = try #require(result.candidates.first)
        #expect(match.gameID == game.id)
        #expect(match.folder == folder)
        let fixture = try LibraryFixture()
        try fixture.advertise(1)
        let events = try await libraryCollect(await fixture.library.adopt(game, folder: match.folder, voices: ["en-us"]))
        #expect(events.last == .phase(.completed))
        let record = try #require(try await fixture.store.load(game.id))
        #expect(record.ownership == .adopted)
        let fs = try ContainedFileSystem(root: record.installPath)
        #expect(try fs.itemType(at: record.executable) == .regularFile)
    }

    @Test func adoptExistingFolderRepairsDifferences() async throws {
        let f = try LibraryFixture(); try f.advertise(1); try f.seedExisting()
        let events = try await libraryCollect(await f.library.adopt(game, folder: f.install, voices: ["en-us"]))
        #expect(events.last == .phase(.completed)); try f.assertFiles(1)
        #expect(try await f.store.load(game.id)?.ownership == .adopted)
    }

    @Test func adoptKeepsForeignFiles() async throws {
        let f = try LibraryFixture(); try f.advertise(1); try f.seedExisting()
        try f.fs.writeAtomically(Data("mine".utf8), to: SafeRelativePath("foreign.txt"))
        _ = try await libraryCollect(await f.library.adopt(game, folder: f.install, voices: ["en-us"]))
        #expect(try f.fs.readFile(at: SafeRelativePath("foreign.txt"), maxBytes: 100) == Data("mine".utf8))
    }

    @Test func addAndRemoveVoice() async throws {
        let f = try LibraryFixture(); try f.advertise(1)
        _ = try await libraryCollect(await f.library.install(game, voices: [], at: f.install, approved: true))
        #expect(try f.fs.itemType(at: SafeRelativePath("audio/en1")) == nil)
        _ = try await libraryCollect(await f.library.setVoices(game, ["en-us"]))
        #expect(try f.fs.itemType(at: SafeRelativePath("audio/en1")) == .regularFile)
        _ = try await libraryCollect(await f.library.setVoices(game, []))
        #expect(try f.fs.itemType(at: SafeRelativePath("audio/en1")) == nil)
        #expect(try f.fs.readFile(at: SafeRelativePath("shared.bin"), maxBytes: 100) == Data("shared-resource".utf8))
        #expect(try await f.store.load(game.id)?.installed?.voices == [])
    }

    @Test func pausedUpdateBlocksOtherOperations() async throws {
        let disk = LibraryDisk(); let f = try LibraryFixture(disk: disk)
        try f.advertise(1); try await f.installGame(); try f.advertise(2, changedFiles: 4)
        disk.bytes.withLock { $0 = SpaceBudget.margin + 80 }
        try await pauseAfterBatch(await f.library.update(game, approved: true), fs: f.fs, store: f.store)
        let record = try #require(try await f.store.load(game.id)); let digest = try #require(record.pending?.planDigest)
        let before = f.cdn.requestLog.count
        for stream in [await f.library.verify(game, mode: .full), await f.library.setVoices(game, []), await f.library.update(game, approved: true)] {
            await #expect(throws: LauncherError.busy("finish or uninstall the paused operation first")) { _ = try await libraryCollect(stream) }
        }
        #expect(try await f.store.load(game.id) == record)
        #expect(try await f.store.loadPlan(for: game.id)?.planDigest == digest)
        #expect(f.cdn.requestLog.count == before)
        disk.bytes.withLock { $0 = Int64.max }
        _ = try await libraryCollect(await f.library.resume(game, approved: true)); try f.assertFiles(2, changedFiles: 4)
    }

    @Test func uninstallPausedFreshInstallBeforeFirstCommit() async throws {
        let f = try LibraryFixture(); try f.advertise(1)
        for try await event in await f.library.install(game, voices: ["en-us"], at: f.install, approved: true) {
            if case .fileVerified = event { break }
        }
        #expect(try await f.store.load(game.id)?.pending != nil)
        #expect(try f.fs.itemType(at: SafeRelativePath("GenshinImpact.exe")) == nil)
        // Dropping a stream cancels workers asynchronously. Uninstall correctly
        // stays busy while they drain; reconcile is the supported drain barrier.
        let runner = OperationRunner(store: f.store, fetcher: ChunkFetcher(http: f.cdn,
            retry: RetryPolicy(maxAttempts: 1), sleeper: InstantSleeper()), disk: f.disk, log: nil)
        _ = try await runner.reconcile(game.id)
        try await f.library.uninstall(game)
        #expect(!FileManager.default.fileExists(atPath: f.install.path))
        #expect(try await f.store.load(game.id) == nil)
    }

    @Test func uninstallAdoptedKeepsForeignFiles() async throws {
        let f = try LibraryFixture(); try f.advertise(1); try f.seedExisting()
        try f.fs.writeAtomically(Data("mine".utf8), to: SafeRelativePath("foreign/note"))
        _ = try await libraryCollect(await f.library.adopt(game, folder: f.install, voices: ["en-us"]))
        try await f.library.uninstall(game)
        #expect(try f.fs.readFile(at: SafeRelativePath("foreign/note"), maxBytes: 100) == Data("mine".utf8))
        #expect(try f.fs.itemType(at: SafeRelativePath("GenshinImpact.exe")) == nil)
        #expect(try f.fs.itemType(at: SafeRelativePath("data")) == nil)
        #expect(try await f.store.load(game.id) == nil)
    }

    @Test func uninstallRefusesForeignFolder() async throws {
        let f = try LibraryFixture(); try f.advertise(1); try f.seedExisting()
        _ = try await libraryCollect(await f.library.adopt(game, folder: f.install, voices: ["en-us"]))
        try FileManager.default.removeItem(at: f.install)
        try f.fs.writeAtomically(Data("foreign".utf8), to: SafeRelativePath("foreign"))
        await #expect(throws: LauncherError.io("install folder was replaced")) { try await f.library.uninstall(game) }
        #expect(try f.fs.readFile(at: SafeRelativePath("foreign"), maxBytes: 100) == Data("foreign".utf8))
    }

    @Test(arguments: [CrashPoint.afterGameFolderRemoved, .afterUninstallPlanDeleted, .afterUninstallManifestCacheDeleted, .afterUninstallBranchDeleted, .afterUninstallManagedPathsDeleted, .afterUninstallCleanupDeleted, .beforeGameRecordDeleted, .afterUninstallRecordDeleted], [false, true])
    func uninstallResumesAfterCrash(point: CrashPoint, adopted: Bool) async throws {
        let f = try LibraryFixture(); try f.advertise(1)
        if adopted {
            try f.seedExisting()
            try f.fs.writeAtomically(Data("mine".utf8), to: SafeRelativePath("foreign"))
            _ = try await libraryCollect(await f.library.adopt(game, folder: f.install, voices: ["en-us"]))
        } else { try await f.installGame() }
        try await f.store.writeState(Data("{}".utf8), named: "uninstall-cleaned.json", for: game.id)
        try await f.store.savePlan(InstallPlan(id: SafeIdentifier("retired"), objects: [:], files: []), for: game.id)
        let bundle = Bundle(for: LibraryBundleToken.self).bundleURL
        let harness = bundle.deletingLastPathComponent().appendingPathComponent("CrashHarness")
        #expect(FileManager.default.isExecutableFile(atPath: harness.path))
        let result = try await SystemProcessRunner().run(harness, arguments: [f.base.path, f.install.path, point.rawValue, f.paths.games.path, "uninstall"], environment: [:], currentDirectory: nil)
        #expect(result.exitCode == 137, "\(String(decoding: result.stderr, as: UTF8.self))")
        let remaining = try await f.store.load(game.id)
        if point == .afterUninstallRecordDeleted { #expect(remaining == nil) }
        else { #expect(remaining?.uninstalling == true); #expect(remaining?.uninstallFilesRemoved == true) }
        #expect(FileManager.default.fileExists(atPath: f.install.path) == adopted)
        let before = f.cdn.requestLog.count
        if remaining == nil { await f.restarted().start() } else { try await f.restarted().uninstall(game) }
        #expect(try await f.store.load(game.id) == nil)
        try await expectOnlyRetainedSessionLock(f)
        #expect(f.cdn.requestLog.count == before)
        if adopted { #expect(try f.fs.readFile(at: SafeRelativePath("foreign"), maxBytes: 100) == Data("mine".utf8)) }
    }

    @Test func installIntoAnotherGamesFolderRefused() async throws {
        let f = try LibraryFixture(); try f.advertise(1)
        let record = GameRecord(installPath: f.install, ownership: .created, executable: try SafeRelativePath("Other.exe"), installIdentity: FileSystemIdentity(volumeUUID: nil, device: 1, inode: 1))
        try await f.store.save(record, for: "starrail")
        await #expect(throws: LauncherError.unsafePath("install location")) {
            _ = try await libraryCollect(await f.library.install(game, voices: [], at: f.install.appendingPathComponent("nested"), approved: true))
        }
        #expect(f.cdn.requestLog.isEmpty)
    }

    @Test func badManifestCacheIsRefetched() async throws {
        let f = try LibraryFixture(); try f.advertise(1); try await f.installGame()
        let cache = try await f.store.manifestCache(for: game.id)
        let cacheFS = try ContainedFileSystem(root: cache)
        try cacheFS.writeAtomically(Data("bad".utf8), to: SafeRelativePath("v1-base.zst"))
        let before = f.cdn.requestLog.count
        _ = try await libraryCollect(await f.library.verify(game, mode: .full))
        let requests = f.cdn.requestLog.dropFirst(before)
        #expect(requests.filter { $0.path == "manifests/v1-base" }.count == 1)
        #expect(!requests.contains { $0.path.hasPrefix("chunks/") })
    }

    @Test func manualUpdateCheckReadsNewBranchAfterCachedStatus() async throws {
        let f = try LibraryFixture(); try f.advertise(1); try await f.installGame()
        #expect(await f.library.status(game) == .installed(tag: "1.0"))
        let before = f.cdn.requestLog.count
        try f.advertise(2)
        #expect(try await f.library.checkForUpdate(game) == .updateAvailable(from: "1.0", to: "2.0"))
        let requests = f.cdn.requestLog.dropFirst(before)
        #expect(requests.filter { $0.path == "hyp/hyp-connect/api/getGameBranches" }.count == 1)
        #expect(!requests.contains { $0.path.contains("build") })
    }

    @Test func manualUpdateCheckRefusesOfflineBranchFallback() async throws {
        let f = try LibraryFixture(); try f.advertise(1); try await f.installGame()
        #expect(await f.library.status(game) == .installed(tag: "1.0"))
        f.cdn.enqueueFault("hyp/hyp-connect/api/getGameBranches", .transportError)
        await #expect(throws: LauncherError.transport("delivery request failed")) {
            _ = try await f.library.checkForUpdate(game)
        }
        #expect(try await f.store.load(game.id)?.installed?.tag == "1.0")
    }

    @Test func offlineStatusUsesCachedBranch() async throws {
        let f = try LibraryFixture(); try f.advertise(1); try await f.installGame(); try f.advertise(2)
        #expect(await f.library.status(game) == .updateAvailable(from: "1.0", to: "2.0"))
        let record = try #require(try await f.store.load(game.id))
        let offline = MockCDN()
        #expect(await f.restarted(http: offline).cachedStatus(game, record: record) == .updateAvailable(from: "1.0", to: "2.0"))
        #expect(offline.requestLog.isEmpty)
        f.cdn.enqueueFault("hyp/hyp-connect/api/getGameBranches", .transportError)
        #expect(await f.restarted().status(game) == .updateAvailable(from: "1.0", to: "2.0"))
    }

    @Test func estimateSeparatesWholeAndMinimum() async throws {
        let f = try LibraryFixture(); try f.advertise(1)
        let estimate = try await f.library.estimate(game, voices: ["en-us"], at: f.install)
        #expect(estimate.diskWhole > estimate.diskMinimum)
        #expect(estimate.diskMinimum > SpaceBudget.margin)
        #expect(estimate.download > 0); #expect(estimate.available == Int64.max)
        #expect(!FileManager.default.fileExists(atPath: f.install.path))
        #expect(try await f.store.load(game.id) == nil)
    }

    @Test(arguments: [Int64?(300), 50, nil]) func estimateSeparatesPurgeableFromUsableSpace(important: Int64?) async throws {
        let f = try LibraryFixture(disk: FixedDiskSpace(bytes: 100), purgeable: LibraryPurgeable(bytes: important))
        try f.advertise(1)
        let estimate = try await f.library.estimate(game, voices: ["en-us"], at: f.install)
        #expect(estimate.available == 100)
        #expect(estimate.purgeable == important.map { max(0, $0 - 100) })
        #expect(try await f.store.load(game.id) == nil)
        #expect(!FileManager.default.fileExists(atPath: f.install.path))
    }

    @Test(arguments: [false, true]) func blockedEstimateDoesNotPreventInstallOrAdopt(adopt: Bool) async throws {
        let gate = LibraryRequestGate(pathSuffix: "getGameBranches")
        let f = try LibraryFixture(requestGate: gate); try f.advertise(1)
        let library = f.library, location = f.install
        let estimate = Task { try await library.estimate(game, voices: ["en-us"], at: location) }
        defer { estimate.cancel(); gate.release() }
        try await gate.waitUntilEntered()
        if adopt { try f.seedExisting() }
        let stream = adopt ? await library.adopt(game, folder: location, voices: ["en-us"]) :
            await library.install(game, voices: ["en-us"], at: location, approved: true)
        let events = try await libraryCollect(stream)
        #expect(events.last == .phase(.completed)); try f.assertFiles(1)
        let record = try #require(try await f.store.load(game.id))
        let managed = try await f.store.readState("managed-paths.json", for: game.id, maxBytes: 1 << 20)
        gate.release()
        #expect(try await estimate.value.download > 0)
        #expect(try await f.store.load(game.id) == record)
        #expect(try await f.store.loadPlan(for: game.id) == nil)
        #expect(try await f.store.readState("managed-paths.json", for: game.id, maxBytes: 1 << 20) == managed)
        try f.assertFiles(1)
    }

    @Test func overlappingEstimatesBothSucceedWithoutCreatingOperationState() async throws {
        let gate = LibraryRequestGate(pathSuffix: "getGameBranches")
        let f = try LibraryFixture(requestGate: gate); try f.advertise(1)
        let library = f.library, location = f.install
        let first = Task { try await library.estimate(game, voices: ["en-us"], at: location) }
        defer { first.cancel(); gate.release() }
        try await gate.waitUntilEntered()
        let second = try await library.estimate(game, voices: [], at: location)
        #expect(second.download > 0)
        gate.release()
        #expect(try await first.value.download > second.download)
        #expect(try await f.store.load(game.id) == nil)
        #expect(try await f.store.loadPlan(for: game.id) == nil)
        #expect(try await f.store.readState("managed-paths.json", for: game.id, maxBytes: 1 << 20) == nil)
        #expect(!FileManager.default.fileExists(atPath: location.path))
    }

    @Test(arguments: [false, true]) func estimateDuringRunningInstallSucceeds(otherGame: Bool) async throws {
        let gate = LibraryRequestGate(pathSuffix: "getGameConfigs")
        let f = try LibraryFixture(requestGate: gate)
        let other = GameDefinition.all[1]
        try f.advertise(1, games: [game, other])
        let library = f.library, location = f.install
        let install = Task { try await libraryCollect(await library.install(game, voices: [], at: location, approved: true)) }
        defer { install.cancel(); gate.release() }
        try await gate.waitUntilEntered()
        let selected = otherGame ? other : game
        let estimateLocation = f.base.appendingPathComponent("Estimate")
        let estimate = try await library.estimate(selected, voices: ["en-us"], at: estimateLocation)
        #expect(estimate.download > 0)
        #expect(try await f.store.load(selected.id) == nil)
        #expect(try await f.store.loadPlan(for: selected.id) == nil)
        #expect(try await f.store.readState("managed-paths.json", for: selected.id, maxBytes: 1 << 20) == nil)
        #expect(!FileManager.default.fileExists(atPath: estimateLocation.path))
        gate.release()
        #expect(try await install.value.last == .phase(.completed))
    }

    @Test func uninstallRefusesAContainingRoot() async throws {
        let f = try LibraryFixture(); try f.advertise(1); try await f.installGame()
        let nested = f.install.appendingPathComponent("OtherGame")
        try await f.store.save(GameRecord(installPath: nested, ownership: .created, executable: SafeRelativePath("Other.exe"), installIdentity: FileSystemIdentity(volumeUUID: nil, device: 1, inode: 1)), for: "starrail")
        await #expect(throws: LauncherError.unsafePath("install location")) { try await f.library.uninstall(game) }
        try f.assertFiles(1)
    }

    @Test func adoptedUninstallNeverFollowsForeignSymlinks() async throws {
        let f = try LibraryFixture(); let outside = try TempDir(); try f.advertise(1); try f.seedExisting()
        let control = outside.url.appendingPathComponent("control"); let bytes = Data("outside".utf8); try bytes.write(to: control)
        let link = f.install.appendingPathComponent("foreign-link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside.url)
        _ = try await libraryCollect(await f.library.adopt(game, folder: f.install, voices: ["en-us"]))
        try await f.library.uninstall(game)
        #expect(try Data(contentsOf: control) == bytes)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == outside.url.path)
    }

    @Test func adoptedUninstallRetriesAfterExecutableWasRemoved() async throws {
        let f = try LibraryFixture(); try f.advertise(1); try f.seedExisting()
        _ = try await libraryCollect(await f.library.adopt(game, folder: f.install, voices: ["en-us"]))
        var record = try #require(try await f.store.load(game.id)); record.uninstalling = true
        try await f.store.save(record, for: game.id)
        try f.fs.removeFile(at: SafeRelativePath("GenshinImpact.exe"))
        try await f.restarted().uninstall(game)
        #expect(try await f.store.load(game.id) == nil)
        #expect(!FileManager.default.fileExists(atPath: f.install.path))
    }

    @Test func concurrentOperationIsRefusedBeforeNetwork() async throws {
        let f = try LibraryFixture(); try f.advertise(1); try await f.installGame()
        for try await event in await f.library.verify(game, mode: .full) {
            #expect(event == .phase(.verifying))
            let before = f.cdn.requestLog.count
            await #expect(throws: LauncherError.busy("another game operation is running")) {
                _ = try await libraryCollect(await f.restarted().install(GameDefinition.all[1], voices: [],
                    at: f.base.appendingPathComponent("Other"), approved: true))
            }
            #expect(f.cdn.requestLog.count == before)
            break
        }
        #expect(try await libraryCollect(await f.library.verify(game, mode: .full)).last == .phase(.completed))
    }

    @Test func adoptCannotCompleteWithoutConfiguredExecutable() async throws {
        let f = try LibraryFixture(); try f.advertise(1); try f.seedExisting()
        f.cdn.serve("hyp/hyp-connect/api/getGameConfigs", data: try jsonData(["launch_configs": [["game": ["id": "test", "biz": game.biz],
            "installation_dir": "TestGame", "exe_file_name": "Missing.exe"]]]))
        await #expect(throws: LauncherError.io("game executable missing")) {
            _ = try await libraryCollect(await f.library.adopt(game, folder: f.install, voices: ["en-us"]))
        }
        #expect(try await f.store.load(game.id)?.installed == nil)
        #expect(try await f.store.load(game.id) == nil)
        #expect(try f.fs.itemType(at: SafeRelativePath(".macgacha-staging")) == nil)
        #expect(try f.fs.itemType(at: SafeRelativePath(".macgacha-receipts")) == nil)
    }

    @Test func pausedAdoptWithoutExecutableCanStillBeUninstalled() async throws {
        let f = try LibraryFixture(); try f.advertise(1); try f.seedExisting()
        try f.fs.writeAtomically(Data("mine".utf8), to: SafeRelativePath("foreign"))
        for try await event in await f.library.adopt(game, folder: f.install, voices: ["en-us"]) {
            if event == .phase(.checkingSpace) { break }
        }
        #expect(try await f.store.load(game.id)?.pending?.kind == .adopt)
        try f.fs.removeFile(at: SafeRelativePath("GenshinImpact.exe"))
        try await f.library.uninstall(game)
        #expect(try await f.store.load(game.id) == nil)
        #expect(try f.fs.readFile(at: SafeRelativePath("foreign"), maxBytes: 100) == Data("mine".utf8))
    }

    @Test(arguments: ["release/1", String(repeating: "b", count: 256)])
    func opaqueBuildIDsProduceSafePlans(buildID: String) async throws {
        let f = try LibraryFixture(); try f.advertise(1, buildID: buildID)
        try await f.installGame()
        #expect(try await f.store.load(game.id)?.installed?.buildID == buildID)
        try f.assertFiles(1)
    }

    @Test func startupLeavesLiveSessionMetadataUntouched() async throws {
        let f = try LibraryFixture()
        let plan = InstallPlan(id: try SafeIdentifier("orphan"), objects: [:], files: [], deletions: [])
        try await f.store.savePlan(plan, for: game.id)
        let fs = try ContainedFileSystem(root: f.paths.games)
        var lock: InstallLock? = try InstallLock(fs: fs, path: SafeRelativePath("\(game.id)/.session.lock"))
        await f.library.start()
        #expect(try await f.store.loadPlan(for: game.id) != nil)
        withExtendedLifetime(lock) {}
        lock = nil
        await f.restarted().start()
        #expect(try await f.store.loadPlan(for: game.id) == nil)
        try await expectOnlyRetainedSessionLock(f)
    }

    @Test func startupReconcilesPlanWithoutRecord() async throws {
        let f = try LibraryFixture()
        let plan = InstallPlan(id: try SafeIdentifier("orphan"), objects: [:], files: [], deletions: [])
        try await f.store.savePlan(plan, for: game.id)
        try await f.store.writeState(Data("{}".utf8), named: "branch.json", for: game.id)
        try await f.store.writeState(Data("[]".utf8), named: "managed-paths.json", for: game.id)
        try await f.store.writeState(Data("{}".utf8), named: "uninstall-cleaned.json", for: game.id)
        try ContainedFileSystem(root: await f.store.manifestCache(for: game.id)).writeAtomically(Data("cache".utf8), to: SafeRelativePath("manifest.zst"))
        await f.library.start()
        #expect(try await f.store.loadPlan(for: game.id) == nil)
        try await expectOnlyRetainedSessionLock(f)
        #expect(f.cdn.requestLog.isEmpty)
    }

    @Test(arguments: [false, true], [false, true])
    func uninstallRefusesReplacementRoot(adopted: Bool, retry: Bool) async throws {
        let f = try LibraryFixture(); try f.advertise(1)
        if adopted { try f.seedExisting(); _ = try await libraryCollect(await f.library.adopt(game, folder: f.install, voices: ["en-us"])) }
        else { try await f.installGame() }
        var record = try #require(try await f.store.load(game.id))
        if retry { record.uninstalling = true; try await f.store.save(record, for: game.id) }
        let old = f.base.appendingPathComponent("OldInstall")
        try FileManager.default.moveItem(at: f.install, to: old)
        try f.fs.writeAtomically(Data("unrelated".utf8), to: SafeRelativePath("GenshinImpact.exe"))
        await #expect(throws: LauncherError.io("install folder was replaced")) { try await f.restarted().uninstall(game) }
        #expect(try f.fs.readFile(at: SafeRelativePath("GenshinImpact.exe"), maxBytes: 100) == Data("unrelated".utf8))
        #expect(try await f.store.load(game.id) == record)
        #expect(try ContainedFileSystem(root: old).readFile(at: SafeRelativePath("GenshinImpact.exe"), maxBytes: 100) == Data(syntheticFiles(1)["GenshinImpact.exe"]!.utf8))
    }

    @Test func orphanReconciliationLeavesUnknownFilesUntouched() async throws {
        let f = try LibraryFixture()
        try await f.store.writeState(Data("user".utf8), named: "unexpected.json", for: game.id)
        await #expect(throws: LauncherError.journalCorrupt("unexpected game metadata")) {
            _ = try await OperationRunner(store: f.store, fetcher: ChunkFetcher(http: f.cdn, retry: RetryPolicy(maxAttempts: 1), sleeper: InstantSleeper()), disk: f.disk, log: nil).reconcile(game.id)
        }
        #expect(try await f.store.readState("unexpected.json", for: game.id, maxBytes: 10) == Data("user".utf8))
    }

    @Test func partialRunnerUpdatePreservesAllTargetManagedPaths() async throws {
        let f = try LibraryFixture(); try f.advertise(1); try f.seedExisting()
        _ = try await libraryCollect(await f.library.adopt(game, folder: f.install, voices: ["en-us"]))
        try f.fs.writeAtomically(Data("foreign".utf8), to: SafeRelativePath("foreign"))
        let record = try #require(try await f.store.load(game.id))
        let installed = try #require(record.installed), body = Data("new executable".utf8)
        let path = try SafeRelativePath("GenshinImpact.exe"), digest = md5Library(body)
        let object = ChunkObject(id: "partial", urls: [URL(string: "https://cdn.hoyoverse.com/partial")!],
            transferSize: Int64(body.count), decodedSize: Int64(body.count), decodedDigest: digest)
        let file = FileTask(path: path, size: Int64(body.count), digest: digest, extents: [
            Extent(source: .chunk(id: "partial"), fileOffset: 0, length: Int64(body.count), digest: digest),
        ])
        let plan = InstallPlan(id: try SafeIdentifier("partial-update"), objects: ["partial": object], files: [file])
        let target = InstalledBuild(tag: "new", buildID: "new", categories: installed.categories, voices: installed.voices)
        f.cdn.serve("partial", data: body)
        let runner = OperationRunner(store: f.store, fetcher: ChunkFetcher(http: f.cdn, retry: RetryPolicy(maxAttempts: 1), sleeper: InstantSleeper()), disk: f.disk, log: nil)
        #expect(try await libraryCollect(await runner.start(game.id, record: record, plan: plan, kind: .update, target: target, approved: true,
            managedPaths: Set(try syntheticFiles(1).keys.map(SafeRelativePath.init)))).last == .phase(.completed))
        let before = f.cdn.requestLog.count
        try await f.library.uninstall(game)
        #expect(f.cdn.requestLog.count == before)
        for managed in syntheticFiles(1).keys { #expect(try f.fs.itemType(at: SafeRelativePath(managed)) == nil) }
        #expect(try f.fs.readFile(at: SafeRelativePath("foreign"), maxBytes: 100) == Data("foreign".utf8))
    }

    @Test(arguments: [false, true])
    func uninstallAfterDurableFileRemovalNeverReopensRoot(adopted: Bool) async throws {
        let f = try LibraryFixture(); try f.advertise(1)
        if adopted {
            try f.seedExisting()
            try f.fs.writeAtomically(Data("original foreign".utf8), to: SafeRelativePath("old-foreign"))
            _ = try await libraryCollect(await f.library.adopt(game, folder: f.install, voices: ["en-us"]))
        } else { try await f.installGame() }
        let harness = Bundle(for: LibraryBundleToken.self).bundleURL.deletingLastPathComponent().appendingPathComponent("CrashHarness")
        let result = try await SystemProcessRunner().run(harness, arguments: [f.base.path, f.install.path,
            CrashPoint.afterGameFolderRemoved.rawValue, f.paths.games.path, "uninstall"], environment: [:], currentDirectory: nil)
        #expect(result.exitCode == 137)
        #expect(try await f.store.load(game.id)?.uninstallFilesRemoved == true)
        if adopted { try FileManager.default.moveItem(at: f.install, to: f.base.appendingPathComponent("old-root")) }
        try f.fs.writeAtomically(Data("unrelated".utf8), to: SafeRelativePath("control"))
        try await f.restarted().uninstall(game)
        #expect(try await f.store.load(game.id) == nil)
        try await expectOnlyRetainedSessionLock(f)
        #expect(try f.fs.contentsOfRootDirectory() == [SafeRelativePath("control")])
        #expect(try f.fs.readFile(at: SafeRelativePath("control"), maxBytes: 100) == Data("unrelated".utf8))
    }

    @Test func recordWithoutIdentityIsCorrupt() async throws {
        let f = try LibraryFixture(); try f.advertise(1); try await f.installGame()
        let record = try #require(try await f.store.load(game.id))
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any])
        json.removeValue(forKey: "installIdentity")
        let bytes = try JSONSerialization.data(withJSONObject: json)
        try ContainedFileSystem(root: f.paths.games).writeAtomically(bytes, to: SafeRelativePath("genshin/record.json"))
        await #expect(throws: LauncherError.journalCorrupt("invalid game record")) { _ = try await f.store.load(game.id) }
        await #expect(throws: LauncherError.journalCorrupt("invalid game record")) { try await f.library.uninstall(game) }
        try f.assertFiles(1)
    }

    @Test func engineRefusesReplacementAfterPendingSave() async throws {
        let f = try LibraryFixture(); try f.advertise(1)
        let root = f.install, moved = f.base.appendingPathComponent("moved")
        let hookError = Mutex<String?>(nil)
        let hooks = CrashHooks(at: .afterGamePendingSaved, action: {
            do {
                try FileManager.default.moveItem(at: root, to: moved)
                try ContainedFileSystem(root: root).writeAtomically(Data("replacement".utf8), to: SafeRelativePath("control"))
            } catch { hookError.withLock { $0 = String(describing: error) } }
        })
        let library = f.restarted(runnerHooks: hooks)
        await #expect(throws: LauncherError.io("install folder was replaced")) {
            _ = try await libraryCollect(await library.install(game, voices: [], at: root, approved: true))
        }
        #expect(hookError.withLock { $0 } == nil)
        #expect(try await f.store.load(game.id)?.pending != nil)
        #expect(try f.fs.contentsOfRootDirectory() == [SafeRelativePath("control")])
        #expect(try f.fs.readFile(at: SafeRelativePath("control"), maxBytes: 100) == Data("replacement".utf8))
    }

    @Test func voiceDeletionRefusesAReplacementRoot() async throws {
        let f = try LibraryFixture(); try f.advertise(1); try await f.installGame()
        var replaced = false
        await #expect(throws: LauncherError.io("install folder was replaced")) {
            for try await event in await f.library.setVoices(game, []) {
                if event == .phase(.deleting), !replaced {
                    try FileManager.default.moveItem(at: f.install, to: f.base.appendingPathComponent("moved"))
                    try f.fs.writeAtomically(Data("foreign voice".utf8), to: SafeRelativePath("audio/en1"))
                    replaced = true
                }
            }
        }
        #expect(replaced)
        #expect(try f.fs.readFile(at: SafeRelativePath("audio/en1"), maxBytes: 100) == Data("foreign voice".utf8))
        #expect(try f.fs.contentsOfRootDirectory() == [SafeRelativePath("audio")])
        #expect(try await f.store.load(game.id)?.pending?.kind == .voices)
    }

    @Test func engineRefusesReplacementBetweenBatches() async throws {
        let disk = LibraryDisk(); let f = try LibraryFixture(disk: disk)
        try f.advertise(1); try await f.installGame(); try f.advertise(2, changedFiles: 4)
        disk.bytes.withLock { $0 = SpaceBudget.margin + 80 }
        var replaced = false
        await #expect(throws: LauncherError.io("install folder was replaced")) {
            for try await event in await f.library.update(game, approved: true) {
                if event == .phase(.checkingSpace), !replaced, let pending = try await f.store.load(game.id)?.pending {
                    let state = try OperationJournal.replay(fs: f.fs, path: SafeRelativePath(".macgacha-staging/\(pending.planID)/journal.jsonl"))
                    if !state.committedFiles.isEmpty {
                        try FileManager.default.moveItem(at: f.install, to: f.base.appendingPathComponent("moved"))
                        try f.fs.writeAtomically(Data("replacement".utf8), to: SafeRelativePath("control"))
                        replaced = true
                    }
                }
            }
        }
        #expect(replaced)
        #expect(try await f.store.load(game.id)?.pending != nil)
        #expect(try f.fs.contentsOfRootDirectory() == [SafeRelativePath("control")])
    }

    @Test func installRechecksFolderAfterMetadataFetch() async throws {
        let gate = LibraryMetadataGate(); let f = try LibraryFixture(metadataGate: gate); try f.advertise(1)
        let library = f.library, location = f.install
        let task = Task { try await libraryCollect(await library.install(game, voices: [], at: location, approved: true)) }
        await gate.waitUntilEntered()
        try f.fs.writeAtomically(Data("arrived".utf8), to: SafeRelativePath("foreign"))
        await gate.release()
        await #expect(throws: LauncherError.io("folder is not empty — use an existing installation instead")) { _ = try await task.value }
        #expect(try await f.store.load(game.id) == nil)
        #expect(try f.fs.contentsOfRootDirectory() == [SafeRelativePath("foreign")])
        #expect(try f.fs.readFile(at: SafeRelativePath("foreign"), maxBytes: 100) == Data("arrived".utf8))
    }

    @Test func adoptCrossOverGameInApplicationSupport() async throws {
        let f = try LibraryFixture(installDirectory: "Library/Application Support/CrossOver/Bottles/Test/drive_c/Program Files/Genshin Impact Game")
        try f.advertise(1)
        try await GameRecordRules.$homeOverride.withValue(f.base) {
            await #expect(throws: LauncherError.unsafePath("install location")) {
                _ = try await f.library.estimate(game, voices: ["en-us"], at: f.install)
            }
            try f.seedExisting()
            let adopted = try await libraryCollect(await f.library.adopt(game, folder: f.install, voices: ["en-us"]))
            try #require(adopted.last == .phase(.completed))
            #expect(try await f.store.load(game.id)?.ownership == .adopted)
            let library = f.restarted()
            await library.start()
            let destination = f.base.appendingPathComponent("Library/Application Support/Yaagl")
            try ContainedFileSystem(root: destination).createRootDurably()
            await #expect(throws: LauncherError.unsafePath("install location")) {
                _ = try await libraryCollect(await library.move(game, to: destination))
            }
            try f.fs.writeAtomically(Data("bad".utf8), to: SafeRelativePath("GenshinImpact.exe"))
            let verified = try await libraryCollect(await library.verify(game, mode: .full))
            #expect(verified.last == .phase(.completed))
            try f.assertFiles(1)
            try f.advertise(2)
            let updated = try await libraryCollect(await library.update(game, approved: true))
            #expect(updated.last == .phase(.completed))
            try f.assertFiles(2)
            _ = try f.advertiseSandbox()
            let sandbox = try await libraryCollect(await library.installSandbox(game))
            #expect(sandbox.last == .phase(.completed))
            try f.fs.writeAtomically(Data("keep".utf8), to: SafeRelativePath("foreign"))
            try await library.uninstall(game)
            #expect(try await f.store.load(game.id) == nil)
            #expect(try f.fs.readFile(at: SafeRelativePath("foreign"), maxBytes: 4) == Data("keep".utf8))
        }
    }

    @Test func adoptedUninstallIsOfflineWithoutManifestCache() async throws {
        let f = try LibraryFixture(); try f.advertise(1); try f.seedExisting()
        _ = try await libraryCollect(await f.library.adopt(game, folder: f.install, voices: ["en-us"]))
        try f.fs.writeAtomically(Data("foreign".utf8), to: SafeRelativePath("foreign"))
        try await f.store.deleteManifestCache(for: game.id)
        let offline = MockCDN(); try await f.restarted(http: offline).uninstall(game)
        #expect(offline.requestLog.isEmpty)
        #expect(try f.fs.itemType(at: SafeRelativePath("GenshinImpact.exe")) == nil)
        #expect(try f.fs.readFile(at: SafeRelativePath("foreign"), maxBytes: 100) == Data("foreign".utf8))
    }

    @Test(arguments: ["data/01", "data"])
    func adoptedUninstallSkipsManagedSymlinks(path: String) async throws {
        let f = try LibraryFixture(); let outside = try TempDir(); try f.advertise(1); try f.seedExisting()
        _ = try await libraryCollect(await f.library.adopt(game, folder: f.install, voices: ["en-us"]))
        let control = outside.url.appendingPathComponent("01"); try Data("outside".utf8).write(to: control)
        let link = f.install.appendingPathComponent(path); try FileManager.default.removeItem(at: link)
        let target = path == "data" ? outside.url : control
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        try await f.library.uninstall(game)
        #expect(try Data(contentsOf: control) == Data("outside".utf8))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == target.path)
        #expect(try await f.store.load(game.id) == nil)
    }

    @Test func estimateIncludesCrossBatchSharedParts() async throws {
        let disk = LibraryDisk(); let f = try LibraryFixture(disk: disk)
        try f.advertise(1, sharedAcrossFiles: true)
        let estimate = try await f.library.estimate(game, voices: [], at: f.install)
        #expect(estimate.diskMinimum < estimate.diskWhole)
        disk.bytes.withLock { $0 = estimate.diskMinimum - 1 }
        await #expect(throws: LauncherError.insufficientSpace(required: estimate.diskMinimum, available: estimate.diskMinimum - 1)) {
            _ = try await libraryCollect(await f.library.install(game, voices: [], at: f.install, approved: true))
        }
        let plan = try #require(try await f.store.loadPlan(for: game.id))
        let preflight = try SpaceBudget.batchedPreflight(plan: plan, state: JournalState(), fs: f.fs, available: estimate.diskMinimum)
        #expect(preflight.required == estimate.diskMinimum)
        #expect(preflight.batches.count > 1)
        let first = preflight.batches.firstIndex { $0.contains { $0.path.description == "data/01" } }
        let second = preflight.batches.firstIndex { $0.contains { $0.path.description == "data/02" } }
        #expect(first != second)
        disk.bytes.withLock { $0 = estimate.diskMinimum }
        let resumed = try await libraryCollect(await f.library.resume(game, approved: true))
        #expect(resumed.last == .phase(.completed))
        #expect(resumed.filter { $0 == .phase(.committing) }.count > 1)
        for (path, body) in syntheticFiles(1, sharedAcrossFiles: true) where !path.hasPrefix("audio/") {
            #expect(try f.fs.readFile(at: SafeRelativePath(path), maxBytes: 1000) == Data(body.utf8))
        }
    }

    @Test func uninstallRetiresMetadataButPreservesSessionLock() async throws {
        let f = try LibraryFixture(); try f.advertise(1); try await f.installGame()
        try await f.library.uninstall(game)
        try await expectOnlyRetainedSessionLock(f)
    }

    @Test(arguments: ["verify", "adopt", "voices"])
    func approvalRequiredByNonInstallOperationsResumes(operation: String) async throws {
        let disk = LibraryDisk(); let f = try LibraryFixture(disk: disk); try f.advertise(1)
        let stream: AsyncThrowingStream<OperationEvent, any Error>
        if operation == "voices" {
            _ = try await libraryCollect(await f.library.install(game, voices: [], at: f.install, approved: true))
            disk.bytes.withLock { $0 = SpaceBudget.margin + 33 }
            stream = await f.library.setVoices(game, ["en-us"])
        } else {
            if operation == "verify" { try await f.installGame() } else { try f.seedExisting() }
            for (path, body) in syntheticFiles(1) { try f.fs.writeAtomically(Data(repeating: 0x42, count: body.count), to: SafeRelativePath(path)) }
            disk.bytes.withLock { $0 = SpaceBudget.margin + 185 }
            stream = operation == "verify" ? await f.library.verify(game, mode: .full) : await f.library.adopt(game, folder: f.install, voices: ["en-us"])
        }
        let events = try await libraryCollect(stream)
        #expect(events.contains { if case .needsBatchApproval = $0 { true } else { false } })
        #expect(!events.contains(.phase(.completed)))
        #expect(try await f.store.load(game.id)?.pending != nil)
        #expect(try await libraryCollect(await f.library.resume(game, approved: true)).last == .phase(.completed))
        try f.assertFiles(1)
    }

    @Test(arguments: [false, true])
    func opaqueManifestIDsAreCachedWithoutPathTraversal(collidingID: Bool) async throws {
        let f = try LibraryFixture(); try f.advertise(1, opaqueIDs: true, collidingID: collidingID); try await f.installGame()
        try f.assertFiles(1)
        let cache = try ContainedFileSystem(root: await f.store.manifestCache(for: game.id))
        let paths = try cache.contentsOfRootDirectory()
        #expect(paths.count == 3)
        #expect(paths.allSatisfy { $0.components.count == 1 && $0.description.hasSuffix(".zst") })
    }
}

private let game = GameDefinition.all[0]
private final class LibraryBundleToken: NSObject {}
/// An interrupted prune occupies the last available space until its orphan is unlinked.
private final class CacheCleanupDisk: DiskSpaceProbe {
    let obsolete = Mutex<URL?>(nil)
    let bytesAfterCleanup = Mutex(Int64.max)
    func availableBytes(at url: URL) throws -> Int64 {
        obsolete.withLock { path in
            if let path, FileManager.default.fileExists(atPath: path.path) { return 0 }
            return bytesAfterCleanup.withLock { $0 }
        }
    }
}

private final class LibraryDisk: DiskSpaceProbe, Sendable {
    let bytes = Mutex(Int64.max)
    let unit: Int64
    init(allocationUnit: Int64 = 4096) { unit = allocationUnit }
    func allocationUnit(at url: URL) throws -> Int64 { unit }
    func availableBytes(at url: URL) throws -> Int64 { bytes.withLock { $0 } }
}
private struct LibraryFixture: ~Copyable {
    let temp: TempDir
    let base: URL
    let paths: AppPaths
    let install: URL
    let store: GameRecordStore
    let cdn: MockCDN
    let library: GameLibrary
    let disk: any DiskSpaceProbe
    let region: Region
    var fs: ContainedFileSystem { get throws { try ContainedFileSystem(root: install) } }
    init(disk: any DiskSpaceProbe = FixedDiskSpace(bytes: Int64.max), purgeable: any PurgeableSpaceProbe = LibraryPurgeable(bytes: nil), metadataGate: LibraryMetadataGate? = nil, requestGate: LibraryRequestGate? = nil,
        fileOps: any FileOps = SystemFileOps(), log: EventLog? = nil, region: Region = .global, pinnedDeliveryHost: String? = nil,
        installDirectory: String = "Install") throws {
        temp = try TempDir(); base = temp.url; paths = AppPaths(root: base.appendingPathComponent("App"))
        install = base.appendingPathComponent(installDirectory); store = GameRecordStore(directory: paths.games, fileOps: fileOps)
        cdn = MockCDN(); self.disk = disk; self.region = region
        let http: any HTTPClient
        if let requestGate { http = LibraryGatedHTTP(cdn: cdn, gate: requestGate) }
        else if let metadataGate { http = LibraryDelayedHTTP(cdn: cdn, gate: metadataGate) }
        else if let pinnedDeliveryHost { http = PublisherPinnedHTTP(cdn: cdn, region: region, deliveryHost: pinnedDeliveryHost) }
        else { http = cdn }
        library = GameLibrary(paths: paths, api: DeliveryAPI(http: http, region: region), runner: OperationRunner(store: store,
            fetcher: ChunkFetcher(http: http, retry: RetryPolicy(maxAttempts: 1), sleeper: InstantSleeper()), disk: disk, log: log),
            store: store, disk: disk, log: log, fileOps: fileOps, purgeable: purgeable, sandboxExtractor: SandboxArchiveExtractor())
    }
    func restarted(http: (any HTTPClient)? = nil, runnerHooks: CrashHooks = .none, operationGuard: (any GameOperationGuard)? = nil, locationProbe: any GameLocationProbing = SystemGameLocationProbe()) -> GameLibrary {
        GameLibrary(paths: paths, api: DeliveryAPI(http: http ?? cdn), runner: OperationRunner(store: store,
            fetcher: ChunkFetcher(http: cdn, retry: RetryPolicy(maxAttempts: 1), sleeper: InstantSleeper()), disk: disk, log: nil, crashHooks: runnerHooks),
            store: store, disk: disk, log: nil, guard: operationGuard, locationProbe: locationProbe, sandboxExtractor: SandboxArchiveExtractor())
    }
    func installGame() async throws { _ = try await libraryCollect(await library.install(game, voices: ["en-us"], at: install, approved: true)) }

    func advertisePublisherPinnedEdition(_ edition: GameDefinition, host: String, version: String, diffTags: [String] = []) throws {
        let wrong = ["id": edition.honkaiImpactServer == nil ? "other-publisher-id" : HonkaiImpactServer.japan.gameID,
            "biz": edition.biz]
        let correct = ["id": edition.gameID, "biz": edition.biz]
        var files = [(category: "base", matching: "game", path: edition.executableName, body: version)]
        if !edition.voices.isEmpty {
            files.append((category: "voice", matching: "en-us", path: "audio/en-us", body: "synthetic voice"))
        }
        let categories: [[String: Any]] = files.map { file in
            ["category_id": file.category, "matching_field": file.matching,
             "type": file.category == "voice" ? "CATEGORY_TYPE_AUDIO" : "CATEGORY_TYPE_RESOURCE",
             "scenarios": ["CATEGORY_SCENARIO_FULL"]]
        }
        let main: [String: Any] = ["package_id": "synthetic", "password": "synthetic", "branch": "main",
            "tag": version, "diff_tags": diffTags, "categories": categories]
        var otherMain = main
        otherMain["tag"] = "8.0.0"
        cdn.serve("hyp/hyp-connect/api/getGameBranches", data: try jsonData(["game_branches": [
            ["game": wrong, "main": otherMain], ["game": correct, "main": main]
        ]]))
        cdn.serve("hyp/hyp-connect/api/getGameConfigs", data: try jsonData(["launch_configs": [
            ["game": wrong, "installation_dir": "Wrong edition", "exe_file_name": "Other.exe", "enable_ldiff": true],
            ["game": correct, "installation_dir": edition.defaultInstallDirectoryName, "exe_file_name": edition.executableName, "enable_ldiff": false]
        ]]))

        let descriptors: [[String: Any]] = files.map { entry in
            let decoded = Data(entry.body.utf8), checksum = md5Library(decoded), compressed = rawZstd(decoded)
            cdn.serve("pinned-chunks/\(checksum.hex)", data: compressed)
            var chunk = ProtobufWriter()
            chunk.string(1, checksum.hex); chunk.string(2, checksum.hex)
            chunk.varint(4, UInt64(compressed.count)); chunk.varint(5, UInt64(decoded.count))
            var file = ProtobufWriter()
            file.string(1, entry.path); file.bytes(2, chunk.data)
            file.varint(4, UInt64(decoded.count)); file.string(5, checksum.hex)
            var manifest = ProtobufWriter(); manifest.bytes(1, file.data)
            let manifestBody = rawZstd(manifest.data), manifestID = "\(version)-\(entry.category)"
            cdn.serve("pinned-manifests/\(manifestID)", data: manifestBody)
            return [
                "category_id": entry.category, "matching_field": entry.matching,
                "manifest": ["id": manifestID, "checksum": md5Library(manifest.data).hex,
                    "compressed_size": String(manifestBody.count), "uncompressed_size": String(manifest.data.count)],
                "manifest_download": ["url_prefix": "https://\(host)/pinned-manifests", "url_suffix": "", "compression": 1, "encryption": 0, "password": ""],
                "chunk_download": ["url_prefix": "https://\(host)/pinned-chunks", "url_suffix": "", "compression": 1, "encryption": 0, "password": ""],
                "stats": ["compressed_size": String(compressed.count), "uncompressed_size": String(decoded.count)]
            ]
        }
        cdn.serve("downloader/sophon_chunk/api/getBuild", data: try jsonData(["build_id": version, "tag": version, "manifests": descriptors]))
    }

    func seedExisting() throws {
        for (path, body) in syntheticFiles(1) { try fs.writeAtomically(Data(body.utf8), to: SafeRelativePath(path)) }
        try fs.writeAtomically(Data("bad".utf8), to: SafeRelativePath("GenshinImpact.exe"))
    }
    func assertFiles(_ version: Int, changedFiles: Int = 1) throws {
        for (path, body) in syntheticFiles(version, changedFiles: changedFiles) { #expect(try fs.readFile(at: SafeRelativePath(path), maxBytes: 100) == Data(body.utf8)) }
    }
    func advertise(_ version: Int, opaqueIDs: Bool = false, collidingID: Bool = false, buildID: String? = nil, sharedAcrossFiles: Bool = false, changedFiles: Int = 1, games: [GameDefinition] = [game], enableLdiff: Bool = false, diffTags: [String] = [], changedVoices: Bool = false, includeTransferMD5: Bool = false, reuseVoice: Bool = false, voiceSources: FixtureVoiceSources = .english, rechunkBase: Bool = false) throws {
        let groups = voiceSources.groups
        let categories: [[String: Any]] = groups.map { id, matching in ["category_id": id, "matching_field": matching,
            "type": id.hasPrefix("voice") ? "CATEGORY_TYPE_AUDIO" : "CATEGORY_TYPE_RESOURCE", "scenarios": ["CATEGORY_SCENARIO_FULL"]] }
        cdn.serve("hyp/hyp-connect/api/getGameBranches", data: try jsonData(["game_branches": games.map { game in ["game": ["id": "test", "biz": game.biz],
            "main": ["package_id": "public-package", "password": "public-selector", "branch": "main", "tag": "\(version).0", "diff_tags": diffTags, "categories": categories]] }]))
        cdn.serve("hyp/hyp-connect/api/getGameConfigs", data: try jsonData(["launch_configs": games.map { game in ["game": ["id": "test", "biz": game.biz], "installation_dir": "TestGame", "exe_file_name": "GenshinImpact.exe", "enable_ldiff": enableLdiff] }]))
        let cdnHost = region == .global ? "cdn.hoyoverse.com" : "cdn.mihoyo.com"
        var descriptors: [[String: Any]] = []
        for (id, matching) in groups {
            var manifest = ProtobufWriter()
            var files = syntheticFiles(version, sharedAcrossFiles: sharedAcrossFiles, changedFiles: changedFiles, changedVoices: changedVoices)
            if rechunkBase { files["audio/en1"] = "file" }
            if reuseVoice { files["data/01"] = "voice-1" }
            if voiceSources == .independent {
                files["audio/ja1"] = "japanese-source"
                if reuseVoice { files["data/02"] = "japanese-source" }
            }
            for (path, body) in files.sorted(by: { $0.key < $1.key }) {
                let belongs = id == "base" ? (path == "GenshinImpact.exe" || (path.hasPrefix("data/") && Int(path.suffix(2))! < 10)) :
                    id == "extra" ? (path == "shared.bin" || (path.hasPrefix("data/") && Int(path.suffix(2))! >= 10)) : id == "voice-ja" ? (path == (voiceSources == .shared ? "audio/en1" : "audio/ja1")) :
                    (path.hasPrefix("audio/en") || path == "shared.bin")
                if !belongs { continue }
                let pieces: [String]
                if sharedAcrossFiles && (path == "data/01" || path == "data/02") { pieces = ["common", String(body.dropFirst(6))] }
                else if rechunkBase && path == "data/02" { pieces = ["file", "-2"] }
                else { pieces = path == "GenshinImpact.exe" ? ["common", "v\(version)!!!"] : [body] }
                var file = ProtobufWriter(); file.string(1, path); var offset: UInt64 = 0
                for piece in pieces {
                    let decoded = Data(piece.utf8); let checksum = md5Library(decoded); let object = checksum.hex
                    let compressed = rawZstd(decoded); cdn.serve("chunks/\(object)", data: compressed)
                    var chunk = ProtobufWriter(); chunk.string(1, object); chunk.string(2, checksum.hex)
                    chunk.varint(3, offset); chunk.varint(4, UInt64(compressed.count)); chunk.varint(5, UInt64(decoded.count))
                    if includeTransferMD5 { chunk.string(7, md5Library(compressed).hex) }
                    file.bytes(2, chunk.data); offset += UInt64(decoded.count)
                }
                file.varint(4, UInt64(body.utf8.count)); file.string(5, md5Library(Data(body.utf8)).hex); manifest.bytes(1, file.data)
            }
            let compressed = rawZstd(manifest.data)
            var manifestID = "v\(version)-\(id)" + (includeTransferMD5 ? "-encoded-md5" : "") + (opaqueIDs ? "/opaque" : "")
            if collidingID, id == "base" {
                var hash = StreamingHasher(.sha256); hash.update(Data("v\(version)-voice/opaque".utf8))
                manifestID = hash.finalize().hex
            }
            cdn.serve("manifests/\(manifestID)", data: compressed)
            let descriptor: [String: Any] = ["url_prefix": "https://\(cdnHost)/manifests", "url_suffix": "", "compression": 1, "encryption": 0, "password": ""]
            var chunks = descriptor; chunks["url_prefix"] = "https://\(cdnHost)/chunks"
            descriptors.append(["category_id": id, "matching_field": matching, "manifest": ["id": manifestID, "checksum": md5Library(manifest.data).hex,
                "compressed_size": String(compressed.count), "uncompressed_size": String(manifest.data.count)],
                "manifest_download": descriptor, "chunk_download": chunks, "stats": ["compressed_size": "1000", "uncompressed_size": "1000"]])
        }
        cdn.serve("downloader/sophon_chunk/api/getBuild", data: try jsonData(["build_id": buildID ?? "build-\(version)", "tag": "\(version).0", "manifests": descriptors]))
    }

    func advertisePatches(tag: String = "2.0", buildID: String = "build-2", omitVoice: Bool = false, changedVoices: Bool = false, patchID: String = "patch-2", chunkOnlyVoice: Bool = false) throws {
        let old = syntheticFiles(1), target = syntheticFiles(2, changedVoices: changedVoices)
        var descriptors: [[String: Any]] = []
        for (id, matching, paths) in [("base", "game", ["GenshinImpact.exe", "data/01"]), ("extra", "extra", []), ("voice", "en-us", chunkOnlyVoice ? [] : ["audio/en1"])] {
            if omitVoice && id == "voice" { continue }
            var manifest = ProtobufWriter(), container = Data("pad".utf8)
            var patchEntries: [(ProtobufWriter, ProtobufWriter)] = []
            for path in paths {
                // A patch exercises the production decoder wiring; copies cover
                // the separate raw-slice route and installed voice selection.
                let patched = path == "GenshinImpact.exe", bytes = Data(target[path]!.utf8)
                let source = Data(old[path]!.utf8)
                let payload = patched ? Data("HDIFF13&\0".utf8)
                    + Data([UInt8(bytes.count), UInt8(source.count), 0, 0, 0, 1, 0, 0, 0, UInt8(bytes.count), 0, UInt8(bytes.count - 1)]) + bytes : bytes
                let offset = container.count; container.append(payload)
                var instruction = ProtobufWriter()
                instruction.string(1, id); instruction.string(2, "1.0"); instruction.string(3, "build-1")
                // Each category has one shared container. Fill geometry after
                // collecting its slices so every instruction binds the same MD5.
                var file = ProtobufWriter(); file.string(1, path); file.varint(2, UInt64(bytes.count)); file.string(3, md5Library(bytes).hex)
                instruction.varint(6, UInt64(offset)); instruction.varint(7, UInt64(payload.count))
                if patched { instruction.string(8, path); instruction.varint(9, UInt64(source.count)); instruction.string(10, md5Library(source).hex) }
                // Keep intermediate messages until the container is complete.
                patchEntries.append((file, instruction))
            }
            for (var file, var instruction) in patchEntries {
                instruction.varint(4, UInt64(container.count)); instruction.string(5, md5Library(container).hex)
                var info = ProtobufWriter(); info.string(1, "1.0"); info.bytes(2, instruction.data)
                file.bytes(4, info.data); manifest.bytes(1, file.data)
            }
            patchEntries.removeAll()
            let frame = rawZstd(manifest.data)
            cdn.serve("patch-manifests/\(id)", data: frame); cdn.serve("diffs/\(id)", data: container)
            let descriptor: [String: Any] = ["url_prefix": "https://cdn.hoyoverse.com/patch-manifests", "url_suffix": "", "compression": 1, "encryption": 0, "password": ""]
            var diff = descriptor; diff["url_prefix"] = "https://cdn.hoyoverse.com/diffs"; diff["compression"] = 0
            descriptors.append(["category_id": id, "matching_field": matching, "manifest": ["id": id, "checksum": md5Library(manifest.data).hex,
                "compressed_size": String(frame.count), "uncompressed_size": String(manifest.data.count)],
                "manifest_download": descriptor, "diff_download": diff, "stats": [:]])
        }
        cdn.serve("downloader/sophon_chunk/api/getPatchBuild", data: try jsonData(["build_id": buildID, "patch_id": patchID, "tag": tag, "manifests": descriptors]))
    }
}
private struct PublisherPinnedHTTP: HTTPClient {
    let cdn: MockCDN
    let region: Region
    let deliveryHost: String

    func get(_ url: URL, byteRangeFrom offset: Int64?) async throws -> (HTTPResponseHead, HTTPBody) {
        let expectedHost = switch url.lastPathComponent {
        case "getGameBranches", "getGameConfigs": region.hypAPIHost
        case "getBuild": region.sophonBuildHost
        default: deliveryHost
        }
        guard url.host == expectedHost else { throw LauncherError.io("Unexpected delivery host") }
        if expectedHost == region.hypAPIHost {
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
            #expect(query?.contains(URLQueryItem(name: "launcher_id", value: region.launcherID)) == true)
        }
        return try await cdn.get(url, byteRangeFrom: offset)
    }

    func post(_ url: URL) async throws -> (HTTPResponseHead, HTTPBody) {
        Issue.record("Unexpected patch request")
        return try await cdn.post(url)
    }
}

private func syntheticFiles(_ version: Int, sharedAcrossFiles: Bool = false, changedFiles: Int = 1, changedVoices: Bool = false) -> [String: String] {
    var files = ["GenshinImpact.exe": "commonv\(version)!!!", "shared.bin": "shared-resource", "audio/en1": "voice-1", "audio/en2": "voice-2"]
    for i in 1...17 { files[String(format: "data/%02d", i)] = i == 1 ? "edit-\(version)" : (i <= changedFiles ? "edit-\(version)-\(i)" : "file-\(i)") }
    if changedVoices { files["audio/en1"] = "voice-1-v\(version)" }
    if sharedAcrossFiles {
        files["data/01"] = "common" + String(repeating: "A", count: 100)
        files["data/02"] = "common" + String(repeating: "B", count: 100)
    }
    return files
}
private func jsonData(_ data: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: ["retcode": 0, "data": data], options: [.sortedKeys]) }
private func md5Library(_ data: Data) -> Digest { var h = StreamingHasher(.md5); h.update(data); return h.finalize() }
/// Synthetic zstd single-segment frame: 4-byte content size and one final raw block.
func rawZstd(_ data: Data) -> Data {
    var result = Data([0x28, 0xb5, 0x2f, 0xfd, 0xa0])
    let size = UInt32(data.count), block = UInt32(data.count) << 3 | 1
    for shift in stride(from: 0, to: 32, by: 8) { result.append(UInt8(truncatingIfNeeded: size >> shift)) }
    for shift in stride(from: 0, to: 24, by: 8) { result.append(UInt8(truncatingIfNeeded: block >> shift)) }
    result.append(data); return result
}
private func libraryCollect(_ stream: AsyncThrowingStream<OperationEvent, any Error>) async throws -> [OperationEvent] {
    var events: [OperationEvent] = []; for try await event in stream { events.append(event) }; return events
}
private func pauseAfterBatch(_ stream: AsyncThrowingStream<OperationEvent, any Error>, fs: ContainedFileSystem, store: GameRecordStore) async throws {
    for try await event in stream where event == .phase(.checkingSpace) {
        if let pending = try await store.load(game.id)?.pending {
            let state = try OperationJournal.replay(fs: fs, path: SafeRelativePath(".macgacha-staging/\(pending.planID)/journal.jsonl"))
            if !state.committedFiles.isEmpty { return }
        }
    }
    Issue.record("No partial batch boundary")
}

/// Holds the first matching MockCDN response, leaving later requests independent.
private final class LibraryRequestGate: Sendable {
    private struct State {
        var entered = false, released = false
        var continuation: CheckedContinuation<Void, Never>?
    }
    private let state = Mutex(State())
    private let entered = TestEvent()
    private let pathSuffix: String
    init(pathSuffix: String) { self.pathSuffix = pathSuffix }
    func pause(_ url: URL) async {
        guard url.path.hasSuffix(pathSuffix) else { return }
        await withCheckedContinuation { continuation in
            let shouldResume = state.withLock {
                guard !$0.entered, !$0.released else { return true }
                $0.continuation = continuation; $0.entered = true
                return false
            }
            if shouldResume { continuation.resume() }
            else { entered.signal() }
        }
    }
    func waitUntilEntered() async throws { try await entered.wait() }
    func release() {
        let continuation = state.withLock {
            $0.released = true
            let continuation = $0.continuation; $0.continuation = nil
            return continuation
        }
        continuation?.resume()
    }
}
private struct LibraryGatedHTTP: HTTPClient {
    func post(_ url: URL) async throws -> (HTTPResponseHead, HTTPBody) {
        let response = try await cdn.post(url)
        await gate.pause(url)
        return response
    }

    let cdn: MockCDN
    let gate: LibraryRequestGate
    func get(_ url: URL, byteRangeFrom offset: Int64?) async throws -> (HTTPResponseHead, HTTPBody) {
        let response = try await cdn.get(url, byteRangeFrom: offset)
        await gate.pause(url)
        return response
    }
}

private actor LibraryMetadataGate {
    private var entered = false
    private var observers: [CheckedContinuation<Void, Never>] = []
    private var continuation: CheckedContinuation<Void, Never>?
    func pause() async {
        entered = true
        for observer in observers { observer.resume() }; observers = []
        await withCheckedContinuation { continuation = $0 }
    }
    func waitUntilEntered() async {
        if !entered { await withCheckedContinuation { observers.append($0) } }
    }
    func release() { continuation?.resume(); continuation = nil }
}
private struct LibraryDelayedHTTP: HTTPClient {
    func post(_ url: URL) async throws -> (HTTPResponseHead, HTTPBody) {
        throw LauncherError.io("Unexpected POST")
    }

    let cdn: MockCDN
    let gate: LibraryMetadataGate
    func get(_ url: URL, byteRangeFrom offset: Int64?) async throws -> (HTTPResponseHead, HTTPBody) {
        if url.path.hasSuffix("getGameConfigs") { await gate.pause() }
        return try await cdn.get(url, byteRangeFrom: offset)
    }
}

/// Pause exactly between a completed cache temporary and its atomic rename.
private final class BranchWriteGate: FileOps {
    private let flags = Mutex((paused: false, released: false))
    private let paused = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private let released = NSCondition()
    private let failingSuffix: String?
    init(failingSuffix: String? = nil) { self.failingSuffix = failingSuffix }
    func release() {
        released.lock(); defer { released.unlock() }
        flags.withLock { $0.released = true }; released.broadcast()
    }
    func waitUntilPaused() async throws { for await _ in paused.stream { return } }
    func write(_ descriptor: Int32, bytes: UnsafeRawBufferPointer) throws -> Int { try SystemFileOps().write(descriptor, bytes: bytes) }
    func synchronize(_ descriptor: Int32, durable: Bool) throws { try SystemFileOps().synchronize(descriptor, durable: durable) }
    func rename(from source: String, in sourceDirectory: Int32, to destination: String, in destinationDirectory: Int32, exclusive: Bool) throws {
        if let failingSuffix {
            if destination.hasSuffix(failingSuffix), !flags.withLock({ $0.released }) {
                throw LauncherError.io("https://example.invalid/private?secret=selector")
            }
        } else if destination == "branch.json" {
            // The store's Dispatch executor models a slow synchronous cache
            // rename without starving the task that must resume this writer.
            released.lock(); defer { released.unlock() }
            flags.withLock { $0.paused = true }; paused.continuation.yield(())
            let deadline = Date().addingTimeInterval(60)
            while !flags.withLock({ $0.released }) {
                guard released.wait(until: deadline) else { throw LauncherError.io("branch write release deadline") }
            }
        }
        try SystemFileOps().rename(from: source, in: sourceDirectory, to: destination, in: destinationDirectory, exclusive: exclusive)
    }
    func unlink(_ name: String, in directory: Int32, isDirectory: Bool) throws { try SystemFileOps().unlink(name, in: directory, isDirectory: isDirectory) }
}

private struct LibraryPurgeable: PurgeableSpaceProbe {
    let bytes: Int64?
    func importantUsageBytes(at url: URL) -> Int64? { bytes }
}

private final class LibraryOperationGuard: GameOperationGuard, Sendable {
    let blocked: String
    let calls = Mutex<[String]>([])
    init(blocked: String) { self.blocked = blocked }
    func willOperate(on game: String) async throws {
        calls.withLock { $0.append(game) }
        if game == blocked { throw LauncherError.busy("guard denied operation") }
    }
}

private func libraryStateFiles(at root: URL) throws -> [String: Data] {
    let fs = try ContainedFileSystem(root: root)
    var result: [String: Data] = [:]
    func visit(_ paths: [SafeRelativePath]) throws {
        for path in paths {
            switch try fs.itemType(at: path) {
            case .directory: try visit(fs.contentsOfDirectory(at: path))
            case .regularFile: result[path.description] = try fs.readFile(at: path, maxBytes: 2 << 20)
            default: break
            }
        }
    }
    try visit(fs.contentsOfRootDirectory())
    return result
}

private actor SessionClaimingLibraryGuard: GameOperationGuard {
    let paths: AppPaths
    var lock: InstallLock?
    init(paths: AppPaths) { self.paths = paths }
    func willOperate(on game: String) async throws {
        let paths = paths
        lock = try await BlockingIO.run {
            try InstallLock(fs: ContainedFileSystem(root: paths.games), path: SafeRelativePath("\(game)/.session.lock"))
        }
    }
}

private struct CrashedSessionLibraryGuard: GameOperationGuard {
    let paths: AppPaths
    let install: URL
    func willOperate(on game: String) async throws {
        try await BlockingIO.run {
            let fs = try ContainedFileSystem(root: paths.root)
            let lock = try InstallLock(fs: fs, path: SafeRelativePath("Games/\(game)/.session.lock"))
            defer { withExtendedLifetime(lock) {} }
            let gameFS = try ContainedFileSystem(root: install)
            try gameFS.moveRegularFile(at: SafeRelativePath("GenshinImpact.exe"), to: SafeRelativePath("GenshinImpact.exe.macgacha-hidden-test"), in: gameFS)
            try fs.writeAtomically(Data("unfinished launch".utf8), to: SafeRelativePath("Games/\(game)/launch-session.json"))
        }
    }
}

private func expectOnlyRetainedSessionLock(_ fixture: borrowing LibraryFixture) async throws {
    #expect(try await fixture.store.gameDirectories() == [game.id])
    let fs = try ContainedFileSystem(root: fixture.paths.games)
    let retained = try SafeRelativePath("\(game.id)/.session.lock")
    #expect(try fs.contentsOfDirectory(at: SafeRelativePath(game.id)) == [retained])
    #expect(try fs.itemType(at: retained) == .regularFile)
}

extension GameLibraryTests {
    @Test func preDownloadDrainDoesNotClaimLeaseHeldByAnotherGamesRefresh() async throws {
        let f = try LibraryFixture(); try f.advertise(1); try await f.installGame(); try f.advertisePreDownload()
        _ = try await libraryCollect(await f.library.preDownload(game))
        let entered = TestEvent(), release = TestEvent(), store = f.store
        let refresh = Task {
            let lease = try await store.acquireOperationLease()
            defer { withExtendedLifetime(lease) {} }
            entered.signal(); try await release.wait()
        }
        defer { refresh.cancel(); release.signal() }
        do {
            try await entered.wait()
            try await f.library.waitForPreDownloadDrain(game.id)
            #expect(try await f.library.preDownloadInfo(game, refresh: false).state == .ready)
            // Ordinary mutation/idle claims still refuse the competing owner.
            await #expect(throws: LauncherError.self) { try await f.library.waitUntilIdle(game.id) }
            release.signal(); try await refresh.value
        } catch {
            release.signal(); _ = await refresh.result
            throw error
        }
    }

    @Test(arguments: [false, true])
    func releaseDayMetadataFailureKeepsMatchingCacheAndRefusesChunkFallback(partial: Bool) async throws {
        for failure in ["config", "build", "manifest"] {
            let disk = LibraryDisk(), f = try LibraryFixture(disk: disk)
            try f.advertise(1); try await f.installGame(); try f.advertisePreDownload()
            _ = try await libraryCollect(await f.library.preDownload(game))
            let cache = try PreDownloadStore(fs: f.fs)
            if partial {
                var state = try #require(try cache.load())
                state.completed = false; state.verified = []; try cache.save(state)
                for entry in state.plan.containers.values {
                    let bytes = try f.fs.readFile(at: cache.part(entry.object), maxBytes: 1 << 20)
                    try f.fs.writeAtomically(Data(bytes.prefix(max(1, bytes.count / 2))), to: cache.part(entry.object))
                }
            }
            let before = try libraryStateFiles(at: f.install), record = try await f.store.load(game.id)
            try f.advertise(2, enableLdiff: true, diffTags: ["1.0"]); try f.advertisePatches()
            let path = failure == "config" ? "hyp/hyp-connect/api/getGameConfigs" :
                failure == "build" ? "downloader/sophon_chunk/api/getPatchBuild" : "patch-manifests/voice"
            f.cdn.enqueueFault(path, .status(503))
            disk.bytes.withLock { $0 = 0 }
            let start = f.cdn.requestLog.count
            await #expect(throws: LauncherError.transport("Update metadata unavailable")) {
                _ = try await libraryCollect(await f.library.update(game, approved: true))
            }
            #expect(try await f.store.load(game.id) == record)
            #expect(try libraryStateFiles(at: f.install) == before)
            #expect(!f.cdn.requestLog.dropFirst(start).contains { $0.path.hasPrefix("chunks/") || $0.path.hasPrefix("diffs/") })
            // A later explicit retry reads metadata again and can finish normally.
            disk.bytes.withLock { $0 = Int64.max }
            #expect(try await libraryCollect(await f.library.update(game, approved: true)).last == .phase(.completed))
        }
    }

    @Test(arguments: [false, true]) func missingLdiffKeepsSavedPatchDescriptors(partial: Bool) async throws {
        let f = try LibraryFixture(); try f.advertise(1); try await f.installGame(); try f.advertisePreDownload()
        _ = try await libraryCollect(await f.library.preDownload(game))
        let cache = try PreDownloadStore(fs: f.fs)
        var saved = try #require(try cache.load())
        if partial { saved.completed = false; try cache.save(saved) }
        let before = try await f.library.preDownloadInfo(game, refresh: false)
        let configPath = "hyp/hyp-connect/api/getGameConfigs"
        let missingFlag = try jsonData(["launch_configs": [["game": ["id": "test", "biz": game.biz],
            "installation_dir": "TestGame", "exe_file_name": "GenshinImpact.exe"]]])
        f.cdn.serve(configPath, data: missingFlag)
        #expect(try await f.library.preDownloadInfo(game) == before)
        await #expect(throws: LauncherError.self) { _ = try await libraryCollect(await f.library.preDownload(game)) }
        #expect(try cache.load() == saved)
        try f.advertise(2, diffTags: ["1.0"])
        f.cdn.serve(configPath, data: missingFlag)
        await #expect(throws: LauncherError.transport("Update metadata unavailable")) {
            _ = try await libraryCollect(await f.library.update(game, approved: true))
        }
        #expect(try cache.load() == saved)
    }

    @Test(arguments: [false, true])
    func patchReleaseKeepsCachedRecipeFallbackChunksThroughPreflight(chunkOnlyVoice: Bool) async throws {
        let disk = LibraryDisk(), f = try LibraryFixture(disk: disk)
        try f.advertise(1)
        try await f.installGame()
        try f.advertisePreDownload(enableLdiff: false, changedVoices: true)
        _ = try await libraryCollect(await f.library.preDownload(game))
        let cache = try PreDownloadStore(fs: f.fs)
        let before = try #require(try cache.load())
        try f.advertise(2, enableLdiff: true, diffTags: ["1.0"], changedVoices: true)
        try f.advertisePatches(changedVoices: true, chunkOnlyVoice: chunkOnlyVoice)
        disk.bytes.withLock { $0 = 0 }
        await #expect(throws: LauncherError.self) { _ = try await libraryCollect(await f.library.update(game, approved: true)) }
        let plan = try #require(try await f.store.loadPlan(for: game.id))
        let voicePath = try SafeRelativePath("audio/en1")
        #expect(Set(plan.files.filter { $0.recipe == nil }.map(\.path)) == (chunkOnlyVoice ? [voicePath] : []))
        let voiceID = md5Library(Data("voice-1-v2".utf8)).hex
        for entry in before.plan.containers.values {
            let object = entry.object
            let path = try chunkOnlyVoice && object.id == voiceID ? StagingLayout(id: plan.id).object(object) : cache.part(object)
            #expect(try f.fs.size(at: path) == object.transferSize)
        }
        if !chunkOnlyVoice { #expect(try cache.load() == before) }
        disk.bytes.withLock { $0 = Int64.max }
        let start = f.cdn.requestLog.count
        #expect(try await libraryCollect(await f.library.resume(game, approved: true)).last == .phase(.completed))
        #expect(!f.cdn.requestLog.dropFirst(start).contains { $0.path.hasPrefix("chunks/") })
        #expect(try f.fs.itemType(at: PreDownloadStore.directory) == nil)
    }

    @Test(arguments: ["modified-source", "missing-container", "corrupt-cached-chunk"])
    func patchFallbackAdoptsVerifiedPreDownloadChunks(failure: String) async throws {
        let f = try LibraryFixture()
        try f.advertise(1); try await f.installGame()
        try f.advertisePreDownload(enableLdiff: false)
        _ = try await libraryCollect(await f.library.preDownload(game))
        let cache = try PreDownloadStore(fs: f.fs), saved = try #require(try cache.load())
        try f.advertise(2, enableLdiff: true, diffTags: ["1.0"])
        try f.advertisePatches()
        let executableChunk = md5Library(Data("v2!!!".utf8)).hex
        if failure == "missing-container" {
            f.cdn.enqueueFault("diffs/base", .status(404))
        } else {
            // The reusable "common" extent still matches, but the patch source MD5 fails.
            try f.fs.writeAtomically(Data("commonBAD!!".utf8), to: SafeRelativePath(game.executableName))
            if failure == "corrupt-cached-chunk" {
                let object = try #require(saved.plan.containers[executableChunk]?.object)
                try f.fs.writeAtomically(Data(repeating: 0, count: Int(object.transferSize)), to: cache.part(object))
            }
        }
        let start = f.cdn.requestLog.count
        #expect(try await libraryCollect(await f.library.update(game, approved: true)).last == .phase(.completed))
        let requests = f.cdn.requestLog.dropFirst(start).filter { $0.path.hasPrefix("chunks/") }
        #expect(requests.map(\.path) == (failure == "corrupt-cached-chunk" ? ["chunks/" + executableChunk] : []))
        try f.assertFiles(2)
        #expect(try cache.load() == nil)
    }

    @Test func unavailableContainerWithPatchOnlyCachePreservesUpdateForRetry() async throws {
        let f = try LibraryFixture()
        try f.advertise(1); try await f.installGame()
        try f.advertisePreDownload()
        _ = try await libraryCollect(await f.library.preDownload(game))
        let cache = try PreDownloadStore(fs: f.fs), saved = try #require(try cache.load())
        for entry in saved.plan.containers.values { try f.fs.removeFile(at: cache.part(entry.object)) }
        try f.advertise(2, enableLdiff: true, diffTags: ["1.0"])
        try f.advertisePatches()
        f.cdn.enqueueFault("diffs/base", .status(404))
        let start = f.cdn.requestLog.count
        await #expect(throws: LauncherError.http(status: 404, url: URL(string: "https://cdn.hoyoverse.com/diffs/base")!)) {
            _ = try await libraryCollect(await f.library.update(game, approved: true))
        }
        #expect(!f.cdn.requestLog.dropFirst(start).contains { $0.path.hasPrefix("chunks/") })
        #expect(try await f.store.load(game.id)?.installed?.tag == "1.0")
    }

    @Test func disabledLdiffChunkPreflightKeepsMatchingCacheUntilDurableCompletion() async throws {
        let disk = LibraryDisk(), f = try LibraryFixture(disk: disk)
        try f.advertise(1); try await f.installGame(); try f.advertisePreDownload()
        _ = try await libraryCollect(await f.library.preDownload(game))
        let cache = try PreDownloadStore(fs: f.fs), before = try #require(try cache.load())
        let parts = try before.plan.containers.values.map { try f.fs.readFile(at: cache.part($0.object), maxBytes: 1 << 20) }
        try f.advertise(2, enableLdiff: false, diffTags: ["1.0"])
        disk.bytes.withLock { $0 = 0 }
        await #expect(throws: LauncherError.self) { _ = try await libraryCollect(await f.library.update(game, approved: true)) }
        #expect(try cache.load() == before)
        #expect(try before.plan.containers.values.map { try f.fs.readFile(at: cache.part($0.object), maxBytes: 1 << 20) } == parts)
        let pending = try #require(try await f.store.load(game.id)?.pending)
        let plan = try #require(try await f.store.loadPlan(for: game.id))
        await #expect(throws: LauncherError.self) { _ = try await libraryCollect(await f.library.preDownload(game)) }
        await #expect(throws: LauncherError.self) { _ = try await libraryCollect(await f.library.resumePreDownload(game)) }
        #expect(try await f.library.preDownloadInfo(game).canDelete)
        try await f.library.deletePreDownload(game)
        #expect(try f.fs.itemType(at: PreDownloadStore.directory) == nil)
        #expect(try await f.store.load(game.id)?.pending == pending)
        #expect(try await f.store.loadPlan(for: game.id)?.planDigest == plan.planDigest)
        try f.assertFiles(1)
        // Deletion supplies no predicted APFS credit. A live probe still at
        // zero must refuse resume; a later observed capacity permits it.
        await #expect(throws: LauncherError.self) { _ = try await libraryCollect(await f.library.resume(game, approved: true)) }
        disk.bytes.withLock { $0 = SpaceBudget.margin + 4_096 }
        let start = f.cdn.requestLog.count
        #expect(try await libraryCollect(await f.library.resume(game, approved: true)).last == .phase(.completed))
        #expect(f.cdn.requestLog.dropFirst(start).contains { $0.path.hasPrefix("chunks/") })
        #expect(try cache.load() == nil)
    }

    @Test func deletingCacheDuringPausedPatchUpdateRefetchesUnmovedContainersFromSavedURLs() async throws {
        let disk = LibraryDisk(), f = try LibraryFixture(disk: disk)
        try f.advertise(1); try await f.installGame(); try f.advertisePreDownload()
        _ = try await libraryCollect(await f.library.preDownload(game))
        let cache = try PreDownloadStore(fs: f.fs)
        var saved = try #require(try cache.load())
        saved.completed = false; saved.verified = []; try cache.save(saved)
        for entry in saved.plan.containers.values {
            let bytes = try f.fs.readFile(at: cache.part(entry.object), maxBytes: 1 << 20)
            try f.fs.writeAtomically(Data(bytes.prefix(1)), to: cache.part(entry.object))
        }
        try f.advertise(2, enableLdiff: true, diffTags: ["1.0"]); try f.advertisePatches()
        disk.bytes.withLock { $0 = 0 }
        await #expect(throws: LauncherError.self) { _ = try await libraryCollect(await f.library.update(game, approved: true)) }
        let pending = try #require(try await f.store.load(game.id)?.pending)
        let plan = try #require(try await f.store.loadPlan(for: game.id))
        #expect(plan.files.contains { if case .patch = $0.recipe { true } else { false } })
        let ids = Set(plan.files.compactMap { $0.recipe?.containerID })
        try #require(!ids.isEmpty)
        for id in ids {
            let object = try #require(plan.objects[id])
            #expect(try f.fs.size(at: cache.part(object)) == 1)
            #expect(try f.fs.size(at: StagingLayout(id: plan.id).object(object)) == nil)
            #expect(object.urls.first?.path == "/diffs/base")
        }
        try await f.library.deletePreDownload(game)
        #expect(try f.fs.itemType(at: PreDownloadStore.directory) == nil)
        #expect(try await f.store.load(game.id)?.pending == pending)
        #expect(try await f.store.loadPlan(for: game.id)?.planDigest == plan.planDigest)
        try f.assertFiles(1)
        try plan.validate(supportedCodecs: ChunkCodec.supportedCodecs)
        let offline = MockCDN(), restart = f.restarted(http: offline), start = f.cdn.requestLog.count
        disk.bytes.withLock { $0 = SpaceBudget.margin + 4_096 }
        #expect(try await libraryCollect(await restart.resume(game, approved: true)).last == .phase(.completed))
        #expect(offline.requestLog.isEmpty)
        #expect(f.cdn.requestLog.dropFirst(start).map(\.path) == ["diffs/base"])
        try f.assertFiles(2)
    }

    @Test(arguments: [false, true], [false, true])
    func transientPreDownloadMetadataFailurePreservesReadyAndPausedState(partial: Bool, ldiff: Bool) async throws {
        let f = try LibraryFixture(); try f.advertise(1); try await f.installGame(); try f.advertisePreDownload(enableLdiff: ldiff)
        _ = try await libraryCollect(await f.library.preDownload(game))
        let cache = try PreDownloadStore(fs: f.fs)
        if partial {
            var state = try #require(try cache.load()); state.completed = false; try cache.save(state)
        }
        let before = try #require(try cache.load()), info = try await f.library.preDownloadInfo(game, refresh: false)
        let configPaths = ["hyp/hyp-connect/api/getGameBranches", "hyp/hyp-connect/api/getGameConfigs"]
        let buildPaths = ldiff ? ["downloader/sophon_chunk/api/getPatchBuild", "patch-manifests/voice"] : ["downloader/sophon_chunk/api/getBuild"]
        for path in configPaths + buildPaths {
            f.cdn.enqueueFault(path, .status(503))
            #expect(try await f.library.preDownloadInfo(game) == info)
            #expect(try cache.load() == before)
        }
        // A successful read can still establish withdrawal and hide the overlay.
        try f.advertise(1, enableLdiff: true)
        let withdrawn = try await f.library.preDownloadInfo(game)
        #expect(withdrawn.state == .unavailable && withdrawn.canDelete)
    }

    @Test(arguments: [CrashPoint.afterPreDownloadObjectStored, .afterPreDownloadCompleted])
    func preDownloadSurvivesProcessDeathWithoutAdvancingInstalled(point: CrashPoint) async throws {
        let disk = LibraryDisk(), f = try LibraryFixture(disk: disk), fixtures = try TempDir()
        try f.advertise(1); try await f.installGame(); try f.advertisePreDownload()
        let before = try await f.store.load(game.id)
        disk.bytes.withLock { $0 = 0 }
        await #expect(throws: LauncherError.self) { _ = try await libraryCollect(await f.library.preDownload(game)) }
        let state = try #require(try PreDownloadStore(fs: f.fs).load()), fixtureFS = try ContainedFileSystem(root: fixtures.url)
        for container in state.plan.containers.values {
            let url = try #require(container.object.urls.first), (_, body) = try await f.cdn.get(url, byteRangeFrom: nil)
            var data = Data(); for try await bytes in body { data.append(bytes) }
            try fixtureFS.writeAtomically(data, to: SafeRelativePath(String(url.path.dropFirst())))
        }
        let executable = Bundle(for: LibraryBundleToken.self).bundleURL.deletingLastPathComponent().appendingPathComponent("CrashHarness")
        let result = try await SystemProcessRunner().run(executable,
            arguments: [fixtures.url.path, f.install.path, point.rawValue, f.paths.games.path, "predownload"], environment: [:], currentDirectory: nil)
        #expect(result.exitCode == 137)
        #expect(try await f.store.load(game.id) == before)
        let interrupted = try #require(try PreDownloadStore(fs: f.fs).load())
        #expect(!interrupted.verified.isEmpty)
        // A sibling may have synced its payload before the process exits at
        // another worker's receipt. Resume must adopt those complete parts too.
        let cache = try PreDownloadStore(fs: f.fs)
        let resident = try interrupted.plan.containers.values.filter {
            try f.fs.size(at: cache.part($0.object)) == $0.object.transferSize
        }.count
        disk.bytes.withLock { $0 = Int64.max }
        let start = f.cdn.requestLog.count, hashes = Mutex([String: Int]())
        let resumed = try await OperationWork.$objectHashObserver.withValue({ id in hashes.withLock { $0[id, default: 0] += 1 } }) {
            try await libraryCollect(await f.library.resumePreDownload(game, expectedPlanID: state.plan.id))
        }
        #expect(resumed.last == .phase(.completed))
        #expect(f.cdn.requestLog.count - start == state.plan.containers.count - resident)
        #expect(hashes.withLock { $0.count == state.plan.containers.count && $0.values.allSatisfy { $0 == 1 } })
        #expect(try await f.store.load(game.id) == before)
        try f.assertFiles(1)
    }

    @Test(arguments: [false, true]) func preDownloadPauseDrainsExclusionAndLeavesASeparatePlan(ldiff: Bool) async throws {
        let payload = ldiff ? "diffs/base" : "chunks/" + md5Library(Data("edit-2".utf8)).hex
        let gate = LibraryRequestGate(pathSuffix: payload), f = try LibraryFixture(requestGate: gate)
        try f.advertise(1); try await f.installGame(); try f.advertisePreDownload(enableLdiff: ldiff)
        let before = try await f.store.load(game.id)
        let library = f.library
        let task = Task { try await libraryCollect(await library.preDownload(game)) }
        defer { task.cancel(); gate.release() }
        try await gate.waitUntilEntered()
        await #expect(throws: LauncherError.self) { try await f.library.deletePreDownload(game) }
        task.cancel(); gate.release()
        // A cancelled stream either throws or exhausts quietly before its next
        // pull. Only an explicit completion would mean the transfer finished.
        do { #expect(try await task.value.last != .phase(.completed)) }
        catch { #expect(error as? LauncherError == .cancelled) }
        try await f.library.waitForPreDownloadDrain(game.id)
        #expect(try await f.library.preDownloadInfo(game, refresh: false).state == .paused)
        #expect(try await f.store.load(game.id) == before)
        try await f.library.deletePreDownload(game)
        #expect(try f.fs.itemType(at: PreDownloadStore.directory) == nil)
    }

    @Test(arguments: [false, true]) func preDownloadRequiresSupportedSource(enabled: Bool) async throws {
        let f = try LibraryFixture(); try f.advertise(1); try await f.installGame()
        try f.advertisePreDownload(enableLdiff: enabled, diffTags: ["0.9"])
        let start = f.cdn.requestLog.count
        #expect(try await f.library.preDownloadInfo(game).state == .unavailable)
        await #expect(throws: LauncherError.self) { _ = try await libraryCollect(await f.library.preDownload(game)) }
        #expect(!f.cdn.requestLog.dropFirst(start).contains { $0.path.hasSuffix("getPatchBuild") })
        #expect(try f.fs.itemType(at: PreDownloadStore.directory) == nil)
    }

    @Test func preDownloadOnlyWritesCacheAndPreservesInstalledFiles() async throws {
        let f = try LibraryFixture(); try f.advertise(1); try await f.installGame()
        let record = try await f.store.load(game.id)
        let before = try syntheticFiles(1).keys.sorted().map { path in
            let path = try SafeRelativePath(path)
            return (path, try f.fs.regularFileIdentity(at: path), try f.fs.modificationDate(at: path), try f.fs.readFile(at: path, maxBytes: 100))
        }
        try f.advertisePreDownload()
        let info = try await f.library.preDownloadInfo(game)
        #expect(info.state == .available && info.version == "2.0" && info.bytes > 0 && !info.canDelete)
        let start = f.cdn.requestLog.count
        #expect(try await libraryCollect(await f.library.preDownload(game)).last == .phase(.completed))
        #expect(try await f.store.load(game.id) == record)
        for (path, identity, modified, data) in before {
            #expect(try f.fs.regularFileIdentity(at: path) == identity)
            #expect(try f.fs.modificationDate(at: path) == modified)
            #expect(try f.fs.readFile(at: path, maxBytes: 100) == data)
        }
        let requests = f.cdn.requestLog.dropFirst(start).map(\.path)
        #expect(Set(requests.filter { $0.hasPrefix("diffs/") }) == ["diffs/base", "diffs/voice"])
        #expect(!requests.contains { $0.hasPrefix("chunks/") || $0.hasPrefix("manifests/") })
        let ready = try await f.library.preDownloadInfo(game, refresh: false)
        #expect(ready.state == .ready && ready.canDelete && ready.planID != nil)
    }

    @Test(arguments: [false, true]) func preDownloadResumeUsesExactSavedDescriptorsWithoutDiscovery(ldiff: Bool) async throws {
        let payload = ldiff ? "diffs/base" : "chunks/" + md5Library(Data("edit-2".utf8)).hex
        let gate = LibraryRequestGate(pathSuffix: payload), f = try LibraryFixture(requestGate: gate)
        defer { gate.release() }
        try f.advertise(1); try await f.installGame(); try f.advertisePreDownload(enableLdiff: ldiff)
        for try await event in await f.library.preDownload(game) {
            if event == .phase(.staging) {
                try await gate.waitUntilEntered()
                break
            }
        }
        gate.release()
        try await f.library.waitForPreDownloadDrain(game.id)
        let saved = try await f.library.preDownloadInfo(game, refresh: false)
        try #require(saved.state == .paused && saved.downloaded < saved.bytes)
        let id = try #require(saved.planID)
        let state = try #require(try PreDownloadStore(fs: f.fs).load())
        let paths = Set(state.plan.containers.values.flatMap { $0.object.urls.map { String($0.path.dropFirst()) } })
        try f.advertise(3)
        let restart = f.restarted(), start = f.cdn.requestLog.count
        #expect(try await libraryCollect(await restart.resumePreDownload(game, expectedPlanID: id)).last == .phase(.completed))
        let fetched = Set(f.cdn.requestLog.dropFirst(start).map(\.path))
        #expect(fetched.contains(payload) && fetched.isSubset(of: paths))
        let ready = try await restart.preDownloadInfo(game, refresh: false)
        #expect(ready.state == .ready && ready.planID == id)
    }

    @Test(arguments: [false, true]) func withdrawnCacheIsDeleteOnlyAndStaleCampaignIsPruned(ldiff: Bool) async throws {
        let f = try LibraryFixture(); try f.advertise(1); try await f.installGame(); try f.advertisePreDownload(enableLdiff: ldiff)
        _ = try await libraryCollect(await f.library.preDownload(game))
        try f.advertise(1, enableLdiff: true)
        let withdrawn = try await f.library.preDownloadInfo(game)
        #expect(withdrawn.state == .unavailable && withdrawn.canDelete)
        #expect(try f.fs.itemType(at: PreDownloadStore.directory) == .directory)
        try f.advertise(3, enableLdiff: true)
        let stale = try await f.library.preDownloadInfo(game)
        #expect(stale.state == .unavailable && !stale.canDelete)
        #expect(try f.fs.itemType(at: PreDownloadStore.directory) == nil)
    }

    @Test(arguments: [false, true]) func promotedCacheSurvivesOverlappingFutureCampaign(validFuture: Bool) async throws {
        let f = try LibraryFixture(); try f.advertise(1); try await f.installGame()
        try f.advertisePreDownload(enableLdiff: false)
        _ = try await libraryCollect(await f.library.preDownload(game))
        let cache = try PreDownloadStore(fs: f.fs), saved = try #require(try cache.load())
        try f.advertisePreDownload(enableLdiff: false, target: "3.0", mainTag: "2.0", futureVersion: validFuture ? 3 : 2)
        let info = try await f.library.preDownloadInfo(game)
        #expect(info.state == .ready && info.version == "2.0")
        await #expect(throws: LauncherError.self) { _ = try await libraryCollect(await f.library.preDownload(game)) }
        #expect(try cache.load() == saved)
        try f.advertise(2, diffTags: ["1.0"])
        let start = f.cdn.requestLog.count
        _ = try await libraryCollect(await f.library.update(game, approved: true))
        #expect(!f.cdn.requestLog.dropFirst(start).contains { $0.path.hasPrefix("chunks/") })
        try f.assertFiles(2)
    }

    @Test(arguments: ["patch", "chunks", "patch-to-chunks", "chunks-to-patch", "edition", "source"])
    func refreshOffersFreshCampaignWhenCacheCannotCarryOver(scenario: String) async throws {
        let f = try LibraryFixture()
        try f.advertise(1); try await f.installGame()
        let oldPatch = ["patch", "patch-to-chunks"].contains(scenario)
        try f.advertisePreDownload(enableLdiff: oldPatch)
        _ = try await libraryCollect(await f.library.preDownload(game))
        let cache = try PreDownloadStore(fs: f.fs)
        if scenario == "edition" || scenario == "source" {
            let old = try #require(try cache.load()).plan
            let stale = try PreDownloadPlan(edition: scenario == "edition" ? "zzz" : old.edition, region: old.region,
                installation: old.installation, sourceTag: scenario == "source" ? "0.9" : old.sourceTag,
                targetTag: old.targetTag, buildID: old.buildID, patchID: old.patchID, kind: old.kind,
                categories: old.categories, voices: Set(old.voices), containers: old.containers)
            try cache.save(PreDownloadState(plan: stale))
        }
        let version = ["patch", "chunks"].contains(scenario) ? 3 : 2
        let patch = ["patch", "chunks-to-patch"].contains(scenario)
        let target = "\(version).0"
        try f.advertisePreDownload(enableLdiff: patch, target: target, futureVersion: version)
        if patch { try f.advertisePatches(tag: target, buildID: "build-\(version)") }
        let info = try await f.library.preDownloadInfo(game)
        #expect(info.state == .available && info.version == target && info.bytes > 0)
        #expect(!info.canDelete && info.planID == nil && info.downloaded == 0)
        #expect(try f.fs.itemType(at: PreDownloadStore.directory) == nil)
    }

    @Test func slowRefreshOfEmptyCacheReturnsOfferAfterExplicitDeletion() async throws {
        let f = try LibraryFixture()
        try f.advertise(1); try await f.installGame()
        try f.advertisePreDownload(enableLdiff: false)
        let gate = LibraryRequestGate(pathSuffix: "manifests/v2-base")
        let slow = f.restarted(http: LibraryGatedHTTP(cdn: f.cdn, gate: gate))
        let refresh = Task { try await slow.preDownloadInfo(game) }
        defer { gate.release(); refresh.cancel() }
        try await gate.waitUntilEntered()

        _ = try await libraryCollect(await f.library.preDownload(game))
        let ready = try await f.library.preDownloadInfo(game, refresh: false)
        try #require(ready.state == .ready && ready.bytes > 0)
        try await f.library.deletePreDownload(game)
        try #require(try f.fs.itemType(at: PreDownloadStore.directory) == nil)

        let start = f.cdn.requestLog.count
        gate.release()
        #expect(try await refresh.value == PreDownloadInfo(state: .available, version: "2.0", bytes: ready.bytes))
        #expect(!f.cdn.requestLog.dropFirst(start).contains { $0.path.hasPrefix("chunks/") })
        #expect(try f.fs.itemType(at: PreDownloadStore.directory) == nil)
        #expect(try await f.library.preDownloadInfo(game, refresh: false) == .unavailable)
    }

    @Test(arguments: [false, true])
    func slowRefreshPreservesCampaignCompletedDuringDiscovery(failingManifest: Bool) async throws {
        let f = try LibraryFixture()
        try f.advertise(1); try await f.installGame()
        try f.advertisePreDownload(enableLdiff: false)
        let path = "manifests/v2-base"
        let gate = LibraryRequestGate(pathSuffix: path)
        let slow = f.restarted(http: LibraryGatedHTTP(cdn: f.cdn, gate: gate))
        if failingManifest { f.cdn.enqueueFault(path, .status(503)) }
        let refresh = Task { try await slow.preDownloadInfo(game) }
        defer { gate.release(); refresh.cancel() }
        try await gate.waitUntilEntered()

        try f.advertisePreDownload(enableLdiff: false, target: "3.0", futureVersion: 3)
        _ = try await libraryCollect(await f.library.preDownload(game))
        let ready = try await f.library.preDownloadInfo(game, refresh: false)
        let cache = try PreDownloadStore(fs: f.fs), saved = try #require(try cache.load())
        #expect(ready.state == .ready && ready.version == "3.0")
        gate.release()
        #expect(try await refresh.value == ready)
        #expect(try cache.load() == saved)
    }

    @Test(arguments: [false, true])
    func slowRefreshPreservesPromotedCacheAfterAnotherRefreshConfirmsIt(shared: Bool) async throws {
        let f = try LibraryFixture()
        try f.advertise(1); try await f.installGame()
        try f.advertisePreDownload(enableLdiff: false, reuseVoice: shared, voiceSources: .independent)
        _ = try await libraryCollect(await f.library.preDownload(game))
        let ready = try await f.library.preDownloadInfo(game, refresh: false)
        try #require(ready.state == .ready && ready.version == "2.0")
        try f.advertisePreDownload(enableLdiff: false, target: "3.0", futureVersion: 3,
            reuseVoice: shared, voiceSources: .independent)
        let gate = LibraryRequestGate(pathSuffix: "manifests/v3-base")
        let slow = f.restarted(http: LibraryGatedHTTP(cdn: f.cdn, gate: gate))
        let refresh = Task { try await slow.preDownloadInfo(game) }
        defer { gate.release(); refresh.cancel() }
        try await gate.waitUntilEntered()
        try f.advertise(2, diffTags: ["1.0"], reuseVoice: shared, voiceSources: .independent)
        #expect(try await f.library.preDownloadInfo(game) == ready)
        gate.release()
        #expect(try await refresh.value == ready)
        #expect(try await f.library.preDownloadInfo(game, refresh: false) == ready)
        let start = f.cdn.requestLog.count
        _ = try await libraryCollect(await f.library.update(game, approved: true))
        #expect(!f.cdn.requestLog.dropFirst(start).contains { $0.path.hasPrefix("chunks/") })
    }

    @Test(arguments: ["unchanged", "added", "removed", "corrupt", "main-advanced"])
    func refreshPublishesReplacementBeforePruningSharedChunks(scenario: String) async throws {
        let gate = BranchWriteGate(failingSuffix: "state.json"), f = try LibraryFixture(fileOps: gate)
        let library = f.restarted()
        try f.advertise(1)
        _ = try await libraryCollect(await library.install(game, voices: ["en-us"], at: f.install, approved: true))
        try f.advertisePreDownload(enableLdiff: false, reuseVoice: true, voiceSources: .independent, includeTransferMD5: scenario == "removed")
        _ = try await libraryCollect(await library.preDownload(game))
        let cache = try PreDownloadStore(fs: f.fs), old = try #require(try cache.load())
        let sharedID = md5Library(Data("japanese-source".utf8)).hex
        let shared = try #require(old.plan.containers[sharedID]?.object)
        let sharedPath = try cache.part(shared), sharedIdentity = try f.fs.regularFileIdentity(at: sharedPath)
        try f.advertisePreDownload(enableLdiff: false, target: "3.0", mainTag: scenario == "main-advanced" ? "1.1" : "1.0",
            futureVersion: 3, reuseVoice: true, voiceSources: .independent, includeTransferMD5: scenario == "added" || scenario == "corrupt")
        if scenario == "corrupt" {
            try f.fs.writeAtomically(Data(repeating: 0, count: Int(shared.transferSize)), to: sharedPath)
            gate.release()
            let info = try await f.library.preDownloadInfo(game)
            #expect(info.state == .available && info.version == "3.0" && !info.canDelete)
            #expect(try cache.load() == nil)
            return
        }
        await #expect(throws: LauncherError.self) { _ = try await f.library.preDownloadInfo(game) }
        #expect(try cache.load() == old)
        gate.release()
        let info = try await f.library.preDownloadInfo(game)
        #expect(info.state == .paused && info.version == "3.0" && info.downloaded == shared.transferSize)
        let replacement = try #require(try cache.load())
        #expect(try replacement.plan.id == info.planID)
        let replacementObject = try #require(replacement.plan.containers[sharedID]?.object)
        let newPath = try cache.part(replacementObject)
        if scenario == "unchanged" || scenario == "main-advanced" { #expect(try f.fs.regularFileIdentity(at: newPath) == sharedIdentity) }
        else {
            #expect(newPath != sharedPath)
            #expect(try f.fs.size(at: sharedPath) == nil)
            #expect(try f.fs.size(at: newPath) == shared.transferSize)
        }
        let start = f.cdn.requestLog.count
        _ = try await libraryCollect(await library.resumePreDownload(game, expectedPlanID: info.planID))
        #expect(!f.cdn.requestLog.dropFirst(start).contains { $0.path == "chunks/" + sharedID })
    }

    @Test(arguments: ["matching", "different-checksum", "empty", "oversized"])
    func supersedingCampaignResumesOnlyMatchingChunkPart(scenario: String) async throws {
        let disk = LibraryDisk(), gate = BranchWriteGate(failingSuffix: "state.json")
        let f = try LibraryFixture(disk: disk, fileOps: gate)
        try f.advertise(1); try await f.installGame()
        try f.advertisePreDownload(enableLdiff: false, reuseVoice: true, voiceSources: .independent)
        disk.bytes.withLock { $0 = 0 }
        // The ordinary transfer publishes its descriptors before its space pause.
        let library = f.restarted()
        await #expect(throws: LauncherError.self) { _ = try await libraryCollect(await library.preDownload(game)) }
        let cache = try PreDownloadStore(fs: f.fs), original = try #require(try cache.load())
        let bytes = rawZstd(Data("japanese-source".utf8))
        let id = md5Library(Data("japanese-source".utf8)).hex
        let object = try #require(original.plan.containers[id]?.object)
        let partial = try cache.transferPart(object)
        let prefix = scenario == "oversized" ? bytes + Data([0]) : Data(bytes.prefix(scenario == "empty" ? 0 : 3))
        try f.fs.writeAtomically(prefix, to: partial)
        try #require(original.verified.isEmpty && !original.completed)

        try f.advertisePreDownload(enableLdiff: false, target: "3.0", futureVersion: 3, reuseVoice: true,
            voiceSources: .independent, includeTransferMD5: scenario == "different-checksum")
        if scenario == "matching" {
            await #expect(throws: LauncherError.self) { _ = try await f.library.preDownloadInfo(game) }
            #expect(try cache.load() == original)
            #expect(try f.fs.readFile(at: partial, maxBytes: bytes.count) == prefix)
        }
        gate.release()
        let info = try await library.preDownloadInfo(game)
        #expect(info.version == "3.0" && info.downloaded == 0)
        if scenario != "matching" {
            #expect(info.state == .available && !info.canDelete)
            #expect(try cache.load() == nil)
            return
        }
        try #require(info.state == .paused && info.canDelete)
        disk.bytes.withLock { $0 = .max }
        let start = f.cdn.requestLog.count
        _ = try await libraryCollect(await library.resumePreDownload(game, expectedPlanID: info.planID))
        let requests = f.cdn.requestLog.dropFirst(start).filter { $0.path == "chunks/" + id }
        #expect(requests.map(\.rangeFrom) == [3])
        let ready = try await library.preDownloadInfo(game, refresh: false)
        #expect(ready.state == .ready && ready.downloaded == ready.bytes)
        #expect(try f.fs.readFile(at: cache.part(object), maxBytes: bytes.count) == bytes)
    }

    @Test(arguments: [Int64(4096), Int64(128 * 1024)])
    func chunkPreflightBudgetsVolumeClustersAndCreditsAllocatedPartial(unit: Int64) async throws {
        let disk = LibraryDisk(allocationUnit: unit), f = try LibraryFixture(disk: disk)
        try f.advertise(1); try await f.installGame()
        try f.advertisePreDownload(enableLdiff: false)
        let offer = try await f.library.preDownloadInfo(game)
        let expectedDownload = Int64(rawZstd(Data("edit-2".utf8)).count + rawZstd(Data("v2!!!".utf8)).count)
        #expect(offer.bytes == expectedDownload)
        let required = SpaceBudget.margin + 2 * unit, available = required - 1
        disk.bytes.withLock { $0 = available }
        let start = f.cdn.requestLog.count
        await #expect(throws: LauncherError.insufficientSpace(required: required, available: available)) {
            _ = try await libraryCollect(await f.library.preDownload(game))
        }
        #expect(!f.cdn.requestLog.dropFirst(start).contains { $0.path.hasPrefix("chunks/") })
        let cache = try PreDownloadStore(fs: f.fs), saved = try #require(try cache.load())
        try #require(saved.verified.isEmpty && !saved.completed)
        let object = try #require(saved.plan.containers[md5Library(Data("edit-2".utf8)).hex]?.object)
        let partial = try cache.transferPart(object)
        try f.fs.writeAtomically(rawZstd(Data("edit-2".utf8)).prefix(5), to: partial)
        let allocated = try f.fs.allocatedBytes(at: partial)
        try #require(allocated > 0)
        let remaining = required - min(allocated, unit)
        disk.bytes.withLock { $0 = remaining - 1 }
        await #expect(throws: LauncherError.insufficientSpace(required: remaining, available: remaining - 1)) {
            _ = try await libraryCollect(await f.library.resumePreDownload(game, expectedPlanID: saved.plan.id))
        }
        disk.bytes.withLock { $0 = remaining }
        #expect(try await libraryCollect(await f.library.resumePreDownload(game, expectedPlanID: saved.plan.id)).last == .phase(.completed))
        #expect(try await f.library.preDownloadInfo(game, refresh: false).downloaded == expectedDownload)
    }

    @Test(arguments: ["deleted-state", "retirement-marker", "initial-publication"])
    func firstRefreshAfterInterruptedCleanupReturnsOffer(interruption: String) async throws {
        let f = try LibraryFixture()
        try f.advertise(1); try await f.installGame()
        try f.advertisePreDownload(enableLdiff: false)
        let cache = try PreDownloadStore(fs: f.fs)
        if interruption == "initial-publication" {
            try cache.advanceRevision()
        } else {
            _ = try await libraryCollect(await f.library.preDownload(game))
            if interruption == "deleted-state" {
                try f.fs.removeFile(at: PreDownloadStore.statePath)
            } else {
                try f.fs.writeAtomically(Data([1]), to: SafeRelativePath(".macgacha-predownload/deleting"))
            }
        }
        let info = try await f.restarted().preDownloadInfo(game)
        #expect(info.state == .available && info.version == "2.0" && info.bytes > 0)
        #expect(try f.fs.itemType(at: PreDownloadStore.directory) == nil)
    }

    @Test func refreshRetiresMalformedCacheUnderExclusionAndDiscoversOffer() async throws {
        let f = try LibraryFixture(); try f.advertise(1); try await f.installGame()
        try f.advertisePreDownload(enableLdiff: false)
        let corrupt = Data("malformed state".utf8)
        try f.fs.writeAtomically(corrupt, to: PreDownloadStore.statePath)
        let deleteOnly = PreDownloadInfo(state: .unavailable, canDelete: true)
        #expect(try await f.library.preDownloadInfo(game, refresh: false) == deleteOnly)
        do {
            let lease = try await f.store.acquireOperationLease()
            defer { withExtendedLifetime(lease) {} }
            #expect(try await f.library.preDownloadInfo(game) == deleteOnly)
            #expect(try f.fs.readFile(at: PreDownloadStore.statePath, maxBytes: 100) == corrupt)
        }
        let info = try await f.library.preDownloadInfo(game)
        #expect(info.state == .available && info.version == "2.0" && !info.canDelete)
        #expect(try f.fs.itemType(at: PreDownloadStore.directory) == nil)
    }

    @Test(arguments: [false, true]) func eligiblePausedCampaignSurvivesIntermediateMain(ldiff: Bool) async throws {
        let disk = LibraryDisk(), f = try LibraryFixture(disk: disk)
        try f.advertise(1); try await f.installGame()
        try f.advertisePreDownload(enableLdiff: ldiff, target: "3.0", mainTag: "2.0", futureVersion: 3)
        if ldiff { try f.advertisePatches(tag: "3.0", buildID: "build-3") }
        disk.bytes.withLock { $0 = 0 }
        await #expect(throws: LauncherError.self) { _ = try await libraryCollect(await f.library.preDownload(game)) }
        let cache = try PreDownloadStore(fs: f.fs), saved = try #require(try cache.load())
        let object = try #require(saved.plan.containers.values.first?.object)
        let path = try cache.transferPart(object)
        let url = try #require(object.urls.first)
        let (_, body) = try await f.cdn.get(url, byteRangeFrom: nil)
        var data = Data()
        for try await piece in body { data.append(piece) }
        try f.fs.writeAtomically(data.prefix(3), to: path)
        let paused = try await f.library.preDownloadInfo(game, refresh: false)
        try #require(paused.state == .paused && saved.verified.isEmpty)
        do {
            let lease = try await f.store.acquireOperationLease()
            defer { withExtendedLifetime(lease) {} }
            #expect(try await f.library.preDownloadInfo(game) == paused)
        }
        #expect(try await f.library.preDownloadInfo(game) == paused)
        #expect(try cache.load() == saved)
        #expect(try f.fs.size(at: path) == 3)
        disk.bytes.withLock { $0 = .max }
        let start = f.cdn.requestLog.count
        _ = try await libraryCollect(await f.library.resumePreDownload(game, expectedPlanID: paused.planID))
        #expect(f.cdn.requestLog.dropFirst(start).contains { $0.path == String(url.path.dropFirst()) && $0.rangeFrom == 3 })
    }

    @Test(arguments: [false, true]) func intermediateUpdateKeepsFutureCacheUntilRecordAdvances(ldiff: Bool) async throws {
        let disk = LibraryDisk(), f = try LibraryFixture(disk: disk)
        try f.advertise(1); try await f.installGame()
        try f.advertisePreDownload(enableLdiff: ldiff, target: "3.0", mainTag: "2.0", futureVersion: 3)
        if ldiff { try f.advertisePatches(tag: "3.0", buildID: "build-3") }
        _ = try await libraryCollect(await f.library.preDownload(game))
        let cache = try PreDownloadStore(fs: f.fs), saved = try #require(try cache.load())
        let sample = try #require(saved.plan.containers.values.first?.object)
        let path = try cache.part(sample), identity = try f.fs.regularFileIdentity(at: path)
        try f.advertise(2)
        disk.bytes.withLock { $0 = 0 }
        await #expect(throws: LauncherError.self) { _ = try await libraryCollect(await f.library.update(game, approved: true)) }
        let paused = try #require(try await f.store.load(game.id))
        #expect(paused.pending?.target.tag == "2.0" && paused.installed?.tag == "1.0")
        #expect(try cache.load() == saved)
        #expect(try f.fs.regularFileIdentity(at: path) == identity)
        disk.bytes.withLock { $0 = .max }
        _ = try await libraryCollect(await f.library.resume(game, approved: true))
        #expect(try await f.store.load(game.id)?.installed?.tag == "2.0")
        #expect(try cache.load() == nil)
    }

    @Test(arguments: ["pre-download", "release", "mixed", "patch-fallback", "intermediate"])
    func interruptedPruneFinishesBeforeSpacePreflight(route: String) async throws {
        let disk = CacheCleanupDisk(), f = try LibraryFixture(disk: disk)
        try f.advertise(1); try await f.installGame()
        let intermediate = route == "intermediate", version = intermediate ? 3 : 2
        try f.advertisePreDownload(enableLdiff: route == "patch-fallback", target: "\(version).0",
            changedVoices: route == "mixed", futureVersion: version)
        _ = try await libraryCollect(await f.library.preDownload(game))
        let cache = try PreDownloadStore(fs: f.fs), saved = try #require(try cache.load())
        let orphan = try SafeRelativePath(".macgacha-predownload/objects/superseded.part")
        try f.fs.writeAtomically(Data([1]), to: orphan)
        disk.obsolete.withLock { $0 = orphan.resolved(against: f.install) }
        if route == "pre-download" {
            let missing = try #require(saved.plan.containers.values.first?.object)
            try f.fs.removeFile(at: cache.part(missing))
            #expect(try await libraryCollect(await f.library.resumePreDownload(game)).last == .phase(.completed))
        } else {
            try f.advertise(2, enableLdiff: route == "mixed", diffTags: ["1.0"], changedVoices: route == "mixed")
            if route == "mixed" {
                try f.advertisePatches(changedVoices: true, chunkOnlyVoice: true)
                disk.bytesAfterCleanup.withLock { $0 = 1 }
                do {
                    _ = try await libraryCollect(await f.library.update(game, approved: true))
                    Issue.record("Expected release preflight to pause for space")
                } catch LauncherError.insufficientSpace(_, let available) {
                    #expect(available == 1) // The first probe sees zero while the orphan exists.
                }
                let plan = try #require(try await f.store.loadPlan(for: game.id))
                #expect(Set(plan.files.filter { $0.recipe != nil }.map { $0.path.description }) == ["GenshinImpact.exe", "data/01"])
                let primary = plan.files.filter { $0.recipe == nil }
                #expect(primary.map { $0.path.description } == ["audio/en1"])
                #expect(InstallPlan.primaryObjectIDs(in: primary) == [md5Library(Data("voice-1-v2".utf8)).hex])
                disk.bytesAfterCleanup.withLock { $0 = .max }
                #expect(try await libraryCollect(await f.library.resume(game, approved: true)).last == .phase(.completed))
            } else {
                #expect(try await libraryCollect(await f.library.update(game, approved: true)).last == .phase(.completed))
            }
        }
        #expect(try f.fs.size(at: orphan) == nil)
    }

    @Test func failedOfferPublicationKeepsSupersededCache() async throws {
        let gate = BranchWriteGate(failingSuffix: "deleting"), f = try LibraryFixture(fileOps: gate)
        try f.advertise(1); try await f.installGame()
        try f.advertisePreDownload(enableLdiff: false)
        _ = try await libraryCollect(await f.library.preDownload(game))
        let cache = try PreDownloadStore(fs: f.fs), saved = try #require(try cache.load())
        try f.advertisePreDownload(enableLdiff: false, target: "3.0", futureVersion: 3)
        await #expect(throws: LauncherError.self) { _ = try await f.library.preDownloadInfo(game) }
        #expect(try cache.load() == saved)
        gate.release()
        #expect(try await f.library.preDownloadInfo(game).state == .available)
        #expect(try f.fs.itemType(at: PreDownloadStore.directory) == nil)
    }

    @Test func supersedingManifestOutagePreservesCacheUntilReplacement() async throws {
        let f = try LibraryFixture(); try f.advertise(1); try await f.installGame()
        try f.advertisePreDownload(enableLdiff: false, reuseVoice: true, voiceSources: .independent)
        _ = try await libraryCollect(await f.library.preDownload(game))
        let cache = try PreDownloadStore(fs: f.fs), old = try #require(try cache.load())
        let ready = try await f.library.preDownloadInfo(game, refresh: false)
        try f.advertisePreDownload(enableLdiff: false, target: "3.0", futureVersion: 3, reuseVoice: true, voiceSources: .independent)
        f.cdn.enqueueFault("manifests/v3-base", .status(503))
        #expect(try await f.library.preDownloadInfo(game) == ready)
        #expect(try cache.load() == old)
        let next = try await f.library.preDownloadInfo(game)
        #expect(next.version == "3.0" && next.state == .paused && next.downloaded > 0)
    }

    @Test func readyCacheSurvivesRefreshWhileMutationLeaseIsBusy() async throws {
        let f = try LibraryFixture(); try f.advertise(1); try await f.installGame(); try f.advertisePreDownload()
        _ = try await libraryCollect(await f.library.preDownload(game))
        let before = try PreDownloadStore(fs: f.fs).load()
        let lease = try await f.store.acquireOperationLease()
        defer { withExtendedLifetime(lease) {} }
        #expect(try await f.library.preDownloadInfo(game).state == .ready)
        #expect(try PreDownloadStore(fs: f.fs).load() == before)
    }
}

private enum FixtureVoiceSources: Sendable {
    case english, shared, independent

    var groups: [(String, String)] {
        [("base", "game"), ("extra", "extra"), ("voice", "en-us")] + (self == .english ? [] : [("voice-ja", "ja-jp")])
    }
}

private extension LibraryFixture {
    func advertisePreDownload(enableLdiff: Bool = true, diffTags: [String] = ["1.0"], target: String = "2.0", changedVoices: Bool = false, edition: GameDefinition = game, mainTag: String = "1.0", futureVersion: Int = 2, reuseVoice: Bool = false, voiceSources: FixtureVoiceSources = .english, rechunkBase: Bool = false, includeTransferMD5: Bool = false) throws {
        try advertise(futureVersion, games: [edition], enableLdiff: enableLdiff, changedVoices: changedVoices, includeTransferMD5: includeTransferMD5, reuseVoice: reuseVoice, voiceSources: voiceSources, rechunkBase: rechunkBase)
        if enableLdiff { try advertisePatches() }
        let groups = voiceSources.groups
        let categories: [[String: Any]] = groups.map { id, matching in ["category_id": id, "matching_field": matching,
            "type": id.hasPrefix("voice") ? "CATEGORY_TYPE_AUDIO" : "CATEGORY_TYPE_RESOURCE", "scenarios": ["CATEGORY_SCENARIO_FULL"]] }
        cdn.serve("hyp/hyp-connect/api/getGameBranches", data: try jsonData(["game_branches": [["game": ["id": edition.gameID, "biz": edition.biz],
            "main": ["package_id": "public-package", "password": "public-selector", "branch": "main", "tag": mainTag, "categories": categories],
            "pre_download": ["package_id": "public-package", "password": "public-selector", "branch": "pre_download", "tag": target, "diff_tags": diffTags, "categories": categories]]]]))
    }
}

extension GameLibraryTests {
    @Test(arguments: ["zzz", "zzz-cn"], [false, true])
    func chunkPreDownloadUsesOnlyDeltaAndInstalledVoices(edition: String, voice: Bool) async throws {
        let game = try #require(GameDefinition.find(edition))
        let f = try LibraryFixture(region: game.region)
        try f.advertise(1, games: [game])
        let voices: Set<String> = voice ? ["en-us"] : []
        _ = try await libraryCollect(await f.library.install(game, voices: voices, at: f.install, approved: true))
        let installed = try await f.store.load(game.id)
        try f.advertisePreDownload(enableLdiff: false, changedVoices: true, edition: game)
        let pieces = ["v2!!!", "edit-2"] + (voice ? ["voice-1-v2"] : [])
        let ids = Set(pieces.map { md5Library(Data($0.utf8)).hex })
        let bytes = Int64(pieces.reduce(0) { $0 + rawZstd(Data($1.utf8)).count })
        let start = f.cdn.requestLog.count
        let info = try await f.library.preDownloadInfo(game)
        try #require(info.state == .available)
        #expect(info.bytes == bytes && info.version == "2.0")
        #expect(!f.cdn.requestLog.dropFirst(start).contains { $0.path.hasPrefix("chunks/") })
        let events = try await libraryCollect(await f.library.preDownload(game))
        #expect(events.last == .phase(.completed))
        let requests = f.cdn.requestLog.dropFirst(start).map(\.path)
        #expect(requests.filter { $0.hasPrefix("chunks/") }.sorted() == ids.map { "chunks/" + $0 }.sorted())
        #expect(!requests.contains { $0.hasSuffix("getPatchBuild") || $0.hasPrefix("diffs/") })
        let ready = try await f.library.preDownloadInfo(game, refresh: false)
        #expect(ready.state == .ready && ready.downloaded == bytes)
        #expect(try await f.store.load(game.id) == installed)
        #expect(try f.fs.readFile(at: SafeRelativePath("GenshinImpact.exe"), maxBytes: 100) == Data("commonv1!!!".utf8))

        try f.advertise(2, buildID: "released", games: [game], diffTags: ["1.0"], changedVoices: true, includeTransferMD5: game.region == .mainlandChina)
        let release = f.cdn.requestLog.count, hashes = Mutex([String: Int]())
        let update = try await OperationWork.$objectHashObserver.withValue({ id in hashes.withLock { $0[id, default: 0] += 1 } }) {
            try await libraryCollect(await f.library.update(game, approved: true))
        }
        #expect(update.last == .phase(.completed))
        #expect(hashes.withLock { $0 } == Dictionary(uniqueKeysWithValues: ids.map { ($0, 1) }))
        #expect(!f.cdn.requestLog.dropFirst(release).contains { $0.path.hasPrefix("chunks/") })
        #expect(try f.fs.itemType(at: PreDownloadStore.directory) == nil)
        #expect(try await f.store.load(game.id)?.installed?.buildID == "released")
        if voice {
            #expect(try f.fs.readFile(at: SafeRelativePath("audio/en1"), maxBytes: 100) == Data("voice-1-v2".utf8))
        }
    }

    @Test func chunkPreDownloadRejectsCorruptPayloadWithoutCompressedMD5() async throws {
        let f = try LibraryFixture()
        try f.advertise(1); try await f.installGame(); try f.advertisePreDownload(enableLdiff: false)
        let id = md5Library(Data("edit-2".utf8)).hex
        f.cdn.serve("chunks/" + id, data: rawZstd(Data("broken".utf8)))
        await #expect(throws: LauncherError.self) { _ = try await libraryCollect(await f.library.preDownload(game)) }
        let state = try #require(try PreDownloadStore(fs: f.fs).load())
        #expect(!state.completed && !state.verified.contains(id))
        #expect(try await f.library.preDownloadInfo(game, refresh: false).state == .paused)
    }

    @Test func chunkPreDownloadResumesPartialRangeThenReplacesOnlyDamagedReleasedChunk() async throws {
        let f = try LibraryFixture()
        try f.advertise(1); try await f.installGame(); try f.advertisePreDownload(enableLdiff: false)
        let id = md5Library(Data("edit-2".utf8)).hex, path = "chunks/" + id
        f.cdn.enqueueFault(path, .dropAfter(bytes: 6))
        await #expect(throws: LauncherError.self) { _ = try await libraryCollect(await f.library.preDownload(game)) }
        try await f.library.waitForPreDownloadDrain(game.id)
        let paused = try await f.library.preDownloadInfo(game, refresh: false)
        try #require(paused.state == .paused)
        let start = f.cdn.requestLog.count
        _ = try await libraryCollect(await f.library.resumePreDownload(game, expectedPlanID: paused.planID))
        #expect(f.cdn.requestLog.dropFirst(start).contains { $0.path == path && $0.rangeFrom == 6 })
        let cache = try PreDownloadStore(fs: f.fs), saved = try #require(try cache.load())
        let object = try #require(saved.plan.containers[id]?.object)
        try f.fs.writeAtomically(rawZstd(Data("broken".utf8)), to: cache.part(object))
        try f.advertise(2, diffTags: ["1.0"])
        let release = f.cdn.requestLog.count
        _ = try await libraryCollect(await f.library.update(game, approved: true))
        #expect(f.cdn.requestLog.dropFirst(release).filter { $0.path.hasPrefix("chunks/") }.map(\.path) == [path])
        try f.assertFiles(2)
    }

    @Test func releaseDayMovesMatchingContainersAcrossChangedBuildAndPatchIDs() async throws {
        let f = try LibraryFixture(); try f.advertise(1); try await f.installGame(); try f.advertisePreDownload()
        _ = try await libraryCollect(await f.library.preDownload(game))
        let cached = try #require(try PreDownloadStore(fs: f.fs).load())
        try f.advertise(2, buildID: "promoted-build", enableLdiff: true, diffTags: ["1.0"])
        try f.advertisePatches(buildID: "promoted-build", patchID: "promoted-patch")
        let start = f.cdn.requestLog.count, hashes = Mutex([String: Int]())
        let events = try await OperationWork.$objectHashObserver.withValue({ id in hashes.withLock { $0[id, default: 0] += 1 } }) {
            try await libraryCollect(await f.library.update(game, approved: true))
        }
        #expect(events.last == .phase(.completed))
        #expect(!f.cdn.requestLog.dropFirst(start).contains { $0.path.hasPrefix("diffs/") })
        let used = try #require(cached.plan.containers.values.first { $0.rawID == "base" }).object
        #expect(hashes.withLock { $0[used.id] } == 1)
        #expect(try f.fs.itemType(at: PreDownloadStore.directory) == nil)
        #expect(try await f.store.load(game.id)?.installed?.buildID == "promoted-build")
        try f.assertFiles(2)
    }

    @Test(arguments: ["stale-directory", "released-link", "patch-directory", "invalid-state", "partial-directory", "linked-payload"])
    func malformedCacheDoesNotBlockUpdate(damage: String) async throws {
        let f = try LibraryFixture(), patch = damage == "patch-directory"
        try f.advertise(1); try await f.installGame(); try f.advertisePreDownload(enableLdiff: patch)
        _ = try await libraryCollect(await f.library.preDownload(game))
        let cache = try PreDownloadStore(fs: f.fs), saved = try #require(try cache.load())
        let object = try #require(saved.plan.containers.values.first?.object)
        if damage == "linked-payload" {
            let source = try cache.part(object).resolved(against: f.install)
            try FileManager.default.linkItem(at: source, to: f.base.appendingPathComponent("second-name"))
        } else if damage == "invalid-state" {
            try f.fs.writeAtomically(Data("invalid".utf8), to: PreDownloadStore.statePath)
        } else {
            let path = try damage == "partial-directory" ? cache.transferPart(object) : cache.part(object)
            try f.fs.removeFile(at: path)
            if damage == "released-link" {
                try FileManager.default.createSymbolicLink(at: path.resolved(against: f.install), withDestinationURL: f.base)
            } else { try f.fs.createDirectory(at: path) }
        }
        let version = damage == "stale-directory" ? 3 : 2
        try f.advertise(version, enableLdiff: patch, diffTags: ["1.0"])
        if patch { try f.advertisePatches() }
        let events = try await libraryCollect(await f.library.update(game, approved: true))
        #expect(events.last == .phase(.completed))
        try f.assertFiles(version)
        #expect(try f.fs.itemType(at: PreDownloadStore.directory) == nil)
    }

    @Test(arguments: ["state-directory", "state-link", "marker-directory", "root-link", "root-file"], [false, true])
    func malformedCacheCanBeDeletedOrUninstalled(damage: String, uninstall: Bool) async throws {
        let f = try LibraryFixture()
        try f.advertise(1); try await f.installGame(); try f.advertisePreDownload(enableLdiff: false)
        _ = try await libraryCollect(await f.library.preDownload(game))
        let outside = f.base.appendingPathComponent("outside"), fm = FileManager.default
        try fm.createDirectory(at: outside, withIntermediateDirectories: false)
        let sentinel = outside.appendingPathComponent("keep")
        try Data([42]).write(to: sentinel)
        let path: SafeRelativePath
        switch damage {
        case "root-file", "root-link": path = PreDownloadStore.directory
        case "marker-directory": path = try SafeRelativePath(".macgacha-predownload/deleting")
        default: path = PreDownloadStore.statePath
        }
        try f.fs.removeItem(at: path)
        if damage.hasSuffix("link") {
            try fm.createSymbolicLink(at: path.resolved(against: f.install), withDestinationURL: outside)
        } else if damage == "root-file" {
            try f.fs.writeAtomically(Data([1]), to: path)
        } else {
            try f.fs.createDirectory(at: path)
            try fm.createSymbolicLink(at: path.resolved(against: f.install).appendingPathComponent("link"), withDestinationURL: outside)
        }
        if uninstall {
            try await f.library.uninstall(game)
            #expect(try await f.store.load(game.id) == nil)
        } else {
            try await f.library.deletePreDownload(game)
            #expect(try f.fs.itemType(at: PreDownloadStore.directory, allowingLeafSymlink: true) == nil)
            try f.assertFiles(1)
        }
        #expect(try Data(contentsOf: sentinel) == Data([42]))
    }

    @Test(arguments: [false, true]) func uninstallRemovesPreDownloadIncludingAdoptedInstall(adopted: Bool) async throws {
        let f = try LibraryFixture(); try f.advertise(1)
        if adopted {
            try f.seedExisting()
            _ = try await libraryCollect(await f.library.adopt(game, folder: f.install, voices: ["en-us"]))
            try f.fs.writeAtomically(Data("keep".utf8), to: SafeRelativePath("unmanaged"))
        } else { try await f.installGame() }
        try f.advertisePreDownload(); _ = try await libraryCollect(await f.library.preDownload(game))
        try await f.library.uninstall(game)
        let root = try ContainedFileSystem(root: f.base)
        #expect(try root.itemType(at: SafeRelativePath("Install/.macgacha-predownload")) == nil)
        if adopted { #expect(try f.fs.readFile(at: SafeRelativePath("unmanaged"), maxBytes: 4) == Data("keep".utf8)) }
        #expect(try await f.store.load(game.id) == nil)
    }

    @Test func removingVoiceDropsChunkAlsoMentionedByUnchangedBaseFile() async throws {
        let f = try LibraryFixture()
        try f.advertise(1)
        try await f.installGame()
        // The target splits the unchanged base file "file-2" into "file" and "-2".
        // Only the changed voice file downloads "file".
        try f.advertisePreDownload(enableLdiff: false, rechunkBase: true)
        _ = try await libraryCollect(await f.library.preDownload(game))
        let cache = try PreDownloadStore(fs: f.fs)
        let before = try #require(try cache.load())
        let voiceID = md5Library(Data("file".utf8)).hex
        let voiceObject = try #require(before.plan.containers[voiceID]?.object)
        _ = try await libraryCollect(await f.library.setVoices(game, []))
        let after = try #require(try cache.load())
        #expect(after.plan.containers[voiceID] == nil)
        #expect(try f.fs.size(at: cache.part(voiceObject)) == nil)
        let info = try await f.library.preDownloadInfo(game, refresh: false)
        #expect(info.state == .ready)
        #expect(info.bytes == Int64(rawZstd(Data("v2!!!".utf8)).count + rawZstd(Data("edit-2".utf8)).count))
    }

    @Test(arguments: [false, true]) func voiceRemovalPrunesOnlyUnreferencedCachedObjects(ldiff: Bool) async throws {
        let f = try LibraryFixture(); try f.advertise(1); try await f.installGame()
        try f.advertisePreDownload(enableLdiff: ldiff, changedVoices: true)
        _ = try await libraryCollect(await f.library.preDownload(game))
        let cache = try PreDownloadStore(fs: f.fs), before = try #require(try cache.load())
        let gameID = ldiff ? "base" : md5Library(Data("edit-2".utf8)).hex
        let voiceID = ldiff ? "voice" : md5Library(Data("voice-1-v2".utf8)).hex
        let gameObject = try #require(before.plan.containers.values.first { $0.rawID == gameID }).object
        let voiceObject = try #require(before.plan.containers.values.first { $0.rawID == voiceID }).object
        _ = try await libraryCollect(await f.library.setVoices(game, []))
        let after = try #require(try cache.load())
        #expect(after.plan.voices.isEmpty)
        #expect(try f.fs.size(at: cache.part(gameObject)) == gameObject.transferSize)
        #expect(try f.fs.size(at: cache.part(voiceObject)) == nil)
        #expect(try await f.library.preDownloadInfo(game, refresh: false).state == .ready)
    }

    @Test(arguments: [FixtureVoiceSources.shared, .independent])
    fileprivate func removingVoiceKeepsCacheWhileEveryLocalSourceHasAnOwner(sources: FixtureVoiceSources) async throws {
        let f = try LibraryFixture()
        try f.advertise(1, voiceSources: sources)
        _ = try await libraryCollect(await f.library.install(game, voices: ["en-us", "ja-jp"], at: f.install, approved: true))
        try f.advertisePreDownload(enableLdiff: false, reuseVoice: true, voiceSources: sources)
        _ = try await libraryCollect(await f.library.preDownload(game))
        #expect(try await f.library.preDownloadInfo(game, refresh: false).state == .ready)
        _ = try await libraryCollect(await f.library.setVoices(game, ["ja-jp"]))
        let afterRemoval = try await f.library.preDownloadInfo(game, refresh: false)
        #expect(afterRemoval.state == (sources == .shared ? .ready : .unavailable))
        if sources == .shared {
            #expect(try f.fs.readFile(at: SafeRelativePath("audio/en1"), maxBytes: 100) == Data("voice-1".utf8))
            _ = try await libraryCollect(await f.library.setVoices(game, []))
            #expect(try await f.library.preDownloadInfo(game, refresh: false).state == .unavailable)
        }
        await #expect(throws: LauncherError.self) { _ = try await libraryCollect(await f.library.resumePreDownload(game)) }
        #expect(try await f.library.preDownloadInfo(game).state == .paused)
        let start = f.cdn.requestLog.count
        _ = try await libraryCollect(await f.library.resumePreDownload(game))
        #expect(f.cdn.requestLog.dropFirst(start).map(\.path) == ["chunks/" + md5Library(Data("voice-1".utf8)).hex])
    }

    @Test func removingLocalVoiceSourceRequiresFreshChunkPlan() async throws {
        let f = try LibraryFixture(); try f.advertise(1); try await f.installGame()
        try f.advertisePreDownload(enableLdiff: false, reuseVoice: true)
        _ = try await libraryCollect(await f.library.preDownload(game))
        let cache = try PreDownloadStore(fs: f.fs), old = try #require(try cache.load())
        let voiceChunk = md5Library(Data("voice-1".utf8)).hex
        #expect(old.completed && old.plan.containers[voiceChunk] == nil)
        _ = try await libraryCollect(await f.library.setVoices(game, []))
        #expect(try await f.library.preDownloadInfo(game, refresh: false).state != .ready)
        await #expect(throws: LauncherError.self) { _ = try await libraryCollect(await f.library.resumePreDownload(game)) }
        let offer = try await f.library.preDownloadInfo(game)
        #expect(offer.state == .paused)
        let start = f.cdn.requestLog.count
        _ = try await libraryCollect(await f.library.resumePreDownload(game, expectedPlanID: offer.planID))
        #expect(f.cdn.requestLog.dropFirst(start).map(\.path) == ["chunks/" + voiceChunk])
        try f.advertise(2, diffTags: ["1.0"], reuseVoice: true)
        let release = f.cdn.requestLog.count
        _ = try await libraryCollect(await f.library.update(game, approved: true))
        #expect(!f.cdn.requestLog.dropFirst(release).contains { $0.path.hasPrefix("chunks/") })
        #expect(try f.fs.readFile(at: SafeRelativePath("data/01"), maxBytes: 100) == Data("voice-1".utf8))
    }

    @Test func voiceAddedAfterCacheDownloadsItsContainerOnlyOnUpdate() async throws {
        let f = try LibraryFixture(); try f.advertise(1)
        _ = try await libraryCollect(await f.library.install(game, voices: [], at: f.install, approved: true))
        try f.advertisePreDownload(); _ = try await libraryCollect(await f.library.preDownload(game))
        try f.advertise(1)
        _ = try await libraryCollect(await f.library.setVoices(game, ["en-us"]))
        #expect(try await f.library.preDownloadInfo(game, refresh: false).state == .paused)
        try f.advertise(2, enableLdiff: true, diffTags: ["1.0"], changedVoices: true); try f.advertisePatches(changedVoices: true)
        let start = f.cdn.requestLog.count
        #expect(try await libraryCollect(await f.library.update(game, approved: true)).last == .phase(.completed))
        #expect(f.cdn.requestLog.dropFirst(start).filter { $0.path.hasPrefix("diffs/") }.map(\.path) == ["diffs/voice"])
    }
}

extension GameLibraryTests {
    @Test(arguments: [CrashPoint.afterPreDownloadContainerMoved, .afterGameRecordSaved])
    func releaseDayCrashRecoversMovesAndDurableCacheCleanup(point: CrashPoint) async throws {
        let f = try LibraryFixture(), fixtures = try TempDir(), fixtureFS = try ContainedFileSystem(root: fixtures.url)
        try f.advertise(1); try await f.installGame(); try f.advertisePreDownload()
        _ = try await libraryCollect(await f.library.preDownload(game))
        try f.advertise(2, buildID: "promoted-build", enableLdiff: true, diffTags: ["1.0"])
        try f.advertisePatches(buildID: "promoted-build", patchID: "promoted-patch")
        for path in ["hyp/hyp-connect/api/getGameBranches", "hyp/hyp-connect/api/getGameConfigs",
            "downloader/sophon_chunk/api/getBuild", "downloader/sophon_chunk/api/getPatchBuild",
            "manifests/v2-base", "manifests/v2-extra", "manifests/v2-voice",
            "patch-manifests/base", "patch-manifests/extra", "patch-manifests/voice"] {
            let (_, body) = try await f.cdn.get(URL(string: "https://cdn.hoyoverse.com/" + path)!, byteRangeFrom: nil)
            var bytes = Data(); for try await piece in body { bytes.append(piece) }
            try fixtureFS.writeAtomically(bytes, to: SafeRelativePath(path))
        }
        let executable = Bundle(for: LibraryBundleToken.self).bundleURL.deletingLastPathComponent().appendingPathComponent("CrashHarness")
        let result = try await SystemProcessRunner().run(executable,
            arguments: [fixtures.url.path, f.install.path, point.rawValue, f.paths.games.path, "patch-update"], environment: [:], currentDirectory: nil)
        try #require(result.exitCode == 137, "\(String(decoding: result.stderr, as: UTF8.self))")
        let start = f.cdn.requestLog.count, restart = f.restarted()
        if point == .afterPreDownloadContainerMoved {
            #expect(try await f.store.load(game.id)?.installed?.tag == "1.0")
            #expect(try await libraryCollect(await restart.resume(game, approved: true)).last == .phase(.completed))
        } else {
            #expect(try await f.store.load(game.id)?.installed?.tag == "2.0")
            #expect(try f.fs.itemType(at: PreDownloadStore.directory) == .directory)
            await restart.start()
        }
        #expect(!f.cdn.requestLog.dropFirst(start).contains { $0.path.hasPrefix("diffs/") || $0.path.contains("api/") })
        #expect(try f.fs.itemType(at: PreDownloadStore.directory) == nil)
        try f.assertFiles(2)
    }
}

private final class LibraryLocationProbe: GameLocationProbing, Sendable {
    let available = Mutex(true)
    func requireAvailable(at root: URL) throws {
        guard available.withLock({ $0 }) else { throw LauncherError.installVolumeUnavailable }
    }
}

@Suite(.serialized, .timeLimit(.minutes(1))) struct SandboxLifecycleTests {
    @Test func gameInstallAndUpdateKeepSandboxOptInAndPreserveUnmanagedAssets() async throws {
        let f = try LibraryFixture(); try f.advertise(1)
        let package = try f.advertiseSandbox()
        let events = try await libraryCollect(await f.library.install(game, voices: ["en-us"], at: f.install, approved: true))
        #expect(events.last == .phase(.completed))
        #expect(!events.contains { if case .sandboxPhase = $0 { true } else { false } })
        #expect(try await f.library.sandboxState(game) == .notInstalled(size: package.size))
        #expect(try f.fs.itemType(at: SafeRelativePath("BeyondAssets")) == nil)
        #expect(!f.cdn.requestLog.contains { $0.path == "sandbox/package.zip" })
        try f.fs.writeAtomically(Data("keep-user-file".utf8), to: SafeRelativePath("BeyondAssets/unmanaged.bin"))
        try f.advertise(2); _ = try f.advertiseSandbox(version: "2.0")
        _ = try await libraryCollect(await f.library.update(game, approved: true))
        #expect(try f.fs.readFile(at: SafeRelativePath("BeyondAssets/unmanaged.bin"), maxBytes: 100) == Data("keep-user-file".utf8))
        #expect(try f.fs.itemType(at: SafeRelativePath("beyond_pkg_version")) == nil)
        #expect(!f.cdn.requestLog.contains { $0.path == "sandbox/package.zip" })
    }

    @Test(arguments: [false, true])
    func automaticSandboxUpdatesOnlyAnInstalledPackage(adopted: Bool) async throws {
        let f = try LibraryFixture(); try f.advertise(1); try await f.installGame()
        _ = try f.advertiseSandbox(version: "1.0")
        if adopted {
            try f.fs.writeAtomically(Data(), to: SafeRelativePath("beyond_pkg_version"))
        } else {
            _ = try await libraryCollect(await f.library.installSandbox(game))
        }
        _ = try f.advertiseSandbox(version: "2.0", editor: "automatic-v2")
        let events = try await libraryCollect(await f.library.automaticallyUpdateSandbox(game, expectedVersion: "2.0"))
        #expect(events.contains(.sandboxPhase(.downloading)))
        #expect(events.last == .phase(.completed))
        #expect(try await f.store.load(game.id)?.sandbox?.version == "2.0")
        #expect(try await f.store.load(game.id)?.installed?.tag == "1.0")
        #expect(try f.fs.readFile(at: sandboxEditorPath, maxBytes: 100) == Data("automatic-v2".utf8))
    }

    @Test(arguments: ["absent", "staleOffer", "gameUpdate", "sandboxJournal", "badConfig"])
    func automaticSandboxRevalidatesBeforeChangingInstalledFiles(reason: String) async throws {
        let f = try LibraryFixture(); try f.advertise(1); try await f.installGame()
        _ = try f.advertiseSandbox(version: "1.0")
        if reason != "absent" { _ = try await libraryCollect(await f.library.installSandbox(game)) }
        if reason == "gameUpdate" { try f.advertise(2) }
        if reason == "sandboxJournal" {
            try await f.store.writeState(Data("unresolved".utf8), named: SandboxPublisher.journalName, for: game.id)
        }
        if reason == "badConfig" { try f.fs.writeAtomically(Data([0xff]), to: SafeRelativePath("config.ini")) }
        _ = try f.advertiseSandbox(version: "2.0")
        let start = f.cdn.requestLog.count
        let expected = reason == "staleOffer" ? "1.0" : "2.0"
        if reason == "sandboxJournal" || reason == "badConfig" {
            await #expect(throws: LauncherError.self) {
                _ = try await libraryCollect(await f.library.automaticallyUpdateSandbox(game, expectedVersion: expected))
            }
        } else {
            let events = try await libraryCollect(await f.library.automaticallyUpdateSandbox(game, expectedVersion: expected))
            #expect(events == (reason == "gameUpdate" ? [.sandboxDeferred] : [.phase(.completed)]))
        }
        #expect(!f.cdn.requestLog.dropFirst(start).contains { $0.path == "sandbox/package.zip" })
        #expect(try await f.store.load(game.id)?.sandbox?.version == (reason == "absent" ? nil : "1.0"))
        #expect(try await f.store.load(game.id)?.installed?.tag == "1.0")
    }

    @Test func cancellingAutomaticSandboxKeepsOldPackageAndReleasesLease() async throws {
        let gate = LibraryRequestGate(pathSuffix: "/sandbox/package.zip")
        let f = try LibraryFixture(); try f.advertise(1); try await f.installGame()
        _ = try f.advertiseSandbox(version: "1.0")
        _ = try await libraryCollect(await f.library.installSandbox(game))
        _ = try f.advertiseSandbox(version: "2.0")
        let library = f.restarted(http: LibraryGatedHTTP(cdn: f.cdn, gate: gate))
        let stream = await library.automaticallyUpdateSandbox(game, expectedVersion: "2.0")
        let task = Task { try await libraryCollect(stream) }
        defer { task.cancel(); gate.release() }
        try await gate.waitUntilEntered()
        task.cancel(); gate.release()
        _ = try? await task.value
        try await library.waitUntilIdle(game.id)
        #expect(try await f.store.load(game.id)?.sandbox?.version == "1.0")
        #expect(try await f.store.readState(SandboxPublisher.journalName, for: game.id, maxBytes: 65536) == nil)
        #expect(try f.fs.itemType(at: SafeRelativePath(".macgacha-staging/sandbox-work")) == nil)
    }

    @Test(arguments: [false, true])
    func automaticSandboxRollsBackInterruptedTreeSwap(cancelled: Bool) async throws {
        let ops = SandboxRetirementFileOps(cancelled: cancelled)
        let f = try LibraryFixture(fileOps: ops); try f.advertise(1); try await f.installGame()
        _ = try f.advertiseSandbox(version: "1.0")
        _ = try await libraryCollect(await f.library.installSandbox(game))
        _ = try f.advertiseSandbox(version: "2.0", editor: "replacement")
        let stream = await f.library.automaticallyUpdateSandbox(game, expectedVersion: "2.0")
        await #expect(throws: LauncherError.self) { _ = try await libraryCollect(stream) }
        try await f.library.waitForSandboxDrain(game.id)
        #expect(try await f.store.load(game.id)?.sandbox?.version == "1.0")
        #expect(try f.fs.readFile(at: sandboxEditorPath, maxBytes: 100) == Data("sandbox-v1".utf8))
        #expect(try f.fs.itemType(at: SafeRelativePath(".macgacha-staging/sandbox-work")) == nil)
    }

    @Test func explicitInstallUpdateAndRemovePreserveExistingConfigAndGame() async throws {
        let f = try LibraryFixture(); try f.advertise(1); try await f.installGame()
        _ = try f.advertiseSandbox()
        let original = "[General]\r\ngame_version=1.0\r\nother=untouched\r\n"
        try f.fs.writeAtomically(Data(original.utf8), to: SafeRelativePath("config.ini"))
        let events = try await libraryCollect(await f.library.installSandbox(game))
        #expect(events.contains(.sandboxPhase(.downloading)))
        #expect(events.contains(.sandboxPhase(.extracting)))
        #expect(events.last == .phase(.completed))
        #expect(try await f.library.sandboxState(game) == .installed(version: "1.0"))
        #expect(try await f.store.load(game.id)?.sandbox?.version == "1.0")
        let installedConfig = try sandboxConfigText(f)
        #expect(installedConfig == original + "wpf_version=1.0\r\n")
        _ = try f.advertiseSandbox(version: "2.0", editor: "sandbox-v2")
        _ = try await libraryCollect(await f.library.updateSandbox(game))
        #expect(try await f.library.sandboxState(game) == .installed(version: "2.0"))
        #expect(try f.fs.readFile(at: sandboxEditorPath, maxBytes: 100) == Data("sandbox-v2".utf8))
        let updatedConfig = try sandboxConfigText(f)
        #expect(updatedConfig == original + "wpf_version=2.0\r\n")
        _ = try await libraryCollect(await f.library.removeSandbox(game))
        #expect(try await f.store.load(game.id)?.sandbox == nil)
        #expect(try f.fs.itemType(at: SafeRelativePath("BeyondAssets")) == nil)
        #expect(try f.fs.itemType(at: SafeRelativePath("beyond_pkg_version")) == nil)
        let removedConfig = try sandboxConfigText(f)
        #expect(removedConfig == original)
        #expect(try await f.store.load(game.id)?.installed?.tag == "1.0")
        try f.assertFiles(1)
    }

    @Test(arguments: ["size", "md5", "partial"])
    func badPackageCannotPublishAndNextAttemptRestartsCleanly(fault: String) async throws {
        let f = try LibraryFixture(); try f.advertise(1); try await f.installGame()
        _ = try f.advertiseSandbox(fault: fault)
        let before = try await f.store.load(game.id)
        await #expect(throws: LauncherError.self) { _ = try await libraryCollect(await f.library.installSandbox(game)) }
        #expect(try await f.store.load(game.id) == before)
        #expect(try f.fs.itemType(at: SafeRelativePath("BeyondAssets")) == nil)
        #expect(try f.fs.itemType(at: SafeRelativePath("beyond_pkg_version")) == nil)
        #expect(try f.fs.itemType(at: SafeRelativePath("config.ini")) == nil)
        _ = try f.advertiseSandbox()
        _ = try await libraryCollect(await f.library.installSandbox(game))
        #expect(try await f.library.sandboxState(game) == .installed(version: "1.0"))
        #expect(f.cdn.requestLog.filter { $0.path == "sandbox/package.zip" }.allSatisfy { $0.rangeFrom == nil })
        #expect(try f.fs.itemType(at: SafeRelativePath("config.ini")) == nil)
    }

    @Test(arguments: [false, true])
    func existingListOptsInWithKnownOrUnknownVersion(hasVersion: Bool) async throws {
        let f = try LibraryFixture(); try f.advertise(1); try f.seedExisting()
        _ = try await libraryCollect(await f.library.adopt(game, folder: f.install, voices: ["en-us"]))
        #expect(try await f.store.load(game.id)?.ownership == .adopted)
        let package = try f.advertiseSandbox(version: "2.0")
        try f.fs.writeAtomically(Data("old".utf8), to: sandboxEditorPath)
        try f.fs.writeAtomically(Data(), to: SafeRelativePath("beyond_pkg_version"))
        if hasVersion { try f.fs.writeAtomically(Data("[General]\nwpf_version=1.0\nother=preserve\n".utf8), to: SafeRelativePath("config.ini")) }
        #expect(try await f.library.sandboxState(game) == .outdated(installed: hasVersion ? "1.0" : nil, available: "2.0", size: package.size))
        #expect(!f.cdn.requestLog.contains { $0.path == "sandbox/package.zip" })
        _ = try await libraryCollect(await f.library.updateSandbox(game))
        #expect(try await f.library.sandboxState(game) == .installed(version: "2.0"))
    }

    @Test(arguments: [false, true])
    func completedGameUpdateChainsSandboxAndRetainsGameSuccessOnSandboxFailure(fails: Bool) async throws {
        let f = try LibraryFixture(); try f.advertise(1); try await f.installGame()
        _ = try f.advertiseSandbox(); _ = try await libraryCollect(await f.library.installSandbox(game))
        try f.advertise(2); _ = try f.advertiseSandbox(version: "2.0", editor: "sandbox-v2", fault: fails ? "md5" : nil)
        let events = try await libraryCollect(await f.library.update(game, approved: true))
        #expect(events.contains(.sandboxPhase(.downloading)))
        #expect(events.last == .phase(.completed))
        #expect(events.contains { if case .sandboxFailed = $0 { true } else { false } } == fails)
        #expect(!events.contains { if case .failed = $0 { true } else { false } })
        #expect(try await f.store.load(game.id)?.installed?.tag == "2.0")
        #expect(try await f.store.load(game.id)?.pending == nil)
        #expect(try await f.store.load(game.id)?.sandbox?.version == (fails ? "1.0" : "2.0"))
        #expect(try f.fs.readFile(at: sandboxEditorPath, maxBytes: 100) == Data((fails ? "sandbox-v1" : "sandbox-v2").utf8))
        try f.assertFiles(2)
    }

    @Test func quickVerifyChecksSizesWhileFullVerifyRepairsSameSizeCorruption() async throws {
        let f = try LibraryFixture(); try f.advertise(1); try await f.installGame()
        _ = try f.advertiseSandbox(); _ = try await libraryCollect(await f.library.installSandbox(game))
        let corrupt = Data(repeating: 88, count: "sandbox-v1".utf8.count)
        try f.fs.writeAtomically(corrupt, to: sandboxEditorPath)
        let initialDownloads = f.cdn.requestLog.filter { $0.path == "sandbox/package.zip" }.count
        let quick = try await libraryCollect(await f.library.verify(game, mode: .quick))
        #expect(quick.last == .phase(.completed))
        #expect(f.cdn.requestLog.filter { $0.path == "sandbox/package.zip" }.count == initialDownloads)
        #expect(try f.fs.readFile(at: sandboxEditorPath, maxBytes: 100) == corrupt)
        let full = try await libraryCollect(await f.library.verify(game, mode: .full))
        #expect(full.contains(.sandboxPhase(.downloading)))
        #expect(full.last == .phase(.completed))
        #expect(try f.fs.readFile(at: sandboxEditorPath, maxBytes: 100) == Data("sandbox-v1".utf8))
        #expect(f.cdn.requestLog.filter { $0.path == "sandbox/package.zip" }.count == initialDownloads + 1)
    }

    @Test(arguments: ["BeyondAssets", "BeyondAssets/BeyondAssistEditor/BeyondEditor.exe", "beyond_pkg_version", "BEYONDASSETS/anything", "BEYOND_PKG_VERSION"])
    func gamePlansCannotWriteOrDeleteSandboxPaths(path: String) async throws {
        let f = try LibraryFixture(); try f.advertise(1); try await f.installGame()
        _ = try f.advertiseSandbox(); _ = try await libraryCollect(await f.library.installSandbox(game))
        let record = try #require(try await f.store.load(game.id)), installed = try #require(record.installed)
        let files = try libraryStateFiles(at: f.install), metadata = try libraryStateFiles(at: f.paths.games)
        let protected = try SafeRelativePath(path)
        let runner = OperationRunner(store: f.store,
            fetcher: ChunkFetcher(http: f.cdn, retry: RetryPolicy(maxAttempts: 1), sleeper: InstantSleeper()), disk: f.disk, log: nil)
        for deletion in [true, false] {
            let plan = InstallPlan(id: try SafeIdentifier(deletion ? "sandbox-delete" : "sandbox-write"), objects: [:],
                files: deletion ? [] : [FileTask(path: protected, size: 0, digest: md5Library(Data()), extents: [])],
                deletions: deletion ? [protected] : [])
            await #expect(throws: LauncherError.self) {
                _ = try await libraryCollect(await runner.start(game.id, record: record, plan: plan, kind: .update,
                    target: installed, approved: true, managedPaths: []))
            }
        }
        #expect(try await f.store.load(game.id) == record)
        #expect(try libraryStateFiles(at: f.install) == files)
        #expect(try libraryStateFiles(at: f.paths.games) == metadata)
    }

    @Test(arguments: ["game.dll", "BEYOND_PKG_VERSION", "../other"])
    func rejectsUnsupportedListBeforeDetectionOrMutation(name: String) async throws {
        let f = try LibraryFixture(); try f.advertise(1); try await f.installGame()
        let canonical = try SafeRelativePath("beyond_pkg_version")
        try f.fs.writeAtomically(Data("unowned".utf8), to: canonical)
        _ = try f.advertiseSandbox(listName: name)
        let before = try libraryStateFiles(at: f.install)
        #expect(try await f.library.sandboxState(game) == nil)
        await #expect(throws: LauncherError.self) { _ = try await libraryCollect(await f.library.installSandbox(game)) }
        await #expect(throws: LauncherError.self) { _ = try await libraryCollect(await f.library.removeSandbox(game)) }
        _ = try await libraryCollect(await f.library.verify(game, mode: .full))
        #expect(try await f.store.load(game.id)?.sandbox == nil)
        #expect(try libraryStateFiles(at: f.install) == before)
        #expect(!f.cdn.requestLog.contains { $0.path == "sandbox/package.zip" })
    }

    @Test func canonicalListOwnedByGameIsNotDetectedOrAdmitted() async throws {
        let f = try LibraryFixture(); try f.advertise(1); try await f.installGame()
        let record = try #require(try await f.store.load(game.id)), target = try #require(record.installed)
        let list = try SafeRelativePath("beyond_pkg_version")
        try await f.store.prepareManagedPaths([list], target: target, record: record, for: game.id)
        try f.fs.writeAtomically(Data("game-owned".utf8), to: list)
        _ = try f.advertiseSandbox()
        #expect(try await f.library.sandboxState(game) == nil)
        await #expect(throws: LauncherError.self) { _ = try await libraryCollect(await f.library.installSandbox(game)) }
        await #expect(throws: LauncherError.self) { _ = try await libraryCollect(await f.library.removeSandbox(game)) }
        #expect(try await f.store.load(game.id)?.sandbox == nil)
        #expect(try f.fs.readFile(at: list, maxBytes: 64) == Data("game-owned".utf8))
    }

    @Test func legacyCustomListDoesNotClaimOrReserveGameFiles() async throws {
        let f = try LibraryFixture(); try f.advertise(1); try await f.installGame()
        let original = try #require(try await f.store.load(game.id))
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(original)) as? [String: Any])
        object["sandboxListPath"] = "game.dll"
        object["sandbox"] = ["version": "1.0", "listPath": "game.dll"]
        let record = try JSONDecoder().decode(GameRecord.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(record.sandbox == nil)
        #expect(record.sandboxListPath == nil)
    }

    @Test(arguments: ["offline", "package", "list", "editor", "both"])
    func durableSandboxRemainsRemovableWithoutAnOffer(withdrawn: String) async throws {
        let f = try LibraryFixture(); try f.advertise(1); try await f.installGame()
        _ = try f.advertiseSandbox()
        _ = try await libraryCollect(await f.library.installSandbox(game))
        let offline = MockCDN(), cold = f.restarted(http: offline)
        if withdrawn == "offline" {
            #expect(try await cold.sandboxState(game) == .installed(version: "1.0"))
        } else {
            if withdrawn == "package" {
                f.cdn.serve("hyp/hyp-connect/api/getWPFPackages", data: try jsonData(["wpf_packages": []]))
            } else {
                var config: [String: Any] = ["game": ["id": game.gameID, "biz": game.biz],
                    "installation_dir": "TestGame", "exe_file_name": game.executableName]
                if withdrawn == "list" { config["wpf_exe_dir"] = sandboxEditorPath.description }
                if withdrawn == "editor" { config["wpf_pkg_version_dir"] = SandboxFiles.defaultList.description }
                f.cdn.serve("hyp/hyp-connect/api/getGameConfigs", data: try jsonData(["launch_configs": [config]]))
            }
            let start = f.cdn.requestLog.count
            #expect(try await f.restarted().sandboxState(game) == .installed(version: "1.0"))
            if withdrawn != "package" {
                #expect(!f.cdn.requestLog.dropFirst(start).contains { $0.path.hasSuffix("getWPFPackages") })
            }
        }
        let count = offline.requestLog.count
        #expect(try await libraryCollect(await cold.removeSandbox(game)).last == .phase(.completed))
        #expect(offline.requestLog.count == count)
        #expect(try await f.store.load(game.id)?.sandbox == nil)
        #expect(try f.fs.itemType(at: SandboxFiles.defaultList) == nil)
    }

    @Test func quickVerifyRepairsMissingSandboxFile() async throws {
        let f = try LibraryFixture(); try f.advertise(1); try await f.installGame()
        _ = try f.advertiseSandbox(); _ = try await libraryCollect(await f.library.installSandbox(game))
        try f.fs.removeFile(at: sandboxEditorPath)
        let events = try await libraryCollect(await f.library.verify(game, mode: .quick))
        #expect(events.contains(.sandboxPhase(.downloading)))
        #expect(events.last == .phase(.completed))
        #expect(try f.fs.readFile(at: sandboxEditorPath, maxBytes: 100) == Data("sandbox-v1".utf8))
    }

    @Test(arguments: SandboxPublishPoint.allCases)
    func interruptedRemovalRollsBackBeforeSwapAndCompletesAfterSwap(point: SandboxPublishPoint) async throws {
        let f = try LibraryFixture(); try f.advertise(1); try await f.installGame()
        _ = try f.advertiseSandbox(); _ = try await libraryCollect(await f.library.installSandbox(game))
        try f.fs.writeAtomically(Data("[General]\nwpf_version=1.0\nother=keep\n".utf8), to: SafeRelativePath("config.ini"))
        let before = try #require(try await f.store.load(game.id))
        let originalList = try f.fs.readFile(at: SafeRelativePath("beyond_pkg_version"), maxBytes: 4096)
        let stage = try SafeRelativePath(".macgacha-staging/sandbox-removal-crash")
        try f.fs.createDirectoryDurably(at: stage)
        let publisher = SandboxPublisher(store: f.store, hooks: SandboxPublishHooks { reached in
            if reached == point { throw LauncherError.io("synthetic sandbox removal interruption") }
        })
        await #expect(throws: LauncherError.io("synthetic sandbox removal interruption")) {
            try await publisher.publish(game: game.id, record: before, stage: stage, installation: nil)
        }
        let recovered = f.restarted()
        await recovered.start()
        let committed = [.swapped, .recordSaved, .cleaned, .beforeCleanupRemoval].contains(point)
        #expect(try await f.store.load(game.id)?.sandbox?.version == (committed ? nil : "1.0"))
        #expect(try f.fs.itemType(at: SafeRelativePath("BeyondAssets")) == (committed ? nil : .directory))
        #expect(try f.fs.itemType(at: SafeRelativePath("beyond_pkg_version")) == (committed ? nil : .regularFile))
        if !committed {
            #expect(try f.fs.readFile(at: sandboxEditorPath, maxBytes: 100) == Data("sandbox-v1".utf8))
            #expect(try f.fs.readFile(at: SafeRelativePath("beyond_pkg_version"), maxBytes: 4096) == originalList)
        }
        let config = try sandboxConfigText(f)
        #expect(config == (committed ? "[General]\nother=keep\n" : "[General]\nwpf_version=1.0\nother=keep\n"))
        #expect(try await f.store.readState(SandboxPublisher.journalName, for: game.id, maxBytes: 65536) == nil)
        #expect(try f.fs.itemType(at: stage) == nil)
        try f.assertFiles(1)
    }

    @Test(arguments: ["install", "update", "remove", "uninstall"])
    func overlapIsRejectedBeforeSandboxMutation(action: String) async throws {
        let f = try LibraryFixture(); try f.advertise(1); try f.seedExisting()
        _ = try await libraryCollect(await f.library.adopt(game, folder: f.install, voices: ["en-us"]))
        try f.fs.writeAtomically(Data("user=keep\n".utf8), to: SafeRelativePath("config.ini"))
        _ = try f.advertiseSandbox()
        if action != "install" { _ = try await libraryCollect(await f.library.installSandbox(game)) }
        _ = try f.advertiseSandbox(version: "2.0")
        let record = try #require(try await f.store.load(game.id))
        let other = try #require(GameDefinition.all.first { $0.id != game.id })
        try await f.store.save(record, for: other.id)
        let before = try libraryStateFiles(at: f.install), requests = f.cdn.requestLog.count
        await #expect(throws: LauncherError.self) {
            if action == "uninstall" { try await f.library.uninstall(game) }
            else { _ = try await libraryCollect(await sandboxOperation(f.library, action: action)) }
        }
        #expect(try await f.store.load(game.id) == record)
        #expect(try libraryStateFiles(at: f.install) == before)
        #expect(f.cdn.requestLog.count == requests)
    }

    @Test func interruptedAdoptedUninstallResumesAfterFolderWasRemoved() async throws {
        let f = try LibraryFixture(); try f.advertise(1); try f.seedExisting()
        _ = try await libraryCollect(await f.library.adopt(game, folder: f.install, voices: ["en-us"]))
        var record = try #require(try await f.store.load(game.id))
        record.uninstalling = true
        try await f.store.save(record, for: game.id)
        try f.fs.pinRoot().removePinnedRoot(onlyIfEmpty: false)
        let offline = MockCDN()
        try await f.restarted(http: offline).uninstall(game)
        #expect(try await f.store.load(game.id) == nil)
        #expect(offline.requestLog.isEmpty)
    }

    @Test func adoptedUninstallRemovesManagedSandboxAndPreservesForeignFiles() async throws {
        let f = try LibraryFixture(); try f.advertise(1); try f.seedExisting()
        _ = try await libraryCollect(await f.library.adopt(game, folder: f.install, voices: ["en-us"]))
        let config = "[General]\ngame_version=1.0\nother=keep\n"
        try f.fs.writeAtomically(Data(config.utf8), to: SafeRelativePath("config.ini"))
        try f.fs.writeAtomically(Data("foreign".utf8), to: SafeRelativePath("user-file.txt"))
        _ = try f.advertiseSandbox()
        _ = try await libraryCollect(await f.library.installSandbox(game))
        try await f.library.uninstall(game)
        #expect(try await f.store.load(game.id) == nil)
        #expect(try f.fs.itemType(at: SafeRelativePath("BeyondAssets")) == nil)
        #expect(try f.fs.itemType(at: SafeRelativePath("beyond_pkg_version")) == nil)
        #expect(try f.fs.readFile(at: SafeRelativePath("user-file.txt"), maxBytes: 100) == Data("foreign".utf8))
        let remainingConfig = try sandboxConfigText(f)
        #expect(remainingConfig == config)
        #expect(try f.fs.itemType(at: SafeRelativePath("GenshinImpact.exe")) == nil)
    }

    @Test(arguments: ["sandbox", "list-only", "manifest-owned"])
    func legacyAdoptedUninstallDetectsSandboxOffline(files: String) async throws {
        let f = try LibraryFixture(); try f.advertise(1); try f.seedExisting()
        _ = try await libraryCollect(await f.library.adopt(game, folder: f.install, voices: ["en-us"]))
        let record = try #require(try await f.store.load(game.id))
        try #require(record.sandbox == nil && record.sandboxListPath == nil)

        let list = SandboxFiles.defaultList, editor = Data("sandbox".utf8), foreign = Data("foreign".utf8)
        let listData = try JSONSerialization.data(withJSONObject: [
            "remoteName": sandboxEditorPath.description, "md5": md5Library(editor).hex, "fileSize": editor.count,
        ])
        try f.fs.writeAtomically(listData, to: list)
        if files != "list-only" { try f.fs.writeAtomically(editor, to: sandboxEditorPath) }
        if files == "manifest-owned" {
            let build = try #require(record.installed)
            let paths = try await f.store.managedPaths(for: game.id, record: record)
            try await f.store.prepareManagedPaths(paths.union([list]), target: build, record: record, for: game.id)
        }
        let userFile = try SafeRelativePath("user-file.txt")
        try f.fs.writeAtomically(foreign, to: userFile)

        let offline = MockCDN()
        try await f.restarted(http: offline).uninstall(game)

        #expect(offline.requestLog.isEmpty)
        #expect(try await f.store.load(game.id) == nil)
        #expect(try f.fs.readFile(at: userFile, maxBytes: 100) == foreign)
        if files == "list-only" {
            #expect(try f.fs.readFile(at: list, maxBytes: 4096) == listData)
        } else {
            #expect(try f.fs.itemType(at: list) == nil)
        }
        if files == "manifest-owned" {
            #expect(try f.fs.readFile(at: sandboxEditorPath, maxBytes: 100) == editor)
        } else {
            #expect(try f.fs.itemType(at: SandboxFiles.assets) == nil)
        }
    }

    @Test(arguments: ["manifest-owned", "manifest-owned-configured", "unowned"])
    func pausedAdoptUninstallPreservesFilesDuringSandboxCleanup(listOwnership: String) async throws {
        let f = try LibraryFixture(); try f.advertise(1); try f.seedExisting()
        for try await event in await f.library.adopt(game, folder: f.install, voices: ["en-us"]) {
            if event == .phase(.checkingSpace) { break }
        }
        var record = try #require(try await f.store.load(game.id))
        let pending = try #require(record.pending)
        try #require(pending.kind == .adopt && record.installed == nil && record.sandbox == nil && record.sandboxListPath == nil)

        let list = SandboxFiles.defaultList, userFile = try SafeRelativePath("BeyondAssets/user-file.txt")
        let listData = Data("canonical list".utf8), userData = Data("user data".utf8)
        try f.fs.writeAtomically(listData, to: list)
        try f.fs.writeAtomically(userData, to: userFile)
        let manifestOwned = listOwnership != "unowned"
        if manifestOwned {
            let paths = try await f.store.managedPaths(for: game.id, record: record)
            try await f.store.prepareManagedPaths(paths.union([list]), target: pending.target, record: record, for: game.id)
        }
        if listOwnership == "manifest-owned-configured" {
            record.sandboxListPath = list
            try await f.store.save(record, for: game.id)
        }

        let offline = MockCDN(), library = f.restarted(http: offline)
        let afterSandboxCleanup = try await library.removeSandboxForUninstall(game, record: record, in: f.fs.pinRoot())
        #expect(afterSandboxCleanup == record)
        #expect((try? f.fs.readFile(at: list, maxBytes: 100)) == listData)
        #expect((try? f.fs.readFile(at: userFile, maxBytes: 100)) == userData)

        try await library.uninstall(game)
        #expect(try await f.store.load(game.id) == nil)
        #expect(try f.fs.readFile(at: userFile, maxBytes: 100) == userData)
        #expect(try f.fs.itemType(at: list) == (manifestOwned ? nil : .regularFile))
        #expect(offline.requestLog.isEmpty)
    }

    @Test(arguments: [false, true])
    func movingGameRetainsSandboxFilesAndVersion(crossVolume: Bool) async throws {
        let f = try LibraryFixture(); try f.advertise(1); try await f.installGame()
        _ = try f.advertiseSandbox()
        _ = try await libraryCollect(await f.library.installSandbox(game))
        let original = try #require(try await f.store.load(game.id))
        let list = try f.fs.readFile(at: SafeRelativePath("beyond_pkg_version"), maxBytes: 4096)
        let parent = f.base.appendingPathComponent("Destination")
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        let mover = GameMover(paths: f.paths, store: f.store, disk: f.disk, sameVolume: { _, _ in !crossVolume })
        try await mover.move(game, to: parent)
        let moved = try #require(try await f.store.load(game.id))
        let destination = parent.appendingPathComponent(game.defaultInstallDirectoryName)
        #expect(moved.installPath == destination)
        #expect(moved.sandbox == original.sandbox)
        #expect(!FileManager.default.fileExists(atPath: f.install.path))
        let fs = try ContainedFileSystem(root: destination)
        #expect(try fs.readFile(at: sandboxEditorPath, maxBytes: 100) == Data("sandbox-v1".utf8))
        #expect(try fs.readFile(at: SafeRelativePath("beyond_pkg_version"), maxBytes: 4096) == list)
        #expect(try await f.library.sandboxState(game) == .installed(version: "1.0"))
        _ = try await libraryCollect(await f.library.removeSandbox(game))
        #expect(try fs.itemType(at: SafeRelativePath("BeyondAssets")) == nil)
        #expect(try fs.itemType(at: SafeRelativePath("beyond_pkg_version")) == nil)
        #expect(try fs.readFile(at: SafeRelativePath("GenshinImpact.exe"), maxBytes: 100) == Data("commonv1!!!".utf8))
    }

    @Test(arguments: ["install", "update", "remove", "automatic"])
    func sessionLeaseAndExternalGuardBlockSandboxBeforeMutation(action: String) async throws {
        let f = try LibraryFixture(); try f.advertise(1); try await f.installGame()
        _ = try f.advertiseSandbox(); _ = try await libraryCollect(await f.library.installSandbox(game))
        let before = try await f.store.load(game.id)
        let installed = try libraryStateFiles(at: f.install)
        let state = try libraryStateFiles(at: f.paths.games)
        do {
            let lease = try await f.store.acquireOperationLease()
            defer { withExtendedLifetime(lease) {} }
            await #expect(throws: LauncherError.self) { _ = try await libraryCollect(await sandboxOperation(f.library, action: action)) }
        }
        do {
            let lock = try InstallLock(fs: ContainedFileSystem(root: f.paths.games), path: SafeRelativePath("\(game.id)/.session.lock"))
            defer { withExtendedLifetime(lock) {} }
            await #expect(throws: LauncherError.self) { _ = try await libraryCollect(await sandboxOperation(f.library, action: action)) }
        }
        let blocker = LibraryOperationGuard(blocked: game.id)
        let library = f.restarted(operationGuard: blocker)
        await #expect(throws: LauncherError.busy("guard denied operation")) { _ = try await libraryCollect(await sandboxOperation(library, action: action)) }
        #expect(blocker.calls.withLock { $0 } == [game.id])
        #expect(try await f.store.load(game.id) == before)
        #expect(try libraryStateFiles(at: f.install) == installed)
        #expect(try libraryStateFiles(at: f.paths.games) == state)
    }

    @Test(arguments: ["install", "update", "remove", "automatic"])
    func unresolvedLaunchJournalAndUnavailableLocationBlockSandbox(action: String) async throws {
        let f = try LibraryFixture(); try f.advertise(1); try await f.installGame()
        _ = try f.advertiseSandbox(); _ = try await libraryCollect(await f.library.installSandbox(game))
        let before = try await f.store.load(game.id)
        let installed = try libraryStateFiles(at: f.install)
        let probe = LibraryLocationProbe(); probe.available.withLock { $0 = false }
        let absentVolume = f.restarted(locationProbe: probe)
        await #expect(throws: LauncherError.installVolumeUnavailable) { _ = try await libraryCollect(await sandboxOperation(absentVolume, action: action)) }
        let metadata = try ContainedFileSystem(root: f.paths.games)
        try metadata.writeAtomically(Data("unfinished launch".utf8), to: SafeRelativePath("\(game.id)/launch-session.json"))
        let state = try libraryStateFiles(at: f.paths.games)
        await #expect(throws: LauncherError.self) { _ = try await libraryCollect(await sandboxOperation(f.library, action: action)) }
        #expect(try await f.store.load(game.id) == before)
        #expect(try libraryStateFiles(at: f.install) == installed)
        #expect(try libraryStateFiles(at: f.paths.games) == state)
    }
}

private struct SandboxRetirementFileOps: FileOps {
    let cancelled: Bool
    private let system = SystemFileOps()

    func write(_ fd: Int32, bytes: UnsafeRawBufferPointer) throws -> Int { try system.write(fd, bytes: bytes) }
    func synchronize(_ fd: Int32, durable: Bool) throws { try system.synchronize(fd, durable: durable) }
    func rename(from source: String, in sourceDirectory: Int32, to destination: String, in destinationDirectory: Int32, exclusive: Bool) throws {
        try system.rename(from: source, in: sourceDirectory, to: destination, in: destinationDirectory, exclusive: exclusive)
        if source == "BeyondAssets", destination == "retired" {
            if cancelled { withUnsafeCurrentTask { $0?.cancel() } }
            else { throw LauncherError.io("Synthetic failure after sandbox retirement") }
        }
    }
    func swap(from source: String, in sourceDirectory: Int32, to destination: String, in destinationDirectory: Int32) throws {
        try system.swap(from: source, in: sourceDirectory, to: destination, in: destinationDirectory)
    }
    func unlink(_ name: String, in directory: Int32, isDirectory: Bool) throws {
        try system.unlink(name, in: directory, isDirectory: isDirectory)
    }
}

private let sandboxEditorPath = try! SafeRelativePath("BeyondAssets/BeyondAssistEditor/BeyondEditor.exe")
private func sandboxConfigText(_ fixture: borrowing LibraryFixture) throws -> String {
    String(decoding: try fixture.fs.readFile(at: SafeRelativePath("config.ini"), maxBytes: 1024), as: UTF8.self)
}
private func sandboxOperation(_ library: GameLibrary, action: String) async -> AsyncThrowingStream<OperationEvent, any Error> {
    switch action {
    case "install": await library.installSandbox(game)
    case "update": await library.updateSandbox(game)
    case "automatic": await library.automaticallyUpdateSandbox(game, expectedVersion: "2.0")
    default: await library.removeSandbox(game)
    }
}
private extension LibraryFixture {
    @discardableResult
    func advertiseSandbox(version: String = "1.0", editor: String = "sandbox-v1", fault: String? = nil, listName: String = "beyond_pkg_version") throws -> SandboxPackage {
        let body = Data(editor.utf8)
        var list = try JSONSerialization.data(withJSONObject: ["remoteName": sandboxEditorPath.description, "md5": md5Library(body).hex, "fileSize": body.count], options: [.sortedKeys])
        list.append(10)
        let archive = sandboxStoredZIP([(sandboxEditorPath.description, body), (listName, list)])
        let digest = fault == "md5" ? try Digest(algorithm: .md5, hex: String(repeating: "0", count: 32)) : md5Library(archive)
        let package = try SandboxPackage(version: version, url: URL(string: "https://autopatchhk.yuanshen.com/sandbox/package.zip")!, md5: digest,
            size: Int64(archive.count) + (fault == "size" ? 1 : 0))
        cdn.serve("sandbox/package.zip", data: archive)
        if fault == "partial" { cdn.enqueueFault("sandbox/package.zip", .dropAfter(bytes: 20)) }
        cdn.serve("hyp/hyp-connect/api/getWPFPackages", data: try jsonData(["wpf_packages": [["game": ["id": game.gameID, "biz": game.biz],
            "wpf_package": ["version": version, "url": package.url.absoluteString, "md5": package.md5.hex, "size": String(package.size)]]]]))
        cdn.serve("hyp/hyp-connect/api/getGameConfigs", data: try jsonData(["launch_configs": [["game": ["id": game.gameID, "biz": game.biz],
            "installation_dir": "TestGame", "exe_file_name": "GenshinImpact.exe", "enable_ldiff": false,
            "wpf_exe_dir": sandboxEditorPath.description, "wpf_pkg_version_dir": listName]]]))
        return package
    }
}

/// Minimal stored ZIP writer: synthetic fixtures only, with checked CRC32 and Unix regular-file metadata.
private func sandboxStoredZIP(_ entries: [(String, Data)]) -> Data {
    var result = Data(), directory = Data()
    func append(_ value: UInt32, bytes: Int, to data: inout Data) {
        for shift in 0..<bytes { data.append(UInt8(truncatingIfNeeded: value >> (shift * 8))) }
    }
    func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = .max
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = (crc >> 1) ^ (crc & 1 == 0 ? 0 : 0xedb88320) }
        }
        return ~crc
    }
    for (name, body) in entries {
        let path = Data(name.utf8), offset = UInt32(result.count), crc = crc32(body)
        append(0x04034b50, bytes: 4, to: &result)
        for value: UInt32 in [20, 0, 0, 0, 0] { append(value, bytes: 2, to: &result) }
        for value in [crc, UInt32(body.count), UInt32(body.count)] { append(value, bytes: 4, to: &result) }
        append(UInt32(path.count), bytes: 2, to: &result); append(0, bytes: 2, to: &result)
        result.append(path); result.append(body)
        append(0x02014b50, bytes: 4, to: &directory)
        for value: UInt32 in [0x0314, 20, 0, 0, 0, 0] { append(value, bytes: 2, to: &directory) }
        for value in [crc, UInt32(body.count), UInt32(body.count)] { append(value, bytes: 4, to: &directory) }
        for value in [UInt32(path.count), 0, 0, 0, 0] { append(value, bytes: 2, to: &directory) }
        append(UInt32(0o100644) << 16, bytes: 4, to: &directory); append(offset, bytes: 4, to: &directory)
        directory.append(path)
    }
    let offset = UInt32(result.count)
    result.append(directory)
    append(0x06054b50, bytes: 4, to: &result)
    for value: UInt32 in [0, 0, UInt32(entries.count), UInt32(entries.count)] { append(value, bytes: 2, to: &result) }
    append(UInt32(directory.count), bytes: 4, to: &result); append(offset, bytes: 4, to: &result); append(0, bytes: 2, to: &result)
    return result
}
