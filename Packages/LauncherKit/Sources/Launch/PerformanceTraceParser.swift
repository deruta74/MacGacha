// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation

/// A pure reducer for newline-delimited or concatenated JSON. Only the current
/// document and per-layer aggregates survive a read.
struct PerformanceTraceParser {
    static let maximumBytes = 8 << 20
    private let pid: Int32
    private let maxBytes: Int
    private var bytes = 0
    private var truncated = false
    private var document = Data()
    private var depth = 0
    private var inString = false
    private var escaped = false
    private var layers: [UInt64: LayerTotals] = [:]

    init(pid: Int32, maxBytes: Int = Self.maximumBytes) {
        self.pid = pid
        self.maxBytes = maxBytes
    }

    mutating func append(_ chunk: Data) {
        let remaining = maxBytes - bytes
        if chunk.count > remaining { truncated = true }
        let allowed = chunk.prefix(remaining)
        bytes += allowed.count
        for byte in allowed {
            if depth == 0, byte != 0x7b { continue }
            document.append(byte)
            if inString {
                if escaped { escaped = false }
                else if byte == 0x5c { escaped = true }
                else if byte == 0x22 { inString = false }
            } else {
                switch byte {
                case 0x22: inString = true
                case 0x7b: depth += 1
                case 0x7d:
                    depth -= 1
                    if depth == 0 {
                        consumeDocument()
                        document.removeAll(keepingCapacity: true)
                    }
                default: break
                }
            }
        }
    }

    private mutating func consumeDocument() {
        guard let report = try? JSONDecoder().decode(Report.self, from: document), report.pid == pid else { return }
        // The trace doesn't expose a layer UUID. Its configuration's creation
        // tick stays stable across windows and size changes. Don't merge layers
        // with an ambiguous creation tick in the same report.
        let keyed = Dictionary(grouping: report.layers.compactMap { layer in
            layer.configuration?.startTick.map { ($0, layer) }
        }, by: { $0.0 })
        for (id, candidates) in keyed where candidates.count == 1 {
            guard let stats = candidates.first?.1.performance else { continue }
            layers[id, default: LayerTotals()].add(stats)
        }
    }

    func finish(refreshHz: Double?, cap: Int?, interrupted: Bool = false) -> PerformanceSummary? {
        guard let layer = layers.max(by: {
            $0.value.frames == $1.value.frames ? $0.key > $1.key : $0.value.frames < $1.value.frames
        })?.value, layer.frames > 0, layer.seconds > 0 else { return nil }

        let fps = layer.frames / layer.seconds
        guard fps.isFinite, fps > 0 else { return nil }
        let refresh = refreshHz.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        let interval = layer.interval.mean, gpu = layer.gpu.mean
        return PerformanceSummary(measuredSeconds: layer.seconds, averageFPS: fps, lowestWindowFPS: layer.lowestFPS,
            meanFrameIntervalMS: interval, frameIntervalStdDevMS: layer.interval.stdDev, meanGPUWalltimeMS: gpu,
            meanPresentLatenessMS: layer.lateness.mean, displayRefreshHz: refresh, frameCap: cap,
            truncated: truncated || depth != 0 || interrupted,
            likelyCause: PerformanceSummary.classify(fps: fps, interval: interval, gpu: gpu, refreshHz: refresh, cap: cap))
    }

    private struct LayerTotals {
        var lastEnd: Double?
        var seconds = 0.0
        var frames = 0.0
        var lowestFPS: Double?
        var interval = Moments(), gpu = Moments(), lateness = Moments()

        mutating func add(_ stats: Window) {
            guard let start = stats.start, let end = stats.end, start.isFinite, end.isFinite, start >= 0, end > start,
                lastEnd.map({ start >= $0 }) ?? true,
                let presented = stats.presented, let count = presented.frames, count >= 0 else { return }
            let duration = end - start, fps = Double(count) / duration
            guard fps.isFinite, (seconds + duration).isFinite else { return }
            lastEnd = end
            seconds += duration
            frames += Double(count)
            // The native listener can coalesce windows. Its aggregate is useful
            // for the mean, but cannot reveal the lowest constituent window.
            if stats.intervals == 1, count > 0 {
                let reported = presented.fps.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? fps
                lowestFPS = min(lowestFPS ?? reported, reported)
            }
            interval.add(stats.interval)
            gpu.add(presented.gpu)
            lateness.add(stats.lateness, nonnegative: false)
        }
    }

    private struct Moments {
        var count = 0.0, total = 0.0, m2 = 0.0
        var varianceAvailable = true
        var mean: Double? { count > 0 ? total / count : nil }
        var stdDev: Double? { varianceAvailable && count > 0 ? (m2 / count).squareRoot() : nil }

        mutating func add(_ sample: Sample?, nonnegative: Bool = true) {
            guard let sample, let count = sample.count, count > 0,
                let sum = sample.total, sum.isFinite, (!nonnegative || sum >= 0), (total + sum).isFinite else { return }
            let n = Double(count)
            if varianceAvailable, let sd = sample.stdDev, sd.isFinite, sd >= 0 {
                // Merge population second moments, including the difference
                // between batch means. Averaging batch deviations loses it.
                let delta = sum / n - (mean ?? sum / n)
                let combined = m2 + n * sd * sd + delta * delta * self.count * n / (self.count + n)
                if combined.isFinite { m2 = combined } else { varianceAvailable = false }
            } else { varianceAvailable = false }
            self.count += n
            total += sum
        }
    }

    private struct Report: Decodable {
        let pid: Int32
        let layers: [Layer]
        enum CodingKeys: String, CodingKey { case pid = "PID", layers = "Layers" }
    }
    private struct Layer: Decodable {
        let configuration: Configuration?
        let performance: Window?
        enum CodingKeys: String, CodingKey { case configuration = "Configuration", performance = "Performance Stats" }
    }
    private struct Configuration: Decodable {
        let startTick: UInt64?
        enum CodingKeys: String, CodingKey { case startTick = "Start Mach Continuous Time" }
    }
    private struct Window: Decodable {
        let start: Double?
        let end: Double?
        let intervals: Int?
        let presented: Presented?
        let interval: Sample?
        let lateness: Sample?
        enum CodingKeys: String, CodingKey {
            case start = "Start MCT Seconds", end = "End MCT Seconds", intervals = "Accumulated Interval Count"
            case presented = "Presented Frame Stats", interval = "Frame-On-Glass Interval Stats"
            case lateness = "On-Glass Present Lateness Stats"
        }
    }
    private struct Presented: Decodable {
        let frames: Int64?
        let fps: Double?
        let gpu: Sample?
        enum CodingKeys: String, CodingKey { case frames = "Frame Count", fps = "FPS", gpu = "On-GPU Walltime Stats" }
    }
    private struct Sample: Decodable {
        let count: Int64?
        let total: Double?
        let stdDev: Double?
        enum CodingKeys: String, CodingKey { case count = "Count", total = "Total (ms)", stdDev = "StdDev (ms)" }
    }
}
