// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Darwin
import DownloadEngine
import Foundation
import LauncherCore
import Synchronization

package struct RecordingManifest: Codable, Sendable {
    struct LogIdentities: Codable, Sendable {
        let wine: ContainedFileSystem.OwnedFileIdentity
        let timeline: ContainedFileSystem.OwnedFileIdentity
    }

    package var schema = 1
    package let game: String
    package let startedAt: Date
    package let bootSessionUUID: String
    /// Unix seconds minus Wine's starting tick in seconds, modulo 2^32 milliseconds.
    /// Wine timestamps can wrap again during a recording.
    package let uptimeOffset: Double
    package let profile: String
    package let topics: [String]
    package let reducedForSpace: Bool
    /// Capture-local zone for folder names and launcher stamps. Older manifests used UTC.
    package var timeZoneIdentifier: String?
    var logIdentities: LogIdentities?
    package var endedAt: Date?
    package var stopReason: String?
    var prefix: RecordingPrefix?
    var launch: RecordingLaunchDetails?
    var launchOptionChanges: [LaunchOptionChange]?
    var launchOptionSkips: [LaunchOptionSkip]?
    var playSeconds: Double?
    var interruptedActivityAt: Date?
    var estimatedExit: Date?
    package var collected: [String: String]?
    var summarySanitized: Bool?
    var summarySanitizerVersion: Int?
    static let currentSanitizerVersion = 3
    var hasCurrentSummary: Bool {
        summarySanitized == true && summarySanitizerVersion == Self.currentSanitizerVersion
    }
}

/// Blocking, best-effort management of private, manifest-owned recording folders.
package struct RecordingStore: Sendable {
    static let root = try! SafeRelativePath("Logs/Recordings")
    static let manifestPath = try! SafeRelativePath("manifest.json")
    static let wine = try! SafeRelativePath("wine.log")
    static let wineMerge = try! SafeRelativePath("wine.log.tail-state")
    static let timeline = try! SafeRelativePath("timeline.log")
    static let hud = try! SafeRelativePath("metal-hud.csv")
    static let lock = try! SafeRelativePath(".recording.lock")
    private static let manifestLimit = 128 << 10

    private struct PassResult {
        var rescan = false
        var error: (any Error)?
    }

    private struct CollectionPass {
        var remaining: Int
        var moreEligible = false
        var progressed = false
        var error: (any Error)?
    }

    private typealias MaintenancePass = @Sendable () async throws -> PassResult

    private struct DirectoryID: Hashable {
        let device: dev_t
        let inode: ino_t
    }

    private struct MaintenanceState {
        var trailing: MaintenancePass?
    }

    private static let collectionsPerPass = 8
    private static let continuationsPerRequest = 9
    private static let activeMaintenance = Mutex<[DirectoryID: MaintenanceState]>([:])

    package struct Entry: Sendable {
        package let name: String
        package let manifest: RecordingManifest
        package let bytes: Int64
    }

    let paths: AppPaths
    private let fileOps: any FileOps

    package init(paths: AppPaths, fileOps: any FileOps = SystemFileOps()) {
        self.paths = paths
        self.fileOps = fileOps
    }

    func create(game: String, at date: Date, timeZone: TimeZone) throws -> (ContainedFileSystem, InstallLock, URL) {
        _ = try SafeIdentifier(game)
        let recordings = try createRoot()
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = timeZone
        format.calendar = Calendar(identifier: .gregorian)
        format.dateFormat = "yyyyMMdd-HHmmss"
        let stem = "\(game)-\(format.string(from: date))"
        for ordinal in 1...4096 {
            let name = try SafeRelativePath(stem + (ordinal == 1 ? "" : "-\(ordinal)"))
            let result = try recordings.pinOrCreateChildDirectory(at: name)
            if result.created {
                return (result.directory, try InstallLock(fs: result.directory, path: Self.lock),
                    name.resolved(against: Self.root.resolved(against: paths.root)))
            }
        }
        throw LauncherError.io("Cannot allocate recording directory")
    }

    func createRoot() throws -> ContainedFileSystem {
        let fs = try ContainedFileSystem(root: paths.root, fileOps: fileOps)
        try fs.createRootDurably()
        let app = try fs.pinRoot()
        let logs = try app.pinOrCreateChildDirectory(at: SafeRelativePath("Logs")).directory
        return try logs.pinOrCreateChildDirectory(at: SafeRelativePath("Recordings")).directory
    }

    package func list() throws -> [Entry] {
        guard let root = try openRoot() else { return [] }
        return try list(in: root)
    }

    private func openRoot() throws -> ContainedFileSystem? {
        try ContainedFileSystem(root: paths.root, fileOps: fileOps).pinDirectoryIfPresent(at: Self.root)
    }

    private func withMaintenanceLock(_ perform: @escaping @Sendable (ContainedFileSystem) async throws -> PassResult) async throws {
        guard let root = try openRoot() else { return }
        let id = try root.withRootDirectoryDescriptor { descriptor -> DirectoryID? in
            var volume = statfs()
            guard fstatfs(descriptor, &volume) == 0 else {
                throw LauncherError.fileSystemFailure("Cannot inspect recording volume")
            }
            // Directory flock is not a reliable cross-client barrier on SMB.
            // Keep recordings on network volumes when maintenance cannot prove exclusivity.
            guard volume.f_flags & UInt32(MNT_LOCAL) != 0 else { return nil }
            var info = stat()
            guard fstat(descriptor, &info) == 0 else {
                throw LauncherError.fileSystemFailure("Cannot inspect recording directory")
            }
            return DirectoryID(device: info.st_dev, inode: info.st_ino)
        }
        guard let id else { return }
        let pass: MaintenancePass = {
            try await BlockingIO.run {
                let descriptor = try root.withRootDirectoryDescriptor { pinned in
                    let duplicate = fcntl(pinned, F_DUPFD_CLOEXEC, 0)
                    guard duplicate >= 0 else { throw LauncherError.fileSystemFailure("Cannot retain recording directory") }
                    return duplicate
                }
                defer { close(descriptor) }
                // Kernel wakeup on release, including a different process.
                while flock(descriptor, LOCK_EX) != 0 {
                    guard errno == EINTR else { throw LauncherError.fileSystemFailure("Cannot lock recording directory") }
                }
                defer { while flock(descriptor, LOCK_UN) != 0 && errno == EINTR {} }
                return try await perform(root)
            }
        }
        let leading = Self.activeMaintenance.withLock { active in
            if active[id] != nil {
                active[id]?.trailing = pass
                return false
            }
            active[id] = MaintenanceState()
            return true
        }
        guard leading else { return }

        var next: MaintenancePass? = pass
        var remainingContinuations = Self.continuationsPerRequest
        var firstError: (any Error)?
        while let current = next {
            let rescan: Bool
            do {
                let result = try await current()
                firstError = firstError ?? result.error
                rescan = result.rescan
            } catch {
                firstError = firstError ?? error
                rescan = false
            }
            next = Self.activeMaintenance.withLock { active in
                if let trailing = active[id]?.trailing {
                    active[id]?.trailing = nil
                    remainingContinuations = Self.continuationsPerRequest
                    return trailing
                }
                // Each continuation releases the store flock and rescans
                // while the caller stays on the background maintenance task.
                if rescan, remainingContinuations > 0 {
                    remainingContinuations -= 1
                    return current
                }
                active[id] = nil
                return nil
            }
        }
        if let firstError { throw firstError }
    }

    private func list(in root: ContainedFileSystem) throws -> [Entry] {
        try root.contentsOfRootDirectory(maximumEntries: 8192).compactMap { path -> Entry? in
            guard let folder = try? root.pinDirectoryIfPresent(at: path),
                let manifest = try? Self.read(folder), manifest.game == Self.game(for: path.description),
                let bytes = try? folder.allocatedBytes(maximumEntries: 8192) else { return nil }
            return Entry(name: path.description, manifest: manifest, bytes: bytes)
        }.sorted {
            ($0.manifest.startedAt, $0.name) < ($1.manifest.startedAt, $1.name)
        }
    }

    package func maintain(finalize: Bool, keepingPerGame: Int = 5, totalBytes: Int64 = 5 << 30,
        running: Set<String>, excludingGames: Set<String> = [], now: Date = Date(),
        collectors: RecordingCollectors? = nil) async throws {
        try await withMaintenanceLock { root in
            let candidates = finalize ? try list(in: root).filter {
                !running.contains($0.name) && !excludingGames.contains($0.manifest.game)
            } : []
            let failed = finish(candidates, in: root, now: now)
            let preserve = Set(failed.map { $0.entry.name })
            var collection = CollectionPass(remaining: Self.collectionsPerPass)
            let deadline = ContinuousClock.now.advanced(by: .seconds(120))
            if let collectors {
                collection = await collectMissing(
                    candidates.filter { !preserve.contains($0.name) }, in: root, using: collectors,
                    remaining: collection.remaining, deadline: deadline, totalBytes: totalBytes,
                    running: running.union(preserve), excludingGames: excludingGames)
            }
            try Task.checkCancellation()
            let pruning = Result {
                try prune(in: root, keepingPerGame: keepingPerGame, totalBytes: totalBytes,
                    running: running.union(preserve), excludingGames: excludingGames)
            }
            let retry = finish(failed.map(\.entry), in: root, now: now)
            if let collectors, !failed.isEmpty {
                let retryNames = Set(retry.map { $0.entry.name })
                let retryCollection = await collectMissing(failed.map(\.entry).filter { !retryNames.contains($0.name) },
                    in: root, using: collectors, remaining: collection.remaining, deadline: deadline,
                    totalBytes: totalBytes, running: running.union(preserve), excludingGames: excludingGames)
                collection.error = collection.error ?? retryCollection.error
                collection.moreEligible = collection.moreEligible || retryCollection.moreEligible
                collection.progressed = collection.progressed || retryCollection.progressed
            }
            try pruning.get()
            return PassResult(rescan: collection.moreEligible && collection.progressed,
                error: retry.first?.error ?? collection.error)
        }
    }

    package func prune(keepingPerGame: Int = 5, totalBytes: Int64 = 5 << 30, running: Set<String>,
        excludingGames: Set<String> = []) async throws {
        try await maintain(finalize: false, keepingPerGame: keepingPerGame, totalBytes: totalBytes,
            running: running, excludingGames: excludingGames)
    }

    private func collectMissing(_ entries: [Entry], in root: ContainedFileSystem, using collectors: RecordingCollectors,
        remaining: Int, deadline: ContinuousClock.Instant, totalBytes: Int64, running: Set<String>,
        excludingGames: Set<String>) async -> CollectionPass {
        var result = CollectionPass(remaining: remaining)
        for entry in entries.reversed() {
            do {
                try Task.checkCancellation()
                guard let (folder, lock, manifest) = try claim(entry.name, in: root),
                    manifest.endedAt != nil, try folder.itemType(at: Self.wineMerge) == nil,
                    journalAllowsMaintenance(entry) else { continue }
                defer { withExtendedLifetime(lock) {} }
                let reservation = RecordingCollectors.reservation(for: manifest)
                let summarySize = try folder.size(at: RecordingSummary.path, requiringSingleLink: true) ?? 0
                guard reservation > 0 || summarySize == 0 || !manifest.hasCurrentSummary else { continue }
                // Reclaim expired bytes before reserving growth for the
                // current recording, which is protected by its own lock.
                try prune(in: root, keepingPerGame: .max, totalBytes: totalBytes,
                    running: running.union([entry.name]), excludingGames: excludingGames)
                let occupied = try list(in: root).reduce(Int64(0)) { $0 + $1.bytes }
                guard reservation + RecordingCollectors.summaryReservation <= totalBytes - occupied,
                    try collectors.hasRoom(in: folder, keeping: reservation) else { continue }
                guard result.remaining > 0, ContinuousClock.now < deadline else {
                    result.moreEligible = true
                    break
                }
                result.remaining -= 1
                var updated = try await collectors.collect(in: folder, manifest: manifest)
                if updated.collected != manifest.collected { result.progressed = true }
                if updated.collected != manifest.collected || summarySize == 0 || !manifest.hasCurrentSummary,
                    try collectors.hasRoom(in: folder, keeping: 0) {
                    try RecordingSummary.write(in: folder, manifest: updated)
                    updated.summarySanitized = true
                    updated.summarySanitizerVersion = RecordingManifest.currentSanitizerVersion
                    try Self.write(updated, fs: folder)
                    result.progressed = true
                }
            } catch {
                result.error = result.error ?? error
                if Task.isCancelled { break }
            }
        }
        return result
    }

    private func prune(in root: ContainedFileSystem, keepingPerGame: Int, totalBytes: Int64,
        running: Set<String>, excludingGames: Set<String>) throws {
        let entries = try list(in: root)
        var sizes: [String: Int64] = [:]
        var counts: [String: Int] = [:]
        for entry in entries {
            sizes[entry.name] = entry.bytes
            counts[entry.manifest.game, default: 0] += 1
        }
        var total = sizes.values.reduce(0, +)
        let candidates = entries.filter {
            $0.manifest.endedAt != nil && !running.contains($0.name) && !excludingGames.contains($0.manifest.game)
        }
        for entry in candidates where counts[entry.manifest.game, default: 0] > keepingPerGame {
            if try remove(entry, in: root) {
                counts[entry.manifest.game, default: 0] -= 1
                total -= sizes.removeValue(forKey: entry.name) ?? 0
            }
        }
        for entry in candidates where total > totalBytes && sizes[entry.name] != nil {
            if try remove(entry, in: root) { total -= sizes.removeValue(forKey: entry.name) ?? 0 }
        }
    }

    package func finalizeInterrupted(running: Set<String>, excludingGames: Set<String> = [], now: Date = Date()) async throws {
        try await withMaintenanceLock { root in
            let candidates = try list(in: root).filter {
                !running.contains($0.name) && !excludingGames.contains($0.manifest.game)
            }
            if let first = finish(candidates, in: root, now: now).first { throw first.error }
            return PassResult()
        }
    }

    private func finish(_ entries: [Entry], in root: ContainedFileSystem, now: Date) -> [(entry: Entry, error: any Error)] {
        var failures: [(entry: Entry, error: any Error)] = []
        for entry in entries {
            do {
                guard let (folder, lock, manifest) = try claim(entry.name, in: root),
                    try manifest.endedAt == nil || folder.itemType(at: Self.wineMerge) == .regularFile else { continue }
                try withExtendedLifetime(lock) {
                    guard journalAllowsMaintenance(entry) else { return }
                    var original = manifest
                    if original.endedAt == nil, original.interruptedActivityAt == nil {
                        original.interruptedActivityAt = Self.lastActivity(in: folder, manifest: manifest,
                            earliest: manifest.startedAt, latest: now) ?? manifest.startedAt
                        // Persist evidence before touching the head or tail. A
                        // failed merge must never move the collection window.
                        try Self.write(original, fs: folder)
                    }
                    try RecordingLog.finalize(fs: folder, name: Self.wine, durable: false)
                    if original.endedAt == nil {
                        try Self.end(folder, manifest: original, reason: "interrupted",
                            at: original.interruptedActivityAt ?? original.startedAt)
                    }
                }
            } catch { failures.append((entry, error)) }
        }
        return failures
    }

    func openFinished(_ name: String) throws -> (ContainedFileSystem, RecordingManifest)? {
        guard let game = Self.game(for: name), let root = try openRoot(),
            let folder = try root.pinDirectoryIfPresent(at: SafeRelativePath(name)) else { return nil }
        let manifest = try Self.read(folder)
        guard manifest.game == game, manifest.endedAt != nil, try folder.itemType(at: Self.wineMerge) == nil else { return nil }
        return (folder, manifest)
    }

    /// A missing or ineligible recording returns nil. Preserve the busy error
    /// from the folder lock so an explicit export can wait for maintenance.
    func claimFinished(_ name: String, game: String, startedAt: Date?)
        throws -> (ContainedFileSystem, InstallLock, RecordingManifest)? {
        guard let (folder, previous) = try openFinished(name), previous.game == game,
            startedAt == nil || startedAt == previous.startedAt else { return nil }
        let lock = try InstallLock(fs: folder, path: Self.lock)
        let current = try Self.read(folder)
        guard current.game == game, current.startedAt == previous.startedAt, current.endedAt != nil,
            try folder.itemType(at: Self.wineMerge, allowingLeafSymlink: true) == nil else { return nil }
        return (folder, lock, current)
    }

    func claim(_ name: String) throws -> (ContainedFileSystem, InstallLock, RecordingManifest)? {
        guard let root = try openRoot() else { return nil }
        return try claim(name, in: root)
    }

    private func claim(_ name: String, in root: ContainedFileSystem) throws -> (ContainedFileSystem, InstallLock, RecordingManifest)? {
        guard let game = Self.game(for: name), let folder = try root.pinDirectoryIfPresent(at: SafeRelativePath(name)),
            let manifest = try? Self.read(folder), manifest.game == game,
            let lock = try? InstallLock(fs: folder, path: Self.lock) else { return nil }
        let current = try Self.read(folder)
        guard current.game == game else { return nil }
        return (folder, lock, current)
    }

    /// Called with launch session ownership while the durable journal still names
    /// this recording. Read without the folder lock so a maintenance probe cannot
    /// hide evidence. Maintenance rechecks the journal before touching the files.
    func lastModificationDate(name: String, game: String, boot: String?, since start: Date?, through end: Date) throws -> Date? {
        guard let boot, let root = try openRoot(), Self.game(for: name) == game else { return nil }
        let path = try SafeRelativePath(name)
        try root.requirePrivateDirectory(at: path)
        guard let folder = try root.pinDirectoryIfPresent(at: path) else { return nil }
        let manifest = try Self.read(folder)
        guard manifest.game == game, manifest.bootSessionUUID.caseInsensitiveCompare(boot) == .orderedSame else { return nil }
        let earliest = max(manifest.startedAt, start ?? manifest.startedAt)
        let latest = min(manifest.endedAt ?? end, end)
        return Self.lastActivity(in: folder, manifest: manifest, earliest: earliest, latest: latest)
    }

    private static func lastActivity(in folder: ContainedFileSystem, manifest: RecordingManifest,
        earliest: Date, latest: Date) -> Date? {
        guard earliest <= latest else { return nil }
        let head = try? folder.regularFileIdentity(at: Self.wine)
        let identities = manifest.logIdentities
        let wine = try? folder.privateContentModificationDate(at: Self.wine, matching: identities?.wine)
        let timeline = try? folder.privateContentModificationDate(at: Self.timeline, matching: identities?.timeline)
        let tail = head.flatMap { identity -> Date? in
            guard identities?.wine == nil || identities?.wine == identity else { return nil }
            return try? RecordingLog.tailModificationDate(fs: folder, name: Self.wine, headIdentity: identity,
                from: earliest, through: latest)
        }
        return [wine, tail, timeline].compactMap { $0 }.filter { $0 >= earliest && $0 <= latest }.max()
    }

    private func remove(_ entry: Entry, in root: ContainedFileSystem) throws -> Bool {
        guard let (folder, lock, info) = try claim(entry.name, in: root), info.endedAt == entry.manifest.endedAt,
            info.startedAt == entry.manifest.startedAt else { return false }
        return try withExtendedLifetime(lock) {
            guard try folder.itemType(at: Self.wineMerge, allowingLeafSymlink: true) == nil,
                journalAllowsMaintenance(entry) else { return false }
            try folder.removePinnedRoot(onlyIfEmpty: false)
            return true
        }
    }

    /// Recheck after acquiring the recording lock. A launcher may have published
    /// the journal and then quit since the maintenance scan began.
    private func journalAllowsMaintenance(_ entry: Entry) -> Bool {
        journalAllowsMaintenance(entry.name, game: entry.manifest.game)
    }

    func journalAllowsMaintenance(_ name: String, game: String) -> Bool {
        do { return try LaunchJournal(paths: paths).read(game: game)?.recording != name }
        catch { return false }
    }

    static func game(for name: String) -> String? {
        guard name.utf8.count <= 180, let parsed = LaunchLogFiles.parseName(name + ".log"),
            GameDefinition.find(parsed.game) != nil else { return nil }
        return parsed.game
    }

    static func read(_ fs: ContainedFileSystem) throws -> RecordingManifest {
        guard try fs.size(at: manifestPath, requiringSingleLink: true) != nil else {
            throw LauncherError.io("Missing recording manifest")
        }
        let manifest = try JSONDecoder().decode(RecordingManifest.self, from: fs.readFile(at: manifestPath, maxBytes: manifestLimit))
        guard manifest.schema == 1, UUID(uuidString: manifest.bootSessionUUID) != nil, manifest.uptimeOffset.isFinite,
            manifest.startedAt.timeIntervalSince1970.isFinite, manifest.endedAt?.timeIntervalSince1970.isFinite != false,
            DebugModeSettings.Profile(rawValue: manifest.profile) != nil,
            manifest.topics.allSatisfy({ DebugModeSettings.Topic(rawValue: $0) != nil }),
            validChanges(manifest.launchOptionChanges), validSkips(manifest.launchOptionSkips),
            (manifest.endedAt == nil) == (manifest.stopReason == nil) else { throw LauncherError.io("Invalid recording manifest") }
        return manifest
    }

    private static func validChanges(_ changes: [LaunchOptionChange]?) -> Bool {
        guard let changes else { return true }
        return changes.count <= 48 && changes.allSatisfy { change in
            [change.name, change.value ?? "", change.replaced ?? ""].allSatisfy { text in
                text.utf8.count <= 1_024 && !text.contains(where: \.isNewline)
            }
        }
    }

    private static func validSkips(_ skips: [LaunchOptionSkip]?) -> Bool {
        guard let skips else { return true }
        return skips.count <= 48 && skips.allSatisfy { !$0.name.isEmpty && $0.name.utf8.count <= 1_024 && !$0.name.contains(where: \.isNewline) }
    }

    static func end(_ fs: ContainedFileSystem, manifest: RecordingManifest, reason: String, at date: Date) throws {
        var finished = manifest
        finished.endedAt = date
        finished.stopReason = reason
        try write(finished, fs: fs)
    }

    static func write(_ manifest: RecordingManifest, fs: ContainedFileSystem) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(manifest)
        guard data.count <= manifestLimit, validChanges(manifest.launchOptionChanges), validSkips(manifest.launchOptionSkips) else {
            throw LauncherError.io("Invalid recording manifest")
        }
        try fs.writeLaunchAtomically(data, to: manifestPath)
    }
}
