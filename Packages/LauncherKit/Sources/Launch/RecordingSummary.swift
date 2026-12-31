// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Diagnostics
import Foundation
import LauncherCore

struct RecordingLaunchDetails: Codable, Sendable {
    let build: String
    let unverified: Bool
    let bundle: String
    let components: [String]
    let digest: String
    let settings: [String: String]
    let environment: LaunchEnvironment?

    init(_ configuration: LaunchConfiguration, game: String, unverified: Bool, surroundMode: String? = nil) {
        build = String(configuration.gameBuild.prefix(128))
        self.unverified = unverified
        bundle = configuration.bundleID
        components = Array(Set(configuration.componentIDs + configuration.compatibilityComponentIDs.values).sorted().prefix(72))
        digest = configuration.runtimeDigest.hex
        environment = configuration.environment
        let actual = configuration.settings, defaults = LaunchSettings.defaults(for: game)
        var settings: [String: String] = [:]
        if actual.backend != defaults.backend { settings["backend"] = actual.backend.rawValue }
        if actual.retina != defaults.retina { settings["Retina"] = String(actual.retina) }
        if actual.frameLimit != defaults.frameLimit { settings["frame limit"] = actual.frameLimit.map(String.init) ?? "off" }
        if actual.directX12 != defaults.directX12 { settings["DirectX 12"] = String(actual.directX12) }
        if actual.compatibilityPatches != defaults.compatibilityPatches { settings["compatibility patches"] = String(actual.compatibilityPatches) }
        if actual.display != nil { settings["display"] = "selected" }
        if actual.surroundSound {
            settings["Surround requested"] = actual.surroundSystemSpatial ? "macOS Spatial Audio" : "standard"
            settings["Surround at launch"] = surroundMode == "system" ? "system" : surroundMode == "1" ? "standard" : "off"
            if actual.surroundSystemSpatial && actual.surroundLowLatency {
                let focused = actual.surroundFocusedLeadMs.map { "\($0) ms" } ?? "automatic"
                let background = actual.surroundUnfocusedLeadMs.map { "\($0) ms" } ?? "automatic"
                settings["Latency requested"] = "focused \(focused), background \(background)"
            }
        }
        if actual.metalHUD {
            settings["Metal HUD"] = actual.metalHUDContents.rawValue
            if actual.metalHUDContents == .custom { settings["HUD elements"] = actual.metalHUDElements.map(\.rawValue).joined(separator: ", ") }
            if actual.metalHUDPosition != defaults.metalHUDPosition { settings["HUD position"] = actual.metalHUDPosition.rawValue }
            if actual.metalHUDSize != defaults.metalHUDSize { settings["HUD size"] = actual.metalHUDSize.rawValue }
        }
        if actual.unlockFPS { settings["FPS unlock"] = String(actual.unlockTarget) }
        if actual.profileSlot != defaults.profileSlot { settings["Wine profile slot"] = String(actual.profileSlot) }
        if configuration.gameModeEnabled == false { settings["Game Mode"] = "off" }
        self.settings = settings
    }
}

enum RecordingSummary {
    struct CrashEvidence {
        let time: Date?
        let game: Bool
    }

    static let path = try! SafeRelativePath("summary.txt")

    static func write(in fs: ContainedFileSystem, manifest: RecordingManifest, retainedBytes: (Int) -> Void = { _ in }) throws {
        let text = try render(in: fs, manifest: manifest, retainedBytes: retainedBytes)
        try fs.writeLaunchAtomically(Data(text.utf8), to: path)
    }

    static func render(in fs: ContainedFileSystem, manifest: RecordingManifest,
        crashEvidence: [CrashEvidence]? = nil, allowTimeline: Bool = true, allowWine: Bool = true,
        additionalOutcomes: [String] = [], retainedBytes: (Int) -> Void = { _ in }) throws -> String {
        let deadline = ContinuousClock.now.advanced(by: .seconds(60))
        var timeline = Timeline()
        let sanitizer = LogSanitizer(knownDigests: Set([manifest.launch?.digest].compactMap { $0 }))
        var wine = Wine(executable: GameDefinition.find(manifest.game)?.executableName.lowercased())
        var hud = HUD()
        var browser = BrowserSignals()
        var failures: [String] = []
        func read(_ path: SafeRelativePath, limit: Int64, includePartial: Bool = true, consume: (String) throws -> Void) throws {
            do {
                guard let size = try fs.size(at: path, requiringSingleLink: true) else { return }
                guard size <= limit else { throw LauncherError.io("Summary input exceeds size limit") }
                try RecordingText.lines(in: fs, path: path, deadline: deadline, includePartial: includePartial, consume: consume)
            } catch {
                try Task.checkCancellation()
                failures.append("\(path): could not summarize")
            }
        }
        if allowTimeline { try read(RecordingStore.timeline, limit: 65 << 20) { timeline.consume($0) } }
        if allowWine {
            do {
                if let size = try fs.size(at: RecordingStore.wine, requiringSingleLink: true) {
                    guard size <= 384 << 20 else { throw LauncherError.io("Summary input exceeds size limit") }
                    let input = try fs.openForReading(at: RecordingStore.wine)
                    defer { try? input.close() }
                    try sanitizer.records(from: input, size: size, deadline: deadline, retainedBytes: retainedBytes) {
                        wine.consume($0)
                    }
                }
            } catch {
                try Task.checkCancellation()
                failures.append("wine.log: could not summarize")
            }
        }
        try read(RecordingCollectors.gameLog, limit: 32 << 20) { browser.consume($0) }
        try read(RecordingStore.hud, limit: 65 << 20) { hud.consume($0) }

        let crashes = crashEvidence ?? storedCrashes(in: fs, manifest: manifest)
        let launch = manifest.launch
        let hardware = SystemInfo.current(appVersion: launch?.environment?.appVersion ?? "unknown")
        let game = [manifest.game, launch?.build].compactMap { $0 }.joined(separator: " ")
            + (launch?.unverified == true ? " (unverified build)" : "")
        let duration = manifest.playSeconds ?? manifest.endedAt?.timeIntervalSince(manifest.startedAt)
        let ready = timeline.readyAt.map { ", window after \(elapsed($0.timeIntervalSince(manifest.startedAt)))" } ?? ""
        var rows = [
            "MacGacha recording",
            "Game            \(game)",
            "Result          \(result(manifest, wine: wine, timeline: timeline, crashes: crashes))",
            "Duration        \(duration.map(elapsed) ?? "unknown")\(ready)",
            "Profile         \(manifest.profile)\(manifest.reducedForSpace ? " (reduced for free space)" : "")",
            "Wine offset     \(manifest.uptimeOffset) s",
            "Mac             \(hardware.chip), \(hardware.memoryBytes >> 30) GiB, macOS \(launch?.environment?.macOSVersion ?? hardware.macOSVersion)",
        ]
        if let launch {
            rows.append("Runtime         \(([launch.bundle] + launch.components).joined(separator: ", "))")
            if let version = launch.environment?.appVersion { rows.append("Launcher        \(version)") }
            rows.append(contentsOf: launch.settings.keys.sorted().map { "Settings        \($0) = \(launch.settings[$0]!)" })
        }
        section("Changed launch options", values: (manifest.launchOptionChanges ?? []).map { change in
            func display(_ raw: String) -> String {
                change.name == "arguments" ? LaunchOptionResolution.recordedArguments(raw) : raw
            }
            let previous = change.replaced.map { " (was " + display($0) + ")" } ?? ""
            return change.name + " = " + (change.value.map(display) ?? "(unset)") + previous
        }, rows: &rows)
        section("Skipped launch options", values: (manifest.launchOptionSkips ?? []).map { skip in
            skip.name + ": " + skip.reason.explanation
        }, rows: &rows)
        if let reason = manifest.stopReason { rows.append("Recording       \(reason)") }
        var limits = wine.gaps.notes(file: "wine.log") + timeline.gaps.notes(file: "timeline.log")
        if timeline.reattached { limits.append("Child output stopped when the launcher closed.") }
        if allowWine { limits.append("Child output is nonblocking. Lines lost before reaching the recorder cannot be counted.") }
        section("Capture limits", values: limits, rows: &rows)
        if hud.total.frames > 0 {
            let low = wine.slowest.lowFPS.map { "\(decimal($0)) 1% low (retained intervals)" } ?? "1% low unavailable"
            rows.append("FPS             \(decimal(hud.total.fps)) average, \(low), \(decimal(hud.longest)) ms longest frame")
            rows.append(contentsOf: hud.minutes.keys.sorted().map { "                \($0) \(decimal(hud.minutes[$0]!.fps)) FPS" })
            if let memory = hud.memory {
                rows.append("Memory          \(memory.first)/\(memory.highest)/\(memory.last) MB (first/highest/last)")
            }
        }
        rows = rows.map(sanitizer.sanitize)
        section("User markers", values: timeline.markers, rows: &rows)
        let signals = browser.observations(supplementedBy: wine.browser)
        section("Browser", values: [timeline.browser, timeline.browserWait].compactMap { $0 } + signals, rows: &rows)
        section("Surround observations", values: wine.surround.observations.map(sanitizer.sanitize), rows: &rows)
        section("Heat", values: timeline.thermal.map(sanitizer.sanitize), rows: &rows)
        section("Freeze captures", values: timeline.freezes.map(sanitizer.sanitize), rows: &rows)
        var observations: [String] = []
        if !crashes.isEmpty {
            observations.append("\(crashes.count) matched macOS crash reports (\(crashes.filter(\.game).count) game)")
        }
        if let fault = wine.debuggerFault {
            observations.append("Wine started its debugger after an unhandled page fault (\(fault))")
        }
        if timeline.debuggerWait { observations.append(RecordingEvents.debuggerWait) }
        if let last = wine.lastUnhandled { observations.append("Observed \(last.description) at Wine time \(last.tick)") }
        section("Crash observations", values: observations, rows: &rows)
        section("First errors", values: wine.firstErrors, rows: &rows)
        section("Last lines", values: wine.lastLines, rows: &rows)
        let frequent = wine.repeats.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.prefix(10).map { "\($0.key) \($0.value)" }
        section("Most repeated", values: Array(frequent), rows: &rows)
        var outcomes = manifest.collected ?? [:]
        if !RecordingCollectors.selectsSystemLog(manifest) { outcomes["system.log"] = "not selected" }
        let collected = ["game.log", "system.log", "crash/"].map { "\($0): \(outcomes[$0] ?? "collection pending")" }
        section("Collected", values: (collected + failures).map(sanitizer.sanitizeFileNote)
            + additionalOutcomes.map(sanitizer.sanitize), rows: &rows)
        rows.append("Check this archive for private details before you share it.")
        return rows.joined(separator: "\n") + "\n"
    }

    private static func section(_ title: String, values: [String], rows: inout [String]) {
        guard !values.isEmpty else { return }
        rows.append(title)
        rows.append(contentsOf: values.map { "    " + $0 })
    }

    private static func storedCrashes(in fs: ContainedFileSystem, manifest: RecordingManifest) -> [CrashEvidence] {
        guard let evidence = try? RecordingCollectors.timelineEvidence(in: fs, manifest: manifest), !evidence.names.isEmpty,
            let folder = try? fs.pinDirectoryIfPresent(at: RecordingCollectors.crash),
            let entries = try? folder.contentsOfRootDirectory(maximumEntries: 10) else { return [] }
        return entries.compactMap { path in
            guard path.description.wholeMatch(of: /(?:[1-9]|10)\.ips/) != nil,
                (try? folder.size(at: path, requiringSingleLink: true)) != nil,
                let data = try? folder.readFile(at: path, maxBytes: 8 << 20),
                let report = RecordingCrashReport(data),
                let id = report.identity(in: evidence.identities, names: evidence.names) else { return nil }
            return CrashEvidence(time: report.exitTime, game: evidence.games.contains(id))
        }
    }

    private static func result(_ manifest: RecordingManifest, wine: Wine, timeline: Timeline,
        crashes: [CrashEvidence]) -> String {
        if let end = manifest.estimatedExit ?? manifest.endedAt,
            manifest.stopReason == "ended" || manifest.stopReason == "before ready" {
            if crashes.contains(where: { $0.game && ($0.time.map { abs(end.timeIntervalSince($0)) <= 2 } ?? false) }) {
                return "macOS crash report"
            }
            for exception in [wine.unhandled, wine.dispatch].compactMap({ $0 }) {
                let difference = end.timeIntervalSince1970 - (manifest.uptimeOffset + exception.tick)
                if (0...2).contains(difference) { return exception.description }
            }
        }
        if let stage = timeline.failureStage,
            ["startupFailure", "startup failure", "before ready", "interrupted"].contains(manifest.stopReason ?? ""),
            timeline.readyAt == nil { return "startup failed at \(stage)" }
        return "ended, cause unknown"
    }

    private static func elapsed(_ value: Double) -> String {
        let seconds = Int(value.isFinite ? min(max(0, value), 31_536_000) : 0)
        return seconds < 60 ? "\(seconds) s" : "\(seconds / 60) min \(seconds % 60) s"
    }

    private static func decimal(_ value: Double) -> String { String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), value) }

    /// Only count explicit markers in retained data. The child writes to a
    /// nonblocking socket, so the receiver cannot count failed writes there.
    private struct Gaps {
        private var dropped: UInt64 = 0
        private var omitted: UInt64 = 0

        mutating func consume(_ line: String) {
            guard line.utf8.first == 91, line.utf8.count <= 80,
                let marker = line.wholeMatch(of: /\[… ([0-9]{1,12}) bytes (dropped by recorder|left out) …\]/),
                let bytes = UInt64(marker.1) else { return }
            if marker.2 == "left out" { omitted += bytes }
            else { dropped += bytes }
        }

        func notes(file: String) -> [String] {
            var notes: [String] = []
            if dropped > 0 { notes.append("\(file): \(dropped) bytes dropped by the recorder queue (retained markers)") }
            if omitted > 0 { notes.append("\(file): \(omitted) bytes omitted between the start and end") }
            return notes
        }
    }

    private struct Timeline {
        var gaps = Gaps()
        var reattached = false
        var readyAt: Date?
        var failureStage: String?
        var thermal: [String] = []
        var freezes: [String] = []
        var markers: [String] = []
        var browser: String?
        var browserWait: String?
        var debuggerWait = false

        mutating func consume(_ line: String) {
            gaps.consume(line)
            guard let space = line.firstIndex(of: " ") else { return }
            let message = line[line.index(after: space)...]
            if message == LaunchRecorder.reattachmentGap { reattached = true }
            else if message == "game window ready", readyAt == nil { readyAt = RecordingText.timestamp(line[..<space]) }
            else if message == "user marker", line.utf8.count <= 80, RecordingText.timestamp(line[..<space]) != nil {
                if markers.count == 32 { markers.removeFirst() }
                markers.append(line)
            } else if message == "browser Vulkan: native for ZFGameBrowser" || message == "browser Vulkan: previous workaround" {
                browser = String(message)
            } else if message == RecordingEvents.browserWait, RecordingText.timestamp(line[..<space]) != nil {
                browserWait = RecordingEvents.browserWait
            } else if message == RecordingEvents.debuggerWait, RecordingText.timestamp(line[..<space]) != nil {
                debuggerWait = true
            }
            else if message.hasPrefix("thermal "), thermal.count < 256, line.utf8.count <= 256 { thermal.append(line) }
            else if message.hasPrefix("freeze capture "), freezes.count < 20, line.utf8.count <= 256 { freezes.append(line) }
            else if message.hasPrefix("failed ") || message.hasPrefix("launch failed during ") {
                let words = message.split(separator: " ")
                let index = words[0] == "failed" ? 1 : 3
                if index < words.count, let stage = LaunchStage(rawValue: String(words[index])) { failureStage = stage.rawValue }
            }
        }
    }

    private struct Exception {
        let tick: Double
        let code: String
        let module: String?
        let thread: String

        var description: String { "Windows exception \(code)" + (module.map { " in \($0)" } ?? "") }
    }

    private struct Wine {
        let executable: String?
        var gamePIDs: Set<Substring> = []
        var lastUnhandled: Exception?
        var debuggerFault: String?
        var firstErrors: [String] = []
        var lastLines: [String] = []
        var repeats: [String: UInt64] = [:]
        var unhandled: Exception?
        var dispatch: Exception?
        var gaps = Gaps()
        var browser = BrowserSignals()
        var surround = SurroundSignals()
        var slowest = Slowest()
        private var errorKeys = Set<String>()

        init(executable: String?) { self.executable = executable }

        mutating func consume(_ line: String) {
            if line.utf8.first == 126 || line.utf8.first == 91 || line.hasPrefix("macgacha-surround: ") {
                browser.consume(line)
                surround.consume(line)
            }
            // Wine's plain crash announcement has no process identity. It
            // may be a service, so never use it to classify the game's exit.
            if debuggerFault == nil, line.utf8.first == 126 || line.utf8.first == 119,
                line.utf8.count <= 256, line.contains("starting debugger...") {
                var message = line[...]
                if message.first == "~", let space = message.firstIndex(of: " "),
                    RecordingText.timestamp(message[..<space]) != nil {
                    message = message[message.index(after: space)...]
                }
                if let match = message.wholeMatch(of: /wine: Unhandled page fault on (read|write|execute) access to [0-9A-Fa-f]{8,16} at address [0-9A-Fa-f]{8,16} \(thread [0-9A-Fa-f]{4,8}\), starting debugger\.\.\.\r?/) {
                    debuggerFault = String(match.1)
                }
            }
            if line.utf8.first == 91 { gaps.consume(line) }
            if line.hasPrefix("[… "), let match = line.wholeMatch(of: /\[… ([0-9]+) more lines from ([!-~]+) between [0-9.]+ and [0-9.]+ …\]/),
                let count = UInt64(match.1) {
                tally(String(match.2), count: count)
                return
            }
            let bounded = String(line.utf8.count > 2048 ? "[omitted Wine line of \(line.utf8.count) bytes]" : line)
            if line.contains(" metal-HUD: ") { _ = MetalHUDSample.parse(line: line) { slowest.add($0) } }
            guard let header = WineLogLimiter.header(line) else { return }
            tally(header.key)
            if lastLines.count == 40 { lastLines.removeFirst() }
            lastLines.append(bounded)
            if header.key.hasPrefix("err:"), firstErrors.count < 20, line.utf8.count <= 2048 {
                let message = line.split(separator: ":", maxSplits: 3, omittingEmptySubsequences: false).last.map(String.init) ?? line
                if errorKeys.insert(message).inserted { firstErrors.append(line) }
            }
            let isLoader = header.key.hasPrefix("trace:loaddll:")
            guard isLoader || header.key.hasPrefix("trace:seh:") || header.key.hasPrefix("err:seh:") else { return }
            let message = line.lowercased()
            let parts = message.split(separator: ":", maxSplits: 3)
            guard parts.count == 4 else { return }
            if isLoader {
                if let image = message.firstMatch(of: /\bloaded l?"(?:[^"]*[\\\/])?([a-z0-9_.-]+\.exe)"/) {
                    if String(image.1) == executable, gamePIDs.count < 256 { gamePIDs.insert(parts[1]) }
                    else { gamePIDs.remove(parts[1]) }
                }
                return
            }
            let thread = "\(parts[1]):\(parts[2])"
            let handled = message.contains("exceptioncontinueexecution") || message.contains("exception handled")
                || ((header.key == "trace:seh:call_seh_handlers" || header.key == "trace:seh:call_stack_handlers")
                    && message.firstMatch(of: /\breturned (?:0x)?0+\s*$/) != nil)
            if dispatch?.thread == thread, handled {
                dispatch = nil
            }
            let unhandledMessage = header.key.hasPrefix("err:seh:") &&
                (message.contains("unhandled exception code") || message.contains("unhandled page fault"))
            guard unhandledMessage || header.key == "trace:seh:dispatch_exception" else { return }
            let code = message.firstMatch(of: /\bcode[= ]+(?:0x)?([a-f0-9]{8})\b/).map { String($0.1) }
                ?? (unhandledMessage && message.contains("unhandled page fault") ? "c0000005" : nil)
            guard let code else { return }
            let module = line.firstMatch(of: /\bin ([a-zA-Z0-9_.-]{1,96}\.(?:dll|exe|dylib))\b/).map { String($0.1) }
            let evidence = Exception(tick: header.seconds, code: code, module: module, thread: thread)
            if unhandledMessage { lastUnhandled = evidence }
            let moduleName = module?.lowercased()
            let identifiedGame = moduleName != nil && moduleName == executable
                || (moduleName?.hasSuffix(".exe") != true && gamePIDs.contains(parts[1]))
            guard identifiedGame else { return }
            if unhandledMessage { unhandled = evidence }
            else { dispatch = code == "c0000005" ? evidence : nil }
        }

        private mutating func tally(_ key: String, count: UInt64 = 1) {
            guard repeats.count < 2048 || repeats[key] != nil else { return }
            let (sum, overflow) = repeats[key, default: 0].addingReportingOverflow(count)
            repeats[key] = overflow ? .max : sum
        }
    }

    private struct FrameAverage {
        var frames = 0
        var milliseconds = 0.0
        var fps: Double { milliseconds > 0 ? 1000 * Double(frames) / milliseconds : 0 }

        mutating func add(frames: Int, avg: Double) {
            self.frames += frames
            milliseconds += avg * Double(frames)
        }
    }

    private struct HUD {
        var total = FrameAverage()
        var minutes: [String: FrameAverage] = [:]
        var memory: (first: String, highest: String, last: String)?
        var longest = 0.0
        private var highest = 0.0

        mutating func consume(_ line: String) {
            let fields = line.split(separator: ",")
            guard fields.count == 8, fields[0].utf8.count == 23, let frames = Int(fields[2]), (1...32768).contains(frames),
                let avg = Double(fields[4]), (0...86_400_000).contains(avg),
                let worst = Double(fields[5]), (0...86_400_000).contains(worst),
                let used = Double(fields[6]), (0...1e9).contains(used) else { return }
            total.add(frames: frames, avg: avg)
            let minute = String(fields[0].prefix(16))
            if minutes.count < 1440 || minutes[minute] != nil { minutes[minute, default: FrameAverage()].add(frames: frames, avg: avg) }
            longest = max(longest, worst)
            let value = String(fields[6])
            if memory == nil { memory = (value, value, value) }
            highest = max(highest, used)
            if highest == used { memory?.highest = value }
            memory?.last = value
        }
    }

    /// Bounded histogram over the retained frame intervals, in quarter-ms bins.
    private struct Slowest {
        var buckets = Array(repeating: FrameAverage(), count: 16_384)
        var frames = 0

        mutating func add(_ interval: Double) {
            guard interval > 0, interval <= 86_400_000 else { return }
            let index = min(buckets.count - 1, Int(interval * 4))
            buckets[index].add(frames: 1, avg: interval)
            frames += 1
        }

        var lowFPS: Double? {
            guard frames > 0 else { return nil }
            let target = max(1, (frames + 99) / 100)
            var slow = FrameAverage()
            for bucket in buckets.reversed() where bucket.frames > 0 {
                let count = min(target - slow.frames, bucket.frames)
                slow.add(frames: count, avg: bucket.milliseconds / Double(bucket.frames))
                if slow.frames == target { break }
            }
            return slow.fps
        }
    }
}
