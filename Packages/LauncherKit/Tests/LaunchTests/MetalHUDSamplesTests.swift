// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Launch
import Testing

@Suite struct MetalHUDSamplesTests {
    private static let stamp = "2026-12-23 14:41:25.170"
    private static let prefix = stamp + " wine[29638:21697355] metal-HUD: "

    @Test func parsesIntervalsAndMemoryFromThreePairs() throws {
        let line = Self.prefix + "1775,15660.72,10971.03,6.48,0.00,8.52,0.10,9.00,0.20"
        let wrapped = "skip" + line
        let (stamp, sample) = try #require(MetalHUDSample.parse(line: wrapped.dropFirst(4)))
        #expect(stamp == Self.stamp)
        #expect(sample.firstFrame == 1775)
        #expect(sample.memoryMB == 15660.72)
        #expect(sample.processMemoryMB == 10971.03)
        #expect(sample.frames == 3)
        #expect(sample.averageMS == 8)
        #expect(sample.worstMS == 9)
    }

    @Test(arguments: ["", ","])
    func discardsADanglingFrameInterval(trailingSeparator: String) throws {
        let line = Self.prefix + "1775,15660.72,10971.03,6.48,0.00,17.00" + trailingSeparator
        let parsed = try #require(MetalHUDSample.parse(line: line))
        #expect(parsed.sample.frames == 1)
        #expect(parsed.sample.averageMS == 6.48)
        #expect(parsed.sample.worstMS == 6.48)
    }

    @Test(arguments: [
        "x,3.27,150.58,8.33,0.02", "-1,3.27,150.58,8.33,0.02",
        "101,NaN,150.58,8.33,0.02", "101,3.27,-150.58,8.33,0.02",
        "101,3.27,150.58,NaN,0.02", "101,3.27,150.58,-8.33,0.02",
        "101,3.27,150.58,8.33,inf", "101,3.27,150.58,8.33,-0.02",
        "101,3.27,150.58,data,0.02", "101,3.27,150.58,8.33,0.02,NaN",
        "101,3.27,150.58,8.33", "101,3.27,150.58,8.33,,9.00,0.00",
        "Metric com.apple.hud-stat.frame-interval already exist"
    ])
    func rejectsInvalidSample(payload: String) {
        #expect(MetalHUDSample.parse(line: Self.prefix + payload) == nil)
    }

    @Test func otherLogLinesCannotBecomeSamples() {
        #expect(MetalHUDSample.parse(line: Self.stamp + " wine[3:4] [libMTLHud] Metric already exists") == nil)
        #expect(MetalHUDSample.parse(line: "metal-HUD: 101,3.27,150.58,8.33,0.02") == nil)
        #expect(MetalHUDSample.parse(line: "2026-12-23,14:41:25.170 wine[3:4] metal-HUD: 101,3.27,150.58,8.33,0.02") == nil)
    }

    @Test func csvUsesPOSIXDecimalsAndFrameIntervalForFPS() throws {
        let parsed = try #require(MetalHUDSample.parse(line: Self.prefix + "101,15660.72,10971.03,6.48,0.00,8.52,0.10\r\n"))
        #expect(MetalHUDSample.csvHeader == "time,first_frame,frames,fps,average_ms,worst_ms,memory_mb,process_memory_mb")
        #expect(parsed.sample.csvRow(stamp: parsed.stamp) == Self.stamp + ",101,2,133.33,7.50,8.52,15660.72,10971.03")
    }

    @Test func zeroIntervalsProduceFiniteCSV() throws {
        let parsed = try #require(MetalHUDSample.parse(line: Self.prefix + "101,3.27,150.58,0.00,0.02"))
        #expect(parsed.sample.csvRow(stamp: parsed.stamp) == Self.stamp + ",101,1,0.00,0.00,0.00,3.27,150.58")
    }
}
