// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import SwiftUI

enum NewYearTheme: String {
    case automatic, on, off
    static let key = "newYearTheme"
    static let progress = Color(red: 0.23, green: 0.66, blue: 1)

    func isEnabled(at date: Date, timeZone: TimeZone = .autoupdatingCurrent) -> Bool {
        switch self {
        case .on: return true
        case .off: return false
        case .automatic:
            // December and January stay Gregorian even with a different system calendar.
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            let month = calendar.component(.month, from: date)
            return month == 12 || month == 1
        }
    }
}

extension EnvironmentValues {
    @Entry var newYear = false
    @Entry var snowTransition = SnowTransition()
}

/// One monotonic clock for the window. A control that replaces another control
/// halfway through the snowfall picks up at the same depth.
struct SnowTransition: Sendable {
    private var start: TimeInterval = 0
    private var origin: CGFloat = 0
    private var target: CGFloat = 0

    var isCovered: Bool { target == 1 }
    var duration: TimeInterval { abs(target - origin) * (target == 1 ? 2.8 : 1.6) }

    func changing(to enabled: Bool, animated: Bool, at time: TimeInterval) -> Self {
        let goal: CGFloat = enabled ? 1 : 0
        let level = animated ? sample(at: time).level : goal
        return Self(start: time, origin: level, target: goal)
    }

    func sample(at time: TimeInterval) -> SnowCover {
        let t = duration > 0 ? min(1, max(0, (time - start) / duration)) : 1
        return SnowCover(level: origin + (target - origin) * t, settling: target == 1)
    }
}

struct SnowCover {
    let level: CGFloat
    let settling: Bool

    var depth: CGFloat { min(1, max(0, (level - 0.16) / 0.84)) }

    // Offset neighbouring landings so the drift grows in patches. During a
    // thaw the same patches shrink, but the flakes never fly back up.
    private func landing(_ index: Int) -> CGFloat {
        0.16 + (CGFloat(index) * 0.618034).truncatingRemainder(dividingBy: 1) * 0.52
    }

    func coverage(index: Int) -> CGFloat {
        min(1, max(0, (level - landing(index)) / 0.32))
    }

    func fall(index: Int) -> CGFloat? {
        guard settling else { return nil }
        let progress = 1 - (landing(index) - level) / 0.16
        return (0..<1).contains(progress) ? progress : nil
    }
}

/// A launcher left open across midnight should pick up the new season without polling.
struct NewYearAppearance: ViewModifier {
    @AppStorage(NewYearTheme.key) private var theme = NewYearTheme.automatic
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var date = Date.now
    @State private var snow = SnowTransition()
    let animatedBackgrounds: Bool

    private struct Target: Equatable {
        let enabled: Bool
        let animate: Bool
    }

    func body(content: Content) -> some View {
        let target = Target(enabled: theme.isEnabled(at: date), animate: animatedBackgrounds && !reduceMotion)
        content.environment(\.newYear, target.enabled)
            .environment(\.snowTransition, snow)
            .task(id: target) {
                guard !Task.isCancelled else { return }
                snow = snow.changing(to: target.enabled, animated: target.animate, at: CACurrentMediaTime())
                guard snow.duration > 0 else { return }
                do {
                    try await Task.sleep(for: .seconds(snow.duration))
                    try Task.checkCancellation()
                } catch { return }
                // Replace the short frame timelines with a still drawing.
                snow = snow.changing(to: target.enabled, animated: false, at: CACurrentMediaTime())
            }
            .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in date = .now }
            .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in date = .now }
            .onReceive(NotificationCenter.default.publisher(for: .NSSystemClockDidChange)) { _ in date = .now }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in date = .now }
    }
}
