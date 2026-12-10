// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore
import Testing
@testable import Launch

@Suite struct PerformanceTests {
    @Test(arguments: [false, true]) func framesBothFormatsAcrossArbitraryReads(pretty: Bool) throws {
        let first = Self.trace(1, layers: [Self.layer(9, start: 1, frames: 60, interval: (3, 30, 2), gpu: (2, 4, 0)),
            Self.layer(8, start: 1, frames: 10)])
        let second = Self.trace(1, layers: [Self.layer(8, start: 2, frames: 12),
            Self.layer(9, start: 2, frames: 40, interval: (1, 30, 0), gpu: (1, 8, 0), late: (2, 14, 0))])
        let noise = Self.trace(2, layers: [Self.layer(9, start: 3, frames: 240)])
        let overlap = Self.trace(1, layers: [Self.layer(9, start: 2.5, frames: 260)])
        let bytes = try [first, second, noise, overlap].map {
            try JSONSerialization.data(withJSONObject: $0, options: pretty ? [.prettyPrinted] : [])
        }.reduce(into: Data()) { all, document in
            if !pretty { all.append(10) }
            all.append(document)
        }
        var parser = PerformanceTraceParser(pid: 1)
        for byte in bytes { parser.append(Data([byte])) }
        let result = try #require(parser.finish(refreshHz: nil, cap: nil))
        #expect(result.measuredSeconds == 2)
        #expect(result.averageFPS == 50)
        #expect(result.lowestWindowFPS == 40)
        #expect(result.meanFrameIntervalMS == 15)
        #expect(abs((result.frameIntervalStdDevMS ?? 0) - (78.0).squareRoot()) < 1e-10)
        #expect(result.meanGPUWalltimeMS == 4)
        #expect(result.meanPresentLatenessMS == 7)
        #expect(!result.truncated)
    }

    @Test func missingFieldsAndCoalescedWindowsAreUnavailable() throws {
        var parser = PerformanceTraceParser(pid: 1)
        parser.append(try Self.json(Self.trace(1, layers: [Self.layer(9, start: 1, frames: 90, seconds: 2, windows: 2,
            interval: (0, 0, 0)), Self.layer(8, start: 1, frames: 0)])))
        let result = try #require(parser.finish(refreshHz: nil, cap: nil))
        #expect(result.averageFPS == 45)
        #expect(result.lowestWindowFPS == nil)
        #expect(result.meanFrameIntervalMS == nil)
        #expect(result.frameIntervalStdDevMS == nil)
        #expect(result.meanGPUWalltimeMS == nil)
        #expect(result.meanPresentLatenessMS == nil)
        var noFrames = PerformanceTraceParser(pid: 1)
        noFrames.append(try Self.json(Self.trace(1, layers: [Self.layer(8, start: 1, frames: 0)])))
        #expect(noFrames.finish(refreshHz: 60, cap: 60) == nil)
    }

    @Test func byteLimitIgnoresLaterDocumentsAndPartialObjects() throws {
        let first = try Self.json(Self.trace(1, layers: [Self.layer(8, start: 1, frames: 60)]))
        let second = try Self.json(Self.trace(1, layers: [Self.layer(8, start: 2, frames: 20)]))
        for limit in [first.count, first.count + 5, first.count + second.count + 1] {
            var parser = PerformanceTraceParser(pid: 1, maxBytes: limit)
            parser.append(first + second.prefix(limit == first.count + second.count + 1 ? 5 : second.count))
            let result = try #require(parser.finish(refreshHz: nil, cap: nil))
            #expect(result.averageFPS == 60)
            #expect(result.truncated)
        }
    }

    private static let causeCases: [(Double, Double, Double, Double?, Int?, PerformanceSummary.LikelyCause)] = [
        (48, 1000.0 / 48, 2, 144, 60, .refreshMismatch(refreshHz: 144, cap: 60)),
        (48, 1000.0 / 48, 19, 60, 60, .gpuBound),
        (48, 1000.0 / 48, 2, 60, 60, .cpuBound),
        (48, 1000.0 / 48, 2, 60, nil, .cpuBound),
        (60, 1000.0 / 60, 2, 60, 60, .none),
        (48, 1000.0 / 48, 2, nil, nil, .none)
    ]

    @Test(arguments: causeCases)
    func causes(fps: Double, interval: Double, gpu: Double, refresh: Double?, cap: Int?, cause: PerformanceSummary.LikelyCause) {
        #expect(PerformanceSummary.classify(fps: fps, interval: interval, gpu: gpu, refreshHz: refresh, cap: cap) == cause)
    }

    @Test func historyRejectsInvalidAndOversizedFilesAndMergesEditions() async throws {
        let temp = try ManagerTemporaryDirectory()
        let paths = AppPaths(root: temp.url)
        let store = PerformanceHistoryStore(paths: paths)
        let fs = try ContainedFileSystem(root: paths.root)
        let file = try SafeRelativePath("PerformanceHistory/last.json")
        #expect(try await store.load().isEmpty)
        try await BlockingIO.run { try fs.createDirectoryDurably(at: SafeRelativePath("PerformanceHistory")) }
        for bytes in [Data("not JSON".utf8), Data(repeating: 0x20, count: (64 << 10) + 1)] {
            try await BlockingIO.run { try fs.writeAtomically(bytes, to: file) }
            #expect(try await store.load().isEmpty)
            try await store.record(Self.summary(seconds: 29), game: "starrail")
            #expect(try await store.load().isEmpty)
            try await store.record(Self.summary(), game: "starrail")
            try await store.record(Self.summary(seconds: 40), game: "genshin")
            try await store.record(Self.summary(seconds: 35), game: "starrail")
            #expect(try await store.load() == ["starrail": Self.summary(seconds: 35), "genshin": Self.summary(seconds: 40)])
        }
    }

    @Test func confirmedGameCapIsCombinedWithRendererCap() {
        #expect(Self.summary(cap: nil).withSessionContext(refreshHz: nil, confirmedGameCap: 120).frameCap == 120)
        #expect(Self.summary(cap: 60).withSessionContext(refreshHz: nil, confirmedGameCap: 120).frameCap == 60)
        #expect(Self.summary(cap: nil).withSessionContext(refreshHz: nil, confirmedGameCap: nil).frameCap == nil)
    }

    @Test func concurrentHistoryWritesMergeBothEditions() async throws {
        let temp = try await BlockingIO.run { try ManagerTemporaryDirectory() }
        let first = PerformanceHistoryStore(paths: AppPaths(root: temp.url))
        let second = PerformanceHistoryStore(paths: AppPaths(root: temp.url))
        async let a: Void = first.record(Self.summary(), game: "genshin")
        async let b: Void = second.record(Self.summary(seconds: 50), game: "genshin-cn")
        _ = try await (a, b)
        #expect(try await first.load() == ["genshin": Self.summary(), "genshin-cn": Self.summary(seconds: 50)])
    }

    static func summary(seconds: Double = 30, cap: Int? = 60) -> PerformanceSummary {
        PerformanceSummary(measuredSeconds: seconds, averageFPS: 60, lowestWindowFPS: 58,
            meanFrameIntervalMS: 16.67, frameIntervalStdDevMS: 2, meanGPUWalltimeMS: 3,
            meanPresentLatenessMS: nil, displayRefreshHz: 60, frameCap: cap, truncated: false, likelyCause: .none)
    }

    static func fixture(pid: Int32, seconds: Int = 30) throws -> Data {
        try (1...seconds).reduce(into: Data()) { bytes, tick in
            bytes.append(try Self.json(Self.trace(pid, layers: [Self.layer(1, start: Double(tick), frames: 60)])))
            bytes.append(10)
        }
    }

    private static func json(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object)
    }

    private static func trace(_ pid: Int32, layers: [[String: Any]]) -> [String: Any] {
        ["PID": pid, "Layers": layers, "Process": #"Synthetic {renderer} with a quote " and slash \"#]
    }

    private static func layer(_ id: Int, start: Double, frames: Int, seconds: Double = 1, windows: Int = 1,
        interval: (Int, Double, Double)? = nil, gpu: (Int, Double, Double)? = nil, late: (Int, Double, Double)? = nil) -> [String: Any] {
        func stats(_ value: (Int, Double, Double)) -> [String: Any] {
            ["Count": value.0, "Total (ms)": value.1, "StdDev (ms)": value.2]
        }
        var presented: [String: Any] = ["Frame Count": frames, "FPS": Double(frames) / seconds]
        if let gpu { presented["On-GPU Walltime Stats"] = stats(gpu) }
        var performance: [String: Any] = ["Start MCT Seconds": start, "End MCT Seconds": start + seconds,
            "Duration MCT Seconds": seconds, "Accumulated Interval Count": windows, "Presented Frame Stats": presented]
        if let interval { performance["Frame-On-Glass Interval Stats"] = stats(interval) }
        if let late { performance["On-Glass Present Lateness Stats"] = stats(late) }
        return ["Configuration": ["Start Mach Continuous Time": id], "Performance Stats": performance]
    }
}
