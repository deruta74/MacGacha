// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import Testing
import Synchronization
import LauncherCore
import RuntimeManager
import GameLibrary
import DownloadEngine
@testable import Launch

struct StorageInventoryTests {
    @Test func recordingFilesDoNotBecomeSessionLogCleanupCandidates() async throws {
        let paths = AppPaths(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: paths.root) }
        let fs = try ContainedFileSystem(root: paths.root)
        try fs.writeLaunchAtomically(Data(repeating: 2, count: 8192),
            to: SafeRelativePath("Logs/Recordings/genshin-20261223-144125/genshin-20261223-144125.log"))
        let snapshot = try await StorageInventory(paths: paths).refresh(StorageContext(region: .global))
        #expect(snapshot.candidates.isEmpty)
    }

    @Test func showsAndRemovesOnlyUnclaimedFinishedRecordings() async throws {
        let paths = AppPaths(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: paths.root) }
        let fs = try ContainedFileSystem(root: paths.root), store = RecordingStore(paths: paths)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let inventory = StorageInventory(paths: paths), context = StorageContext(region: .global)
        let candidate: StorageCleanupCandidate
        let url: URL
        var manifest = RecordingManifest(game: "genshin", startedAt: start, bootSessionUUID: UUID().uuidString,
            uptimeOffset: 0, profile: "graphics", topics: [], reducedForSpace: false)
        do {
            let (finished, lock, directory) = try store.create(game: "genshin", at: start, timeZone: .gmt)
            url = directory
            try RecordingStore.write(manifest, fs: finished)
            try finished.writeLaunchAtomically(Data(repeating: 1, count: 8192), to: RecordingStore.wine)
            #expect(try await inventory.refresh(context).candidates.isEmpty)
            manifest.endedAt = start.addingTimeInterval(60)
            manifest.stopReason = "ended"
            try RecordingStore.write(manifest, fs: finished)
            #expect(try await inventory.refresh(context).candidates.isEmpty)
            withExtendedLifetime(lock) {}
        }
        let snapshot = try await inventory.refresh(context)
        candidate = try #require(snapshot.candidates.first)
        #expect(snapshot.candidates.count == 1)
        #expect(candidate.kind == .recording && candidate.gameID == "genshin" && candidate.recordedAt == start)
        #expect(candidate.bytes >= 8192)
        #expect(snapshot.logs.bytes == (try fs.allocatedBytes(at: SafeRelativePath("Logs"), excluding: [RecordingStore.root])))
        do {
            let claim = try #require(try store.claim(url.lastPathComponent))
            #expect(try await inventory.refresh(context).candidates.isEmpty)
            await #expect(throws: (any Error).self) { try await inventory.cleanUp(candidate, context: context) }
            try claim.0.removePinnedRoot(onlyIfEmpty: false)
            withExtendedLifetime(claim.1) {}
        }
        // A stale candidate cannot delete a replacement at the same name.
        do {
            let (replacement, replacementLock, _) = try store.create(game: "genshin", at: start, timeZone: .gmt)
            try RecordingStore.write(manifest, fs: replacement)
            withExtendedLifetime(replacementLock) {}
        }
        await #expect(throws: (any Error).self) { try await inventory.cleanUp(candidate, context: context) }
        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    @Test func recordingCleanupRechecksTheJournalUnderTheFolderClaim() async throws {
        let paths = AppPaths(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: paths.root) }
        let store = RecordingStore(paths: paths), now = Date(timeIntervalSince1970: 1_800_000_000)
        let url: URL
        do {
            let (folder, lock, directory) = try store.create(game: "genshin", at: now, timeZone: .gmt)
            try RecordingStore.write(.init(game: "genshin", startedAt: now, bootSessionUUID: UUID().uuidString,
                uptimeOffset: 0, profile: "standard", topics: [], reducedForSpace: false, endedAt: now, stopReason: "ended"), fs: folder)
            url = directory
            withExtendedLifetime(lock) {}
        }
        let inventory = StorageInventory(paths: paths), context = StorageContext(region: .global)
        let candidate = try #require(try await inventory.refresh(context).candidates.first)
        let fs = try ContainedFileSystem(root: paths.root)
        let journal = try SafeRelativePath("Games/genshin/launch-session.json")
        let session = LaunchSession(sessionID: UUID(), game: "genshin", installRoot: paths.games,
            installIdentity: .init(volumeUUID: nil, device: 1, inode: 1), prefix: paths.prefixes,
            bundleID: "test", runtimeDigest: try Digest(algorithm: .sha256, hex: String(repeating: "a", count: 64)),
            wineBinary: paths.runtimes.appendingPathComponent("wine"), wineserver: paths.runtimes.appendingPathComponent("wineserver"),
            componentIDs: [], recipeVersion: 1, settings: .defaults(for: "genshin"), recording: url.lastPathComponent)
        try LaunchJournal(paths: paths).write(session)
        #expect(try await inventory.refresh(context).candidates.isEmpty)
        await #expect(throws: (any Error).self) { try await inventory.cleanUp(candidate, context: context) }
        try fs.removeFile(at: journal)
        try await inventory.cleanUp(candidate, context: context)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func yaaglCleanupIsContainedAndRevalidated() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = AppPaths(root: root), store = GameRecordStore(directory: paths.games)
        let url = root.appendingPathComponent("install")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let fs = try ContainedFileSystem(root: url)
        let build = InstalledBuild(tag: "1", buildID: "1", categories: [], voices: [])
        var record = GameRecord(installPath: url, ownership: .adopted, executable: try SafeRelativePath("game.exe"),
            installed: build, installIdentity: try fs.rootIdentity())
        try await store.save(record, for: "genshin")
        let service = StorageInventory(paths: paths), context = StorageContext(region: .global)
        let directory = try SafeRelativePath(".sophon-predownload")
        let operation = try SafeRelativePath(".sophon-operation.lock")
        let chunk = try SafeRelativePath(".sophon-predownload/chunk.bin")
        let lock = try SafeRelativePath(".sophon-predownload/chunk.lock")
        let own = try SafeRelativePath(".macgacha-predownload/file")
        let payload = Data(repeating: 7, count: 16384)
        try fs.writeAtomically(payload, to: record.executable)
        try fs.writeAtomically(payload, to: own)
        try fs.writeAtomically(Data(), to: operation)
        #expect(try await service.refresh(context).candidates.isEmpty)
        let link = directory.resolved(against: url)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: own.resolved(against: url).deletingLastPathComponent())
        #expect(try await service.refresh(context).candidates.isEmpty)
        try FileManager.default.removeItem(at: link)
        try fs.writeAtomically(payload, to: chunk)
        try fs.writeAtomically(Data(), to: lock)
        try FileManager.default.createSymbolicLink(at: link.appendingPathComponent("alias"), withDestinationURL: url)
        let snapshot = try await service.refresh(context)
        let item = try #require(snapshot.candidates.first)
        #expect(snapshot.candidates.count == 1 && item.gameID == "genshin")
        #expect(item.kind == .foreignPreDownload)
        var smb = service
        smb.keepsIdentity = { _ in false }
        #expect(try await smb.refresh(context).candidates.isEmpty)
        let journal = try SafeRelativePath("Games/genshin/launch-session.json")
        let state = try ContainedFileSystem(root: root)
        try state.writeAtomically(Data("{}".utf8), to: journal)
        #expect(try await service.refresh(context).candidates.isEmpty)
        try state.removeFile(at: journal)
        #expect(item.bytes == (try fs.reclaimableAllocatedBytes(at: [directory, operation])))
        let expected = try fs.allocatedBytes(at: nil, excluding: [directory, operation, SafeRelativePath(".macgacha-predownload")])
        #expect(snapshot.editions.first { $0.id == "genshin" }?.game == .available(expected))
        let offline = StorageInventory(paths: paths, locationProbe: UnavailableStorageVolume())
        #expect(try await offline.refresh(context).candidates.isEmpty)
        for path in [operation, lock] {
            let handle = try fs.openForReading(at: path)
            try #require(flock(handle.fileDescriptor, LOCK_EX | LOCK_NB) == 0)
            #expect(try await service.refresh(context).candidates.isEmpty)
            await #expect(throws: (any Error).self) { try await service.cleanUp(item, context: context) }
            try handle.close()
        }
        do {
            let session = try SessionLock.acquire(paths: paths, game: "genshin")
            defer { withExtendedLifetime(session) {} }
            #expect(try await service.refresh(context).candidates.isEmpty)
        }
        record.pending = try PendingOperation(kind: .update, planID: SafeIdentifier("plan"),
            planDigest: Digest(algorithm: .sha256, hex: String(repeating: "a", count: 64)), target: build)
        try await store.save(record, for: "genshin")
        #expect(try await service.refresh(context).candidates.isEmpty)
        record.pending = nil
        record.uninstalling = true
        try await store.save(record, for: "genshin")
        #expect(try await service.refresh(context).candidates.isEmpty)
        record.uninstalling = false
        try await store.save(record, for: "genshin")
        try FileManager.default.moveItem(at: link, to: url.appendingPathComponent("saved"))
        try fs.writeAtomically(payload, to: chunk)
        await #expect(throws: (any Error).self) { try await service.cleanUp(item, context: context) }
        #expect(try fs.itemType(at: chunk) == .regularFile)
        try FileManager.default.createSymbolicLink(at: link.appendingPathComponent("alias"), withDestinationURL: url)
        let fresh = try #require(try await service.refresh(context).candidates.first)
        try await service.cleanUp(fresh, context: context)
        #expect(try fs.itemType(at: directory) == nil)
        #expect(try fs.itemType(at: operation) == nil)
        for path in [record.executable, own, try SafeRelativePath("saved/chunk.bin")] {
            #expect(try fs.readFile(at: path, maxBytes: payload.count) == payload)
        }
    }

    @Test(arguments: ["genshin", "genshin-cn"])
    func installedProfilesSurviveCleanupAndRuntimeChanges(game: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let paths = AppPaths(root: root), fs = try ContainedFileSystem(root: root)
        let service = StorageInventory(paths: paths)
        let context = StorageContext(region: .global, selectedRuntimeIDs: ["d3dmetal-current"],
            pinnedRuntimeIDs: ["dxmt-pinned"])
        // Slot 9 is from a newer build. Names are not bounded by the current picker or Int.
        let slots = (2...9).map(String.init) + ["12", "999999999999999999999999"]
        for slot in slots {
            for runtime in ["d3dmetal-current", "dxmt-previous", "dxmt-pinned"] {
                try fs.createDirectory(at: SafeRelativePath("Prefixes/\(game)-profile\(slot)-\(runtime)"))
            }
        }
        let before = try await service.refresh(context).candidates.filter { $0.kind == .orphanedPrefix }
        #expect(before.count == slots.count * 2)
        #expect(before.allSatisfy { $0.gameID == game && $0.prefixIdentity?.hasSuffix("dxmt-pinned") == false })

        try fs.createDirectory(at: SafeRelativePath("install"))
        let install = try #require(try fs.pinDirectoryIfPresent(at: SafeRelativePath("install")))
        let record = GameRecord(installPath: root.appendingPathComponent("install"), ownership: .created,
            executable: try SafeRelativePath("game.exe"),
            installed: InstalledBuild(tag: "1", buildID: "1", categories: [], voices: []),
            installIdentity: try install.rootIdentity())
        try await GameRecordStore(directory: paths.games).save(record, for: game)
        let after = try await service.refresh(context)
        #expect(after.candidates.allSatisfy { $0.kind != .orphanedPrefix })
        for slot in [2, 9] {
            let suffix = "profile\(slot)-dxmt-previous"
            let stale = try #require(before.first { $0.prefixIdentity == suffix })
            await #expect(throws: (any Error).self) { try await service.cleanUp(stale, context: context) }
            #expect(try fs.itemType(at: SafeRelativePath("Prefixes/\(game)-\(suffix)")) == .directory)
        }
    }

    @Test func everyEditionIsListedAndOnlyOrphanPrefixesCanBeCleaned() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let paths = AppPaths(root: root), fs = try ContainedFileSystem(root: root)
        try fs.writeAtomically(Data([1]), to: SafeRelativePath("Prefixes/genshin-old/drive_c/file"))
        try fs.writeAtomically(Data([2]), to: SafeRelativePath("Games/precious/file"))
        let service = StorageInventory(paths: paths)
        let context = StorageContext(region: .global)
        let snapshot = try await service.refresh(context)
        #expect(snapshot.editions.count == GameDefinition.all.count)
        let candidate = try #require(snapshot.candidates.first { $0.kind == .orphanedPrefix })
        #expect(candidate.bytes > 0)
        do {
            let lease = try await GameRecordStore(directory: paths.games).acquireOperationLease()
            await #expect(throws: (any Error).self) { try await service.cleanUp(candidate, context: context) }
            withExtendedLifetime(lease) {}
        }
        try await service.cleanUp(candidate, context: context)
        #expect(try fs.itemType(at: SafeRelativePath("Prefixes/genshin-old")) == nil)
        #expect(try fs.readFile(at: SafeRelativePath("Games/precious/file"), maxBytes: 10) == Data([2]))
    }

    @Test func journalAndSessionExclusionsAndStaleCandidates() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let paths = AppPaths(root: root), fs = try ContainedFileSystem(root: root)
        try fs.createDirectory(at: SafeRelativePath("Prefixes/genshin-old"))
        let service = StorageInventory(paths: paths), context = StorageContext(region: .global)
        let candidate = try #require(try await service.refresh(context).candidates.first)
        let session = try SessionLock.acquire(paths: paths, game: "genshin")
        #expect(try await service.refresh(context).candidates.isEmpty)
        await #expect(throws: (any Error).self) { try await service.cleanUp(candidate, context: context) }
        withExtendedLifetime(session) {}
        try fs.writeAtomically(Data("{}".utf8), to: SafeRelativePath("Games/genshin/launch-session.json"))
        #expect(try await service.refresh(context).candidates.isEmpty)
        await #expect(throws: (any Error).self) { try await service.cleanUp(candidate, context: context) }
    }

    @Test func unavailableLocationKeepsOtherTotalsAndSelectedPrefixes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let paths = AppPaths(root: root), fs = try ContainedFileSystem(root: root)
        try fs.createDirectory(at: SafeRelativePath("install"))
        let install = try #require(try fs.pinDirectoryIfPresent(at: SafeRelativePath("install")))
        let record = GameRecord(installPath: root.appendingPathComponent("install"), ownership: .created,
            executable: try SafeRelativePath("game.exe"),
            installed: InstalledBuild(tag: "1", buildID: "1", categories: [], voices: []),
            installIdentity: try install.rootIdentity())
        try await GameRecordStore(directory: paths.games).save(record, for: "genshin-cn")
        try fs.createDirectory(at: SafeRelativePath("Prefixes/genshin-cn-current"))
        try fs.createDirectory(at: SafeRelativePath("Prefixes/genshin-cn-old"))
        try fs.writeAtomically(Data([1]), to: SafeRelativePath("Logs/ordinary.log"))
        let context = StorageContext(region: .global, selectedRuntimeIDs: ["current"])
        let probe = UnavailableStorageVolume()
        let service = StorageInventory(paths: paths, locationProbe: probe)
        let snapshot = try await service.refresh(context)
        let edition = try #require(snapshot.editions.first { $0.id == "genshin-cn" })
        #expect(edition.game == .unavailable)
        #expect(edition.preDownload == .unavailable)
        #expect(edition.prefixes.bytes != nil)
        #expect(snapshot.logs.bytes! > 0)
        #expect(snapshot.candidates.filter { $0.kind == .orphanedPrefix }.count == 1)
        let unknownSelection = StorageContext(region: .global, prefixSelectionKnown: false)
        #expect(try await service.refresh(unknownSelection).candidates.allSatisfy { $0.kind != .orphanedPrefix })
        let old = try #require(snapshot.candidates.first)
        probe.visits.withLock { $0 = 0 }
        try fs.moveItem(at: SafeRelativePath("Prefixes/genshin-cn-old"), to: SafeRelativePath("Prefixes/saved"))
        try fs.createDirectory(at: SafeRelativePath("Prefixes/genshin-cn-old"))
        await #expect(throws: (any Error).self) { try await service.cleanUp(old, context: context) }
        #expect(probe.visits.withLock { $0 } == 0)
        #expect(try fs.itemType(at: SafeRelativePath("Prefixes/genshin-cn-old")) == .directory)
    }

    @Test func gameAndPreDownloadAccountingAreSeparate() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let paths = AppPaths(root: root), fs = try ContainedFileSystem(root: root)
        try fs.writeAtomically(Data(repeating: 1, count: 4096), to: SafeRelativePath("install/game.exe"))
        try fs.writeAtomically(Data(repeating: 2, count: 32768), to: SafeRelativePath("install/.macgacha-predownload/container"))
        let install = try #require(try fs.pinDirectoryIfPresent(at: SafeRelativePath("install")))
        let record = GameRecord(installPath: root.appendingPathComponent("install"), ownership: .created,
            executable: try SafeRelativePath("game.exe"), installIdentity: try install.rootIdentity())
        try await GameRecordStore(directory: paths.games).save(record, for: "zzz")
        let snapshot = try await StorageInventory(paths: paths).refresh(StorageContext(region: .global))
        let edition = try #require(snapshot.editions.first { $0.id == "zzz" })
        #expect(edition.game.bytes == (try install.allocatedBytes(excluding: [SafeRelativePath(".macgacha-predownload")])))
        #expect(edition.preDownload.bytes == (try install.allocatedBytes(at: SafeRelativePath(".macgacha-predownload"))))
    }

    @Test func newestOwnedLogSurvivesCleanup() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let paths = AppPaths(root: root)
        let first = try SessionLog.create(paths: paths, game: "genshin", header: [:], now: Date(timeIntervalSince1970: 100), timeZone: .gmt, maxBytes: 4096)
        first.finish()
        let newest = try SessionLog.create(paths: paths, game: "genshin", header: [:], now: Date(timeIntervalSince1970: 200), timeZone: .gmt, maxBytes: 4096)
        newest.finish()
        let service = StorageInventory(paths: paths)
        let context = StorageContext(region: .global)
        let snapshot = try await service.refresh(context)
        let log = try #require(snapshot.candidates.first { $0.kind == .oldSessionLog })
        try await service.cleanUp(log, context: context)
        #expect(!FileManager.default.fileExists(atPath: first.url.path))
        #expect(FileManager.default.fileExists(atPath: newest.url.path))
    }

    @Test(arguments: Region.allCases)
    func onlyInactiveRegionCacheIsCountedAndRemoved(active: Region) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cacheDirectory = root.appendingPathComponent("cache", isDirectory: true)
        try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        let fs = try ContainedFileSystem(root: cacheDirectory)
        // Spell out the on-disk layout independently of production path helpers.
        let globalFiles = try ["GameArt/global.png", "GameEvents/events-index.json"].map { try SafeRelativePath($0) }
        let chinaFiles = try ["GameArt/mainlandChina/image.png", "GameEvents/mainlandChina/events-index.json"]
            .map { try SafeRelativePath($0) }
        let otherFiles = try ["GameArt/other/image.png", "GameEvents/other/events-index.json"].map { try SafeRelativePath($0) }
        let otherData = Data(repeating: 3, count: 128 << 10)
        let globalData = Data(repeating: 1, count: 8 << 10)
        let chinaData = Data(repeating: 2, count: 32 << 10)
        for path in globalFiles { try fs.writeAtomically(globalData, to: path) }
        for path in chinaFiles { try fs.writeAtomically(chinaData, to: path) }
        for path in otherFiles { try fs.writeAtomically(otherData, to: path) }

        let inactive: Region = active == .global ? .mainlandChina : .global
        let expectedTargets = inactive == .global ? globalFiles :
            try ["GameArt/mainlandChina", "GameEvents/mainlandChina"].map { try SafeRelativePath($0) }
        let expectedBytes = try fs.reclaimableAllocatedBytes(at: expectedTargets)
        #expect(expectedBytes > 0)
        let service = StorageInventory(paths: AppPaths(root: root))
        let context = StorageContext(region: active, cacheDirectory: cacheDirectory)
        let candidates = try await service.refresh(context).candidates.filter { $0.kind == .inactiveRegionCache }
        #expect(candidates.count == 1)
        let cache = try #require(candidates.first)
        #expect(cache.region == inactive)
        #expect(Set(cache.targets) == Set(expectedTargets))
        #expect(cache.bytes == expectedBytes)
        await #expect(throws: (any Error).self) {
            try await service.cleanUp(cache, context: StorageContext(region: inactive, cacheDirectory: cacheDirectory))
        }
        try await service.cleanUp(cache, context: context)
        for path in expectedTargets { #expect(try fs.itemType(at: path) == nil) }
        let activeFiles = active == .global ? globalFiles : chinaFiles
        let activeData = active == .global ? globalData : chinaData
        for path in activeFiles { #expect((try? fs.readFile(at: path, maxBytes: activeData.count)) == activeData) }
        for path in otherFiles { #expect((try? fs.readFile(at: path, maxBytes: otherData.count)) == otherData) }
        #expect(try await service.refresh(context).candidates.allSatisfy { $0.kind != .inactiveRegionCache })
    }

    @Test func runtimeCandidatesRespectSelectionRollbackPinsAndLivePins() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let paths = AppPaths(root: root), fs = try ContainedFileSystem(root: root)
        for version in ["old", "current", "pinned", "live"] {
            let installed = try InstalledComponent(kind: .wine, version: version, installedAt: Date(timeIntervalSince1970: 1), source: .download)
            try fs.writeAtomically(JSONEncoder().encode(installed), to: SafeRelativePath("Runtimes/wine/\(version)/.macgacha-component.json"))
            try fs.writeAtomically(Data([1]), to: SafeRelativePath("Runtimes/wine/\(version)/bin/wine"))
        }
        let pin = try RuntimePin.pin(paths: paths, componentIDs: ["wine-live"])
        let service = StorageInventory(paths: paths)
        let context = StorageContext(region: .global, selectedRuntimeIDs: ["wine-current"],
            pinnedRuntimeIDs: ["wine-pinned"], manifest: try RuntimeManifest(components: []))
        let snapshot = try await service.refresh(context)
        let candidates = snapshot.candidates.filter { $0.kind == .runtimeVersion }
        #expect(candidates.map(\.runtimeID) == ["wine-old"])
        withExtendedLifetime(pin) {}
        let item = try #require(candidates.first)
        try await service.validateRuntimeCandidate(item, context: context)
        let newContext = StorageContext(region: .global, selectedRuntimeIDs: ["wine-old"], manifest: context.manifest)
        await #expect(throws: (any Error).self) { try await service.validateRuntimeCandidate(item, context: newContext) }
        // A bundle this app does not list may use any of them.
        try fs.writeAtomically(Data(), to: SafeRelativePath("Runtimes/bundles/dxmt-from-a-newer-app/.macgacha-bundle.json"))
        #expect(try await service.refresh(context).candidates.allSatisfy { $0.kind != .runtimeVersion })
        await #expect(throws: (any Error).self) { try await service.validateRuntimeCandidate(item, context: context) }
    }

    @Test(arguments: [false, true])
    func legacyBundleComponentsRespectSelectionAndRollbackPins(pinned: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = AppPaths(root: root), fs = try ContainedFileSystem(root: root)
        let component = try RuntimeComponent(id: SafeIdentifier("d3dmetal-4.0b3"), kind: .d3dmetal,
            version: SafeIdentifier("4.0b3"), sourceMode: .importFromGPTK,
            license: ComponentLicense(name: "Fixture", url: URL(string: "https://fixtures.invalid/license")!,
                redistributable: false, termsRevision: "1"), consent: .appleGPTK,
            rootPath: SafeRelativePath("payload"), wineBinary: SafeRelativePath("bin/wine"))
        let bundle = try RuntimeBundle(id: SafeIdentifier("d3dmetal-wine11.20-gptk4.0b3"), displayName: "Fixture",
            backend: .d3dmetal, components: [component.id])
        let manifest = try RuntimeManifest(components: [component], bundles: [bundle])
        let installed = try InstalledComponent(kind: .d3dmetal, version: "4.0b3",
            installedAt: Date(timeIntervalSince1970: 1), source: .importFromGPTK)
        try fs.writeAtomically(JSONEncoder().encode(installed),
            to: SafeRelativePath("Runtimes/d3dmetal/4.0b3/.macgacha-component.json"))
        try fs.writeAtomically(Data([7]), to: SafeRelativePath("Runtimes/d3dmetal/4.0b3/bin/wine"))
        #expect(try fs.itemType(at: SafeRelativePath("Runtimes/bundles/\(bundle.id)")) == nil)
        let service = StorageInventory(paths: paths)
        let candidate = try #require(try await service.refresh(StorageContext(region: .global, manifest: manifest))
            .candidates.first { $0.runtimeID == "d3dmetal-4.0b3" })
        let context = StorageContext(region: .global,
            selectedRuntimeIDs: pinned ? [] : [bundle.id.rawValue],
            pinnedRuntimeIDs: pinned ? [bundle.id.rawValue] : [], manifest: manifest)
        #expect(try await service.refresh(context).candidates.allSatisfy { $0.kind != .runtimeVersion })
        await #expect(throws: (any Error).self) { try await service.validateRuntimeCandidate(candidate, context: context) }
        #expect(try fs.readFile(at: SafeRelativePath("Runtimes/d3dmetal/4.0b3/bin/wine"), maxBytes: 10) == Data([7]))
    }

    @Test func cacheContainingAnInstallationIsNeverDeleted() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let paths = AppPaths(root: root), fs = try ContainedFileSystem(root: root)
        try fs.writeAtomically(Data([9]), to: SafeRelativePath("cache/GameArt/mainlandChina/game/game.exe"))
        let service = StorageInventory(paths: paths)
        let context = StorageContext(region: .global, cacheDirectory: root.appendingPathComponent("cache"))
        let candidate = try #require(try await service.refresh(context).candidates.first { $0.kind == .inactiveRegionCache })
        let install = try #require(try fs.pinDirectoryIfPresent(at: SafeRelativePath("cache/GameArt/mainlandChina/game")))
        let record = GameRecord(installPath: root.appendingPathComponent("cache/GameArt/mainlandChina/game").resolvingSymlinksInPath(), ownership: .adopted,
            executable: try SafeRelativePath("game.exe"), installIdentity: try install.rootIdentity())
        try await GameRecordStore(directory: paths.games).save(record, for: "zzz")
        #expect(try await service.refresh(context).candidates.allSatisfy { $0.kind != .inactiveRegionCache })
        await #expect(throws: (any Error).self) { try await service.cleanUp(candidate, context: context) }
        #expect(try fs.readFile(at: SafeRelativePath("cache/GameArt/mainlandChina/game/game.exe"), maxBytes: 10) == Data([9]))
    }

    @Test func runtimeBundleEstimateIncludesItsHelperHardLinks() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = AppPaths(root: root), fs = try ContainedFileSystem(root: root)
        let license = try ComponentLicense(name: "Fixture", url: URL(string: "https://fixtures.invalid/license")!, redistributable: true, termsRevision: "1")
        let components = try [ComponentKind.wine, .dxmt].map { kind in
            try RuntimeComponent(id: SafeIdentifier("\(kind.idPrefix)-old"), kind: kind, version: SafeIdentifier("old"),
                sourceMode: .download, url: URL(string: "https://fixtures.invalid/runtime.zip")!, size: 1, installedSize: 1,
                sha256: Digest(algorithm: .sha256, hex: String(repeating: "a", count: 64)), archive: .zip, license: license,
                rootPath: SafeRelativePath("payload"), wineBinary: kind == .wine ? SafeRelativePath("bin/wine") : nil,
                overlay: kind == .dxmt ? [RuntimeOverlay(source: SafeRelativePath("d3d11.dll"), destination: SafeRelativePath("lib/wine/d3d11.dll"))] : [])
        }
        let bundle = try RuntimeBundle(id: SafeIdentifier("dxmt-old-bundle"), displayName: "Fixture", backend: .dxmt, components: components.map(\.id))
        let manifest = try RuntimeManifest(components: components, bundles: [bundle])
        for component in components {
            let installed = try InstalledComponent(kind: component.kind, version: "old", installedAt: Date(timeIntervalSince1970: 1), source: .download)
            try fs.writeAtomically(JSONEncoder().encode(installed), to: SafeRelativePath("Runtimes/\(component.kind.rawValue)/old/.macgacha-component.json"))
        }
        let payload = try SafeRelativePath("Runtimes/wine/old/bin/wine")
        try fs.writeAtomically(Data(repeating: 1, count: 2 << 20), to: payload)
        try fs.createDirectory(at: SafeRelativePath("Runtimes/bundles/dxmt-old-bundle/bin"))
        try fs.createDirectory(at: SafeRelativePath("Runtimes/GameMode/dxmt-old-bundle/genshin"))
        try fs.createHardLink(at: SafeRelativePath("Runtimes/bundles/dxmt-old-bundle/bin/wine"), to: payload)
        try fs.createHardLink(at: SafeRelativePath("Runtimes/GameMode/dxmt-old-bundle/genshin/wine"), to: payload)
        let snapshot = try await StorageInventory(paths: paths).refresh(StorageContext(region: .global, manifest: manifest))
        let candidate = try #require(snapshot.candidates.first { $0.runtimeID == "dxmt-old-bundle" })
        #expect(candidate.bytes >= 2 << 20)
    }

    @Test func cancelledRefreshDoesNotProducePartialSnapshot() async throws {
        let service = StorageInventory(paths: AppPaths(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)))
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await service.refresh(StorageContext(region: .global))
        }
        await #expect(throws: (any Error).self) { try await task.value }
    }
}

private final class UnavailableStorageVolume: GameLocationProbing {
    let visits = Mutex(0)
    func requireAvailable(at root: URL) throws { visits.withLock { $0 += 1 }; throw LauncherError.installVolumeUnavailable }
}
