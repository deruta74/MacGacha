// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Darwin
import Dispatch
import DownloadEngine
import Foundation
import LauncherCore
import RuntimeManager
import Synchronization

package final class LaunchRecorder: Sendable {
    package struct Limits: Sendable {
        var headBytes = 64 << 20
        var tailBytes = 256 << 20
        var segmentBytes = 32 << 20
        var bufferBytes = 32 << 20
        var bufferPackets = 4096
    }

    private struct Packet: Sendable {
        let data: Data
        let timestamp: Date?
        let lostBefore: Int64
    }

    private struct Budget {
        var bytes = 0
        var packets = 0
        var lost: Int64 = 0

        mutating func admit(_ count: Int, maxBytes: Int, maxPackets: Int) -> Int64? {
            guard count <= maxBytes - bytes, packets < maxPackets else {
                lost += Int64(count)
                return nil
            }
            bytes += count
            packets += 1
            defer { lost = 0 }
            return lost
        }

        mutating func release(_ count: Int) {
            bytes -= count
            packets -= 1
        }
    }

    private struct Pending {
        var packets: [Packet] = []
        var child = Budget()
        var timeline = Budget()
        var pumping = false
        var reason: String?
        var closed = false
        var failureReason: String?
    }

    private static let hudMarker = Data(" metal-HUD: ".utf8)
    private static let block = 64 << 10
    private static let reducedBelow: Int64 = 5 << 30
    private static let stopBelow: Int64 = 2 << 30
    private static let ancillaryLimit: Int64 = 64 << 20
    private let pending = Mutex(Pending())
    private let frame = Mutex(Data())
    private let owner: Mutex<InstallLock?>
    private let monitor = Mutex<Task<Void, Never>?>(nil)
    private let writer = DispatchQueue(label: "MacGacha.recording.writer", qos: .utility)
    private let done = DispatchGroup()
    private let socket: LogOutputSocket?
    private let fs: ContainedFileSystem
    private let manifest: RecordingManifest
    private let wine: RecordingLog?
    private let hud: ContainedFileSystem.OwnedRegularFile?
    private let timeline: ContainedFileSystem.OwnedRegularFile
    private let disk: any DiskSpaceProbe
    private let now: @Sendable () -> Date
    private let failure: @Sendable (String) -> Void
    private let limits: Limits
    private let beforeWrite: @Sendable () -> Void

    package let directory: URL
    package var name: String { directory.lastPathComponent }
    var isCapturing: Bool { pending.withLock { $0.reason == nil } }
    func pinForSession() -> InstallLock? {
        guard isCapturing else { return nil }
        return owner.withLock { $0 }
    }
    package var output: ProcessOutput { socket?.output ?? .discard }
    package let plan: DebugLogPlan?
    package let dxmtLogDirectory: URL?

    /// All file creation and policy checks run on the caller's blocking queue.
    static func start(paths: AppPaths, game: String, settings: DebugModeSettings, backend: RuntimeBackend,
        startedAt: Date, bootSessionUUID: String, uptimeOffset: Double, disk: any DiskSpaceProbe, clock: any Clock<Duration>,
        now: @escaping @Sendable () -> Date, failure: @escaping @Sendable (String) -> Void) throws -> LaunchRecorder {
        let free = try disk.availableBytes(at: RecordingStore.root.resolved(against: paths.root))
        guard free >= stopBelow else { throw LauncherError.io("Insufficient free space to record") }
        let reduced = free < reducedBelow
        guard let plan = DebugLogPlan(settings: settings, lowSpace: reduced) else { throw LauncherError.io("Recording is disabled") }
        let manifest = RecordingManifest(game: game, startedAt: startedAt, bootSessionUUID: bootSessionUUID,
            uptimeOffset: uptimeOffset, profile: (reduced ? .standard : settings.profile).rawValue,
            topics: plan.topics.map(\.rawValue).sorted(), reducedForSpace: reduced)
        return try start(paths: paths, game: game, plan: plan, manifest: manifest,
            limits: Limits(tailBytes: reduced ? 64 << 20 : 256 << 20), backend: backend, disk: disk,
            clock: clock, now: now, failure: failure)
    }

    package static func start(paths: AppPaths, game: String, plan: DebugLogPlan, manifest: RecordingManifest, limits: Limits,
        backend: RuntimeBackend = .d3dmetal, disk: any DiskSpaceProbe = SystemDiskSpaceProbe(),
        clock: any Clock<Duration> = ContinuousClock(), now: @escaping @Sendable () -> Date = { Date() },
        failure: @escaping @Sendable (String) -> Void = { _ in }, beforeWrite: @escaping @Sendable () -> Void = {}) throws -> LaunchRecorder {
        let (fs, lock, directory) = try RecordingStore(paths: paths).create(game: game, at: manifest.startedAt)
        return try withExtendedLifetime(lock) {
            do {
                guard let hud = try fs.createOwnedFile(at: RecordingStore.hud),
                    let timeline = try fs.createOwnedFile(at: RecordingStore.timeline) else {
                    throw LauncherError.io("Cannot create recording output")
                }
                try hud.append(Data((MetalHUDSample.csvHeader + "\n").utf8))
                let wine = try RecordingLog(fs: fs, name: RecordingStore.wine, headBytes: limits.headBytes,
                    tailBytes: limits.tailBytes, segmentBytes: limits.segmentBytes)
                let dxmt = try SafeRelativePath("dxmt")
                var dxmtDirectory: URL?
                if backend == .dxmt, plan.topics.contains(.graphics),
                    DebugLogPlan.dxmtLogPath(dxmt.resolved(against: directory)) != nil {
                    if (try? fs.pinOrCreateChildDirectory(at: dxmt)) != nil { dxmtDirectory = dxmt.resolved(against: directory) }
                }
                try RecordingStore.write(manifest, fs: fs)
                guard let socket = LogOutputSocket(label: "MacGacha.recording.reader", qos: .userInitiated, largeBuffers: true) else {
                    throw LauncherError.io("Cannot open recording output socket")
                }
                return LaunchRecorder(fs: fs, directory: directory, lock: lock, manifest: manifest, plan: plan, socket: socket, wine: wine,
                    hud: hud, timeline: timeline, dxmtDirectory: dxmtDirectory, clock: clock, disk: disk,
                    now: now, limits: limits, failure: failure, beforeWrite: beforeWrite)
            } catch {
                try? fs.removePinnedRoot(onlyIfEmpty: false)
                throw error
            }
        }
    }

    static func resume(store: RecordingStore, name: String, game: String, clock: any Clock<Duration>,
        disk: any DiskSpaceProbe, now: @escaping @Sendable () -> Date, failure: @escaping @Sendable (String) -> Void) throws -> LaunchRecorder? {
        guard let (fs, lock, manifest) = try store.claim(name), manifest.game == game, manifest.endedAt == nil,
            try fs.size(at: RecordingStore.timeline, requiringSingleLink: true) != nil,
            let timeline = try fs.openOwnedFile(at: RecordingStore.timeline,
                matching: fs.regularFileIdentity(at: RecordingStore.timeline)) else { return nil }
        return LaunchRecorder(fs: fs, directory: RecordingStore.root.resolved(against: store.paths.root).appendingPathComponent(name), lock: lock, manifest: manifest, plan: nil, socket: nil, wine: nil,
            hud: nil, timeline: timeline, dxmtDirectory: nil, clock: clock, disk: disk,
            now: now, limits: Limits(), failure: failure, beforeWrite: {})
    }

    private init(fs: ContainedFileSystem, directory: URL, lock: InstallLock, manifest: RecordingManifest, plan: DebugLogPlan?,
        socket: LogOutputSocket?, wine: RecordingLog?, hud: ContainedFileSystem.OwnedRegularFile?,
        timeline: ContainedFileSystem.OwnedRegularFile, dxmtDirectory: URL?, clock: any Clock<Duration>,
        disk: any DiskSpaceProbe, now: @escaping @Sendable () -> Date, limits: Limits,
        failure: @escaping @Sendable (String) -> Void, beforeWrite: @escaping @Sendable () -> Void) {
        self.fs = fs
        self.directory = directory
        owner = Mutex(lock)
        self.manifest = manifest
        self.plan = plan
        self.socket = socket
        self.wine = wine
        self.hud = hud
        self.timeline = timeline
        dxmtLogDirectory = dxmtDirectory
        self.disk = disk
        self.now = now
        self.limits = limits
        self.failure = failure
        self.beforeWrite = beforeWrite
        done.enter()
        socket?.source.setEventHandler { [weak self] in self?.drain(turns: 16) }
        socket?.source.activate()
        monitor.withLock { $0 = Task { [weak self, clock] in
            while !Task.isCancelled {
                do { try await clock.sleep(for: .seconds(60)) }
                catch { return }
                guard let self, await self.checkCapacity() else { return }
            }
        } }
    }

    deinit { monitor.withLock { $0?.cancel() } }

    package func append(line: String) { append(line: line, at: now()) }

    func append(line: String, at timestamp: Date) {
        let text = String(line.prefix(Self.block / 4)).replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\n", with: "\\n")
        enqueue(Data((text + "\n").utf8), timestamp: timestamp)
    }

    /// Closing is ordered behind the reader and the writer. The launch owner never waits for disk.
    package func finish(reason: String) {
        let requested = pending.withLock { pending in
            guard pending.reason == nil else { return false }
            pending.reason = reason
            return true
        }
        guard requested else { return }
        monitor.withLock { $0?.cancel(); $0 = nil }
        if let socket {
            socket.queue.async { [self] in
                drain(turns: 128)
                socket.source.cancel()
                endInput(reason: reason)
            }
        } else { endInput(reason: reason) }
    }

    package func waitUntilFinished() async {
        await withCheckedContinuation { continuation in
            done.notify(queue: .global(qos: .utility)) { continuation.resume() }
        }
    }

    private func checkCapacity() async -> Bool {
        do {
            guard try await BlockingIO.run({ try self.fs.availableBytes(using: self.disk) }) >= Self.stopBelow else {
                report("lowSpace")
                finish(reason: "lowSpace")
                return false
            }
        } catch {
            if !Task.isCancelled {
                report("spaceCheckFailed")
                finish(reason: "spaceCheckFailed")
            }
            return false
        }
        return !Task.isCancelled
    }

    private func report(_ reason: String) {
        let first = pending.withLock { pending in
            guard pending.failureReason == nil else { return false }
            pending.failureReason = reason
            return true
        }
        if first { failure(reason) }
    }

    private func drain(turns: Int) {
        guard let socket else { return }
        var buffer = [UInt8](repeating: 0, count: Self.block)
        for _ in 0..<turns {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(socket.input, $0.baseAddress, $0.count) }
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { break }
            receive(Data(buffer.prefix(count)))
        }
    }

    // Frame short lines before the bounded handoff, so overflow drops complete lines.
    // Megabyte lines go through as bounded fragments even when no newline arrives.
    private func receive(_ data: Data) {
        frame.withLock { frame in
            frame.append(data)
            if let newline = frame.lastIndex(of: 10) {
                let end = frame.index(after: newline)
                enqueue(Data(frame[..<end]), timestamp: nil)
                frame = Data(frame[end...])
            }
            if frame.count >= Self.block {
                enqueue(frame, timestamp: nil)
                frame = Data()
            }
        }
    }

    private func enqueue(_ data: Data, timestamp: Date?) {
        pending.withLock { pending in
            guard !pending.closed else { return }
            let lost = if timestamp == nil {
                pending.child.admit(data.count, maxBytes: limits.bufferBytes, maxPackets: limits.bufferPackets)
            } else {
                pending.timeline.admit(data.count, maxBytes: 256 << 10, maxPackets: 512)
            }
            guard let lost else { return }
            pending.packets.append(Packet(data: data, timestamp: timestamp, lostBefore: lost))
            if !pending.pumping {
                pending.pumping = true
                writer.async { [self] in pump() }
            }
        }
    }

    private func pump() {
        while true {
            var packets = pending.withLock { pending -> [Packet] in
                let packets = pending.packets
                pending.packets = []
                if packets.isEmpty { pending.pumping = false }
                return packets
            }
            guard !packets.isEmpty else { return }
            packets.reverse()
            while !packets.isEmpty {
                let (bytes, child) = writeNext(&packets)
                pending.withLock {
                    if child { $0.child.release(bytes) }
                    else { $0.timeline.release(bytes) }
                }
            }
        }
    }

    private func writeNext(_ packets: inout [Packet]) -> (Int, Bool) {
        let packet = packets.removeLast()
        write(packet)
        // The packet is released before the reader gets its budget back.
        return (packet.data.count, packet.timestamp == nil)
    }

    private func write(_ packet: Packet) {
        beforeWrite()
        do {
            if packet.timestamp == nil, let wine {
                if packet.lostBefore > 0 { wine.append(Self.marker(packet.lostBefore)) }
                wine.append(packet.data)
                if wine.takeWriteFailure() != nil {
                    report("writeFailed")
                    finish(reason: "writeFailed")
                    return
                }
                if let hud, packet.data.range(of: Self.hudMarker) != nil, try hud.size() < Self.ancillaryLimit {
                    var rows = Data()
                    for line in packet.data.split(separator: 10) {
                        guard line.range(of: Self.hudMarker) != nil,
                            let sample = MetalHUDSample.parse(line: String(decoding: line, as: UTF8.self)) else { continue }
                        rows.append(contentsOf: (sample.sample.csvRow(stamp: sample.stamp) + "\n").utf8)
                    }
                    if !rows.isEmpty { try hud.append(rows) }
                }
            } else if let timestamp = packet.timestamp, try timeline.size() < Self.ancillaryLimit {
                if packet.lostBefore > 0 { try timeline.append(Self.marker(packet.lostBefore)) }
                let date = timestamp.formatted(.iso8601.time(includingFractionalSeconds: true))
                try timeline.append(Data(("~" + date + " ").utf8) + packet.data)
            }
        } catch {
            report("writeFailed")
            finish(reason: "writeFailed")
        }
    }

    private func endInput(reason: String) {
        frame.withLock { frame in
            if !frame.isEmpty { enqueue(frame, timestamp: nil); frame = Data() }
        }
        pending.withLock { pending in
            pending.closed = true
            let lostChild = pending.child.lost, lostTimeline = pending.timeline.lost
            writer.async { [self] in
                var endReason = self.pending.withLock { $0.failureReason } ?? reason
                if lostChild > 0 { wine?.append(Self.marker(lostChild)) }
                if lostTimeline > 0 {
                    do { try timeline.append(Self.marker(lostTimeline)) }
                    catch { report("writeFailed"); endReason = "writeFailed" }
                }
                do {
                    if let wine { try wine.finish(durable: false) }
                    else { try RecordingLog.finalize(fs: fs, name: RecordingStore.wine, durable: false) }
                } catch {
                    report("finalizationFailed")
                    if endReason == "ended" { endReason = "finalizationFailed" }
                }
                do { try RecordingStore.end(fs, manifest: manifest, reason: endReason, at: now()) }
                catch { report("manifestWriteFailed") }
                owner.withLock { $0 = nil }
                done.leave()
            }
        }
    }

    private static func marker(_ bytes: Int64) -> Data {
        Data("\n[… \(bytes) bytes dropped by recorder …]\n".utf8)
    }

    package func receiveForTesting(_ data: Data) { receive(data) }
    package func drainForTesting() { writer.sync {} }
}
