// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Darwin
import Diagnostics
import DownloadEngine
import Foundation
import LauncherCore

public struct RecordingExport: Sendable {
    private static let maximumBytes = 200_000_000
    private let paths: AppPaths
    private let runner: any ProcessRunner
    private let crashRoot: URL?
    private let clock: AnyLaunchClock
    private let byteLimit: Int

    public init(paths: AppPaths) {
        self.init(paths: paths, runner: SystemProcessRunner(stdoutLimit: 16 << 10, stderrLimit: 16 << 10),
            crashRoot: Self.systemCrashRoot)
    }

    init(paths: AppPaths, runner: any ProcessRunner, crashRoot: URL?, clock: any Clock<Duration> = ContinuousClock(),
        byteLimit: Int = Self.maximumBytes) {
        self.paths = paths
        self.runner = runner
        self.crashRoot = crashRoot
        self.clock = AnyLaunchClock(clock)
        self.byteLimit = min(Self.maximumBytes, max(1024, byteLimit))
    }

    static var systemCrashRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/DiagnosticReports", isDirectory: true)
    }

    public struct Listing: Equatable, Sendable {
        public let game: String
        public let name: String
        public let bytes: Int64
        public let startedAt: Date
        public let finished: Bool
    }

    /// Oldest first, using the store's manifest dates to order repeated local times.
    public static func recordings(paths: AppPaths) async throws -> [Listing] {
        try await BlockingIO.run {
            let store = RecordingStore(paths: paths)
            return try store.list().map { entry in
                try Task.checkCancellation()
                return Listing(game: entry.manifest.game, name: entry.name, bytes: entry.bytes, startedAt: entry.manifest.startedAt,
                    finished: entry.manifest.endedAt != nil && (try? store.openFinished(entry.name)) != nil)
            }
        }
    }

    public static func directory(for game: String? = nil, paths: AppPaths) async throws -> URL {
        try await BlockingIO.run {
            let store = RecordingStore(paths: paths)
            let root = try store.createRoot()
            let directory = RecordingStore.root.resolved(against: paths.root)
            if let game, let entry = try store.list().last(where: { $0.manifest.game == game }),
                try root.pinDirectoryIfPresent(at: SafeRelativePath(entry.name)) != nil {
                return directory.appendingPathComponent(entry.name, isDirectory: true)
            }
            return directory
        }
    }

    public static func latest(for game: String, paths: AppPaths) async throws -> URL? {
        try await BlockingIO.run {
            let store = RecordingStore(paths: paths)
            for entry in try store.list().reversed() where entry.manifest.game == game && entry.manifest.endedAt != nil {
                if (try? store.openFinished(entry.name)) != nil {
                    return RecordingStore.root.resolved(against: paths.root).appendingPathComponent(entry.name, isDirectory: true)
                }
            }
            return nil
        }
    }

    /// The caller owns the private ZIP in the app’s export directory.
    public func make(recording: URL) async throws -> URL {
        let recordings = RecordingStore.root.resolved(against: paths.root)
        guard recording.isFileURL, recording.deletingLastPathComponent().standardizedFileURL.path == recordings.standardizedFileURL.path,
            let game = RecordingStore.game(for: recording.lastPathComponent) else {
            throw LauncherError.busy("Recording unavailable")
        }
        return try await make(game: game, name: recording.lastPathComponent, expectedStart: nil,
            workspace: Workspace(paths: paths))
    }

    public func make(game: String, name: String, startedAt: Date, workspace: Workspace) async throws -> URL {
        try await make(game: game, name: name, expectedStart: startedAt, workspace: workspace)
    }

    private func make(game: String, name: String, expectedStart: Date?, workspace: Workspace) async throws -> URL {
        try await BlockingIO.run {
            let (source, lock, manifest) = try await claimForExport(game: game, name: name, startedAt: expectedStart)
            defer { withExtendedLifetime(lock) {} }
            do {
                let (work, workURL) = try workspace.prepare()
                let archive = try await buildArchive(from: source, manifest: manifest, work: work,
                    workURL: workURL, workspace: workspace)
                try? await BlockingIO.finish { workspace.clearStaging() }
                return archive
            } catch {
                try? await BlockingIO.finish { workspace.discard() }
                throw error
            }
        }
    }

    private func claimForExport(game: String, name: String, startedAt: Date?) async throws
        -> (ContainedFileSystem, InstallLock, RecordingManifest) {
        let store = RecordingStore(paths: paths)
        let deadline = clock.now + .seconds(120)
        while true {
            try Task.checkCancellation()
            do {
                guard let claimed = try store.claimFinished(name, game: game, startedAt: startedAt) else {
                    throw LauncherError.busy("Recording unavailable")
                }
                return claimed
            } catch LauncherError.busy("install root in use") {
                let remaining = deadline - clock.now
                guard remaining > .zero else { throw LauncherError.busy("Recording unavailable") }
                // Only a per-recording contention result retries. The store's
                // retention lock is never acquired by the exporter.
                try await clock.sleep(for: min(remaining, .milliseconds(200)))
            }
        }
    }

    private func buildArchive(from source: ContainedFileSystem, manifest: RecordingManifest,
        work: ContainedFileSystem, workURL: URL, workspace: Workspace) async throws -> URL {
        let stagePath = try SafeRelativePath("archive")
        let stage = try work.createExclusiveDirectory(at: stagePath)
        let digests = Set([manifest.launch?.digest].compactMap { $0 })
        let summaryBudget = min(512 << 10, byteLimit / 3)
        let fileBudget = byteLimit - summaryBudget
        var staging = Staging(fs: stage, sanitizer: LogSanitizer(knownDigests: digests),
            wineReservation: min(2 << 20, fileBudget / 4), remaining: fileBudget)

        let verifiedTimeline = try? source.privateContentModificationDate(at: RecordingStore.timeline, matching: manifest.logIdentities?.timeline)
        if manifest.logIdentities?.timeline != nil, verifiedTimeline != nil {
            try staging.add(RecordingStore.timeline, from: source)
        } else { staging.omissions.append("timeline.log: omitted because ownership could not be verified") }
        for path in [RecordingStore.hud, RecordingCollectors.gameLog] {
            try staging.add(path, from: source)
        }

        if RecordingCollectors.selectsSystemLog(manifest) {
            try staging.add(RecordingCollectors.systemLog, from: source)
        }

        let evidence = (try? RecordingCollectors.timelineEvidence(in: source, manifest: manifest)) ?? .init()
        let crashEvidence = try stageCrashes(source: source, evidence: evidence, staging: &staging)
        try stageSamples(source: source, staging: &staging)

        let verifiedWine = try? source.privateContentModificationDate(at: RecordingStore.wine, matching: manifest.logIdentities?.wine)
        if manifest.logIdentities?.wine != nil, verifiedWine != nil {
            try staging.addWine(from: source)
        } else { staging.omissions.append("wine.log: omitted because ownership could not be verified") }

        let report = try RecordingSummary.render(in: source, manifest: manifest, crashEvidence: crashEvidence,
            allowTimeline: manifest.logIdentities?.timeline != nil && verifiedTimeline != nil,
            allowWine: manifest.logIdentities?.wine != nil && verifiedWine != nil)
        try staging.addSummary(report, budget: summaryBudget)
        try Task.checkCancellation()

        let archiveName = try SafeRelativePath("recording.zip")
        let archive = archiveName.resolved(against: workURL)
        let result = try await runner.run(URL(fileURLWithPath: "/usr/bin/ditto"),
            arguments: ["-c", "-k", stagePath.resolved(against: workURL).path, archive.path],
            environment: [:], currentDirectory: nil, timeout: .seconds(120),
            timeoutWait: { try await Task.sleep(for: $0) })
        guard result.exitCode == 0,
            let bytes = try work.size(at: archiveName, requiringSingleLink: true), bytes > 0, bytes <= Self.maximumBytes + (8 << 20) else {
            throw LauncherError.io("Recording archive could not be created")
        }
        try Task.checkCancellation()
        return try workspace.publish(archiveName, in: work)
    }

    private func stageCrashes(source: ContainedFileSystem,
        evidence: RecordingCollectors.TimelineEvidence, staging: inout Staging) throws -> [RecordingSummary.CrashEvidence] {
        var seen = Set<Digest>()
        var count = 0
        var observed: [RecordingSummary.CrashEvidence] = []
        if let crash = try? source.pinDirectoryIfPresent(at: RecordingCollectors.crash) {
            let entries = try crash.contentsOfRootDirectory(maximumEntries: 10)
            for entry in entries where entry.description.wholeMatch(of: /(?:[1-9]|10)\.ips/) != nil {
                let path = try SafeRelativePath("crash/\(count + 1).ips")
                if let size = try? crash.size(at: entry, requiringSingleLink: true), size <= 8 << 20,
                    let data = try? crash.readFile(at: entry, maxBytes: 8 << 20),
                    let report = RecordingCrashReport(data),
                    let identity = report.identity(in: evidence.identities, names: evidence.names) {
                    seen.insert(Self.digest(data))
                    count += 1
                    observed.append(.init(time: report.exitTime, game: evidence.games.contains(identity)))
                    try staging.addCrash(report, at: path)
                } else { staging.omissions.append("\(path): omitted because it could not be opened safely") }
            }
        }
        guard let crashRoot, !evidence.identities.isEmpty else { return observed }
        do {
            guard let reports = try ContainedFileSystem(root: crashRoot.deletingLastPathComponent())
                .pinDirectoryIfPresent(at: SafeRelativePath(crashRoot.lastPathComponent)) else { return observed }
            try RecordingCollectors.visitCrashReports(in: reports, identities: evidence.identities, names: evidence.names) { data, report, identity in
                guard count < 10, seen.insert(Self.digest(data)).inserted else { return }
                count += 1
                observed.append(.init(time: report.exitTime, game: evidence.games.contains(identity)))
                try staging.addCrash(report, at: SafeRelativePath("crash/\(count).ips"))
            }
        } catch {
            try Task.checkCancellation()
            staging.omissions.append("late crash reports: could not check or sanitize")
        }
        return observed
    }

    private static func digest(_ data: Data) -> Digest {
        var hasher = StreamingHasher(.sha256)
        hasher.update(data)
        return hasher.finalize()
    }

    private func stageSamples(source: ContainedFileSystem, staging: inout Staging) throws {
        guard let hang = try? source.pinDirectoryIfPresent(at: FreezeCapture.hang) else { return }
        for name in try hang.contentsOfRootDirectory(maximumEntries: 10)
            where name.description.wholeMatch(of: /[0-9]{6}(?:-[0-9]{1,2})?/) != nil {
            guard let capture = try? hang.pinDirectoryIfPresent(at: name) else {
                staging.omissions.append("hang/\(name): omitted because it could not be opened safely")
                continue
            }
            for file in try capture.contentsOfRootDirectory(maximumEntries: 8)
                where file.description.wholeMatch(of: /[0-9]{1,10}-[0-9]{1,20}\.sample/) != nil {
                try staging.addSample(file, from: capture, as: SafeRelativePath("hang/\(name)/\(file)"))
            }
        }
    }

    public static func diagnosticRecordings(paths: AppPaths) throws -> [DiagnosticRecording] {
        let store = RecordingStore(paths: paths)
        var latest: [String: DiagnosticRecording] = [:]
        for entry in try store.list().reversed() where entry.manifest.endedAt != nil && latest[entry.manifest.game] == nil {
            guard let (_, manifest) = try? store.openFinished(entry.name) else { continue }
            latest[manifest.game] = DiagnosticRecording(game: manifest.game, folder: entry.name,
                wine: manifest.logIdentities?.wine, timeline: manifest.logIdentities?.timeline,
                digests: Set([manifest.launch?.digest].compactMap { $0 }), summarySanitized: manifest.summarySanitized == true)
        }
        return latest.values.sorted { $0.game < $1.game }
    }

    private struct Staging {
        let fs: ContainedFileSystem
        let sanitizer: LogSanitizer
        let wineReservation: Int
        var remaining: Int
        var omissions: [String] = []
        private var ancillaryAllowance: Int { max(0, remaining - wineReservation) }

        mutating func add(_ path: SafeRelativePath, from source: ContainedFileSystem,
            as destination: SafeRelativePath? = nil, completeLastLine: Bool = false) throws {
            let destination = destination ?? path
            do {
                guard let size = try source.size(at: path, requiringSingleLink: true) else { return }
                let allowance = ancillaryAllowance
                guard size <= 65 << 20, size <= allowance else {
                    omissions.append("\(destination): omitted for archive size limit")
                    return
                }
                let input = try source.openForReading(at: path)
                defer { try? input.close() }
                let output = try fs.openForWriting(at: destination, truncate: true)
                defer { try? output.close() }
                let result: LogSanitizer.CopyResult
                if path == RecordingCollectors.gameLog, size == 32 << 20 {
                    let head = try sanitizer.copy(from: input, to: output, range: 0..<(8 << 20), outputLimit: allowance)
                    let tail = try sanitizer.copyUnityTail(from: input, to: output, range: (8 << 20)..<size,
                        outputLimit: allowance - head.bytes)
                    if tail.bytes == 0, !tail.exhaustedBudget {
                        omissions.append("game.log: tail discarded because no complete Unity record was found")
                    }
                    result = .init(bytes: head.bytes + tail.bytes, exhaustedBudget: head.exhaustedBudget || tail.exhaustedBudget)
                } else {
                    result = try sanitizer.copy(from: input, to: output, range: 0..<size, outputLimit: allowance,
                        includeFinalLine: completeLastLine)
                }
                guard !result.exhaustedBudget else { throw LauncherError.io("Sanitized file exceeds export size limit") }
                remaining -= result.bytes
            } catch {
                try? fs.removeFile(at: destination)
                try Task.checkCancellation()
                omissions.append("\(destination): omitted because it could not be sanitized")
            }
        }

        mutating func addCrash(_ report: RecordingCrashReport, at path: SafeRelativePath) throws {
            let sanitizer = sanitizer
            try addStructured(path) { try report.sanitized(using: sanitizer) }
        }

        mutating func addSample(_ path: SafeRelativePath, from source: ContainedFileSystem, as destination: SafeRelativePath) throws {
            let sanitizer = sanitizer
            try addStructured(destination) {
                guard try source.size(at: path, requiringSingleLink: true) != nil else {
                    throw LauncherError.io("Sample missing")
                }
                let data = try source.readFile(at: path, maxBytes: FreezeCapture.sampleLimit)
                return try RecordingSampleReport.sanitized(data, using: sanitizer)
            }
        }

        private mutating func addStructured(_ path: SafeRelativePath, content: () throws -> Data) throws {
            do {
                let data = try content()
                guard data.count <= ancillaryAllowance else {
                    omissions.append("\(path): omitted for archive size limit")
                    return
                }
                try fs.writeLaunchAtomically(data, to: path)
                remaining -= data.count
            } catch {
                try Task.checkCancellation()
                omissions.append("\(path): omitted because it could not be sanitized")
            }
        }

        mutating func addWine(from source: ContainedFileSystem) throws {
            let path = RecordingStore.wine
            do {
                guard let size = try source.size(at: path, requiringSingleLink: true), size <= 384 << 20 else {
                    throw LauncherError.io("Invalid Wine log size")
                }
                let input = try source.openForReading(at: path)
                defer { try? input.close() }
                let output = try fs.openForWriting(at: path, truncate: true)
                defer { try? output.close() }
                if size <= remaining {
                    let result = try sanitizer.copy(from: input, to: output, range: 0..<size, outputLimit: remaining)
                    if !result.exhaustedBudget { remaining -= result.bytes; return }
                    try output.truncate(atOffset: 0)
                    try output.seek(toOffset: 0)
                }
                let marker = Data("[… Wine log shortened for archive size limit …]\n".utf8)
                guard remaining > marker.count else { throw LauncherError.io("No space for Wine excerpts") }
                let headBudget = min(64 << 20, (remaining - marker.count) / 3)
                let head = try sanitizer.copy(from: input, to: output, range: 0..<min(size / 2, Int64(headBudget)),
                    outputLimit: headBudget)
                try output.write(contentsOf: marker)
                let tailOffset = head.bytes + marker.count
                let tailBudget = remaining - tailOffset
                var tailBytes = min(size / 2, Int64(tailBudget))
                while true {
                    let tail = try sanitizer.copy(from: input, to: output, range: (size - tailBytes)..<size,
                        outputLimit: tailBudget)
                    if !tail.exhaustedBudget {
                        remaining -= tailOffset + tail.bytes
                        break
                    }
                    try output.truncate(atOffset: UInt64(tailOffset))
                    try output.seek(toOffset: UInt64(tailOffset))
                    tailBytes /= 2
                }
                omissions.append("wine.log: retained the beginning and end within the archive size limit")
            } catch {
                try? fs.removeFile(at: path)
                try Task.checkCancellation()
                omissions.append("wine.log: omitted because it could not be sanitized")
            }
        }

        func addSummary(_ report: String, budget: Int) throws {
            let notice = "Check this archive for private details before you share it.\n"
            let notes = omissions.prefix(100).map(sanitizer.sanitizeFileNote)
            let suffix = Data((notes.joined(separator: "\n") + (notes.isEmpty ? "" : "\n") + notice).utf8)
            let output = try fs.openForWriting(at: RecordingSummary.path, truncate: true)
            defer { try? output.close() }
            var available = max(0, budget - suffix.count)
            for line in report.split(separator: "\n") where line != notice.dropLast() {
                let bytes = Data((String(line) + "\n").utf8)
                if bytes.count > available { break }
                try output.write(contentsOf: bytes)
                available -= bytes.count
            }
            if suffix.count <= budget { try output.write(contentsOf: suffix) }
            else { try output.write(contentsOf: Data(notice.utf8)) }
        }
    }
}
