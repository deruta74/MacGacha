// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation

package struct MetalHUDSample: Equatable, Sendable {
    package let firstFrame: Int
    package let memoryMB: Double
    package let processMemoryMB: Double
    package let frames: Int
    package let averageMS: Double
    package let worstMS: Double

    package static let csvHeader = "time,first_frame,frames,fps,average_ms,worst_ms,memory_mb,process_memory_mb"
    private static let stampPattern = "dddd-dd-dd dd:dd:dd.ddd".utf8
    private static let csvLocale = Locale(identifier: "en_US_POSIX")

    package static func parse(line input: some StringProtocol, interval: (Double) -> Void = { _ in }) -> (stamp: String, sample: MetalHUDSample)? {
        guard input.utf8.prefix((64 << 10) + 1).count <= 64 << 10 else { return nil }
        let line = input.last?.isNewline == true ? input.dropLast() : input[...]
        guard let marker = line.range(of: " metal-HUD: "),
            let stampEnd = line.index(line.startIndex, offsetBy: stampPattern.count, limitedBy: marker.lowerBound),
            stampEnd < marker.lowerBound, line[stampEnd] == " " else { return nil }
        let stamp = line[..<stampEnd]
        guard stamp.utf8.count == stampPattern.count, zip(stamp.utf8, stampPattern).allSatisfy({ byte, pattern in
            pattern == 100 ? (48...57).contains(byte) : byte == pattern
        }) else { return nil }

        var fields = line[marker.upperBound...].split(separator: ",", omittingEmptySubsequences: false)
        if fields.last?.isEmpty == true { fields.removeLast() }
        guard fields.count >= 5,
            let firstFrame = Int(fields[0]), firstFrame >= 0,
            let memory = decimal(fields[1]), let processMemory = decimal(fields[2]) else { return nil }

        var frames = 0, average = 0.0, worst = 0.0
        for index in stride(from: 3, to: fields.count, by: 2) {
            guard let frameInterval = decimal(fields[index]) else { return nil }
            if index + 1 == fields.count { break }
            guard decimal(fields[index + 1]) != nil else { return nil }
            frames += 1
            interval(frameInterval)
            average += (frameInterval - average) / Double(frames)
            worst = max(worst, frameInterval)
        }
        guard average == 0 || (1000 / average).isFinite else { return nil }
        return (String(stamp), MetalHUDSample(firstFrame: firstFrame, memoryMB: memory, processMemoryMB: processMemory,
            frames: frames, averageMS: average, worstMS: worst))
    }

    package func csvRow(stamp: String) -> String {
        let fps = averageMS > 0 ? 1000 / averageMS : 0
        let numbers = [fps, averageMS, worstMS, memoryMB, processMemoryMB]
            .map { String(format: "%.2f", locale: Self.csvLocale, $0) }
        return ([stamp, String(firstFrame), String(frames)] + numbers).joined(separator: ",")
    }

    private static func decimal(_ field: some StringProtocol) -> Double? {
        guard field.utf8.allSatisfy({ $0 == 46 || (48...57).contains($0) }),
            let value = Double(field), value.isFinite else { return nil }
        return value
    }
}
