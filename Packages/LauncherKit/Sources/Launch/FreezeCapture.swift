// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore

public struct FreezeCaptureResult: Sendable {
    public let processes: Int
    public let directory: URL

    public init(processes: Int, directory: URL) {
        self.processes = processes; self.directory = directory
    }
}

struct FreezeCapture: Sendable {
    static let maximumCaptures = 10
    static let sampleLimit = 8 << 20
    static let hang = try! SafeRelativePath("hang")

    let runner: any ProcessRunner
    var timeoutWait: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }

    static let unavailable = LauncherError.busy("Freeze capture unavailable")
    static func count(in fs: ContainedFileSystem) throws -> Int {
        guard let hang = try fs.pinDirectoryIfPresent(at: hang) else { return 0 }
        return try hang.contentsOfRootDirectory(maximumEntries: maximumCaptures).count
    }

    func run(in fs: ContainedFileSystem, directory: URL, at date: Date, timeZone: TimeZone,
        processes: [ProcessIdentity], games: Set<ProcessIdentity>,
        isAlive: @escaping @Sendable (ProcessIdentity) -> Bool, isRecording: @escaping @Sendable () -> Bool,
        started: @Sendable () -> Void = {}, finished: @Sendable (Int) -> Void = { _ in }) async throws -> FreezeCaptureResult {
        guard isRecording(), !processes.isEmpty, try Self.count(in: fs) < Self.maximumCaptures else { throw Self.unavailable }
        let hang = try fs.pinOrCreateChildDirectory(at: Self.hang).directory
        let entries = try hang.contentsOfRootDirectory(maximumEntries: Self.maximumCaptures)
        guard entries.count < Self.maximumCaptures else { throw Self.unavailable }
        let names = Set(entries.map(\.description))
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "HHmmss"
        let stamp = formatter.string(from: date)
        guard let name = (1...Self.maximumCaptures).lazy.map({ $0 == 1 ? stamp : "\(stamp)-\($0)" })
            .first(where: { !names.contains($0) }) else { throw Self.unavailable }
        let output = try hang.createExclusiveDirectory(at: SafeRelativePath(name))
        started()
        var written = 0
        defer { finished(written) }

        var seen = Set<ProcessIdentity>()
        let ordered = (processes.filter(games.contains) + processes.filter { !games.contains($0) })
            .filter { seen.insert($0).inserted && $0.pid > 0 }.prefix(8)

        // Start the game sampler first. Subsequent processes run in pairs.
        for (index, group) in [Array(ordered.prefix(1)), Array(ordered.dropFirst())].enumerated() where !group.isEmpty {
            let width = index == 0 ? 1 : 2
            for start in stride(from: 0, to: group.count, by: width) {
                try Task.checkCancellation()
                guard isRecording() else { break }
                let count = await withTaskGroup(of: Bool.self, returning: Int.self) { tasks in
                    for identity in group[start..<min(start + width, group.count)] {
                        tasks.addTask {
                            await sample(identity, to: output, isAlive: isAlive, isRecording: isRecording)
                        }
                    }
                    var completed = 0
                    for await success in tasks where success { completed += 1 }
                    return completed
                }
                written += count
            }
        }
        try Task.checkCancellation()
        return FreezeCaptureResult(processes: written,
            directory: Self.hang.resolved(against: directory).appendingPathComponent(name, isDirectory: true))
    }

    private func sample(_ identity: ProcessIdentity, to output: ContainedFileSystem,
        isAlive: @escaping @Sendable (ProcessIdentity) -> Bool, isRecording: @escaping @Sendable () -> Bool) async -> Bool {
        do {
            return try await BlockingIO.run {
                // sample takes a numeric PID. Reuse between this check and
                // attachment remains possible. The final check discards output
                // if the kernel start identity changed during that window.
                guard isRecording(), isAlive(identity) else { return false }
                // Collect about 300 snapshots. The 1 ms default can spend
                // longer than the deadline unwinding large translated games.
                let result = try await runner.run(URL(fileURLWithPath: "/usr/bin/sample"),
                    arguments: [String(identity.pid), "3", "10", "-mayDie", "-file", "/dev/stdout"],
                    environment: [:], currentDirectory: nil, timeout: .seconds(20), timeoutWait: timeoutWait)
                guard result.exitCode == 0, let report = RecordingSampleReport.bounded(result.stdout),
                    !Task.isCancelled, isRecording(), isAlive(identity) else { return false }
                try output.writeLaunchAtomically(report, to: SafeRelativePath("\(identity.pid)-\(identity.startTime).sample"))
                return true
            }
        } catch { return false }
    }
}
