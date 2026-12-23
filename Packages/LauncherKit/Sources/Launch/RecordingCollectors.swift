// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Darwin
import Foundation
import LauncherCore

struct RecordingPrefix: Codable, Sendable {
    let name: SafeRelativePath
    let identity: FileSystemIdentity
}

struct RecordingCollectors: Sendable {
    let paths: AppPaths
    let runner: any ProcessRunner
    let crashRoot: URL?
    let timeoutWait: @Sendable (Duration) async throws -> Void

    static let gameLog = try! SafeRelativePath("game.log")
    static let systemLog = try! SafeRelativePath("system.log")
    static let crash = try! SafeRelativePath("crash")
    static let systemLimit = 32 << 20
    private static let maxIdentities = 256

    init(paths: AppPaths, runner: any ProcessRunner, crashRoot: URL?,
        timeoutWait: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.paths = paths
        self.runner = runner
        self.crashRoot = crashRoot
        self.timeoutWait = timeoutWait
    }

    /// The recording lock spans these per-file, durable receipts. Reopening
    /// after interruption repeats only work whose receipt did not publish.
    func collect(in folder: ContainedFileSystem, manifest: RecordingManifest) async throws -> RecordingManifest {
        guard let endedAt = manifest.endedAt, endedAt >= manifest.startedAt else { return manifest }
        let interval = manifest.startedAt...endedAt
        var result = manifest
        var collected = manifest.collected ?? [:]
        let evidence = (try? Self.timelineEvidence(in: folder, manifest: manifest)) ?? TimelineEvidence()
        if collected["game.log"] == nil {
            do {
                if let prefix = manifest.prefix, let root = try openPrefix(prefix),
                    try Self.copyPlayerLog(game: manifest.game, prefix: root, to: folder, interval: interval) {
                    collected["game.log"] = "collected"
                } else { collected["game.log"] = "no fresh Player.log in the recorded prefix" }
            } catch { collected["game.log"] = "could not copy Player.log" }
            try Self.checkpoint(collected, manifest: &result, in: folder)
        }
        if collected["system.log"] == nil {
            do {
                try await collectSystemLog(to: folder, interval: interval, identities: evidence.identities, freezes: evidence.freezes)
                collected["system.log"] = "collected"
            } catch { collected["system.log"] = "log show unavailable, failed or timed out" }
            try Self.checkpoint(collected, manifest: &result, in: folder)
        }
        if collected["crash/"] == nil {
            do {
                let count = try copyCrashReports(to: folder, identities: evidence.identities)
                collected["crash/"] = count == 0 ? "no matching crash report" : "collected \(count)"
            } catch { collected["crash/"] = "could not read or copy crash reports" }
            try Self.checkpoint(collected, manifest: &result, in: folder)
        }
        return result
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

    func collectSystemLog(to folder: ContainedFileSystem, interval: ClosedRange<Date>,
        identities: [ProcessIdentity], freezes: [Date]) async throws {
        let clock = ContinuousClock(), deadline = clock.now.advanced(by: .seconds(60))
        let segments = Self.windows(interval: interval, freezes: freezes)
        let predicate = Self.predicate(pids: Set(identities.prefix(Self.maxIdentities).map(\.pid)).filter { $0 > 0 }.sorted())
        let date = DateFormatter()
        date.locale = Locale(identifier: "en_US_POSIX")
        date.timeZone = .gmt
        date.dateFormat = "yyyy-MM-dd HH:mm:ssZ"
        let temporary = try SafeRelativePath(".system-log-\(UUID().uuidString)")
        let output = try folder.openForWriting(at: temporary, truncate: true)
        defer { try? output.close(); try? folder.removeFile(at: temporary) }
        var remaining = Self.systemLimit
        for segment in segments where remaining > 0 {
            let arguments = ["show", "--style", "compact", "--start", date.string(from: segment.lowerBound),
                "--end", date.string(from: segment.upperBound), "--info", "--no-pager", "--color", "none",
                "--predicate", predicate]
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

    func copyCrashReports(to folder: ContainedFileSystem, identities: [ProcessIdentity]) throws -> Int {
        guard let crashRoot, !identities.isEmpty else { return 0 }
        let parent = try ContainedFileSystem(root: crashRoot.deletingLastPathComponent())
        guard let source = try parent.pinDirectoryIfPresent(at: SafeRelativePath(crashRoot.lastPathComponent)) else { return 0 }
        return try Self.copyCrashReports(from: source, to: folder, identities: identities)
    }

    static func copyCrashReports(from source: ContainedFileSystem, to folder: ContainedFileSystem,
        identities: [ProcessIdentity]) throws -> Int {
        var count = 0
        try visitCrashReports(in: source, identities: identities) { data in
            count += 1
            try folder.writeLaunchAtomically(data, to: SafeRelativePath("crash/\(count).ips"))
        }
        return count
    }

    static func visitCrashReports(in source: ContainedFileSystem, identities: [ProcessIdentity],
        consume: (Data) throws -> Void) throws {
        guard !identities.isEmpty else { return }
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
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
                reportMatches(data, identities: identities, formatter: formatter) else { continue }
            try consume(data)
            count += 1
        }
    }

    private static func reportMatches(_ data: Data, identities: [ProcessIdentity], formatter: DateFormatter) -> Bool {
        let records: [Data]
        if let lineEnd = data.firstIndex(of: 10), data.index(after: lineEnd) < data.endIndex {
            records = [data, data.prefix(upTo: lineEnd), data.suffix(from: data.index(after: lineEnd))]
        } else { records = [data] }
        for record in records {
            guard let fields = (try? JSONSerialization.jsonObject(with: record)) as? [String: Any],
                let pid = fields["pid"] as? Int32, pid > 0, let start = fields["procLaunch"] as? String, start.utf8.count <= 64 else { continue }
            formatter.dateFormat = start.contains(".") ? "yyyy-MM-dd HH:mm:ss.SSS Z" : "yyyy-MM-dd HH:mm:ss Z"
            guard let date = formatter.date(from: start) else { continue }
            if identities.contains(where: { $0.pid == pid && abs(Double($0.startTime) / 1e6 - date.timeIntervalSince1970) <= 2 }) { return true }
        }
        return false
    }

    struct TimelineEvidence {
        var identities: [ProcessIdentity] = []
        var freezes: [Date] = []
    }

    static func timelineEvidence(in folder: ContainedFileSystem, manifest: RecordingManifest) throws -> TimelineEvidence {
        guard let identity = manifest.logIdentities?.timeline,
            try folder.privateContentModificationDate(at: RecordingStore.timeline, matching: identity) != nil else { return TimelineEvidence() }
        var result = TimelineEvidence()
        var seen = Set<ProcessIdentity>()
        try RecordingText.lines(in: folder, path: RecordingStore.timeline) { line in
            if result.identities.count < maxIdentities, line.contains(" process appeared ") {
                let fields = line.split(separator: " ").suffix(3)
                guard let pidField = fields.first, pidField.hasPrefix("pid="),
                    let pid = Int32(pidField.dropFirst(4)), pid > 0,
                    let startField = fields.dropFirst().first, startField.hasPrefix("start="),
                    let start = UInt64(startField.dropFirst(6)) else { return }
                let identity = ProcessIdentity(pid: pid, startTime: start)
                if seen.insert(identity).inserted { result.identities.append(identity) }
            } else if result.freezes.count < 10, line.hasSuffix("freeze capture started"),
                let stamp = line.split(separator: " ").first, let date = RecordingText.timestamp(stamp) {
                result.freezes.append(date)
            }
        }
        return result
    }

    static func publish(_ path: SafeRelativePath, in folder: ContainedFileSystem, write: (FileHandle) throws -> Void) throws {
        let temporary = try SafeRelativePath(".collection-\(UUID().uuidString)")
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
        deadline: ContinuousClock.Instant? = nil, consume: (String) throws -> Void) throws {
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
        if !oversized, !bytes.isEmpty { try consume(String(decoding: bytes, as: UTF8.self)) }
    }
}
