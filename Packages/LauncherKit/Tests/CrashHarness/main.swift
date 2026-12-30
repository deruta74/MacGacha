// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Darwin
import Foundation
import LauncherCore
import DownloadEngine
import TestSupport
import GameLibrary
import Sophon
import Launch
import Synchronization

private final class LaunchJournalCrashOps: FileOps {
    let point: String
    let renamed = Mutex(false)
    let base = SystemFileOps()
    init(point: String) { self.point = point }
    private func reach(_ name: String) { if point == name { _exit(137) } }
    func write(_ fd: Int32, bytes: UnsafeRawBufferPointer) throws -> Int {
        reach("afterTempCreate")
        let count = try base.write(fd, bytes: bytes)
        reach("afterTempWrite")
        return count
    }
    func synchronize(_ fd: Int32, durable: Bool) throws {
        var bytes = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard bytes.withUnsafeMutableBufferPointer({ fcntl(fd, F_GETPATH, $0.baseAddress!) }) == 0 else { throw LauncherError.io("Missing journal descriptor path") }
        let path = bytes.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        let temporary = path.contains(".macgacha-write-")
        if temporary { reach("beforeTempSync") }
        else if renamed.withLock({ $0 }) { reach("beforeDirectorySync") }
        try base.synchronize(fd, durable: durable)
        if temporary { reach("afterTempSync") }
        else if renamed.withLock({ $0 }) { reach("afterDirectorySync") }
    }
    func rename(from source: String, in src: Int32, to target: String, in dst: Int32, exclusive: Bool) throws {
        if target == "launch-session.json" { reach("beforeRename") }
        try base.rename(from: source, in: src, to: target, in: dst, exclusive: exclusive)
        if target == "launch-session.json" { renamed.withLock { $0 = true }; reach("afterRename") }
    }
    func unlink(_ name: String, in dir: Int32, isDirectory: Bool) throws { try base.unlink(name, in: dir, isDirectory: isDirectory) }
}

@main
struct CrashHarness {
    static func main() async {
        do {
            let args = CommandLine.arguments
            if args.count == 2, args[1] == "wait-for-inspection" {
                try await Task.sleep(for: .seconds(30))
                return
            }
            if args.count == 2, args[1] == "closed-session-output" {
                signal(SIGPIPE, SIG_DFL)
                var byte: UInt8 = 1
                var endpoint = pollfd(fd: STDOUT_FILENO, events: Int16(POLLIN), revents: 0)
                guard poll(&endpoint, 1, 5000) > 0 else { _exit(2) }
                if Darwin.write(STDOUT_FILENO, &byte, 1) < 0 && (errno == EPIPE || errno == ECONNRESET || errno == ENOTCONN) {
                    _exit(0)
                }
                _exit(1)
            }
            if args.count == 5, args[1] == "move-game" {
                let root = URL(fileURLWithPath: args[2])
                let paths = AppPaths(root: root.appendingPathComponent("app"))
                let store = GameRecordStore(directory: paths.games)
                let point = args[3], cross = args[4] == "cross"
                let mover = GameMover(paths: paths, store: store, sameVolume: { _, _ in !cross }, checkpoint: {
                    if $0.rawValue == point { Darwin._exit(137) }
                })
                try await mover.move(GameDefinition.all[0], to: root.appendingPathComponent("new"))
                return
            }
            if args.count == 5, args[1] == "launch-integration" {
                try await runLaunchIntegration(root: URL(fileURLWithPath: args[2]), mode: args[3], conflict: args[4] == "conflict")
                return
            }
            if args.count == 6, args[1] == "hold-wine-server-lock" {
                try await BlockingIO.run {
                    let fs = try ContainedFileSystem(root: URL(fileURLWithPath: args[2]))
                    let file = try fs.openForWriting(at: SafeRelativePath(args[3]), truncate: false)
                    defer { try? file.close() }
                    var record = flock()
                    record.l_type = Int16(F_WRLCK); record.l_whence = Int16(SEEK_SET)
                    guard fcntl(file.fileDescriptor, F_SETLK, &record) == 0 else { throw LauncherError.io("Cannot hold Wine server lock") }
                    let release = try FileAppearanceEvent(URL(fileURLWithPath: args[5]))
                    let ready = URL(fileURLWithPath: args[4])
                    try ContainedFileSystem(root: ready.deletingLastPathComponent()).writeAtomically(Data(), to: SafeRelativePath(ready.lastPathComponent))
                    try await release.wait()
                }
                return
            }
            if args.count == 4, args[1] == "launch-journal-write" {
                try await BlockingIO.run {
                    let paths = AppPaths(root: URL(fileURLWithPath: args[2]))
                    guard var session = try LaunchJournal(paths: paths).read(game: "starrail") else { throw LauncherError.io("Missing launch fixture") }
                    session.state = .running
                    try LaunchJournal(paths: paths, fileOps: LaunchJournalCrashOps(point: args[3])).write(session)
                    _exit(1)
                }
            }
            if args.count == 5, args[1] == "launch-files", let point = LaunchFileStep(rawValue: args[3]) {
                try await BlockingIO.run {
                    let journal = LaunchJournal(paths: AppPaths(root: URL(fileURLWithPath: args[2])))
                    guard var session = try journal.read(game: "starrail") else { throw LauncherError.io("Missing launch fixture") }
                    let files = HiddenFiles(hooks: LaunchFileHooks(at: point, action: { _exit(137) }))
                    if args[4] == "hide" { try files.hide([SafeRelativePath("data/vulkan-1.dll")], session: &session, journal: journal) }
                    else { _ = try files.restore(session: &session, journal: journal) }
                    _exit(1)
                }
            }
            if args.count == 4, args[1] == "spawn-inherited-signals", let signalNumber = Int32(args[2]) {
                try await BlockingIO.run {
                    var blocked = sigset_t()
                    sigemptyset(&blocked); sigaddset(&blocked, SIGTERM)
                    guard pthread_sigmask(SIG_BLOCK, &blocked, nil) == 0 else { throw LauncherError.io("Blocking supervisor signal") }
                    signal(SIGPIPE, SIG_IGN)
                    // No await between the thread-local mask change and spawn.
                    let output = URL(fileURLWithPath: args[3])
                    let child = try SystemProcessSpawner().spawn(URL(fileURLWithPath: "/bin/sleep"), arguments: ["30"],
                        environment: [:], currentDirectory: output.deletingLastPathComponent(), outputFile: output)
                    var ownsChild = true
                    defer {
                        if ownsChild {
                            _ = kill(-child.pid, SIGKILL)
                            var status: Int32 = 0
                            while waitpid(child.pid, &status, 0) < 0 && errno == EINTR { }
                        }
                    }
                    guard kill(child.pid, signalNumber) == 0 else { throw LauncherError.io("Signalling child") }
                    let deadline = ContinuousClock.now.advanced(by: .seconds(3))
                    while true {
                        var status: Int32 = 0
                        let reaped = waitpid(child.pid, &status, WNOHANG)
                        if reaped == child.pid {
                            ownsChild = false
                            guard status & 0x7f == signalNumber else { throw LauncherError.io("Wrong child termination signal") }
                            break
                        }
                        guard reaped == 0 || (reaped < 0 && errno == EINTR), ContinuousClock.now < deadline else {
                            throw LauncherError.io("Child inherited blocked or ignored signal")
                        }
                        usleep(10_000)
                    }
                }
                return
            }
            if args.count == 5, args[1] == "spawn-writer" {
                try await BlockingIO.run {
                    let output = URL(fileURLWithPath: args[2])
                    let stop = try FileAppearanceEvent(URL(fileURLWithPath: args[4]))
                    let script = #"while :; do /usr/bin/head -c 65536 /dev/zero | /usr/bin/tr '\000' x; /bin/sleep 0.05; done"#
                    let child = try SystemProcessSpawner().spawn(URL(fileURLWithPath: "/bin/sh"),
                        arguments: ["-c", script], environment: [:], currentDirectory: output.deletingLastPathComponent(), outputFile: output)
                    // This fixture owns/reaps its child on ordinary exit. SIGKILL
                    // bypasses this cleanup so the parent test can verify survival.
                    defer {
                        _ = kill(-child.pid, SIGKILL)
                        var status: Int32 = 0
                        while waitpid(child.pid, &status, 0) < 0 && errno == EINTR { }
                    }
                    let identity = try JSONEncoder().encode(child)
                    try FileHandle.standardOutput.write(contentsOf: identity + Data("\n".utf8))
                    try identity.write(to: URL(fileURLWithPath: args[3]), options: .atomic)
                    // Failsafe for a missing controller: never leave a writer
                    // running indefinitely if the expected SIGKILL does not arrive.
                    try await withThrowingTaskGroup(of: Void.self) { group in
                        group.addTask { try await BlockingIO.run { try await stop.wait() } }
                        group.addTask { try await Task.sleep(for: .seconds(45)) }
                        defer { group.cancelAll() }
                        _ = try await group.next()
                    }
                }
                return
            }
            if args.count == 3, args[1] == "crash-cache-write" {
                let store = GameRecordStore(directory: URL(fileURLWithPath: args[2]), fileOps: CacheWriteCrashOps())
                try await store.writeCacheState(Data("{\"interrupted\":true}".utf8), named: "branch.json", for: "genshin")
                _exit(1) // The rename seam must terminate the process first.
            }
            if args.count == 6, ["hold-session-lock", "hold-runtime-pin"].contains(args[1]) {
                try await BlockingIO.run {
                    let paths = AppPaths(root: URL(fileURLWithPath: args[2]))
                    let release = try FileAppearanceEvent(URL(fileURLWithPath: args[5]))
                    let sessionLock = args[1] == "hold-session-lock" ? try SessionLock.acquire(paths: paths, game: args[3]) : nil
                    let runtimePin = args[1] == "hold-runtime-pin" ? try RuntimePin.pin(paths: paths, componentIDs: [args[3]]) : nil
                    defer { withExtendedLifetime((sessionLock, runtimePin)) {} }
                    let ready = URL(fileURLWithPath: args[4])
                    try ContainedFileSystem(root: ready.deletingLastPathComponent()).writeAtomically(Data(), to: SafeRelativePath(ready.lastPathComponent))
                    try await release.wait()
                }
                return
            }
            if args.count == 5, args[1] == "hold-game-store" {
                let store = GameRecordStore(directory: URL(fileURLWithPath: args[2]))
                let lease = try await store.acquireOperationLease()
                defer { withExtendedLifetime(lease) {} }
                let release = try FileAppearanceEvent(URL(fileURLWithPath: args[4]))
                try Data().write(to: URL(fileURLWithPath: args[3]))
                try await release.wait()
                return
            }
            guard (args.count == 4 || args.count == 6), let point = CrashPoint(rawValue: args[3]) else {
                throw LauncherError.io("Usage: CrashHarness <fixtureDir> <installRoot> <crashPoint>")
            }
            let fixtures = URL(fileURLWithPath: args[1], isDirectory: true)
            let root = URL(fileURLWithPath: args[2], isDirectory: true)
            let fileOps: any FileOps = [.duringCompletionReceiptWrite, .duringGamePlanWrite].contains(point)
                ? ReceiptWriteCrashOps(gameMetadata: point == .duringGamePlanWrite) : SystemFileOps()
            let fs = try ContainedFileSystem(root: fixtures)
            if args.count == 6, ["predownload", "patch-update"].contains(args[5]) {
                let storeURL = URL(fileURLWithPath: args[4]), store = GameRecordStore(directory: URL(fileURLWithPath: args[4]))
                let http = try FileBackedHTTPClient(root: fixtures)
                let library = GameLibrary(paths: AppPaths(root: storeURL.deletingLastPathComponent()), api: DeliveryAPI(http: http),
                    runner: OperationRunner(store: store, fetcher: ChunkFetcher(http: http, retry: RetryPolicy(maxAttempts: 1), sleeper: InstantSleeper()),
                        disk: FixedDiskSpace(bytes: Int64.max), log: nil, crashHooks: CrashHooks(at: point, action: { _exit(137) })), store: store, disk: FixedDiskSpace(bytes: Int64.max), log: nil,
                    crashHooks: CrashHooks(at: point, action: { _exit(137) }))
                let stream = if args[5] == "predownload" { await library.resumePreDownload(GameDefinition.all[0]) }
                    else { await library.update(GameDefinition.all[0], approved: true) }
                for try await _ in stream {}
                _exit(1)
            }
            if args.count == 6, args[5] == "uninstall" {
                let storeURL = URL(fileURLWithPath: args[4])
                let store = GameRecordStore(directory: storeURL)
                let http = try FileBackedHTTPClient(root: fixtures)
                let runner = OperationRunner(store: store, fetcher: ChunkFetcher(http: http,
                    retry: RetryPolicy(maxAttempts: 1), sleeper: InstantSleeper()), disk: FixedDiskSpace(bytes: Int64.max), log: nil)
                let library = GameLibrary(paths: AppPaths(root: storeURL.deletingLastPathComponent()), api: DeliveryAPI(http: http),
                    runner: runner, store: store, disk: FixedDiskSpace(bytes: Int64.max), log: nil,
                    crashHooks: CrashHooks(at: point, action: { _exit(137) }))
                try await library.uninstall(GameDefinition.all[0]); _exit(1)
            }
            let plan = try JSONDecoder().decode(InstallPlan.self,
                from: fs.readFile(at: SafeRelativePath("plan.json"), maxBytes: InstallPlan.maximumEncodedBytes))
            if args.count == 6 {
                guard let kind = PendingOperation.Kind(rawValue: args[5]) else { throw LauncherError.io("Invalid game operation kind") }
                let record = try JSONDecoder().decode(GameRecord.self,
                    from: fs.readFile(at: SafeRelativePath("record.json"), maxBytes: GameRecordStore.maximumRecordBytes))
                let target = try JSONDecoder().decode(InstalledBuild.self,
                    from: fs.readFile(at: SafeRelativePath("target.json"), maxBytes: GameRecordStore.maximumRecordBytes))
                let runner = OperationRunner(store: GameRecordStore(directory: URL(fileURLWithPath: args[4]), fileOps: fileOps),
                    fetcher: ChunkFetcher(http: try FileBackedHTTPClient(root: fixtures), retry: RetryPolicy(maxAttempts: 1), sleeper: InstantSleeper()),
                    disk: FixedDiskSpace(bytes: Int64.max), log: nil, crashHooks: CrashHooks(at: point, action: { _exit(137) }), fileOps: fileOps)
                for try await _ in await runner.start("genshin", record: record, plan: plan, kind: kind, target: target, approved: true, managedPaths: Set(plan.files.map(\.path))) {}
                _exit(1)
            }
            let operation = try InstallOperation(plan: plan, installRoot: root,
                fetcher: ChunkFetcher(http: FileBackedHTTPClient(root: fixtures),
                    retry: RetryPolicy(maxAttempts: 1), sleeper: InstantSleeper()),
                fileOps: fileOps, crashHooks: CrashHooks(at: point, action: { _exit(137) }),
                writesCompletionReceipt: [.afterOperationCompleted, .duringCompletionReceiptWrite, .afterCompletionReceipt, .afterEngineCleanup].contains(point))
            for try await _ in operation.run() {}
            // A missing hook must fail the parent test rather than masquerade as a crash.
            _exit(1)
        } catch {
            try? FileHandle.standardError.write(contentsOf: Data("CrashHarness: \(error)\n".utf8))
            _exit(2)
        }
    }


}

/// A real process death after writing/syncing the cache sibling, before rename.
private struct CacheWriteCrashOps: FileOps {
    func write(_ descriptor: Int32, bytes: UnsafeRawBufferPointer) throws -> Int { try SystemFileOps().write(descriptor, bytes: bytes) }
    func synchronize(_ descriptor: Int32, durable: Bool) throws { try SystemFileOps().synchronize(descriptor, durable: durable) }
    func rename(from source: String, in sourceDirectory: Int32, to destination: String, in destinationDirectory: Int32, exclusive: Bool) throws {
        if destination == "branch.json", source.hasPrefix(".macgacha-cache-write-") { _exit(137) }
        try SystemFileOps().rename(from: source, in: sourceDirectory, to: destination, in: destinationDirectory, exclusive: exclusive)
    }
    func unlink(_ name: String, in directory: Int32, isDirectory: Bool) throws { try SystemFileOps().unlink(name, in: directory, isDirectory: isDirectory) }
}

/// Kill after the receipt's temporary file is flushed, before its atomic rename.
/// This process-termination seam exists only in the test executable.
private struct ReceiptWriteCrashOps: FileOps {
    var gameMetadata = false
    func write(_ descriptor: Int32, bytes: UnsafeRawBufferPointer) throws -> Int { try SystemFileOps().write(descriptor, bytes: bytes) }
    func synchronize(_ descriptor: Int32, durable: Bool) throws {
        try SystemFileOps().synchronize(descriptor, durable: durable)
        var buffer = [UInt8](repeating: 0, count: Int(MAXPATHLEN))
        let status = buffer.withUnsafeMutableBytes { fcntl(descriptor, F_GETPATH, $0.baseAddress!) }
        guard status == 0 else { throw LauncherError.io("Cannot inspect crash-injection descriptor") }
        let path = String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
        if path.contains("/.macgacha-receipts/.macgacha-write-") { _exit(137) }
        if gameMetadata, path.contains("/genshin/.macgacha-write-") { _exit(137) }
    }
    func rename(from source: String, in sourceDirectory: Int32, to destination: String, in destinationDirectory: Int32, exclusive: Bool) throws {
        try SystemFileOps().rename(from: source, in: sourceDirectory, to: destination, in: destinationDirectory, exclusive: exclusive)
    }
    func unlink(_ name: String, in directory: Int32, isDirectory: Bool) throws { try SystemFileOps().unlink(name, in: directory, isDirectory: isDirectory) }
}
