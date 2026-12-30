// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Darwin
import Dispatch
import DownloadEngine
import Foundation
import LauncherCore
import Synchronization

/// Current launch-owned recording work and the most recent completion per edition.
public struct LaunchRecordingUpdate: Equatable, Sendable {
    public struct Completion: Equatable, Sendable {
        public let attemptID: UUID
        public let name: String

        public init(attemptID: UUID, name: String) {
            self.attemptID = attemptID; self.name = name
        }
    }

    public let pending: Set<String>
    public let completed: [String: Completion]
    public let revision: UInt64

    public init(pending: Set<String> = [], completed: [String: Completion] = [:], revision: UInt64 = 0) {
        self.pending = pending; self.completed = completed; self.revision = revision
    }
}

/// A live snapshot of the recorder bound to the observed launch.
public struct LaunchRecordingActivity: Equatable, Sendable {
    public let name: String
    public let profile: DebugModeSettings.Profile
    public let reduced: Bool
    public let canCaptureFreeze: Bool

    public init(name: String, profile: DebugModeSettings.Profile, reduced: Bool, canCaptureFreeze: Bool) {
        self.name = name; self.profile = profile; self.reduced = reduced
        self.canCaptureFreeze = canCaptureFreeze
    }
}

package final class LaunchRecorder: Sendable {
    package struct Limits: Sendable {
        var headBytes = 64 << 20
        var tailBytes = 256 << 20
        var segmentBytes = 32 << 20
        var bufferBytes = 32 << 20
        var bufferPackets = 4096
    }

    private struct Packet: Sendable {
        enum Source: Sendable {
            case child(Receipt)
            case timeline(Date)

            var isChild: Bool {
                if case .child = self { return true }
                return false
            }
        }

        var data: Data
        let source: Source
        let lostBefore: Int64
        let lostLineEnd: Bool
    }

    private struct Receipt: Sendable {
        let startsLine: Bool
        let first: Date
        let remaining: Date
    }

    private struct Frame {
        var data = Data()
        var startsLine = true
        var receivedAt: Date?
    }

    private struct ChildWriterState {
        var limiter: WineLogLimiter?
        var suppressContinuation = false
        var endsAtBoundary = true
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
        var lostChildLineEnd = false
        var pumping = false
        var reason: String?
        var closed = false
        var failureReason: String?

        // Keep the packet limit from evicting many small writes in one
        // millisecond. Never combine across a partial line or a loss marker.
        mutating func coalesce(_ data: Data, receipt: Receipt, maxBytes: Int) -> Bool {
            guard receipt.startsLine, data.last == 10, child.lost == 0,
                data.count <= maxBytes - child.bytes, let index = packets.indices.last,
                case .child(let previous) = packets[index].source,
                packets[index].data.count <= block - data.count, packets[index].data.last == 10 else { return false }
            func millisecond(_ date: Date) -> Double { (date.timeIntervalSinceReferenceDate * 1000).rounded(.down) }
            let stamp = millisecond(previous.remaining)
            guard millisecond(receipt.first) == stamp, millisecond(receipt.remaining) == stamp else { return false }
            packets[index].data.append(data)
            child.bytes += data.count
            return true
        }
    }

    static let reattachmentGap = "recording gap: launcher was closed and child output cannot be reattached"
    private static let hudMarker = Data(" metal-HUD: ".utf8)
    private static let block = 64 << 10
    private static let reducedBelow: Int64 = 5 << 30
    private static let stopBelow: Int64 = 2 << 30
    private static let ancillaryLimit: Int64 = 64 << 20
    private let pending = Mutex(Pending())
    private let frame = Mutex(Frame())
    private let childWriter: Mutex<ChildWriterState>
    private let timestampStyle: Date.ISO8601FormatStyle
    private let freeze: Mutex<(running: Bool, count: Int)>
    private let eventObservation = Mutex<(RecordingEvents, Task<Void, Never>)?>(nil)
    private let owner: Mutex<InstallLock?>
    private let monitor = Mutex<Task<Void, Never>?>(nil)
    // A utility writer can starve behind other work while the socket reader
    // fills the bounded queue. Keep the writer below the reader's priority.
    private let writer = DispatchQueue(label: "MacGacha.recording.writer", qos: .default)
    private let done = DispatchGroup()
    private let socket: LogOutputSocket?
    private let fs: ContainedFileSystem
    private let manifest: Mutex<RecordingManifest>
    private let profile: DebugModeSettings.Profile
    private let reducedForSpace: Bool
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
    var isCapturing: Bool { pending.withLock { $0.reason == nil && $0.failureReason == nil } }
    var activity: LaunchRecordingActivity? {
        guard isCapturing else { return nil }
        return LaunchRecordingActivity(name: name, profile: profile, reduced: reducedForSpace,
            canCaptureFreeze: canCaptureFreeze)
    }
    func pinForSession() -> InstallLock? {
        guard isCapturing else { return nil }
        return owner.withLock { $0 }
    }
    package var output: ProcessOutput { socket?.output ?? .discard }
    package let plan: DebugLogPlan?

    /// All file creation and policy checks run on the caller's blocking queue.
    static func start(paths: AppPaths, game: String, settings: DebugModeSettings,
        startedAt: Date, bootSessionUUID: String, uptimeOffset: Double, disk: any DiskSpaceProbe, clock: any Clock<Duration>, timeZone: TimeZone = .current,
        now: @escaping @Sendable () -> Date, failure: @escaping @Sendable (String) -> Void) throws -> LaunchRecorder {
        let free = try disk.availableBytes(at: RecordingStore.root.resolved(against: paths.root))
        guard free >= stopBelow else { throw LauncherError.io("Insufficient free space to record") }
        let reduced = free < reducedBelow
        guard let plan = DebugLogPlan(settings: settings, lowSpace: reduced) else { throw LauncherError.io("Recording is disabled") }
        let manifest = RecordingManifest(game: game, startedAt: startedAt, bootSessionUUID: bootSessionUUID,
            uptimeOffset: uptimeOffset, profile: (reduced ? .standard : settings.profile).rawValue,
            topics: plan.topics.map(\.rawValue).sorted(), reducedForSpace: reduced)
        return try start(paths: paths, game: game, plan: plan, manifest: manifest,
            limits: Limits(tailBytes: reduced ? 64 << 20 : 256 << 20), disk: disk,
            clock: clock, timeZone: timeZone, now: now, failure: failure)
    }

    package static func start(paths: AppPaths, game: String, plan: DebugLogPlan, manifest: RecordingManifest, limits: Limits,
        disk: any DiskSpaceProbe = SystemDiskSpaceProbe(),
        clock: any Clock<Duration> = ContinuousClock(), timeZone: TimeZone = .current, now: @escaping @Sendable () -> Date = { Date() },
        failure: @escaping @Sendable (String) -> Void = { _ in }, beforeWrite: @escaping @Sendable () -> Void = {}) throws -> LaunchRecorder {
        let zoneIdentifier = timeZone.identifier
        let zone = TimeZone(identifier: zoneIdentifier) ?? timeZone
        let (fs, lock, directory) = try RecordingStore(paths: paths).create(game: game, at: manifest.startedAt, timeZone: zone)
        return try withExtendedLifetime(lock) {
            do {
                guard let hud = try fs.createOwnedFile(at: RecordingStore.hud),
                    let timeline = try fs.createOwnedFile(at: RecordingStore.timeline) else {
                    throw LauncherError.io("Cannot create recording output")
                }
                try hud.append(Data((MetalHUDSample.csvHeader + "\n").utf8))
                let wine = try RecordingLog(fs: fs, name: RecordingStore.wine, headBytes: limits.headBytes,
                    tailBytes: limits.tailBytes, segmentBytes: limits.segmentBytes)
                var manifest = manifest
                manifest.timeZoneIdentifier = zoneIdentifier
                manifest.logIdentities = RecordingManifest.LogIdentities(wine: wine.headIdentity, timeline: timeline.identity)
                try RecordingStore.write(manifest, fs: fs)
                guard let socket = LogOutputSocket(label: "MacGacha.recording.reader", qos: .userInitiated, largeBuffers: true) else {
                    throw LauncherError.io("Cannot open recording output socket")
                }
                return LaunchRecorder(fs: fs, directory: directory, lock: lock, manifest: manifest, plan: plan, socket: socket, wine: wine,
                    hud: hud, timeline: timeline, clock: clock, timeZone: zone, disk: disk,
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
            let identity = manifest.logIdentities?.timeline,
            try fs.size(at: RecordingStore.timeline, requiringSingleLink: true) != nil,
            let timeline = try fs.openOwnedFile(at: RecordingStore.timeline, matching: identity) else { return nil }
        let timeZone = manifest.timeZoneIdentifier.flatMap(TimeZone.init(identifier:)) ?? .gmt
        return LaunchRecorder(fs: fs, directory: RecordingStore.root.resolved(against: store.paths.root).appendingPathComponent(name), lock: lock, manifest: manifest, plan: nil, socket: nil, wine: nil,
            hud: nil, timeline: timeline, clock: clock, timeZone: timeZone, disk: disk,
            now: now, limits: Limits(), failure: failure, beforeWrite: {}, freezeCount: (try? FreezeCapture.count(in: fs)) ?? FreezeCapture.maximumCaptures)
    }

    private init(fs: ContainedFileSystem, directory: URL, lock: InstallLock, manifest: RecordingManifest, plan: DebugLogPlan?,
        socket: LogOutputSocket?, wine: RecordingLog?, hud: ContainedFileSystem.OwnedRegularFile?,
        timeline: ContainedFileSystem.OwnedRegularFile, clock: any Clock<Duration>, timeZone: TimeZone,
        disk: any DiskSpaceProbe, now: @escaping @Sendable () -> Date, limits: Limits,
        failure: @escaping @Sendable (String) -> Void, beforeWrite: @escaping @Sendable () -> Void, freezeCount: Int = 0) {
        self.fs = fs
        freeze = Mutex((false, freezeCount))
        self.directory = directory
        owner = Mutex(lock)
        self.manifest = Mutex(manifest)
        profile = DebugModeSettings.Profile(rawValue: manifest.profile) ?? .standard
        reducedForSpace = manifest.reducedForSpace
        self.plan = plan
        childWriter = Mutex(ChildWriterState(limiter: plan?.limitsRepeatedWineLines == true ? WineLogLimiter() : nil))
        timestampStyle = Date.ISO8601FormatStyle(timeZoneSeparator: .colon, includingFractionalSeconds: true, timeZone: timeZone)
        self.socket = socket
        self.wine = wine
        self.hud = hud
        self.timeline = timeline
        self.disk = disk
        self.now = now
        self.limits = limits
        self.failure = failure
        self.beforeWrite = beforeWrite
        done.enter()
        socket?.source.setEventHandler { [weak self] in self?.drain(turns: 64) }
        socket?.source.activate()
        monitor.withLock { $0 = Task { [weak self, clock] in
            while !Task.isCancelled {
                do { try await clock.sleep(for: .seconds(60)) }
                catch { return }
                guard let self, await self.checkCapacity() else { return }
            }
        } }
    }

    deinit {
        monitor.withLock { $0?.cancel() }
        eventObservation.withLock { $0?.1.cancel() }
    }

    var canCaptureFreeze: Bool {
        isCapturing && freeze.withLock { !$0.running && $0.count < FreezeCapture.maximumCaptures }
    }

    func captureFreeze(using capture: FreezeCapture, scan: @escaping @Sendable () throws -> ([ProcessIdentity], Set<ProcessIdentity>),
        isAlive: @escaping @Sendable (ProcessIdentity) -> Bool) async throws -> FreezeCaptureResult {
        guard let pin = pinForSession(), freeze.withLock({ state in
            guard !state.running, state.count < FreezeCapture.maximumCaptures else { return false }
            state.running = true
            return true
        }) else { throw FreezeCapture.unavailable }
        defer {
            freeze.withLock { $0.running = false }
            withExtendedLifetime(pin) {}
        }
        return try await BlockingIO.run {
            guard self.isCapturing else { throw FreezeCapture.unavailable }
            let (processes, games) = try scan()
            return try await capture.run(in: self.fs, directory: self.directory, at: self.now(),
                timeZone: self.timestampStyle.timeZone, processes: processes, games: games,
                isAlive: isAlive, isRecording: { self.isCapturing }, started: {
                    self.freeze.withLock { $0.count += 1 }
                    self.append(line: "freeze capture started")
                }, finished: { self.append(line: "freeze capture ended with \($0) samples") })
        }
    }

    func captureLaunch(_ prefix: URL, paths: AppPaths, details: RecordingLaunchDetails?, changes: [LaunchOptionChange] = [],
        skips: [LaunchOptionSkip] = []) {
        writer.async { [self] in
            do {
                var value: RecordingPrefix?
                if prefix.deletingLastPathComponent().standardizedFileURL.path == paths.prefixes.standardizedFileURL.path {
                    let name = try SafeRelativePath(prefix.lastPathComponent)
                    if let prefixes = try ContainedFileSystem(root: paths.root).pinDirectoryIfPresent(at: SafeRelativePath("Prefixes")),
                        let pinned = try prefixes.pinDirectoryIfPresent(at: name) {
                        value = RecordingPrefix(name: name, identity: try pinned.rootIdentity())
                    }
                }
                try manifest.withLock {
                    guard $0.endedAt == nil else { return }
                    $0.prefix = value
                    $0.launch = details
                    $0.launchOptionChanges = changes.isEmpty ? nil : changes
                    $0.launchOptionSkips = skips.isEmpty ? nil : skips
                    try RecordingStore.write($0, fs: fs)
                }
            } catch { /* Missing metadata is reported by the collector. */ }
        }
    }

    func startEvents(_ source: @escaping RecordingEventSource) {
        eventObservation.withLock { observation in
            guard observation == nil, isCapturing else { return }
            let events = RecordingEvents(now: now) { [weak self] in self?.append(line: $0) }
            observation = (events, Task.detached(priority: .utility) {
                await source { events.receive($0) }
            })
        }
    }

    func observeProcesses(_ processes: [InspectedProcess], games: [ProcessIdentity], at date: Date) {
        eventObservation.withLock { $0?.0.observe(processes, games: Set(games), at: date) }
    }

    package func append(line: String) { append(line: line, at: now()) }

    func append(line: String, at timestamp: Date) {
        let text = String(line.prefix(Self.block / 4)).replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\n", with: "\\n")
        enqueue(Data((text + "\n").utf8), source: .timeline(timestamp))
    }

    /// Closing is ordered behind the reader and the writer. The launch owner never waits for disk.
    package func finish(reason: String, at end: Date? = nil, playSeconds: Double? = nil, estimatedExit: Date? = nil) {
        let requested = pending.withLock { pending in
            guard pending.reason == nil else { return false }
            pending.reason = reason
            return true
        }
        guard requested else { return }
        eventObservation.withLock {
            $0?.0.finish()
            $0?.1.cancel()
            $0 = nil
        }
        monitor.withLock { $0?.cancel(); $0 = nil }
        if let socket {
            socket.queue.async { [self] in
                drain(turns: 128)
                socket.source.cancel()
                endInput(reason: reason, at: end, playSeconds: playSeconds, estimatedExit: estimatedExit)
            }
        } else { endInput(reason: reason, at: end, playSeconds: playSeconds, estimatedExit: estimatedExit) }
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
        // Batch the short writes already in the socket before using a queue
        // slot. Never wait for another write just to fill the block.
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: Self.block) { buffer in
            guard let base = buffer.baseAddress else { return }
            var used = 0
            for _ in 0..<turns {
                let count = Darwin.read(socket.input, base + used, buffer.count - used)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { break }
                used += count
                if used == buffer.count {
                    receive(Data(bytes: base, count: used))
                    used = 0
                }
            }
            if used > 0 { receive(Data(bytes: base, count: used)) }
        }
    }

    // Frame short lines before the bounded handoff, so overflow drops complete lines.
    // Megabyte lines go through as bounded fragments even when no newline arrives.
    private func receive(_ data: Data) {
        guard !data.isEmpty else { return }
        let receivedAt = now()
        frame.withLock { frame in
            let first = frame.receivedAt ?? receivedAt
            if frame.data.isEmpty, data.last == 10 {
                let receipt = Receipt(startsLine: frame.startsLine, first: first, remaining: receivedAt)
                enqueue(data, source: .child(receipt))
                frame = Frame()
                return
            }
            frame.data.append(data)
            if let newline = frame.data.lastIndex(of: 10) {
                let end = frame.data.index(after: newline)
                let receipt = Receipt(startsLine: frame.startsLine, first: first, remaining: receivedAt)
                enqueue(Data(frame.data[..<end]), source: .child(receipt))
                frame = Frame(data: Data(frame.data[end...]), receivedAt: receivedAt)
            } else {
                frame.receivedAt = first
            }
            if frame.data.count >= Self.block {
                let stamp = frame.receivedAt ?? receivedAt
                enqueue(frame.data, source: .child(Receipt(startsLine: frame.startsLine, first: stamp, remaining: receivedAt)))
                frame = Frame(startsLine: false)
            } else if frame.data.isEmpty {
                frame.receivedAt = nil
            }
        }
    }

    func mark() -> Bool {
        enqueue(Data("user marker\n".utf8), source: .timeline(now()), requireActive: true)
    }

    @discardableResult
    private func enqueue(_ data: Data, source: Packet.Source, requireActive: Bool = false) -> Bool {
        pending.withLock { pending in
            guard !pending.closed, !requireActive || pending.reason == nil else { return false }
            if case .child(let receipt) = source, pending.coalesce(data, receipt: receipt, maxBytes: limits.bufferBytes) {
                return true
            }
            let child = source.isChild
            let lost = if child {
                pending.child.admit(data.count, maxBytes: limits.bufferBytes, maxPackets: limits.bufferPackets)
            } else {
                pending.timeline.admit(data.count, maxBytes: 256 << 10, maxPackets: 512)
            }
            guard let lost else {
                if child, data.last == 10 { pending.lostChildLineEnd = true }
                return false
            }
            let lostLineEnd = child && pending.lostChildLineEnd
            if child { pending.lostChildLineEnd = false }
            pending.packets.append(Packet(data: data, source: source, lostBefore: lost, lostLineEnd: lostLineEnd))
            if !pending.pumping {
                pending.pumping = true
                writer.async { [self] in pump() }
            }
            return true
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
        return (packet.data.count, packet.source.isChild)
    }

    private func write(_ packet: Packet) {
        beforeWrite()
        do {
            if case .child(let receipt) = packet.source, let wine {
                if packet.lostBefore > 0 { wine.append(Self.marker(packet.lostBefore)) }
                let formatted = childWriter.withLock { state in
                    if packet.lostBefore > 0 {
                        // Losing just a fragment does not begin a different source line.
                        if packet.lostLineEnd { state.suppressContinuation = false }
                        state.endsAtBoundary = true
                    }
                    let output = formatChild(packet.data, receipt: receipt, state: &state)
                    if let last = output.last { state.endsAtBoundary = last == 10 }
                    return output
                }
                if !formatted.isEmpty { wine.append(formatted) }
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
            } else if case .timeline(let timestamp) = packet.source, try timeline.size() < Self.ancillaryLimit {
                if packet.lostBefore > 0 { try timeline.append(Self.marker(packet.lostBefore)) }
                try timeline.append(timestampPrefix(timestamp) + packet.data)
            }
        } catch {
            report("writeFailed")
            finish(reason: "writeFailed")
        }
    }

    private func endInput(reason: String, at end: Date?, playSeconds: Double?, estimatedExit: Date?) {
        frame.withLock { frame in
            if let receivedAt = frame.receivedAt {
                enqueue(frame.data, source: .child(Receipt(startsLine: frame.startsLine, first: receivedAt, remaining: receivedAt)))
            }
            frame = Frame()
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
                    if let wine {
                        let (summaries, endsAtBoundary) = childWriter.withLock { state in
                            (state.limiter?.closeWindow(), state.endsAtBoundary)
                        }
                        if let summaries {
                            if !endsAtBoundary, lostChild == 0 { wine.append(Data([10])) }
                            wine.append(summaries)
                        }
                        try wine.finish(durable: false)
                    } else { try RecordingLog.finalize(fs: fs, name: RecordingStore.wine, durable: false) }
                } catch {
                    report("finalizationFailed")
                    if endReason == "ended" { endReason = "finalizationFailed" }
                }
                do {
                    try manifest.withLock {
                        $0.endedAt = max($0.startedAt, end ?? now())
                        $0.playSeconds = playSeconds
                        $0.estimatedExit = estimatedExit
                        $0.stopReason = endReason
                        try RecordingStore.write($0, fs: fs)
                    }
                }
                catch { report("manifestWriteFailed") }
                owner.withLock { $0 = nil }
                done.leave()
            }
        }
    }

    private func formatChild(_ data: Data, receipt: Receipt, state: inout ChildWriterState) -> Data {
        data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return data }
            var output = Data()
            var offset = 0, copied = 0
            var laterPrefix: Data?
            var changed = false
            while offset < bytes.count {
                let newline = memchr(base.advanced(by: offset), 10, bytes.count - offset)
                let end = newline.map { base.distance(to: UnsafeRawPointer($0)) + 1 } ?? bytes.count
                let first = offset == 0
                let startsLine = !first || receipt.startsLine
                let line = UnsafeRawBufferPointer(rebasing: bytes[offset..<end])
                let decision = startsLine ? state.limiter?.inspect(line) : nil
                if startsLine { state.suppressContinuation = decision?.suppress == true }
                let stamp = startsLine && decision?.isWine != true && !Self.hasTimestamp(line)
                if decision?.summaries != nil || stamp || state.suppressContinuation {
                    if !changed && stamp { output.reserveCapacity(bytes.count + bytes.count / 8) }
                    if copied < offset { output.append(contentsOf: bytes[copied..<offset]) }
                    if let summaries = decision?.summaries { output.append(summaries) }
                    if stamp {
                        if first && receipt.first != receipt.remaining {
                            output.append(timestampPrefix(receipt.first))
                        } else {
                            let prefix = laterPrefix ?? timestampPrefix(receipt.remaining)
                            laterPrefix = prefix
                            output.append(prefix)
                        }
                    }
                    copied = state.suppressContinuation ? end : offset
                    changed = true
                }
                if newline != nil { state.suppressContinuation = false }
                offset = end
            }
            guard changed else { return data }
            if copied < bytes.count { output.append(contentsOf: bytes[copied...]) }
            return output
        }
    }

    private func timestampPrefix(_ time: Date) -> Data {
        Data(("~" + time.formatted(timestampStyle) + " ").utf8)
    }

    private static func hasTimestamp(_ line: UnsafeRawBufferPointer) -> Bool {
        let start = line.startIndex
        // NSLog emits a calendar date followed by a wall-clock time.
        if line.count >= 19, line[start + 4] == 45 {
            return (0..<19).allSatisfy { offset in
                switch offset {
                case 4, 7: return line[start + offset] == 45
                case 10: return line[start + offset] == 32
                case 13, 16: return line[start + offset] == 58
                default: return (48...57).contains(line[start + offset])
                }
            }
        }
        // Wine +timestamp emits uptime seconds and three milliseconds before a colon.
        var cursor = start
        while cursor < min(start + 4, line.endIndex), line[cursor] == 32 { cursor += 1 }
        let seconds = cursor
        while cursor < min(seconds + 13, line.endIndex), (48...57).contains(line[cursor]) { cursor += 1 }
        return cursor > seconds && cursor + 4 < line.endIndex && line[cursor] == 46
            && (1...3).allSatisfy { (48...57).contains(line[cursor + $0]) }
            && line[cursor + 4] == 58
    }

    private static func marker(_ bytes: Int64) -> Data {
        Data("\n[… \(bytes) bytes dropped by recorder …]\n".utf8)
    }

    package func receiveForTesting(_ data: Data) { receive(data) }
    package func drainForTesting() { writer.sync {} }
}
