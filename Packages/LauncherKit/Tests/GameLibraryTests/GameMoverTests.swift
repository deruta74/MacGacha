// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Darwin
import Foundation
import Synchronization
import Testing
import LauncherCore
@testable import DownloadEngine
import Sophon
import TestSupport
@testable import GameLibrary

@Suite(.serialized, .timeLimit(.minutes(1))) struct GameMoverTests {
    @Test(arguments: [MoveSyncBoundary.sourceParent, .destinationParent], [MoveDurabilityTrigger.rollbackRename, .forwardRename])
    func retriedSameVolumeRollbackSyncsBothParentsBeforeRetiringJournal(boundary: MoveSyncBoundary, trigger: MoveDurabilityTrigger) async throws {
        let temp = try TempDir(), f = try MoveFixture(root: temp.url)
        try await f.save()
        let ops = MoveDurabilityOps(fixture: f, trigger: trigger, boundary: boundary)
        let store = GameRecordStore(directory: f.paths.games, fileOps: ops)
        let mover = GameMover(paths: f.paths, store: store, disk: MoveDisk(), fileOps: ops,
            checkpoint: { if trigger == .rollbackRename && $0 == .published { throw LauncherError.cancelled } })
        await #expect(throws: (any Error).self) { try await mover.move(f.game, to: f.destination) }
        #expect(ops.didTrigger)
        #expect(FileManager.default.fileExists(atPath: f.source.path))
        #expect(!FileManager.default.fileExists(atPath: f.final.path))
        #expect(try await f.store.readState("move-journal.json", for: f.game.id, maxBytes: 65536) != nil)
        await #expect(throws: (any Error).self) { try await mover.recover(f.game.id) }
        #expect(try await f.store.readState("move-journal.json", for: f.game.id, maxBytes: 65536) != nil)
        ops.allowSyncs()
        try await mover.recover(f.game.id)
        let events = ops.events
        let retired = try #require(events.firstIndex(of: "retire"))
        #expect(try #require(events.firstIndex(of: "sync:sourceParent")) < retired)
        #expect(try #require(events.firstIndex(of: "sync:destinationParent")) < retired)
        #expect(try await f.store.load(f.game.id)?.installPath == f.source)
        #expect(try await f.store.readState("move-journal.json", for: f.game.id, maxBytes: 65536) == nil)
    }

    @Test(arguments: [MoveDurabilityTrigger.stagingRemoved, .sourceRemoved])
    func missingCleanupTreeStillRequiresParentSyncBeforeJournalRetirement(trigger: MoveDurabilityTrigger) async throws {
        let temp = try TempDir(), f = try MoveFixture(root: temp.url)
        try await f.save()
        let rollback = trigger == .stagingRemoved
        let boundary: MoveSyncBoundary = rollback ? .destinationParent : .sourceParent
        let ops = MoveDurabilityOps(fixture: f, trigger: trigger, boundary: boundary)
        let store = GameRecordStore(directory: f.paths.games, fileOps: ops)
        let mover = GameMover(paths: f.paths, store: store, disk: MoveDisk(), fileOps: ops,
            sameVolume: { _, _ in false }, checkpoint: { if rollback && $0 == .verified { throw LauncherError.cancelled } })
        await #expect(throws: (any Error).self) { try await mover.move(f.game, to: f.destination) }
        #expect(ops.didTrigger)
        #expect(!FileManager.default.fileExists(atPath: rollback ? f.staging.path : f.source.path))
        #expect(try await f.store.readState("move-journal.json", for: f.game.id, maxBytes: 65536) != nil)
        await #expect(throws: (any Error).self) { try await mover.recover(f.game.id) }
        #expect(try await f.store.readState("move-journal.json", for: f.game.id, maxBytes: 65536) != nil)
        ops.allowSyncs()
        try await mover.recover(f.game.id)
        let events = ops.events, retired = try #require(events.firstIndex(of: "retire"))
        #expect(try #require(events.firstIndex(of: "sync:sourceParent")) < retired)
        #expect(try #require(events.firstIndex(of: "sync:destinationParent")) < retired)
        #expect(try await f.store.load(f.game.id)?.installPath == (rollback ? f.source : f.final))
        #expect(try await f.store.readState("move-journal.json", for: f.game.id, maxBytes: 65536) == nil)
    }

    @Test func retryOfUncertainJournalRemovalSyncsEvenWhenJournalIsAbsent() async throws {
        let temp = try TempDir(), f = try MoveFixture(root: temp.url)
        try await f.save()
        let ops = MoveDurabilityOps(fixture: f, trigger: .journalRemoved, boundary: .recordParent)
        let store = GameRecordStore(directory: f.paths.games, fileOps: ops)
        let mover = GameMover(paths: f.paths, store: store, disk: MoveDisk(), fileOps: ops)
        await #expect(throws: (any Error).self) { try await mover.move(f.game, to: f.destination) }
        #expect(ops.didTrigger)
        #expect(try await f.store.readState("move-journal.json", for: f.game.id, maxBytes: 65536) == nil)
        await #expect(throws: (any Error).self) { try await mover.recover(f.game.id) }
        ops.allowSyncs()
        try await mover.recover(f.game.id)
        #expect(ops.events.contains("sync:recordParent"))
        #expect(try await f.store.load(f.game.id)?.installPath == f.final)
    }

    @Test func uncertainRecordSwitchIsDurableBeforeOldCopyRemoval() async throws {
        let temp = try TempDir(), f = try MoveFixture(root: temp.url)
        try await f.save()
        let ops = MoveDurabilityOps(fixture: f, trigger: .recordRenamed, boundary: nil)
        let store = GameRecordStore(directory: f.paths.games, fileOps: ops)
        let mover = GameMover(paths: f.paths, store: store, disk: MoveDisk(), fileOps: ops, sameVolume: { _, _ in false })
        await #expect(throws: (any Error).self) { try await mover.move(f.game, to: f.destination) }
        let events = ops.events
        let removed = try #require(events.firstIndex(of: "removeSource"))
        #expect(try #require(events.firstIndex(of: "sync:recordParent")) < removed)
        #expect(try await f.store.load(f.game.id)?.installPath == f.final)
        #expect(!FileManager.default.fileExists(atPath: f.source.path))
    }

    @Test(arguments: [false, true])
    func ejectDuringCopyRollsBackAfterReconnectAndAllowsFreshMove(sourceEjected: Bool) async throws {
        let temp = try TempDir(), f = try MoveFixture(root: temp.url)
        try await f.save()
        let original = try #require(await f.store.load(f.game.id))
        try Data("second file".utf8).write(to: f.source.appendingPathComponent("second.bin"))
        let probe = MoveDriveProbe(), ejected = sourceEjected ? f.source : f.final
        let mover = GameMover(paths: f.paths, store: f.store, disk: MoveDisk(), locationProbe: probe,
            sameVolume: { _, _ in false })
        await #expect(throws: LauncherError.installVolumeUnavailable) {
            try await mover.move(f.game, to: f.destination) { event in
                if case .progress(_, _, let copied, _) = event, copied > 0 {
                    probe.unavailable.withLock { $0 = ejected }
                }
            }
        }
        #expect(try await f.store.load(f.game.id) == original)
        #expect(FileManager.default.fileExists(atPath: f.staging.path))
        probe.unavailable.withLock { $0 = nil }
        let cdn = MockCDN(), fetcher = ChunkFetcher(http: cdn, retry: RetryPolicy(), sleeper: ContinuousSleeper())
        let library = GameLibrary(paths: f.paths, api: DeliveryAPI(http: cdn),
            runner: OperationRunner(store: f.store, fetcher: fetcher, disk: MoveDisk(), log: nil),
            store: f.store, disk: MoveDisk(), log: nil, locationProbe: probe)
        #expect(await library.recoverPendingMoves() == [f.game.id])
        #expect(try await f.store.load(f.game.id) == original)
        #expect(try await library.locationStatus(f.game) == .installed(tag: "1.0"))
        #expect(try await f.store.loadPlan(for: f.game.id) == nil)
        #expect(try await f.store.readState("move-journal.json", for: f.game.id, maxBytes: 65536) == nil)
        #expect(!FileManager.default.fileExists(atPath: f.staging.path))
        #expect(!FileManager.default.fileExists(atPath: f.final.path))
        #expect(try Data(contentsOf: f.source.appendingPathComponent("second.bin")) == Data("second file".utf8))
        try await f.mover(crossVolume: true).move(f.game, to: f.destination)
        #expect(try await f.store.load(f.game.id)?.installPath == f.final)
        #expect(!FileManager.default.fileExists(atPath: f.source.path))
        #expect(cdn.requestLog.isEmpty)
    }

    @Test func libraryMoveStreamPreservesPhaseOrder() async throws {
        let temp = try TempDir(), f = try MoveFixture(root: temp.url)
        try await f.save()
        let cdn = MockCDN(), fetcher = ChunkFetcher(http: cdn, retry: RetryPolicy(), sleeper: ContinuousSleeper())
        let library = GameLibrary(paths: f.paths, api: DeliveryAPI(http: cdn),
            runner: OperationRunner(store: f.store, fetcher: fetcher, disk: MoveDisk(), log: nil),
            store: f.store, disk: MoveDisk(), log: nil)
        var phases: [OperationPhase] = []
        for try await event in await library.move(f.game, to: f.destination) {
            if case .phase(let phase) = event { phases.append(phase) }
        }
        #expect(phases == [.verifying, .committing, .completed])
        #expect(cdn.requestLog.isEmpty)
    }

    @Test func deferredRecoveryRetriesAfterVolumesBecomeAvailable() async throws {
        let temp = try TempDir(), f = try MoveFixture(root: temp.url)
        try await f.save()
        let probe = MoveLocationProbe()
        let mover = GameMover(paths: f.paths, store: f.store, disk: MoveDisk(), locationProbe: probe,
            sameVolume: { _, _ in false }, checkpoint: { if $0 == .verified { probe.available.withLock { $0 = false } } })
        await #expect(throws: LauncherError.installVolumeUnavailable) { try await mover.move(f.game, to: f.destination) }
        let cdn = MockCDN(), fetcher = ChunkFetcher(http: cdn, retry: RetryPolicy(), sleeper: ContinuousSleeper())
        let library = GameLibrary(paths: f.paths, api: DeliveryAPI(http: cdn),
            runner: OperationRunner(store: f.store, fetcher: fetcher, disk: MoveDisk(), log: nil),
            store: f.store, disk: MoveDisk(), log: nil, locationProbe: probe)
        await library.start() // Startup occurs while destination is still absent.
        probe.available.withLock { $0 = true }
        #expect(await library.recoverPendingMoves() == [f.game.id])
        #expect(try await f.store.load(f.game.id)?.installPath == f.source)
        #expect(try await f.store.readState("move-journal.json", for: f.game.id, maxBytes: 65536) == nil)
        try LaunchMutationBarrier.requireNoMove(paths: f.paths, game: f.game.id)
    }

    @Test func missingDestinationVolumeRetainsJournalUntilRemount() async throws {
        let temp = try TempDir(), f = try MoveFixture(root: temp.url)
        try await f.save()
        let probe = MoveLocationProbe()
        let mover = GameMover(paths: f.paths, store: f.store, disk: MoveDisk(), locationProbe: probe,
            sameVolume: { _, _ in false }, checkpoint: { point in
                if point == .verified { probe.available.withLock { $0 = false } }
            })
        await #expect(throws: LauncherError.installVolumeUnavailable) { try await mover.move(f.game, to: f.destination) }
        #expect(try await f.store.load(f.game.id)?.installPath == f.source)
        #expect(FileManager.default.fileExists(atPath: f.source.path))
        #expect(try await f.store.readState("move-journal.json", for: f.game.id, maxBytes: 65536) != nil)
        probe.available.withLock { $0 = true }
        try await f.mover(crossVolume: true).recover(f.game.id)
        #expect(!FileManager.default.fileExists(atPath: f.staging.path))
    }

    @Test func refusedSpaceAndExistingSessionNeverStartCopy() async throws {
        let temp = try TempDir(), f = try MoveFixture(root: temp.url)
        try await f.save()
        let mover = GameMover(paths: f.paths, store: f.store, disk: EmptyMoveDisk(), sameVolume: { _, _ in false })
        await #expect(throws: (any Error).self) { try await mover.move(f.game, to: f.destination) }
        #expect(!FileManager.default.fileExists(atPath: f.staging.path))
        let fs = try ContainedFileSystem(root: f.paths.root)
        let lock = try InstallLock(fs: fs, path: SafeRelativePath("Games/\(f.game.id)/.session.lock"))
        await #expect(throws: (any Error).self) { try await f.mover(crossVolume: false).move(f.game, to: f.destination) }
        withExtendedLifetime(lock) {}
        #expect(try await f.store.load(f.game.id)?.installPath == f.source)
    }

    @Test(arguments: [false, true]) func readonlyDirectoriesArePreservedOrRemovedOnlyWhenOwned(cancel: Bool) async throws {
        let temp = try TempDir(), f = try MoveFixture(root: temp.url)
        try await f.save()
        let directory = f.source.appendingPathComponent("readonly")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("nested".utf8).write(to: directory.appendingPathComponent("file"))
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
        let mover = f.mover(crossVolume: true, checkpoint: { if cancel && $0 == .verified { throw LauncherError.cancelled } })
        if cancel {
            await #expect(throws: LauncherError.cancelled) { try await mover.move(f.game, to: f.destination) }
            #expect(!FileManager.default.fileExists(atPath: f.staging.path))
            let attributes = try FileManager.default.attributesOfItem(atPath: directory.path)
            #expect(attributes[.posixPermissions] as? Int == 0o555)
            // Restore only the test source so TempDir can retire the fixture.
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        } else {
            try await mover.move(f.game, to: f.destination)
            #expect(!FileManager.default.fileExists(atPath: f.source.path))
            let target = f.final.appendingPathComponent("readonly")
            let attributes = try FileManager.default.attributesOfItem(atPath: target.path)
            #expect(attributes[.posixPermissions] as? Int == 0o555)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.path)
        }
        #expect(try await f.store.readState("move-journal.json", for: f.game.id, maxBytes: 65536) == nil)
    }

    @Test func readonlyFilesRetainPermissionsAfterCopy() async throws {
        let temp = try TempDir(), f = try MoveFixture(root: temp.url)
        try await f.save()
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: f.source.appendingPathComponent("game.bin").path)
        try await f.mover(crossVolume: true).move(f.game, to: f.destination)
        let attributes = try FileManager.default.attributesOfItem(atPath: f.final.appendingPathComponent("game.bin").path)
        #expect(attributes[.posixPermissions] as? Int == 0o444)
    }

    @Test func copiedContentMismatchRollsBackWithoutChangingSource() async throws {
        let temp = try TempDir(), f = try MoveFixture(root: temp.url)
        try await f.save()
        let mover = GameMover(paths: f.paths, store: f.store, disk: MoveDisk(), fileOps: CorruptMoveCopy(),
            sameVolume: { _, _ in false })
        await #expect(throws: (any Error).self) { try await mover.move(f.game, to: f.destination) }
        #expect(try Data(contentsOf: f.source.appendingPathComponent("game.bin")) == Data("game bytes".utf8))
        #expect(!FileManager.default.fileExists(atPath: f.final.path))
        #expect(!FileManager.default.fileExists(atPath: f.staging.path))
        #expect(try await f.store.load(f.game.id)?.installPath == f.source)
    }

    @Test func sameVolumePerformsExactlyOneExclusiveFolderRename() async throws {
        let temp = try TempDir(), f = try MoveFixture(root: temp.url)
        try await f.save()
        let ops = MoveRenameObserver()
        try await GameMover(paths: f.paths, store: f.store, disk: EmptyMoveDisk(), fileOps: ops).move(f.game, to: f.destination)
        #expect(ops.renames.withLock { $0 } == [true])
        #expect(try await f.store.load(f.game.id)?.installPath == f.final)
    }

    @Test func interruptedStagingIdentityWriteRemovesOnlyTheEmptyClaim() async throws {
        let temp = try TempDir(), f = try MoveFixture(root: temp.url)
        try await f.save()
        let ops = MoveStagingJournalFault()
        let mover = GameMover(paths: f.paths, store: GameRecordStore(directory: f.paths.games, fileOps: ops),
            disk: MoveDisk(), sameVolume: { _, _ in false })
        await #expect(throws: (any Error).self) { try await mover.move(f.game, to: f.destination) }
        #expect(!FileManager.default.fileExists(atPath: f.staging.path))
        #expect(try await f.store.load(f.game.id)?.installPath == f.source)
    }

    @Test func uncertainRecordWriteUsesDurableAuthorityBeforeCleanup() async throws {
        let temp = try TempDir(), f = try MoveFixture(root: temp.url)
        try await f.save()
        let ops = MoveRecordFault()
        let mover = GameMover(paths: f.paths, store: GameRecordStore(directory: f.paths.games, fileOps: ops), disk: MoveDisk(),
            sameVolume: { _, _ in false }, checkpoint: { if $0 == .published { ops.armed.withLock { $0 = true } } })
        await #expect(throws: (any Error).self) { try await mover.move(f.game, to: f.destination) }
        #expect(try await f.store.load(f.game.id)?.installPath == f.final)
        #expect(!FileManager.default.fileExists(atPath: f.source.path))
        #expect(try Data(contentsOf: f.final.appendingPathComponent("game.bin")) == Data("game bytes".utf8))
    }

    @Test(arguments: [false, true], [false, true])
    func retiresInvalidCacheBeforeInspectingMoveTree(crossVolume: Bool, interrupted: Bool) async throws {
        let temp = try TempDir(), f = try MoveFixture(root: temp.url)
        try await f.save()
        let source = try ContainedFileSystem(root: f.source), cache = try PreDownloadStore(fs: source)
        let plan = try cachePlan(fs: source, chunk: true)
        try cache.replace(plan)
        let object = try #require(plan.containers.values.first).object
        if interrupted {
            try source.removeFile(at: PreDownloadStore.statePath)
            // An interrupted deletion may leave even an unsafe link. Scanning it
            // as game content would reject the move before recovery could run.
            let marker = temp.url.appendingPathComponent("outside")
            try Data("keep".utf8).write(to: marker)
            try FileManager.default.createSymbolicLink(at: f.source.appendingPathComponent(".macgacha-predownload/objects/old"),
                withDestinationURL: marker)
        } else {
            try source.createDirectory(at: cache.transferPart(object))
        }
        try await f.mover(crossVolume: crossVolume).move(f.game, to: f.destination)
        let target = try ContainedFileSystem(root: f.final)
        #expect(try target.itemType(at: PreDownloadStore.directory) == nil)
        #expect(try target.readFile(at: SafeRelativePath("game.bin"), maxBytes: 16) == Data("game bytes".utf8))
        if interrupted { #expect(try Data(contentsOf: temp.url.appendingPathComponent("outside")) == Data("keep".utf8)) }
    }

    @Test(arguments: [false, true], [false, true]) func predownloadRemainsLoadableAndResumable(crossVolume: Bool, chunk: Bool) async throws {
        let temp = try TempDir(), f = try MoveFixture(root: temp.url)
        try await f.save()
        let source = try ContainedFileSystem(root: f.source), cache = try PreDownloadStore(fs: source)
        let plan = try cachePlan(fs: source, chunk: chunk), object = try #require(plan.containers.values.first).object
        let payload = chunk ? rawZstd(Data("cache".utf8)) : Data("cache".utf8)
        var saved = try cache.replace(plan)
        try source.writeAtomically(payload, to: cache.part(object))
        saved.verified = [object.id]
        try cache.save(saved)
        // Replacement can be interrupted after publication, leaving objects
        // outside the saved plan (and therefore outside its entry budget).
        let orphan = try SafeRelativePath(".macgacha-predownload/objects/superseded.part")
        try source.writeAtomically(Data([1]), to: orphan)
        try await f.mover(crossVolume: crossVolume).move(f.game, to: f.destination)
        let target = try ContainedFileSystem(root: f.final), movedCache = try PreDownloadStore(fs: target)
        #expect(try target.size(at: orphan) == nil)
        let state = try #require(try movedCache.load())
        #expect(state.plan.installation == (try target.rootIdentity()))
        #expect(state.verified == saved.verified && !state.completed)
        #expect(state.plan.containers == saved.plan.containers)
        #expect(try target.readFile(at: movedCache.part(object), maxBytes: payload.count) == payload)
        // Resume uses the same saved descriptor and retains verified parts.
        let resumed = try movedCache.replace(state.plan)
        #expect(resumed.verified == state.verified)
        let cdn = MockCDN(), fetcher = ChunkFetcher(http: cdn, retry: RetryPolicy(), sleeper: ContinuousSleeper())
        let library = GameLibrary(paths: f.paths, api: DeliveryAPI(http: cdn),
            runner: OperationRunner(store: f.store, fetcher: fetcher, disk: MoveDisk(), log: nil),
            store: f.store, disk: MoveDisk(), log: nil)
        var completed = false
        for try await event in await library.resumePreDownload(f.game) {
            if event == .phase(.completed) { completed = true }
        }
        #expect(completed)
        #expect(cdn.requestLog.isEmpty)
        #expect(try movedCache.load()?.completed == true)
    }

    @Test func preservesFileAndDirectoryAttributesAndCopiesHardlinksIndependently() async throws {
        let temp = try TempDir(), f = try MoveFixture(root: temp.url)
        try await f.save()
        let file = f.source.appendingPathComponent("game.bin"), directory = f.source.appendingPathComponent("data")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.linkItem(at: file, to: f.source.appendingPathComponent("hard.bin"))
        try FileManager.default.createSymbolicLink(atPath: f.source.appendingPathComponent("relative").path, withDestinationPath: "game.bin")
        let date = Date(timeIntervalSince1970: 1234567890)
        for item in [file, directory, f.source] {
            try FileManager.default.setAttributes([.modificationDate: date, .posixPermissions: 0o751], ofItemAtPath: item.path)
            #expect(setxattr(item.path, "user.move-test", "value", 5, 0, 0) == 0)
        }
        try await f.mover(crossVolume: true).move(f.game, to: f.destination)
        for item in [f.final.appendingPathComponent("game.bin"), f.final.appendingPathComponent("data"), f.final] {
            let attributes = try FileManager.default.attributesOfItem(atPath: item.path)
            #expect(attributes[.posixPermissions] as? Int == 0o751)
            #expect(attributes[.modificationDate] as? Date == date)
            var value = [UInt8](repeating: 0, count: 5)
            #expect(getxattr(item.path, "user.move-test", &value, 5, 0, 0) == 5)
            #expect(value == Array("value".utf8))
        }
        let fs = try ContainedFileSystem(root: f.final)
        #expect(try fs.regularFileIdentity(at: SafeRelativePath("game.bin")) != fs.regularFileIdentity(at: SafeRelativePath("hard.bin")))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: f.final.appendingPathComponent("relative").path) == "game.bin")
    }

    @Test(arguments: [false, true], GameMoveCheckpoint.allCases)
    func processDeathRecoversOneAuthoritativeCopy(crossVolume: Bool, point: GameMoveCheckpoint) async throws {
        let temp = try TempDir(), f = try MoveFixture(root: temp.url)
        try await f.save()
        let harness = Bundle(for: MoveBundleToken.self).bundleURL.deletingLastPathComponent().appendingPathComponent("CrashHarness")
        let result = try await SystemProcessRunner().run(harness,
            arguments: ["move-game", temp.url.path, point.rawValue, crossVolume ? "cross" : "same"],
            environment: [:], currentDirectory: nil, timeout: .seconds(20), timeoutWait: { try await Task.sleep(for: $0) })
        #expect(result.exitCode == 137, "\(String(decoding: result.stderr, as: UTF8.self))")
        let cdn = MockCDN(), fetcher = ChunkFetcher(http: cdn, retry: RetryPolicy(), sleeper: ContinuousSleeper())
        let library = GameLibrary(paths: f.paths, api: DeliveryAPI(http: cdn),
            runner: OperationRunner(store: f.store, fetcher: fetcher, disk: MoveDisk(), log: nil),
            store: f.store, disk: MoveDisk(), log: nil)
        await library.start()
        #expect(cdn.requestLog.isEmpty)
        let switched = [.switched, .cleaned].contains(point)
        #expect(try await f.store.load(f.game.id)?.installPath == (switched ? f.final : f.source))
        #expect(FileManager.default.fileExists(atPath: f.source.path) != switched)
        #expect(FileManager.default.fileExists(atPath: f.final.path) == switched)
        #expect(!FileManager.default.fileExists(atPath: f.staging.path))
    }

    @Test(arguments: [false, true]) func movesWithoutChangingOwnershipOrBuild(crossVolume: Bool) async throws {
        let temp = try TempDir(), f = try MoveFixture(root: temp.url)
        try await f.save()
        let original = try #require(await f.store.load(f.game.id))
        try await f.mover(crossVolume: crossVolume).move(f.game, to: f.destination)
        let result = try #require(await f.store.load(f.game.id))
        #expect(result.installPath == f.final)
        #expect(result.ownership == original.ownership && result.installed == original.installed)
        #expect(!FileManager.default.fileExists(atPath: f.source.path))
        #expect(try Data(contentsOf: f.final.appendingPathComponent("game.bin")) == Data("game bytes".utf8))
        #expect(crossVolume ? result.installIdentity != original.installIdentity : result.installIdentity == original.installIdentity)
        #expect(try await f.store.readState("move-journal.json", for: f.game.id, maxBytes: 65536) == nil)
    }

    @Test(arguments: ["empty", "emptyNote", "copy", "entry", "intent", "unreadable", "link"])
    func onlyRecoveredFilesFromEarlierSessionsBlockAMove(content: String) async throws {
        let temp = try TempDir(), f = try MoveFixture(root: temp.url)
        try await f.save()
        let fs = try ContainedFileSystem(root: f.paths.root), folder = "Games/\(f.game.id)/recovery"
        try fs.createDirectory(at: SafeRelativePath(folder))
        let note = try SafeRelativePath("\(folder)/\(UUID().uuidString).json")
        switch content {
        case "empty": break
        case "emptyNote": try fs.writeAtomically(Data(#"{"entries":[],"intents":[]}"#.utf8), to: note)
        case "copy": try fs.writeAtomically(Data("saved".utf8), to: SafeRelativePath("\(folder)/session/game.bin"))
        case "entry": try fs.writeAtomically(Data(#"{"entries":[{}]}"#.utf8), to: note)
        case "intent": try fs.writeAtomically(Data(#"{"entries":[],"intents":[{}]}"#.utf8), to: note)
        case "unreadable": try fs.writeAtomically(Data("{".utf8), to: note)
        default: try FileManager.default.createSymbolicLink(at: note.resolved(against: f.paths.root), withDestinationURL: f.source)
        }
        if content.hasPrefix("empty") {
            try await f.mover(crossVolume: true).move(f.game, to: f.destination)
            #expect(try await f.store.load(f.game.id)?.installPath == f.final)
        } else {
            await #expect(throws: LauncherError.self) { try await f.mover(crossVolume: true).move(f.game, to: f.destination) }
            #expect(try await f.store.load(f.game.id)?.installPath == f.source)
        }
    }

    @Test(arguments: ["exists", "nested", "escape", "chain", "recovery", "notice", "plan", "launch"])
    func refusesUnsafeOrBusyMoves(reason: String) async throws {
        let temp = try TempDir(), f = try MoveFixture(root: temp.url)
        try await f.save()
        var destination = f.destination
        switch reason {
        case "exists": try FileManager.default.createDirectory(at: f.final, withIntermediateDirectories: true)
        case "nested": destination = f.source
        case "escape": try FileManager.default.createSymbolicLink(atPath: f.source.appendingPathComponent("bad").path, withDestinationPath: "../outside")
        case "chain":
            try FileManager.default.createSymbolicLink(atPath: f.source.appendingPathComponent("root").path, withDestinationPath: ".")
            try FileManager.default.createSymbolicLink(atPath: f.source.appendingPathComponent("bad").path, withDestinationPath: "root/..")
        case "recovery": try FileManager.default.createDirectory(at: f.source.deletingLastPathComponent().appendingPathComponent(".macgacha-recovery/\(f.game.id)"), withIntermediateDirectories: true)
        case "notice":
            let fs = try ContainedFileSystem(root: f.paths.root)
            try fs.writeAtomically(Data("[{}]".utf8), to: SafeRelativePath("RecoveryNotices/\(f.game.id).json"))
        case "plan": try await f.store.writeState(Data("{}".utf8), named: "pending-plan.json", for: f.game.id)
        default: try await f.store.writeState(Data("{}".utf8), named: "launch-session.json", for: f.game.id)
        }
        let target = destination
        await #expect(throws: (any Error).self) { try await f.mover(crossVolume: true).move(f.game, to: target) }
        #expect(try await f.store.load(f.game.id)?.installPath == f.source)
        #expect(try Data(contentsOf: f.source.appendingPathComponent("game.bin")) == Data("game bytes".utf8))
    }

    @Test(arguments: [GameMoveCheckpoint.planned, .copying, .verified, .published, .switched, .cleaned])
    func cancellationBeforeSwitchRollsBackAndAfterSwitchFinishes(point: GameMoveCheckpoint) async throws {
        let temp = try TempDir(), f = try MoveFixture(root: temp.url)
        try await f.save()
        let entered = TestEvent(), release = TestEvent()
        let mover = f.mover(crossVolume: true, checkpoint: { checkpoint in
            if checkpoint == point { entered.signal(); try await release.wait() }
        })
        let task = Task { try await mover.move(f.game, to: f.destination) }
        try await entered.wait(); task.cancel(); release.signal()
        _ = try? await task.value
        let switched = [.switched, .cleaned].contains(point)
        #expect(try await f.store.load(f.game.id)?.installPath == (switched ? f.final : f.source))
        #expect(FileManager.default.fileExists(atPath: f.source.path) != switched)
        #expect(FileManager.default.fileExists(atPath: f.final.path) == switched)
        #expect(!FileManager.default.fileExists(atPath: f.staging.path))
    }
}

@Test(.serialized, .timeLimit(.minutes(1)), arguments: [FolderOwnership.created, .adopted])
func chunkCacheMoveReplacementAdoptionAndUninstall(ownership: FolderOwnership) async throws {
    // Cross a real 2,048-name removal batch, including the scan after the boundary.
    try await ContainedFileSystem.$listingLimitForTesting.withValue(1_024) {
        try await checkChunkCacheLifecycle(ownership: ownership, siblings: 2_049)
    }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MACGACHA_LARGE_CACHE"] == "1"),
    .serialized, .timeLimit(.minutes(6)), arguments: [FolderOwnership.created, .adopted])
func largeChunkCacheMoveReplacementAdoptionAndUninstall(ownership: FolderOwnership) async throws {
    try await checkChunkCacheLifecycle(ownership: ownership, siblings: 200_000)
}

private func checkChunkCacheLifecycle(ownership: FolderOwnership, siblings: Int) async throws {
    let temp = try TempDir(), f = try MoveFixture(root: temp.url)
    try await f.save(ownership: ownership)
    let source = try ContainedFileSystem(root: f.source), cache = try PreDownloadStore(fs: source)
    let plan = try cachePlan(fs: source, target: "1.5", chunk: true)
    let object = try #require(plan.containers.values.first).object
    let payload = rawZstd(Data("cache".utf8))
    try cache.replace(plan)
    try source.writeAtomically(payload, to: cache.part(object))
    try seedCampaignSiblings(in: PreDownloadStore.objects.resolved(against: f.source), count: siblings)
    #expect(throws: LauncherError.io("Directory entry limit exceeded")) {
        try source.contentsOfDirectory(at: PreDownloadStore.objects)
    }
    let ordinary = try SafeRelativePath("game-data")
    try source.createDirectory(at: ordinary)
    try seedCampaignSiblings(in: ordinary.resolved(against: f.source), count: siblings)
    #expect(throws: LauncherError.io("Directory entry limit exceeded")) { try source.contentsOfDirectory(at: ordinary) }
    let keep = try SafeRelativePath("unmanaged"), sentinel = Data("personal".utf8)
    try source.writeAtomically(sentinel, to: keep)

    try await f.mover(crossVolume: false).move(f.game, to: f.destination)
    let target = try ContainedFileSystem(root: f.final), moved = try PreDownloadStore(fs: target)
    let preserved = try target.regularFileIdentity(at: moved.part(object))
    let replacement = try cachePlan(fs: target, target: "2.0", chunk: true)
    try seedCampaignSiblings(in: PreDownloadStore.objects.resolved(against: f.final), count: siblings)
    try moved.replace(replacement)
    #expect(try target.contentsOfDirectory(at: PreDownloadStore.objects) == [moved.part(object)])
    #expect(try moved.load()?.verified == [object.id])

    let cdn = MockCDN(), fetcher = ChunkFetcher(http: cdn, retry: RetryPolicy(), sleeper: ContinuousSleeper())
    let runner = OperationRunner(store: f.store, fetcher: fetcher, disk: EmptyMoveDisk(), log: nil)
    let library = GameLibrary(paths: f.paths, api: DeliveryAPI(http: cdn), runner: runner,
        store: f.store, disk: EmptyMoveDisk(), log: nil)
    let record = try #require(try await f.store.load(f.game.id)), installed = try #require(record.installed)
    try await f.store.prepareManagedPaths([record.executable], target: installed, record: record, for: f.game.id)
    let extent = Extent(source: .chunk(id: object.id), fileOffset: 0, length: object.decodedSize, digest: object.decodedDigest)
    let file = FileTask(path: record.executable, size: object.decodedSize, digest: object.decodedDigest, extents: [extent])
    let release = InstallPlan(id: try SafeIdentifier("released"), objects: [object.id: object], files: [file])
    let installedTarget = InstalledBuild(tag: "2.0", buildID: "promoted", categories: [], voices: [])
    let staged = try StagingLayout(id: release.id).object(object)
    do {
        for try await event in await runner.start(f.game.id, record: record, plan: release, kind: .update,
            target: installedTarget, approved: true, managedPaths: [file.path]) {
            if event == .phase(.checkingSpace) {
                let directory = staged.resolved(against: f.final).deletingLastPathComponent()
                // Reuse the files that crossed the ordinary move-tree
                // walker to model other parts already adopted into engine staging.
                try FileManager.default.moveItem(at: ordinary.resolved(against: f.final), to: directory)
            }
        }
        Issue.record("The release should pause for insufficient space")
    } catch LauncherError.insufficientSpace(let required, let available) {
        #expect(required > 0 && available == 0)
    }
    try await library.waitUntilIdle(f.game.id)
    #expect(try await f.store.load(f.game.id)?.pending?.kind == .update)
    #expect(try target.regularFileIdentity(at: staged) == preserved)
    #expect(try target.readFile(at: staged, maxBytes: payload.count) == payload)
    #expect(try target.size(at: moved.part(object)) == nil)
    #expect(cdn.requestLog.isEmpty)

    try seedCampaignSiblings(in: PreDownloadStore.objects.resolved(against: f.final), count: siblings)
    try await library.deletePreDownload(f.game)
    #expect(try target.itemType(at: PreDownloadStore.directory) == nil)
    #expect(try target.regularFileIdentity(at: staged) == preserved)
    try await library.uninstall(f.game)
    #expect(try await f.store.load(f.game.id) == nil)
    if ownership == .adopted {
        #expect(try target.readFile(at: keep, maxBytes: sentinel.count) == sentinel)
        #expect(try target.itemType(at: record.executable) == nil)
        #expect(try target.itemType(at: SafeRelativePath(".macgacha-staging")) == nil)
    } else {
        #expect(!FileManager.default.fileExists(atPath: f.final.path))
    }
}

@Test func cachedChunkAdoptionReportsProgressAndBatchesDirectorySync() async throws {
    try await checkChunkCampaignRelease(count: 9, batchSize: 4)
}

/// Opt-in because every object goes through the release-day runner and its journal.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MACGACHA_SCALE_PREDOWNLOAD"] == "1"))
func maximumChunkCampaignCanPublishReadyAndReloadAllReceipts() async throws {
    try await checkChunkCampaignRelease(count: PreDownloadPlan.maximumChunks, batchSize: 256)
}

private func checkChunkCampaignRelease(count: Int, batchSize: Int) async throws {
    let temp = try TempDir(), f = try MoveFixture(root: temp.url, game: #require(GameDefinition.find("zzz")))
    try await f.save(ownership: .created)
    let release = try publishChunkCampaign(f, count: count)
    try await f.mover(crossVolume: false).move(f.game, to: f.destination)
    let fs = try ContainedFileSystem(root: f.final)
    let record = try #require(try await f.store.load(f.game.id)), installed = try #require(record.installed)
    try await f.store.prepareManagedPaths([record.executable], target: installed, record: record, for: f.game.id)

    let cdn = MockCDN(), fetcher = ChunkFetcher(http: cdn, retry: RetryPolicy(), sleeper: ContinuousSleeper())
    let ops = CampaignFileOps()
    let runner = OperationRunner(store: f.store, fetcher: fetcher, disk: EmptyMoveDisk(), log: nil, fileOps: ops,
        pipeline: PipelineConfiguration(prefetchObjects: batchSize))
    let library = GameLibrary(paths: f.paths, api: DeliveryAPI(http: cdn), runner: runner,
        store: f.store, disk: EmptyMoveDisk(), log: nil)
    let hashes = Mutex([String: Int]())
    let future = InstalledBuild(tag: "2.0", buildID: "released", categories: [], voices: [])
    var progress: [Int64] = []
    do {
        try await OperationWork.$objectHashObserver.withValue({ id in hashes.withLock { $0[id, default: 0] += 1 } }) {
            for try await event in await runner.start(f.game.id, record: record, plan: release, kind: .update,
                target: future, approved: true, managedPaths: [record.executable]) {
                if case .progress(let credited, _, _, _) = event { progress.append(credited) }
            }
        }
        Issue.record("The release should pause for insufficient space")
    } catch LauncherError.insufficientSpace(let required, let available) {
        #expect(required > 0 && available == 0)
    }
    try await library.waitUntilIdle(f.game.id)
    let batches = (count + batchSize - 1) / batchSize
    let total = release.objects.values.reduce(Int64(0)) { $0 + $1.transferSize }
    #expect(progress.contains { $0 > 0 && $0 < total })
    #expect(progress.last == total)
    #expect(ops.payloadSyncs.withLock { $0 } == 0)
    #expect(ops.directorySyncs.withLock { $0 } <= batches)
    #expect(hashes.withLock { $0.count } == count)
    let verifiedExactlyOnce = hashes.withLock { counts in release.objects.keys.allSatisfy { counts[$0] == 1 } }
    #expect(verifiedExactlyOnce)
    #expect(cdn.requestLog.isEmpty)
    #expect(try await f.store.load(f.game.id)?.pending?.kind == .update)
    #expect(try fs.contentsOfDirectory(at: PreDownloadStore.objects).isEmpty)
    // Replay the persisted journal to ensure the same 200,000 objects were
    // credited to staging, including IDs at the end of the release plan.
    let journal = try SafeRelativePath(".macgacha-staging/\(release.id)/journal.jsonl")
    let replay = try OperationJournal.replay(fs: fs, path: journal)
    #expect(replay.verifiedObjects == Set(release.objects.keys))
    let sample = try #require(release.objects.values.first)
    let staged = try StagingLayout(id: release.id).object(sample)
    #expect(try fs.size(at: staged) == sample.transferSize)
    try await library.deletePreDownload(f.game)
    #expect(try fs.itemType(at: PreDownloadStore.directory) == nil)
    #expect(try fs.size(at: staged) == sample.transferSize)
    try await library.uninstall(f.game)
    #expect(try await f.store.load(f.game.id) == nil)
    #expect(!FileManager.default.fileExists(atPath: f.final.path))
}

private func publishChunkCampaign(_ fixture: MoveFixture, count: Int) throws -> InstallPlan {
    let fs = try ContainedFileSystem(root: fixture.source), cache = try PreDownloadStore(fs: fs)
    let bytes = Data("cache".utf8), payload = rawZstd(bytes), md5 = cacheDigest(bytes)
    var descriptors: [String: PreDownloadContainer] = [:], extents: [Extent] = []
    var wholeFile = StreamingHasher(.md5)
    for index in 0..<count {
        let id = md5.hex + "-" + String(format: "%016x", index)
        let url = try #require(URL(string: "https://cdn.hoyoverse.com/chunks/" + id))
        let object = ChunkObject(id: id, urls: [url], transferSize: Int64(payload.count),
            decodedSize: Int64(bytes.count), decodedDigest: md5, codec: .zstd)
        descriptors[id] = PreDownloadContainer(rawID: id, object: object)
        extents.append(Extent(source: .chunk(id: id), fileOffset: Int64(index * bytes.count),
            length: Int64(bytes.count), digest: md5))
        wholeFile.update(bytes)
    }
    let category = PreDownloadCategory(id: "base", matchingField: "game", containers: Array(descriptors.keys))
    let identity = try fs.rootIdentity()
    func plan(_ target: String) throws -> PreDownloadPlan {
        try PreDownloadPlan(edition: fixture.game.id, region: .global, installation: identity, sourceTag: "1.0",
            targetTag: target, buildID: "future", patchID: nil, kind: .chunks, categories: [category], voices: [], containers: descriptors)
    }
    var state = try PreDownloadState(plan: plan("1.5"))
    try cache.save(state)
    let initialSize = try #require(try fs.size(at: PreDownloadStore.statePath))
    if count == PreDownloadPlan.maximumChunks { #expect(initialSize > 64 << 20) }
    let fd = open(PreDownloadStore.objects.resolved(against: fixture.source).path, O_RDONLY | O_DIRECTORY)
    try #require(fd >= 0)
    defer { close(fd) }
    for entry in descriptors.values {
        let name = try cache.part(entry.object).components.last!
        let child = openat(fd, name, O_CREAT | O_EXCL | O_WRONLY, 0o600)
        guard child >= 0 else { throw POSIXError(.EIO) }
        let count = payload.withUnsafeBytes { Darwin.write(child, $0.baseAddress, $0.count) }
        close(child)
        guard count == payload.count else { throw POSIXError(.EIO) }
    }
    state.verified = Set(descriptors.keys)
    state.completed = true
    try cache.save(state)
    let finalSize = try #require(try fs.size(at: PreDownloadStore.statePath))
    #expect(finalSize <= initialSize)
    let obsolete = try SafeRelativePath(".macgacha-predownload/objects/discarded.part")
    try fs.writeAtomically(payload, to: obsolete)
    let replaced = try cache.replace(plan("2.0"))
    #expect(replaced.completed && replaced.verified.count == count)
    #expect(try fs.size(at: obsolete) == nil)
    let file = FileTask(path: try SafeRelativePath("game.bin"), size: Int64(extents.count * bytes.count),
        digest: wholeFile.finalize(), extents: extents)
    return InstallPlan(id: try SafeIdentifier("released"), objects: descriptors.mapValues(\.object), files: [file])
}

private final class CampaignFileOps: FileOps {
    let moving = Mutex(false)
    let payloadSyncs = Mutex(0)
    let directorySyncs = Mutex(0)
    let base = SystemFileOps()
    func write(_ fd: Int32, bytes: UnsafeRawBufferPointer) throws -> Int { try base.write(fd, bytes: bytes) }
    func synchronize(_ fd: Int32, durable: Bool) throws {
        if moving.withLock({ $0 }) {
            var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard fcntl(fd, F_GETPATH, &path) == 0 else { throw POSIXError(.EIO) }
            let name = path.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
            if name.hasSuffix("/objects") { directorySyncs.withLock { $0 += 1 } }
            if name.hasSuffix(".part") { payloadSyncs.withLock { $0 += 1 } }
        }
        try base.synchronize(fd, durable: durable)
    }
    func rename(from source: String, in src: Int32, to destination: String, in dst: Int32, exclusive: Bool) throws {
        if source.hasSuffix(".verified") && destination.hasSuffix(".part") { moving.withLock { $0 = true } }
        try base.rename(from: source, in: src, to: destination, in: dst, exclusive: exclusive)
    }
    func unlink(_ name: String, in dir: Int32, isDirectory: Bool) throws { try base.unlink(name, in: dir, isDirectory: isDirectory) }
}

private func seedCampaignSiblings(in directory: URL, count: Int) throws {
    let fd = open(directory.path, O_RDONLY | O_DIRECTORY)
    try #require(fd >= 0)
    defer { close(fd) }
    for index in 0..<count {
        let child = openat(fd, "\(index).part", O_CREAT | O_EXCL | O_WRONLY, 0o600)
        guard child >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        close(child)
    }
}

private struct MoveFixture: Sendable {
    let root: URL, source: URL, destination: URL, paths: AppPaths, store: GameRecordStore
    let game: GameDefinition
    var final: URL { destination.appendingPathComponent(game.defaultInstallDirectoryName) }
    var staging: URL { destination.appendingPathComponent(".macgacha-moving-\(game.id)") }
    init(root: URL, game: GameDefinition = GameDefinition.all[0]) throws {
        self.game = game; self.root = root; paths = AppPaths(root: root.appendingPathComponent("app"))
        source = root.appendingPathComponent("old/Game"); destination = root.appendingPathComponent("new")
        store = GameRecordStore(directory: paths.games)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try Data("game bytes".utf8).write(to: source.appendingPathComponent("game.bin"))
    }
    func save(ownership: FolderOwnership = .adopted) async throws {
        let identity = try ContainedFileSystem(root: source).rootIdentity()
        try await store.save(GameRecord(installPath: source, ownership: ownership, executable: SafeRelativePath("game.bin"),
            installed: InstalledBuild(tag: "1.0", buildID: "build", categories: [], voices: []), installIdentity: identity), for: game.id)
    }
    func mover(crossVolume: Bool, checkpoint: @escaping @Sendable (GameMoveCheckpoint) async throws -> Void = { _ in }) -> GameMover {
        GameMover(paths: paths, store: store, disk: MoveDisk(), sameVolume: { _, _ in !crossVolume }, checkpoint: checkpoint)
    }
}
private struct MoveDisk: DiskSpaceProbe { func availableBytes(at url: URL) throws -> Int64 { .max } }

private final class MoveBundleToken: NSObject {}

private final class MoveLocationProbe: GameLocationProbing {
    let available = Mutex(true)
    func requireAvailable(at root: URL) throws {
        if !available.withLock({ $0 }) { throw LauncherError.installVolumeUnavailable }
    }
}
private struct EmptyMoveDisk: DiskSpaceProbe { func availableBytes(at url: URL) throws -> Int64 { 0 } }
private final class MoveRecordFault: FileOps {
    let armed = Mutex(false)
    let base = SystemFileOps()
    func write(_ fd: Int32, bytes: UnsafeRawBufferPointer) throws -> Int { try base.write(fd, bytes: bytes) }
    func synchronize(_ fd: Int32, durable: Bool) throws { try base.synchronize(fd, durable: durable) }
    func rename(from source: String, in src: Int32, to destination: String, in dst: Int32, exclusive: Bool) throws {
        try base.rename(from: source, in: src, to: destination, in: dst, exclusive: exclusive)
        if destination == "record.json", armed.withLock({ value in let result = value; value = false; return result }) {
            throw LauncherError.io("Injected uncertain record write")
        }
    }
    func unlink(_ name: String, in dir: Int32, isDirectory: Bool) throws { try base.unlink(name, in: dir, isDirectory: isDirectory) }
}

private final class MoveStagingJournalFault: FileOps {
    let writes = Mutex(0)
    let base = SystemFileOps()
    func write(_ fd: Int32, bytes: UnsafeRawBufferPointer) throws -> Int { try base.write(fd, bytes: bytes) }
    func synchronize(_ fd: Int32, durable: Bool) throws { try base.synchronize(fd, durable: durable) }
    func rename(from source: String, in src: Int32, to destination: String, in dst: Int32, exclusive: Bool) throws {
        if destination == "move-journal.json", writes.withLock({ $0 += 1; return $0 }) == 3 {
            throw LauncherError.io("Injected staging identity write failure")
        }
        try base.rename(from: source, in: src, to: destination, in: dst, exclusive: exclusive)
    }
    func unlink(_ name: String, in dir: Int32, isDirectory: Bool) throws { try base.unlink(name, in: dir, isDirectory: isDirectory) }
}

private final class CorruptMoveCopy: FileOps {
    let base = SystemFileOps()
    func write(_ fd: Int32, bytes: UnsafeRawBufferPointer) throws -> Int { try base.write(fd, bytes: bytes) }
    func synchronize(_ fd: Int32, durable: Bool) throws {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        if fcntl(fd, F_GETPATH, &path) == 0 {
            let text = path.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
            if text.contains(".macgacha-moving-"), text.hasSuffix("/game.bin") {
                var byte: UInt8 = 0x42
                #expect(pwrite(fd, &byte, 1, 0) == 1)
            }
        }
        try base.synchronize(fd, durable: durable)
    }
    func rename(from source: String, in src: Int32, to destination: String, in dst: Int32, exclusive: Bool) throws {
        try base.rename(from: source, in: src, to: destination, in: dst, exclusive: exclusive)
    }
    func unlink(_ name: String, in dir: Int32, isDirectory: Bool) throws { try base.unlink(name, in: dir, isDirectory: isDirectory) }
}
private final class MoveRenameObserver: FileOps {
    let base = SystemFileOps()
    let renames = Mutex<[Bool]>([])
    func write(_ fd: Int32, bytes: UnsafeRawBufferPointer) throws -> Int { try base.write(fd, bytes: bytes) }
    func synchronize(_ fd: Int32, durable: Bool) throws { try base.synchronize(fd, durable: durable) }
    func rename(from source: String, in src: Int32, to destination: String, in dst: Int32, exclusive: Bool) throws {
        if source == "Game" { renames.withLock { $0.append(exclusive) } }
        try base.rename(from: source, in: src, to: destination, in: dst, exclusive: exclusive)
    }
    func unlink(_ name: String, in dir: Int32, isDirectory: Bool) throws { try base.unlink(name, in: dir, isDirectory: isDirectory) }
}

private final class MoveDriveProbe: GameLocationProbing {
    let unavailable = Mutex<URL?>(nil)
    func requireAvailable(at root: URL) throws {
        if unavailable.withLock({ $0?.standardizedFileURL.path == root.standardizedFileURL.path }) {
            throw LauncherError.installVolumeUnavailable
        }
    }
}

enum MoveSyncBoundary: String, Sendable { case sourceParent, destinationParent, recordParent }
enum MoveDurabilityTrigger: Sendable { case rollbackRename, forwardRename, stagingRemoved, sourceRemoved, journalRemoved, recordRenamed }
private final class MoveDurabilityOps: FileOps {
    private struct State {
        var triggered = false
        var failing = true
        var events: [String] = []
    }
    private let state = Mutex(State())
    private let trigger: MoveDurabilityTrigger
    private let boundary: MoveSyncBoundary?
    private let directories: [String: MoveSyncBoundary]
    private let gameName: String
    private let base = SystemFileOps()

    init(fixture: MoveFixture, trigger: MoveDurabilityTrigger, boundary: MoveSyncBoundary?) {
        self.trigger = trigger; self.boundary = boundary
        gameName = fixture.game.defaultInstallDirectoryName
        directories = [
            fixture.source.deletingLastPathComponent().resolvingSymlinksInPath().path: .sourceParent,
            fixture.destination.resolvingSymlinksInPath().path: .destinationParent,
            fixture.paths.games.appendingPathComponent(fixture.game.id).resolvingSymlinksInPath().path: .recordParent
        ]
    }
    var didTrigger: Bool { state.withLock { $0.triggered } }
    var events: [String] { state.withLock { $0.events } }
    func allowSyncs() { state.withLock { $0.failing = false; $0.events = [] } }
    private func directoryKind(_ fd: Int32) throws -> MoveSyncBoundary? {
        var bytes = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &bytes) == 0 else { throw LauncherError.io("Missing move test descriptor") }
        let path = bytes.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        return directories[URL(fileURLWithPath: path).resolvingSymlinksInPath().path]
    }
    func write(_ fd: Int32, bytes: UnsafeRawBufferPointer) throws -> Int { try base.write(fd, bytes: bytes) }
    func synchronize(_ fd: Int32, durable: Bool) throws {
        let kind = try directoryKind(fd)
        let fail = state.withLock { state in
            guard state.triggered else { return false }
            if let kind { state.events.append("sync:" + kind.rawValue) }
            return state.failing && kind != nil && kind == boundary
        }
        if fail { throw LauncherError.io("Injected move directory synchronization failure") }
        try base.synchronize(fd, durable: durable)
    }
    func rename(from source: String, in src: Int32, to destination: String, in dst: Int32, exclusive: Bool) throws {
        try base.rename(from: source, in: src, to: destination, in: dst, exclusive: exclusive)
        if trigger == .forwardRename && source == "Game" && destination == gameName {
            state.withLock { $0.triggered = true }
        }
        if trigger == .rollbackRename && source == gameName && destination == "Game" {
            state.withLock { $0.triggered = true }
        }
        if trigger == .recordRenamed && destination == "record.json" {
            state.withLock { $0.triggered = true }
            throw LauncherError.io("Injected failure after record rename")
        }
    }
    func unlink(_ name: String, in directory: Int32, isDirectory: Bool) throws {
        let kind = try directoryKind(directory)
        try base.unlink(name, in: directory, isDirectory: isDirectory)
        state.withLock { state in
            if trigger == .stagingRemoved && name.hasPrefix(".macgacha-moving-") && isDirectory { state.triggered = true }
            if name == "Game", isDirectory, kind == .sourceParent {
                if trigger == .sourceRemoved { state.triggered = true }
                if state.triggered { state.events.append("removeSource") }
            }
            if name == "move-journal.json" {
                if trigger == .journalRemoved { state.triggered = true }
                if state.triggered { state.events.append("retire") }
            }
        }
    }
}

struct MoveUserDataTests {
    @Test(arguments: [false, true]) func preserveScreenshot(addedAfterVerification: Bool) async throws {
        let temp = try TempDir(), f = try MoveFixture(root: temp.url)
        try await f.save()
        let old = f.source.appendingPathComponent("photo.png")
        let new = f.final.appendingPathComponent("photo.png")
        let bytes = Data("synthetic photo".utf8)
        if !addedAfterVerification { try bytes.write(to: old) }
        let mover = f.mover(crossVolume: true) { point in
            if addedAfterVerification && point == .verified {
                try bytes.write(to: old)
                #expect(try Data(contentsOf: old) == bytes)
            }
        }
        try await mover.move(f.game, to: f.destination)
        let preserved = [old,new].contains { (try? Data(contentsOf: $0)) == bytes }
        #expect(preserved)
    }

    @Test(arguments: [false, true]) func sameSizeEditKeepsOriginal(editDestination: Bool) async throws {
        let temp = try TempDir(), f = try MoveFixture(root: temp.url)
        try await f.save()
        let old = f.source.appendingPathComponent("game.bin")
        let new = f.final.appendingPathComponent("game.bin")
        try await f.mover(crossVolume: true) { point in
            if point == .switched {
                let file = try FileHandle(forWritingTo: editDestination ? new : old)
                try file.write(contentsOf: Data("other data".utf8))
                try file.close()
            }
        }.move(f.game, to: f.destination)
        #expect(try Data(contentsOf: old) == Data((editDestination ? "game bytes" : "other data").utf8))
        #expect(try Data(contentsOf: new) == Data((editDestination ? "other data" : "game bytes").utf8))
        #expect(try await f.store.readState("move-journal.json", for: f.game.id, maxBytes: 65536) == nil)
    }

    @Test(arguments: [false, true]) func preservePhotoAfterInterruptedMove(newInSource: Bool) async throws {
        let temp = try TempDir(), f = try MoveFixture(root: temp.url)
        try await f.save()
        let old = f.source.appendingPathComponent("photo.png")
        let new = f.final.appendingPathComponent("photo.png")
        let bytes = Data("synthetic photo".utf8)
        if !newInSource { try bytes.write(to: old) }
        let harness = Bundle(for: MoveBundleToken.self).bundleURL.deletingLastPathComponent().appendingPathComponent("CrashHarness")
        let result = try await SystemProcessRunner().run(harness,
            arguments: ["move-game", temp.url.path, GameMoveCheckpoint.switched.rawValue, "cross"],
            environment: [:], currentDirectory: nil, timeout: .seconds(20), timeoutWait: { try await Task.sleep(for: $0) })
        try #require(result.exitCode == 137)
        if newInSource { try bytes.write(to: old) }
        else {
            try #require(try Data(contentsOf: new) == bytes)
            try FileManager.default.removeItem(at: new)
        }
        try #require(try Data(contentsOf: old) == bytes)
        try await f.mover(crossVolume: true).recover(f.game.id)
        let preserved = [old, new].contains { (try? Data(contentsOf: $0)) == bytes }
        #expect(preserved)
    }
}

extension MoveUserDataTests {
    @Test func rollbackPreservesFilesAddedToPublishedDestination() async throws {
        let temp = try TempDir(), f = try MoveFixture(root: temp.url)
        try await f.save()
        let photo = f.final.appendingPathComponent("photo.png")
        let bytes = Data("new photo".utf8)
        let mover = f.mover(crossVolume: true) { point in
            if point == .published {
                try bytes.write(to: photo)
                throw LauncherError.cancelled
            }
        }
        await #expect(throws: LauncherError.cancelled) { try await mover.move(f.game, to: f.destination) }
        #expect(try await f.store.load(f.game.id)?.installPath == f.source)
        #expect(try Data(contentsOf: photo) == bytes)
    }
}
