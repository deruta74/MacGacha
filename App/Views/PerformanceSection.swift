// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Launch
import SwiftUI

/// The game settings switch for measuring sessions, with the last measured session under it.
struct PerformanceSection: View {
    @Binding var measure: Bool
    let summary: PerformanceSummary?

    var body: some View {
        Section {
            Toggle("Measure performance", isOn: $measure)
            if let summary {
                LabeledContent("Last session") {
                    Text(Self.fps(summary.averageFPS))
                }
                if let low = summary.lowestWindowFPS {
                    LabeledContent("Slowest second", value: Self.fps(low))
                }
                if let interval = summary.meanFrameIntervalMS {
                    LabeledContent("Frame time", value: Self.milliseconds(interval))
                }
                if let gpu = summary.meanGPUWalltimeMS {
                    LabeledContent("GPU time", value: Self.milliseconds(gpu))
                }
                if let lateness = summary.meanPresentLatenessMS {
                    LabeledContent("On-glass lateness", value: Self.milliseconds(lateness))
                }
                if let cause = Self.explanation(summary) {
                    Label(cause, systemImage: "lightbulb")
                        .foregroundStyle(.secondary)
                }
            }
        } footer: {
            Text("Records the frame rate, frame time and GPU time of each session without showing anything over the game. Only the last session is kept, on this Mac.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private static func fps(_ value: Double) -> String {
        String(localized: "\(value.formatted(.number.precision(.fractionLength(0)))) FPS",
            comment: "A measured frame rate, e.g. 48 FPS")
    }

    private static func milliseconds(_ value: Double) -> String {
        Measurement(value: value, unit: UnitDuration.milliseconds)
            .formatted(.measurement(width: .abbreviated, numberFormatStyle: .number.precision(.fractionLength(1))))
    }

    static func explanation(_ summary: PerformanceSummary) -> String? {
        switch summary.likelyCause {
        case .refreshMismatch(let refreshHz, let cap):
            let hz = refreshHz.formatted(.number.precision(.fractionLength(0)))
            return String(localized: "The display runs at \(hz) Hz, which \(cap) FPS doesn't divide evenly, so frames wait for the next refresh. Set the display to a rate that's a multiple of \(cap), such as \(cap * 2) Hz, or change the frame limit.",
                comment: "First argument is the display refresh rate, the others are the frame limit and twice the frame limit")
        case .gpuBound:
            return String(localized: "The GPU was busy for almost the whole frame. Lower the graphics quality or resolution for a higher frame rate.")
        case .cpuBound:
            return String(localized: "The frame rate stayed below the limit while the GPU had time to spare, so the game or Wine was the bottleneck.")
        case .none:
            return nil
        }
    }
}
