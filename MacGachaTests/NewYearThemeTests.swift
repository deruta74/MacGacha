// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import AppKit
import Testing
@testable import MacGacha

@Suite struct NewYearThemeTests {
    @Test(arguments: 1...12)
    func automaticCoversAllOfDecemberAndJanuary(month: Int) throws {
        let calendar = Calendar(identifier: .gregorian)
        let start = try #require(calendar.date(from: DateComponents(year: 2027, month: month, day: 1)))
        let end = try #require(calendar.date(byAdding: .month, value: 1, to: start))
        for date in [start, end.addingTimeInterval(-1)] {
            #expect(NewYearTheme.automatic.isEnabled(at: date, timeZone: calendar.timeZone) == (month == 12 || month == 1))
            #expect(NewYearTheme.on.isEnabled(at: date))
            #expect(!NewYearTheme.off.isEnabled(at: date))
        }
    }

    @Test func boundariesFollowTheLocalDay() throws {
        let east = try #require(TimeZone(secondsFromGMT: 3 * 3600))
        let west = try #require(TimeZone(secondsFromGMT: -5 * 3600))
        let december = try Date("2026-12-01T00:00:00Z", strategy: .iso8601)
        let february = try Date("2027-02-01T00:00:00Z", strategy: .iso8601)
        #expect(NewYearTheme.automatic.isEnabled(at: december, timeZone: east))
        #expect(!NewYearTheme.automatic.isEnabled(at: december, timeZone: west))
        #expect(!NewYearTheme.automatic.isEnabled(at: february, timeZone: east))
        #expect(NewYearTheme.automatic.isEnabled(at: february, timeZone: west))
    }
}

@Suite @MainActor struct SnowfallTests {
    @Test func particlesAreBoundedAndIgnoreInput() throws {
        let view = SnowfallView(frame: CGRect(x: 0, y: 0, width: 1280, height: 720))
        view.layoutSubtreeIfNeeded()
        let sky = try #require(view.layer?.sublayers?.first)
        let original = try #require(sky.sublayers)
        #expect((32...100).contains(original.count))
        #expect(view.hitTest(CGPoint(x: 460, y: 200)) == nil)
        #expect(!view.isAccessibilityElement())
        // AppKit's unflipped Y axis reaches the top of the window at its height.
        #expect(!view.isFlipped)
        let fall = try #require(original.first?.animation(forKey: "snowfall") as? CAKeyframeAnimation)
        let positions = try #require(fall.values as? [NSValue])
        let top = try #require(positions.first?.pointValue)
        let bottom = try #require(positions.last?.pointValue)
        #expect(top.y > view.bounds.maxY)
        #expect(bottom.y < view.bounds.minY)
        #expect(fall.duration > 15)
        view.needsLayout = true
        view.layoutSubtreeIfNeeded()
        #expect(sky.sublayers?.first === original.first)
        view.setFrameSize(CGSize(width: 5120, height: 2880))
        view.layoutSubtreeIfNeeded()
        #expect(sky.sublayers?.count == 96)
        view.setFrameSize(.zero)
        view.layoutSubtreeIfNeeded()
        #expect(sky.sublayers?.isEmpty != false)
        #expect(sky.speed == 0)
    }

    @Test func inactivityAndReducedMotionSuspendSnow() {
        #expect(Snowfall.animates(active: true, reduceMotion: false, animatedBackgrounds: true))
        #expect(!Snowfall.animates(active: false, reduceMotion: false, animatedBackgrounds: true))
        #expect(!Snowfall.animates(active: true, reduceMotion: true, animatedBackgrounds: true))
        #expect(!Snowfall.animates(active: true, reduceMotion: false, animatedBackgrounds: false))
    }

    @Test func capsGrowOnlyAfterFlakesLandAndMeltWithoutRising() {
        let start = SnowCover(level: 0, settling: true)
        let first = SnowCover(level: 0.1, settling: true)
        let middle = SnowCover(level: 0.5, settling: true)
        let full = SnowCover(level: 1, settling: true)
        let melting = SnowCover(level: 0.5, settling: false)
        #expect(start.depth == 0)
        #expect(first.depth == 0)
        #expect(first.fall(index: 0) != nil)
        #expect(middle.depth > 0 && middle.depth < 1)
        #expect(middle.coverage(index: 0) != middle.coverage(index: 1))
        #expect(melting.depth == middle.depth)
        #expect(full.depth == 1)
        for index in 0..<32 {
            #expect(start.coverage(index: index) == 0)
            #expect(full.coverage(index: index) == 1)
            #expect(full.fall(index: index) == nil)
            #expect(melting.fall(index: index) == nil)
            var last: CGFloat = 0
            for step in 0...50 {
                let cover = SnowCover(level: CGFloat(step) / 50, settling: true)
                let next = cover.coverage(index: index)
                #expect(next >= last && next <= 1)
                last = next
            }
        }
    }

    @Test func theWindowOwnsOneReversibleTransition() {
        let clear = SnowTransition()
        #expect(!clear.isCovered)
        let snowfall = clear.changing(to: true, animated: true, at: 10)
        #expect(snowfall.sample(at: 10).level == 0)
        let mid = snowfall.sample(at: 11).level
        #expect(mid > 0 && mid < 1)
        let thaw = snowfall.changing(to: false, animated: true, at: 11)
        #expect(thaw.sample(at: 11).level == mid)
        #expect(thaw.sample(at: 11.1).level < mid)
        #expect(thaw.sample(at: 13).level == 0)
        let full = snowfall.changing(to: true, animated: true, at: 20)
        #expect(full.sample(at: 20).level == 1)
        #expect(full.duration == 0)
        #expect(full.isCovered)
        let still = clear.changing(to: true, animated: false, at: 20)
        #expect(still.sample(at: 20).level == 1)
        #expect(still.duration == 0)
        #expect(!thaw.isCovered)
        #expect(still.changing(to: false, animated: false, at: 30).sample(at: 30).level == 0)
    }
}
