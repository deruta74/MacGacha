// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore
import TestSupport
import RuntimeManager
import Testing
@testable import Launch

struct RecordingSummaryTests {
    @Test func separatesKnownCaptureGapsFromOutputLostBeforeReception() throws {
        let temp = try TempDir(), fs = try ContainedFileSystem(root: temp.url)
        let timeline = """
        2027-01-15T08:00:01.000+00:00 recording gap: launcher was closed and child output cannot be reattached
        [… 72 bytes dropped by recorder …]
        """
        let wine = """
        ~2027-01-15T08:00:00.000+00:00 [… 15000 bytes dropped by recorder …]
        [… 12 bytes dropped by recorder …]
        [… 17 bytes left out …]
        [… 51 bytes dropped by recorder …]
        """
        try fs.writeLaunchAtomically(Data((timeline + "\n").utf8), to: RecordingStore.timeline)
        try fs.writeLaunchAtomically(Data((wine + "\n").utf8), to: RecordingStore.wine)
        let report = try RecordingSummary.render(in: fs, manifest: fixture())
        #expect(report.contains("wine.log: 63 bytes dropped by the recorder queue"))
        #expect(report.contains("wine.log: 17 bytes omitted between the start and end"))
        #expect(report.contains("timeline.log: 72 bytes dropped by the recorder queue"))
        #expect(report.contains("Child output stopped when the launcher closed"))
        #expect(report.contains("before reaching the recorder"))
        let withoutInputs = try RecordingSummary.render(in: fs, manifest: fixture(), allowTimeline: false, allowWine: false)
        #expect(!withoutInputs.contains("dropped by the recorder queue"))
        #expect(!withoutInputs.contains("omitted between"))
        #expect(!withoutInputs.contains("Child output stopped"))
    }

    @Test(arguments: ["read", "write", "execute"])
    func debuggerObservationDoesNotBlameTheGameOrCopyTheFaultLine(_ access: String) throws {
        let temp = try TempDir(), fs = try ContainedFileSystem(root: temp.url)
        let stamp = "2027-01-15T08:00:28.000+00:00"
        let wait = "Wine debugger still present after 15 seconds without a game process"
        let start = "wine: Unhandled page fault on \(access) access to 00007FF720B82150 at address 00007FF720B82150 (thread 0050), starting debugger..."
        let note = "Wine started its debugger after an unhandled page fault (\(access))"
        try fs.writeLaunchAtomically(Data("~\(stamp) \(start)\n".utf8), to: RecordingStore.wine)
        try fs.writeLaunchAtomically(Data("\(stamp) \(wait)\n".utf8), to: RecordingStore.timeline)
        let report = try RecordingSummary.render(in: fs, manifest: fixture())
        #expect(report.contains(wait) && report.contains(note))
        #expect(report.contains("ended, cause unknown") && !report.contains("7FF720B82150"))
        let excluded = try RecordingSummary.render(in: fs, manifest: fixture(), allowTimeline: false, allowWine: false)
        #expect(!excluded.contains(wait) && !excluded.contains(note))
        try fs.writeLaunchAtomically(Data("\(start)\r\n".utf8), to: RecordingStore.wine)
        let unprefixed = try RecordingSummary.render(in: fs, manifest: fixture(), allowTimeline: false)
        #expect(unprefixed.contains(note) && !unprefixed.contains(wait) && !unprefixed.contains("7FF720B82150"))
        try fs.writeLaunchAtomically(Data("\(start) private\n~bad \(start)\npage says \(start)\n".utf8), to: RecordingStore.wine)
        try fs.writeLaunchAtomically(Data("bad \(wait)\n".utf8), to: RecordingStore.timeline)
        let malformed = try RecordingSummary.render(in: fs, manifest: fixture())
        #expect(!malformed.contains(note) && !malformed.contains(wait))
    }

    @Test func browserSectionNamesEvidenceWithoutCopyingURLsOrBlamingThePage() throws {
        let temp = try TempDir(), fs = try ContainedFileSystem(root: temp.url)
        let game = """
        [1226/223005.922:INFO:API.cpp(330)] zfb_init: Started browser
        [1226/223015.399:ERROR:gpu_process_host.cc(974)] GPU process exited unexpectedly: exit_code=-2147483391
        [1226/223015.399:WARNING:gpu_process_host.cc(1279)] The GPU process has crashed 1 time(s)
        [1226/223018.462:ERROR:gpu_process_host.cc(974)] GPU process exited unexpectedly: exit_code=-2147483391
        [1226/223021.043:ERROR:gpu_process_host.cc(974)] GPU process exited unexpectedly: exit_code=-2147483391
        [1226/223023.276:ERROR:angle_platform_impl.cc(44)] Internal Vulkan error (-3): https://example.org/?private=moon
        [1226/223023.281:ERROR:gl_surface_egl.cc(1430)] eglInitialize SwANGLE failed with error EGL_NOT_INITIALIZED
        [1226/223024.876:ERROR:gpu_init.cc(446)] Passthrough is not supported, GL is disabled, ANGLE is
        [1226/223021.043:ERROR:command_buffer_proxy_impl.cc(125)] ContextResult::kTransientFailure: Failed to send GpuControl.CreateCommandBuffer.
        [1226/223030.930:ERROR:command_buffer_proxy_impl.cc(125)] ContextResult::kTransientFailure: Failed to send GpuControl.CreateCommandBuffer.
        [1226/223031.000:INFO:CONSOLE(1)] "GPU process exited unexpectedly: exit_code=123"
        """
        try fs.writeLaunchAtomically(Data((game + "\n").utf8), to: RecordingCollectors.gameLog)
        let timeline = "2027-01-15T08:00:01.000+00:00 browser Vulkan: native for ZFGameBrowser\n" +
            "2027-01-15T08:00:02.000+00:00 user marker\n" +
            "2027-01-15T08:00:28.000+00:00 ZFGameBrowser still present after 15 seconds without a game process\n"
        try fs.writeLaunchAtomically(Data(timeline.utf8), to: RecordingStore.timeline)
        let text = try RecordingSummary.render(in: fs, manifest: fixture())
        #expect(text.contains("Browser"))
        #expect(text.contains("native for ZFGameBrowser"))
        #expect(text.contains("ZFGameBrowser still present after 15 seconds without a game process"))
        #expect(text.contains("GPU process exits: 3"))
        #expect(text.contains("exit code -2147483391, 0x80000101 EXCEPTION_WINE_ASSERTION"))
        #expect(!text.contains("STATUS_ACCESS_VIOLATION"))
        #expect(text.contains("22:30:30.930 last GPU command buffer failure"))
        #expect(!text.contains("exit code 123"))
        #expect(text.contains("22:30:15.399"))
        #expect(text.contains("Vulkan error -3"))
        #expect(text.contains("EGL_NOT_INITIALIZED"))
        #expect(text.contains("GL disabled"))
        #expect(text.contains("08:00:02.000+00:00 user marker"))
        #expect(!text.contains("example.org") && !text.contains("moon"))
        #expect(text.contains("ended, cause unknown"))
        let excluded = try RecordingSummary.render(in: fs, manifest: fixture(), allowTimeline: false)
        #expect(!excluded.contains("user marker") && !excluded.contains("native for ZFGameBrowser"))
        #expect(!excluded.contains("ZFGameBrowser still present"))
    }

    @Test func partialBrowserEvidenceUsesBothLogsWithoutCountingMirroredExitsTwice() throws {
        let temp = try TempDir(), fs = try ContainedFileSystem(root: temp.url)
        let start = "[1226/223005.922:INFO:API.cpp(330)] zfb_init: Started browser\n"
        let exit = "[1226/223015.399:ERROR:gpu_process_host.cc(974)] GPU process exited unexpectedly: exit_code=42\n"
        let angle = "[1226/223023.276:ERROR:angle_platform_impl.cc(44)] Internal Vulkan error (-7): private\n"
        let receipt = "~2026-12-26T22:30:15.399+01:00 "
        try fs.writeLaunchAtomically(Data((start + exit).utf8), to: RecordingCollectors.gameLog)
        try fs.writeLaunchAtomically(Data((receipt + exit + receipt + angle).utf8), to: RecordingStore.wine)
        let report = try RecordingSummary.render(in: fs, manifest: fixture())
        #expect(report.contains("browser started"))
        #expect(report.contains("GPU process exits: 1"))
        #expect(!report.contains("GPU process exits: 2"))
        #expect(report.contains("Vulkan error -7"))
        let withoutWine = try RecordingSummary.render(in: fs, manifest: fixture(), allowWine: false)
        #expect(!withoutWine.contains("Vulkan error"))
    }

    @Test func commandFailuresUseTheNewestTimestampInEitherLog() {
        func event(_ timestamp: String) -> String {
            "[\(timestamp):ERROR:command_buffer_proxy_impl.cc(125)] ContextResult::kTransientFailure: Failed to send GpuControl.CreateCommandBuffer."
        }
        for (earlier, later, expected) in [
            ("1226/223021.043", "1226/223030.930", "22:30:30.930"),
            ("1226/223030.909", "1226/223030.919", "22:30:30.919"),
            ("1226/235959.999", "1227/000001.001", "00:00:01.001"),
            ("1231/235959.999", "0101/000000.000", "00:00:00.000")
        ] {
            var first = BrowserSignals(), second = BrowserSignals()
            first.consume(event(earlier))
            second.consume("~2026-12-26T22:30:30.930+01:00 " + event(later))
            let result = [expected + " last GPU command buffer failure"]
            #expect(first.observations(supplementedBy: second) == result)
            #expect(second.observations(supplementedBy: first) == result)
            second.consume(event(earlier))
            #expect(second.observations(supplementedBy: .init()) == result)
        }
    }

    @Test func browserExitMetadataKeepsOnlySigned32BitCodes() {
        for raw in ["-1073741819", "2147483648", "1504875130_private", "42 https://example.org", "unavailable"] {
            var signals = BrowserSignals()
            signals.consume("[1230/012045.968:ERROR:gpu_process_host.cc(974)] GPU process exited unexpectedly: exit_code=" + raw)
            let report = signals.observations(supplementedBy: .init()).joined()
            #expect(report.contains("GPU process exits: 1"))
            #expect(report.contains("exit code") == (raw == "-1073741819"))
            #expect(report.contains("0xc0000005 STATUS_ACCESS_VIOLATION") == (raw == "-1073741819"))
            #expect(!report.contains("EXCEPTION_WINE_ASSERTION"))
            #expect(!report.contains("example.org") && !report.contains("private"))
        }
    }

    @Test func recognizesLegacySurroundFallbackAfterAnEarlierSpatialRoute() throws {
        let temp = try TempDir(), fs = try ContainedFileSystem(root: temp.url)
        let initial = "macgacha-surround: stream output=headphones device-channels=2 channels=8 rate=48000 spatial=on\n"
        for (output, value, mode) in [
            ("stereo-downmix", "fallback:initialize-mixer:-10863", "fallback"),
            ("failed", "fallback:create-mixer:-2147483648", "fallback"),
            ("stock", "off:device-channels", "off"),
            ("stereo-downmix", "fallback", "fallback")
        ] {
            let next = "~2027-01-15T08:00:03.003+00:00 macgacha-surround: stream output=\(output) device-channels=2 channels=8 rate=44100 spatial=\(value)\r\n"
            try fs.writeLaunchAtomically(Data((initial + next).utf8), to: RecordingStore.wine)
            let text = try RecordingSummary.render(in: fs, manifest: fixture())
            #expect(text.contains("last output: \(output), 2 device channels, 44100 Hz, spatial \(mode)"))
            #expect(!text.contains("last output: headphones"))
            #expect(!text.contains("renderer fallback to revision 2"))
            #expect(text.contains("output setup failed") == (output == "failed"))
        }
    }

    @Test func ignoresMalformedSurroundRecordsWithoutReportingTheirContents() {
        let start = "macgacha-surround: stream output=stereo-downmix device-channels=2 channels=8 rate=48000 spatial="
        for suffix in ["fallback:stage", "fallback:stage:2147483648", "fallback:stage:-2147483649",
            "fallback:stage:12 private", "fallback::0", "on:device-channels", "off:private", "fallback:unknown/path:1"] {
            var signals = SurroundSignals()
            signals.consume(start + suffix)
            #expect(signals.observations.isEmpty)
        }
        var signals = SurroundSignals()
        signals.consume("macgacha-surround: stream output=private-name device-channels=2 channels=8 rate=48000 spatial=on")
        #expect(signals.observations.isEmpty)
    }

    @Test func reportsEffectiveAudioWithoutClaimingAudibility() throws {
        let temp = try TempDir(), fs = try ContainedFileSystem(root: temp.url)
        var settings = LaunchSettings.defaults(for: "zzz")
        settings.surroundSound = true
        settings.surroundSystemSpatial = true
        settings.surroundLowLatency = true
        settings.surroundFocusedLeadMs = 133
        let config = LaunchConfiguration(gameBuild: "a", bundleID: "test", runtimeProfileID: SurroundAudio.wine1122BundleID,
            runtimeDigest: try Digest(algorithm: .sha256, hex: String(repeating: "1", count: 64)), componentIDs: ["wine-a"],
            compatibilityComponentIDs: [.surroundAudio: SurroundPreview.id], recipeVersion: 1, settings: settings)
        var data = fixture()
        data.launch = RecordingLaunchDetails(config, game: "zzz", unverified: true, surroundMode: "system")
        let lines = """
        ~2027-01-15T08:00:01.000+00:00 macgacha-surround: focus=1 fullscreen=1 background-ms=255 focused-ms=133
        ~2027-01-15T08:00:03.000+00:00 macgacha-surround: system renderer failed, rev2 output start=0
        ~2027-01-15T08:00:03.003+00:00 macgacha-surround: stream output=headphones device-channels=2 channels=8 rate=48000 spatial=on
        """
        try fs.writeLaunchAtomically(Data((lines + "\n").utf8), to: RecordingStore.wine)
        let text = try RecordingSummary.render(in: fs, manifest: data)
        #expect(text.contains(SurroundPreview.id))
        #expect(text.contains("Surround requested = macOS Spatial Audio"))
        #expect(text.contains("Surround at launch = system"))
        #expect(text.contains("focused 133 ms"))
        #expect(text.contains("renderer fallback to revision 2"))
        #expect(text.contains("headphones"))
        let excluded = try RecordingSummary.render(in: fs, manifest: data, allowWine: false)
        #expect(!excluded.contains("renderer fallback") && !excluded.contains("headphones"))
    }

    @Test(arguments: [#"--pass"word" RoseGarden!"#, "--password\u{00A0}RoseGarden!",
        #"--pass\word RoseGarden!"#, #"["--password", "RoseGarden!"]"#, #"--password "RoseGarden!"#])
    func protectsArgumentsInEarlierRecordings(_ raw: String) throws {
        let temp = try TempDir(), fs = try ContainedFileSystem(root: temp.url)
        var data = fixture()
        data.launchOptionChanges = [.init(name: "arguments", value: raw, replaced: raw)]
        let text = try RecordingSummary.render(in: fs, manifest: data)
        #expect(!text.contains("RoseGarden!"))
        #expect(text.contains("<redacted>"))
    }

    @Test func summaryMasksPrivateOptions() throws {
        let temp = try TempDir(), fs = try ContainedFileSystem(root: temp.url)
        var data = fixture()
        data.launchOptionChanges = [
            .init(name: "arguments", value: "--password \"Winter Garden!\" --token MapleGlow5", replaced: nil),
            .init(name: "GST_AUTH_TOKEN", value: "Star Bloom", replaced: "Pine Forest"),
            .init(name: "WINEMSYNC", value: "0", replaced: "1")
        ]
        let text = try RecordingSummary.render(in: fs, manifest: data)
        for secret in ["Winter", "Garden!", "MapleGlow5", "Star Bloom", "Pine Forest"] {
            #expect(!text.contains(secret))
        }
        #expect(text.contains("WINEMSYNC = 0 (was 1)"))
    }

    @Test(arguments: [
        ("ended", "", "", false, "ended, cause unknown"),
        ("interrupted", "", "", false, "ended, cause unknown"),
        ("startupFailure", "", "2027-01-15T08:00:01.000+00:00 launch failed during prepare\n", false, "startup failed at prepare"),
        ("ended", "109.900:0001:0002:err:seh:raise_exception Unhandled exception code c0000005 in ZenlessZoneZero.exe", "", false, "Windows exception c0000005 in ZenlessZoneZero.exe"),
        ("ended", "109.900:0001:0002:trace:seh:dispatch_exception code=c0000005 flags=0 in ZenlessZoneZero.exe", "", false, "Windows exception c0000005 in ZenlessZoneZero.exe"),
        ("ended", "101.900:0001:0002:err:seh:raise_exception Unhandled exception code c0000005 in ZenlessZoneZero.exe", "", false, "ended, cause unknown"),
        ("ended", "109.900:0001:0002:err:seh:raise_exception Unhandled exception code c0000005 in Helper.exe", "", false, "ended, cause unknown"),
        ("ended", "109.900:0001:0002:trace:seh:dispatch_exception code=c0000005 flags=0", "", false, "ended, cause unknown"),
        ("ended", "107.900:0001:0002:trace:seh:dispatch_exception code=c0000005 flags=0", "", false, "ended, cause unknown"),
        ("ended", "109.900:0001:0002:trace:seh:dispatch_exception code=c0000005 flags=0 in ZenlessZoneZero.exe\n109.901:0001:0002:trace:seh:call_handler handler returned ExceptionContinueExecution", "", false, "ended, cause unknown"),
        ("ended", "109.900:0001:0002:trace:seh:dispatch_exception code=c0000005 flags=0 in ZenlessZoneZero.exe\n109.901:0001:0002:trace:seh:call_seh_handlers handler at 0x01 returned 0", "", false, "ended, cause unknown"),
        ("ended", "", "", true, "ended, cause unknown"),
    ])
    func resultUsesOnlyEvidence(reason: String, wine: String, timeline: String, crash: Bool, result: String) throws {
        let temp = try TempDir()
        let fs = try ContainedFileSystem(root: temp.url)
        let manifest = fixture(reason: reason, collected: ["crash/": crash ? "collected 1" : "no matching crash report",
            "system.log": "log show unavailable"])
        try fs.writeLaunchAtomically(Data((wine + "\n").utf8), to: RecordingStore.wine)
        try fs.writeLaunchAtomically(Data(timeline.utf8), to: RecordingStore.timeline)
        try RecordingSummary.write(in: fs, manifest: manifest)
        let summary = try readSummary(fs)
        #expect(summary.contains("Result          \(result)\n"))
        #expect(summary.contains("system.log: log show unavailable"))
        #expect(!summary.contains("FPS "))
        #expect(summary.contains("Check this archive for private details before you share it."))
    }

    @Test func summaryUsesSourceOrderForSecretContinuations() throws {
        let temp = try TempDir()
        let fs = try ContainedFileSystem(root: temp.url)
        let lines = """
            100.000:1:2:trace:wininet:request Authorization: Bearer
            100.001:1:2:err:wininet:reply folded-value-canary
            100.002:1:2:err:seh:open useful message

            """
        try fs.writeLaunchAtomically(Data(lines.utf8), to: RecordingStore.wine)
        try RecordingSummary.write(in: fs, manifest: fixture())
        let summary = try readSummary(fs)
        #expect(!summary.contains("folded-value-canary"))
        #expect(summary.contains("useful message"))
    }

    @Test func listsDistinctErrorsBoundedTailRepeatsAndHUD() throws {
        let temp = try TempDir()
        let fs = try ContainedFileSystem(root: temp.url)
        let wine = """
            100.000:1:2:err:game:open first message
            100.001:1:3:err:game:open first message
            [… 900 more lines from trace:seh:foo between 100.000 and 109.999 …]
            2027-01-15 08:00:00.000 App[12:34] metal-HUD: 1,512,256,10,0,20,0
            """
        try fs.writeLaunchAtomically(Data((wine + "\n").utf8), to: RecordingStore.wine)
        try fs.writeLaunchAtomically(Data("""
            time,first_frame,frames,fps,average_ms,worst_ms,memory_mb,process_memory_mb
            2027-01-15 08:00:00.000,1,2,66.67,15,20,512,256
            """.utf8), to: RecordingStore.hud)
        try fs.writeLaunchAtomically(Data("""
            2027-01-15T08:00:02.000+00:00 game window ready
            2027-01-15T08:00:03.000+00:00 thermal serious
            """.utf8), to: RecordingStore.timeline)
        try RecordingSummary.write(in: fs, manifest: fixture())
        let summary = try readSummary(fs)
        #expect(summary.contains("window after 2 s"))
        #expect(summary.contains("thermal serious"))
        #expect(summary.components(separatedBy: "first message").count == 4)
        #expect(summary.contains("trace:seh:foo 900"))
        #expect(summary.contains("66.67 average, 50.00 1% low"))
        #expect(summary.contains("512/512/512 MB"))
    }

    @Test func streamsThreeHundredMiBWithoutRetainingTheTranscript() throws {
        let temp = try TempDir()
        let fs = try ContainedFileSystem(root: temp.url)
        let log = try fs.openForWriting(at: RecordingStore.wine, truncate: true)
        try log.write(contentsOf: Data("100.000:1:2:err:test:open first\n".utf8))
        try log.truncate(atOffset: 300 << 20)
        try log.seek(toOffset: 300 << 20)
        try log.write(contentsOf: Data("\n110.000:1:2:warn:test:close last\n".utf8))
        try log.close()
        var peak = 0
        try RecordingSummary.write(in: fs, manifest: fixture(), retainedBytes: { peak = max(peak, $0) })
        #expect(peak >= 64 << 10)
        #expect(peak <= 192 << 10)
        let summary = try readSummary(fs)
        #expect(summary.contains("err:test:open first"))
        #expect(summary.contains("warn:test:close last"))
        #expect(summary.utf8.count < 4096)
    }

    @Test func onlyTheLast32ValidUserMarkersAreIncluded() throws {
        let temp = try TempDir(), fs = try ContainedFileSystem(root: temp.url)
        let timeline = (0..<35).map { String(format: "2027-01-15T08:00:%02d.000+00:00 user marker", $0) }
        let lines = timeline + ["invalid user marker", "2027-01-15T08:00:35.000+00:00 user marker and private text"]
        try fs.writeLaunchAtomically(Data((lines.joined(separator: "\n") + "\n").utf8), to: RecordingStore.timeline)
        let text = try RecordingSummary.render(in: fs, manifest: fixture())
        for line in timeline.prefix(3) { #expect(!text.contains(line)) }
        for line in timeline.suffix(32) { #expect(text.contains(line)) }
        #expect(!text.contains("invalid user marker") && !text.contains("private text"))
        let excluded = try RecordingSummary.render(in: fs, manifest: fixture(), allowTimeline: false)
        #expect(!excluded.contains("user marker"))
    }

    private func fixture(reason: String = "ended", collected: [String: String]? = nil) -> RecordingManifest {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        return RecordingManifest(game: "zzz", startedAt: start, bootSessionUUID: UUID().uuidString,
            uptimeOffset: start.timeIntervalSince1970 - 100, profile: "standard", topics: [],
            reducedForSpace: false, endedAt: start.addingTimeInterval(10), stopReason: reason, collected: collected)
    }

    private func readSummary(_ fs: ContainedFileSystem) throws -> String {
        String(decoding: try fs.readFile(at: SafeRelativePath("summary.txt"), maxBytes: 512 << 10), as: UTF8.self)
    }
}
