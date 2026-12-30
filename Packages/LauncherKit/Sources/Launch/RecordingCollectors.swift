// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Darwin
import Foundation
import LauncherCore

struct RecordingPrefix: Codable, Sendable {
    let name: SafeRelativePath
    let identity: FileSystemIdentity
}

package struct RecordingCollectors: Sendable {
    let paths: AppPaths
    let runner: any ProcessRunner
    let crashRoot: URL?
    let disk: any DiskSpaceProbe
    let timeoutWait: @Sendable (Duration) async throws -> Void

    static let gameLog = try! SafeRelativePath("game.log")
    static let systemLog = try! SafeRelativePath("system.log")
    static let crash = try! SafeRelativePath("crash")
    static let systemLimit = 32 << 20
    static let minimumFreeBytes: Int64 = 2 << 30
    static let summaryReservation: Int64 = 1 << 20
    private static let receiptLimits: [String: Int64] = ["game.log": 32 << 20, "system.log": 32 << 20, "crash/": 80 << 20]

    static func selectsSystemLog(_ manifest: RecordingManifest) -> Bool {
        manifest.profile != "custom" || manifest.topics.contains("systemLog")
    }

    static func reservation(for manifest: RecordingManifest) -> Int64 {
        receiptLimits.reduce(0) { total, entry in
            guard manifest.collected?[entry.key] == nil,
                entry.key != "system.log" || selectsSystemLog(manifest) else { return total }
            return total + entry.value
        }
    }
    private static let maxIdentities = 256

    init(paths: AppPaths, runner: any ProcessRunner, crashRoot: URL?, disk: any DiskSpaceProbe = SystemDiskSpaceProbe(),
        timeoutWait: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.paths = paths
        self.runner = runner
        self.crashRoot = crashRoot
        self.disk = disk
        self.timeoutWait = timeoutWait
    }

    /// The recording lock spans these per-file, durable receipts. Reopening
    /// after interruption repeats only work whose receipt did not publish.
    func collect(in folder: ContainedFileSystem, manifest: RecordingManifest) async throws -> RecordingManifest {
        guard let endedAt = manifest.endedAt, endedAt >= manifest.startedAt else { return manifest }
        var result = manifest
        var collected = manifest.collected ?? [:]
        if !Self.selectsSystemLog(manifest), collected["system.log"] != "not selected" {
            collected["system.log"] = "not selected"
            try Self.checkpoint(collected, manifest: &result, in: folder)
        }
        let reservation = Self.reservation(for: result)
        guard reservation > 0, try hasRoom(in: folder, keeping: reservation) else { return result }
        let interval = manifest.startedAt...endedAt
        let needsEvidence = collected["system.log"] == nil || collected["crash/"] == nil
        let evidence = needsEvidence ? (try? Self.timelineEvidence(in: folder, manifest: manifest)) ?? TimelineEvidence() : TimelineEvidence()
        if collected["game.log"] == nil, try hasRoom(in: folder, keeping: 32 << 20) {
            do {
                if let prefix = manifest.prefix, let root = try openPrefix(prefix),
                    try Self.copyPlayerLog(game: manifest.game, prefix: root, to: folder, interval: interval) {
                    collected["game.log"] = "collected"
                } else { collected["game.log"] = "no fresh Player.log in the recorded prefix" }
            } catch { collected["game.log"] = "could not copy Player.log" }
            try Self.checkpoint(collected, manifest: &result, in: folder)
        }
        if collected["system.log"] == nil, try hasRoom(in: folder, keeping: 32 << 20) {
            do {
                let limited = try await collectSystemLog(to: folder, interval: interval, identities: evidence.identities,
                    freezes: evidence.freezes, confirmedThrough: evidence.confirmedThrough)
                collected["system.log"] = limited ? "collected (32 MiB output limit)" : "collected"
            } catch LauncherError.io("Process timed out") { collected["system.log"] = "log show timed out" }
            catch LauncherError.io("log show failed") { collected["system.log"] = "log show unavailable (non-zero exit)" }
            catch { collected["system.log"] = "could not collect system log" }
            try Self.checkpoint(collected, manifest: &result, in: folder)
        }
        if collected["crash/"] == nil, try hasRoom(in: folder, keeping: 80 << 20) {
            do {
                let count = try copyCrashReports(to: folder, identities: evidence.identities, names: evidence.names)
                collected["crash/"] = count == 0 ? "no matching crash report" : "collected \(count)"
            } catch { collected["crash/"] = "could not read or copy crash reports" }
            try Self.checkpoint(collected, manifest: &result, in: folder)
        }
        return result
    }

    func hasRoom(in folder: ContainedFileSystem, keeping payload: Int64) throws -> Bool {
        try folder.availableBytes(using: disk) >= Self.minimumFreeBytes + Self.summaryReservation + payload
    }

    private static func checkpoint(_ collected: [String: String], manifest: inout RecordingManifest,
        in folder: ContainedFileSystem) throws {
        try Task.checkCancellation()
        manifest.collected = collected
        try RecordingStore.write(manifest, fs: folder)
    }

    private func openPrefix(_ prefix: RecordingPrefix) throws -> ContainedFileSystem? {
        guard prefix.name.components.count == 1,
            let prefixes = try ContainedFileSystem(root: paths.root).pinDirectoryIfPresent(at: SafeRelativePath("Prefixes")),
            let pinned = try prefixes.pinDirectoryIfPresent(at: prefix.name), try pinned.rootIdentity() == prefix.identity else { return nil }
        return pinned
    }

    static func copyPlayerLog(game: String, prefix: ContainedFileSystem, to output: ContainedFileSystem,
        interval: ClosedRange<Date>) throws -> Bool {
        guard let users = try prefix.pinDirectoryIfPresent(at: SafeRelativePath("drive_c/users")) else { return false }
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        var newest: (path: SafeRelativePath, stamp: Date)?
        for user in try users.contentsOfRootDirectory(maximumEntries: 32) {
            for relative in LaunchLogFiles.gameLogPaths(for: game) where relative.components.last == "Player.log" {
                let path = try SafeRelativePath("\(user)/\(relative)")
                guard ContinuousClock.now < deadline else { throw LauncherError.io("Player.log collection timed out") }
                guard let handle = try? users.openForReading(at: path) else { continue }
                defer { try? handle.close() }
                let file = try metadata(handle)
                guard interval.contains(file.date), newest.map({ $0.stamp < file.date }) ?? true else { continue }
                newest = (path, file.date)
            }
        }
        guard let newest else { return false }
        let input = try users.openForReading(at: newest.path)
        defer { try? input.close() }
        let original = try metadata(input)
        guard original.date == newest.stamp else { return false }
        try publish(Self.gameLog, in: output) { destination in
            let head = min(original.size, 8 << 20)
            let tail = min(original.size - head, 24 << 20)
            try copy(input, to: destination, byteCount: head, deadline: deadline)
            try input.seek(toOffset: UInt64(original.size - tail))
            try copy(input, to: destination, byteCount: tail, deadline: deadline)
            let current = try metadata(input)
            guard current == original else { throw LauncherError.io("Player.log changed during collection") }
        }
        return true
    }

    private static func metadata(_ file: FileHandle) throws -> (size: Int64, date: Date) {
        var info = stat()
        guard fstat(file.fileDescriptor, &info) == 0, info.st_nlink == 1, info.st_uid == geteuid(),
            info.st_size >= 0 else { throw LauncherError.io("Invalid diagnostic input") }
        return (info.st_size, Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9))
    }

    private static func copy(_ input: FileHandle, to output: FileHandle, byteCount: Int64,
        deadline: ContinuousClock.Instant) throws {
        var remaining = byteCount
        while remaining > 0 {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw LauncherError.io("Player.log collection timed out") }
            guard let data = try input.read(upToCount: Int(min(remaining, 64 << 10))), !data.isEmpty else {
                throw LauncherError.io("Truncated diagnostic input")
            }
            try output.write(contentsOf: data)
            remaining -= Int64(data.count)
        }
    }

    @discardableResult func collectSystemLog(to folder: ContainedFileSystem, interval: ClosedRange<Date>,
        identities: [ProcessIdentity], freezes: [Date], confirmedThrough: [ProcessIdentity: Date] = [:]) async throws -> Bool {
        let clock = ContinuousClock(), deadline = clock.now.advanced(by: .seconds(60))
        let segments = Self.windows(interval: interval, freezes: freezes)
        let queries = segments.flatMap {
            Self.verifiedQueries(in: $0, identities: identities.prefix(Self.maxIdentities),
                confirmedThrough: confirmedThrough, limit: max(2, 24 / segments.count))
        }
        let date = DateFormatter()
        date.locale = Locale(identifier: "en_US_POSIX")
        date.timeZone = .gmt
        date.dateFormat = "yyyy-MM-dd HH:mm:ssZ"
        let temporary = try SafeRelativePath(".system-log.collecting")
        let output = try folder.openForWriting(at: temporary, truncate: true)
        defer { try? output.close(); try? folder.removeFile(at: temporary) }
        var remaining = Self.systemLimit
        for (segment, pids) in queries where remaining > 0 {
            let arguments = ["show", "--style", "compact", "--start", date.string(from: segment.lowerBound),
                "--end", date.string(from: segment.upperBound), "--info", "--no-pager", "--color", "none",
                "--predicate", Self.predicate(pids: pids)]
            let result = try await runner.run(URL(fileURLWithPath: "/usr/bin/log"), arguments: arguments,
                environment: [:], currentDirectory: nil, timeout: clock.now.duration(to: deadline), timeoutWait: timeoutWait)
            guard result.exitCode == 0 else { throw LauncherError.io("log show failed") }
            var bytes = result.stdout.prefix(remaining)
            if bytes.count == remaining {
                if let newline = bytes.lastIndex(of: 10) { bytes = bytes[...newline] }
                else { bytes = bytes.prefix(0) }
                remaining = 0
            } else { remaining -= bytes.count }
            try output.write(contentsOf: bytes)
        }
        try output.close()
        try folder.rename(from: temporary, to: Self.systemLog)
        return remaining == 0
    }

    private static func windows(interval: ClosedRange<Date>, freezes: [Date]) -> [ClosedRange<Date>] {
        guard interval.upperBound.timeIntervalSince(interval.lowerBound) > 1800 else { return [interval] }
        var windows = [interval.lowerBound...interval.lowerBound.addingTimeInterval(300),
            interval.upperBound.addingTimeInterval(-1500)...interval.upperBound]
        for freeze in freezes.prefix(10) where interval.contains(freeze) {
            let lower = max(interval.lowerBound, freeze.addingTimeInterval(-120))
            let upper = min(interval.upperBound, freeze.addingTimeInterval(120))
            windows.append(lower...upper)
        }
        var merged: [ClosedRange<Date>] = []
        for window in windows.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = merged.last, last.upperBound >= window.lowerBound {
                merged[merged.count - 1] = last.lowerBound...max(last.upperBound, window.upperBound)
            } else { merged.append(window) }
        }
        return merged
    }

    /// Split the fixed collection windows so PID predicates only run between a
    /// recorded kernel start and the last instant that identity was seen alive.
    /// In a busy process tree, keep fixed macOS filters if subdivision exceeds
    /// the command budget. The log tool dates have whole-second precision.
    private static func verifiedQueries(in window: ClosedRange<Date>, identities: ArraySlice<ProcessIdentity>,
        confirmedThrough: [ProcessIdentity: Date], limit: Int) -> [(ClosedRange<Date>, [Int32])] {
        let lifetimes: [(Int32, ClosedRange<Date>)] = identities.compactMap { identity in
            guard identity.pid > 0, let seen = confirmedThrough[identity] else { return nil }
            let start = Date(timeIntervalSince1970: (Double(identity.startTime) / 1e6).rounded(.up))
            let end = Date(timeIntervalSince1970: seen.timeIntervalSince1970.rounded(.down))
            let windowStart = Date(timeIntervalSince1970: window.lowerBound.timeIntervalSince1970.rounded(.up))
            let windowEnd = Date(timeIntervalSince1970: window.upperBound.timeIntervalSince1970.rounded(.down))
            let lower = max(windowStart, start), upper = min(windowEnd, end)
            return lower < upper ? (identity.pid, lower...upper) : nil
        }
        guard !lifetimes.isEmpty else { return [(window, [])] }
        let points = Set([window.lowerBound, window.upperBound] + lifetimes.flatMap { [$0.1.lowerBound, $0.1.upperBound] }).sorted()
        var queries: [(ClosedRange<Date>, [Int32])] = []
        for (start, end) in zip(points, points.dropFirst()) {
            let lower = Date(timeIntervalSince1970: start.timeIntervalSince1970.rounded(.down))
            let upper = Date(timeIntervalSince1970: end.timeIntervalSince1970.rounded(.down))
            let pids = Set(lifetimes.compactMap { pid, life in life.contains(lower) && life.contains(upper) ? pid : nil }).sorted()
            if let previous = queries.last, previous.1 == pids {
                queries[queries.count - 1] = (previous.0.lowerBound...end, pids)
            } else { queries.append((start...end, pids)) }
            if queries.count > limit { return [(window, [])] }
        }
        return queries
    }

    private static func predicate(pids: [Int32]) -> String {
        var clauses = [
            #"(process == "kernel" AND (eventMessage CONTAINS[c] "AGX" OR eventMessage CONTAINS[c] "GPU" OR eventMessage CONTAINS[c] "memorystatus"))"#,
            #"process == "thermalmonitord""#,
            #"(process == "coreaudiod" AND (messageType == error OR messageType == fault))"#,
        ]
        if !pids.isEmpty {
            let joined = pids.map(String.init).joined(separator: ",")
            clauses.append("""
                (processIdentifier IN {\(joined)} AND NOT (subsystem IN {"com.apple.cache_delete","com.apple.metal.hud","com.apple.xpc","com.apple.appintents","com.apple.corespotlight"}) AND sender != "libMTLHud.dylib")
                """)
            let mentions = pids.map { "eventMessage MATCHES[c] \".*[^0-9]\($0)([^0-9].*|$)|\($0)([^0-9].*|$)\"" }.joined(separator: " OR ")
            clauses.append("(subsystem == \"com.apple.gamepolicyd\" AND (\(mentions)))")
        }
        return clauses.joined(separator: " OR ")
    }

    func copyCrashReports(to folder: ContainedFileSystem, identities: [ProcessIdentity], names: [ProcessIdentity: String]) throws -> Int {
        guard let crashRoot, !identities.isEmpty else { return 0 }
        let parent = try ContainedFileSystem(root: crashRoot.deletingLastPathComponent())
        guard let source = try parent.pinDirectoryIfPresent(at: SafeRelativePath(crashRoot.lastPathComponent)) else { return 0 }
        return try Self.copyCrashReports(from: source, to: folder, identities: identities, names: names)
    }

    static func copyCrashReports(from source: ContainedFileSystem, to folder: ContainedFileSystem,
        identities: [ProcessIdentity], names: [ProcessIdentity: String]) throws -> Int {
        var count = 0
        try visitCrashReports(in: source, identities: identities, names: names) { data, _, _ in
            count += 1
            try folder.writeLaunchAtomically(data, to: SafeRelativePath("crash/\(count).ips"))
        }
        return count
    }

    static func visitCrashReports(in source: ContainedFileSystem, identities: [ProcessIdentity], names: [ProcessIdentity: String],
        consume: (Data, RecordingCrashReport, ProcessIdentity) throws -> Void) throws {
        guard !identities.isEmpty else { return }
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        let candidates = try source.contentsOfRootDirectory(maximumEntries: 2048).sorted { $0.description > $1.description }
        var examinedBytes: Int64 = 0
        var count = 0
        for path in candidates where path.description.hasSuffix(".ips") {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline, examinedBytes < 160 << 20, count < 10 else { break }
            guard let size = try? source.size(at: path, requiringSingleLink: true), size > 0, size <= 8 << 20,
                let input = try? source.openForReading(at: path) else { continue }
            defer { try? input.close() }
            examinedBytes += size
            guard let data = try? input.read(upToCount: (8 << 20) + 1), data.count == size,
                (try? metadata(input).size) == size,
                let report = RecordingCrashReport(data),
                let identity = report.identity(in: identities, names: names) else { continue }
            try consume(data, report, identity)
            count += 1
        }
    }

    struct TimelineEvidence {
        var identities: [ProcessIdentity] = []
        var names: [ProcessIdentity: String] = [:]
        var games: Set<ProcessIdentity> = []
        var freezes: [Date] = []
        var confirmedThrough: [ProcessIdentity: Date] = [:]
    }

    static func timelineEvidence(in folder: ContainedFileSystem, manifest: RecordingManifest) throws -> TimelineEvidence {
        guard let identity = manifest.logIdentities?.timeline,
            try folder.privateContentModificationDate(at: RecordingStore.timeline, matching: identity) != nil,
            let bytes = try folder.size(at: RecordingStore.timeline), bytes <= 65 << 20 else { return TimelineEvidence() }
        var result = TimelineEvidence()
        var seen = Set<ProcessIdentity>()
        try RecordingText.lines(in: folder, path: RecordingStore.timeline, deadline: ContinuousClock.now.advanced(by: .seconds(10))) { line in
            if line.contains(" process appeared ") || line.contains(" process exited ") {
                let entry = line.split(separator: " ", maxSplits: 1)
                guard entry.count == 2, let timestamp = RecordingText.timestamp(entry[0]) else { return }
                let exited = entry[1].hasPrefix("process exited ")
                guard exited || entry[1].hasPrefix("process appeared ") else { return }
                let words = line.split(separator: " ")
                let hasSeen = words.last?.hasPrefix("seen=") == true
                let fields = words.suffix(hasSeen ? 4 : 3)
                guard let pidField = fields.first, pidField.hasPrefix("pid="),
                    let pid = Int32(pidField.dropFirst(4)), pid > 0,
                    let startField = fields.dropFirst().first, startField.hasPrefix("start="),
                    let start = UInt64(startField.dropFirst(6)) else { return }
                let started = Double(start) / 1e6
                guard started >= manifest.startedAt.timeIntervalSince1970 - 2,
                    manifest.endedAt.map({ started <= $0.timeIntervalSince1970 + 2 }) ?? true else { return }
                let identity = ProcessIdentity(pid: pid, startTime: start)
                if !seen.contains(identity) {
                    guard !exited, result.identities.count < maxIdentities else { return }
                    seen.insert(identity)
                    result.identities.append(identity)
                    let description = entry[1]
                    if let boundary = description.range(of: " pid=", options: .backwards) {
                        let name = description[..<boundary.lowerBound].dropFirst("process appeared ".count)
                        if !name.isEmpty { result.names[identity] = String(name) }
                    }
                    if fields.dropFirst(2).first == "game=yes" { result.games.insert(identity) }
                }
                // Older timelines can verify crash identities but lack a pre-scan time bound.
                if hasSeen {
                    guard let field = fields.last, field.hasPrefix("seen="), let seconds = Double(field.dropFirst(5)),
                        seconds.isFinite else { return }
                    let last = min(timestamp, Date(timeIntervalSince1970: seconds))
                    guard last.timeIntervalSince1970 >= started else { return }
                    result.confirmedThrough[identity] = max(result.confirmedThrough[identity] ?? last, last)
                }
            } else if result.freezes.count < 10, line.hasSuffix("freeze capture started"),
                let stamp = line.split(separator: " ").first, let date = RecordingText.timestamp(stamp) {
                result.freezes.append(date)
            }
        }
        return result
    }

    static func publish(_ path: SafeRelativePath, in folder: ContainedFileSystem, write: (FileHandle) throws -> Void) throws {
        let temporary = try SafeRelativePath(".collection-working")
        let handle = try folder.openForWriting(at: temporary, truncate: true)
        defer { try? handle.close(); try? folder.removeFile(at: temporary) }
        try write(handle)
        try handle.close()
        try folder.rename(from: temporary, to: path)
    }
}

enum RecordingText {
    static func timestamp(_ stamp: Substring) -> Date? {
        let value = stamp.hasPrefix("~") ? stamp.dropFirst() : stamp
        return try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(String(value))
    }

    /// Bounded line assembly, including a line split across read blocks.
    static func lines(in fs: ContainedFileSystem, path: SafeRelativePath, maximumLine: Int = 64 << 10,
        deadline: ContinuousClock.Instant? = nil, includePartial: Bool = true, consume: (String) throws -> Void) throws {
        var bytes = Data()
        var oversized = false
        try fs.readFile(at: path) { chunk in
            if let deadline, ContinuousClock.now >= deadline { throw LauncherError.io("Recording text scan timed out") }
            var start = chunk.startIndex
            while start < chunk.endIndex {
                let end = chunk[start...].firstIndex(of: 10) ?? chunk.endIndex
                if !oversized {
                    if end - start <= maximumLine - bytes.count { bytes.append(chunk[start..<end]) }
                    else { oversized = true }
                }
                if end == chunk.endIndex { break }
                if !oversized { try consume(String(decoding: bytes, as: UTF8.self)) }
                bytes.removeAll(keepingCapacity: true)
                oversized = false
                start = end + 1
            }
        }
        if includePartial, !oversized, !bytes.isEmpty { try consume(String(decoding: bytes, as: UTF8.self)) }
    }
}
