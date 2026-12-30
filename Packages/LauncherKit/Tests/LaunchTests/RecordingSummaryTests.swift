// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore
import TestSupport
import Testing
@testable import Launch

struct RecordingSummaryTests {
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
