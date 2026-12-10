// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation

public struct PerformanceSummary: Codable, Equatable, Sendable {
    public enum LikelyCause: Codable, Equatable, Sendable {
        case refreshMismatch(refreshHz: Double, cap: Int)
        case gpuBound, cpuBound, none
    }

    public let measuredSeconds: Double
    public let averageFPS: Double
    /// Lowest single reporting window, not a percentile of individual frames.
    public let lowestWindowFPS: Double?
    public let meanFrameIntervalMS: Double?
    public let frameIntervalStdDevMS: Double?
    public let meanGPUWalltimeMS: Double?
    public let meanPresentLatenessMS: Double?
    public let displayRefreshHz: Double?
    public let frameCap: Int?
    public let truncated: Bool
    public let likelyCause: LikelyCause

    func withSessionContext(refreshHz: Double?, confirmedGameCap: Int?) -> Self {
        let refresh = refreshHz.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        let cap = [frameCap, confirmedGameCap].compactMap { $0 }.min()
        return Self(measuredSeconds: measuredSeconds, averageFPS: averageFPS, lowestWindowFPS: lowestWindowFPS,
            meanFrameIntervalMS: meanFrameIntervalMS, frameIntervalStdDevMS: frameIntervalStdDevMS,
            meanGPUWalltimeMS: meanGPUWalltimeMS, meanPresentLatenessMS: meanPresentLatenessMS,
            displayRefreshHz: refresh, frameCap: cap, truncated: truncated,
            likelyCause: Self.classify(fps: averageFPS, interval: meanFrameIntervalMS, gpu: meanGPUWalltimeMS, refreshHz: refresh, cap: cap))
    }

    static func classify(fps: Double, interval: Double?, gpu: Double?, refreshHz: Double?, cap: Int?) -> LikelyCause {
        if let cap, let refreshHz, let interval, fps < Double(cap) * 0.9 {
            let periods = interval * refreshHz / 1_000
            let nearest = periods.rounded()
            if nearest >= 2, abs(periods - nearest) <= nearest * 0.05 {
                return .refreshMismatch(refreshHz: refreshHz, cap: cap)
            }
        }
        if let interval, interval > 0, let gpu, gpu >= 0.9 * interval { return .gpuBound }
        if let target = cap.map(Double.init) ?? refreshHz, fps < target * 0.9 { return .cpuBound }
        return .none
    }

    static let minimumMeasuredSeconds = 30.0

    var isValid: Bool {
        guard measuredSeconds.isFinite, measuredSeconds >= Self.minimumMeasuredSeconds,
            averageFPS.isFinite, averageFPS > 0,
            [lowestWindowFPS, meanFrameIntervalMS, frameIntervalStdDevMS, meanGPUWalltimeMS]
                .compactMap({ $0 }).allSatisfy({ $0.isFinite && $0 >= 0 }),
            meanPresentLatenessMS?.isFinite ?? true,
            displayRefreshHz.map({ $0.isFinite && $0 > 0 }) ?? true,
            frameCap.map({ $0 > 0 }) ?? true else { return false }
        if case .refreshMismatch(let refreshHz, let cap) = likelyCause {
            return refreshHz == displayRefreshHz && cap == frameCap
        }
        return true
    }
}
