// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation

/// One writer owns the table. Windows advance in ten-second Wine-time buckets.
/// Small backward steps stay in the active bucket, even across its start.
struct WineLogLimiter {
    struct Decision {
        var isWine = false
        var suppress = false
        var summaries: Data?
    }

    private struct Stamp {
        let milliseconds: Int64
        let secondDigits: Int

        var raw: String {
            let seconds = String(milliseconds / 1000)
            let fraction = String(milliseconds % 1000)
            return String(repeating: "0", count: max(0, secondDigits - seconds.count)) + seconds + "."
                + String(repeating: "0", count: 3 - fraction.count) + fraction
        }
    }

    private struct Line {
        let stamp: Stamp
        let key: Range<Int>
        let allowance: Int?
    }

    private struct Counter {
        let key: Data
        var seen = 1
        var suppressed: UInt64 = 0
        var earliest: Stamp?
        var latest: Stamp?
    }

    private static let maxKeys = 2048
    private static let maxKeyBytes = 256
    private var indexes: [Data: Int] = [:]
    private var counters: [Counter] = []
    private var previous: Int64?
    private var window: Int64?

    mutating func inspect(_ bytes: UnsafeRawBufferPointer) -> Decision {
        guard let line = Self.parse(bytes) else { return Decision() }
        let time = line.stamp.milliseconds
        let bucket = time / 10_000
        var decision = Decision(isWine: true)
        if let previous, let window, previous - time > 1000 || bucket > window {
            decision.summaries = closeWindow()
        }
        previous = time
        window = window ?? bucket
        guard let allowance = line.allowance else { return decision }

        let key = Data(bytes: bytes.baseAddress!.advanced(by: line.key.lowerBound), count: line.key.count)
        if let index = indexes[key] {
            if counters[index].seen < allowance {
                counters[index].seen += 1
            } else {
                counters[index].suppressed += 1
                if time < (counters[index].earliest?.milliseconds ?? .max) { counters[index].earliest = line.stamp }
                if time > (counters[index].latest?.milliseconds ?? .min) { counters[index].latest = line.stamp }
                decision.suppress = true
            }
        } else if counters.count < Self.maxKeys {
            indexes[key] = counters.count
            counters.append(Counter(key: key))
        }
        return decision
    }

    mutating func closeWindow() -> Data? {
        var summaries = Data()
        for counter in counters {
            guard let first = counter.earliest, let last = counter.latest else { continue }
            let key = String(decoding: counter.key, as: UTF8.self)
            summaries.append(contentsOf: "[… \(counter.suppressed) more lines from \(key) between \(first.raw) and \(last.raw) …]\n".utf8)
        }
        indexes.removeAll(keepingCapacity: true)
        counters.removeAll(keepingCapacity: true)
        previous = nil
        window = nil
        return summaries.isEmpty ? nil : summaries
    }

    static func header(_ line: String) -> (seconds: Double, key: String)? {
        line.utf8.withContiguousStorageIfAvailable { bytes -> (Double, String)? in
            let raw = UnsafeRawBufferPointer(bytes)
            guard let header = parse(raw) else { return nil }
            return (Double(header.stamp.milliseconds) / 1000, String(decoding: raw[header.key], as: UTF8.self))
        } ?? nil
    }

    private static func parse(_ bytes: UnsafeRawBufferPointer) -> Line? {
        var i = 0
        while i < min(4, bytes.count), bytes[i] == 32 { i += 1 }
        let start = i
        var seconds: Int64 = 0
        while i < min(start + 13, bytes.count), (48...57).contains(bytes[i]) {
            seconds = seconds * 10 + Int64(bytes[i] - 48)
            i += 1
        }
        let secondDigits = i - start
        guard secondDigits > 0, i + 4 < bytes.count, bytes[i] == 46, bytes[i + 4] == 58 else { return nil }
        var fraction: Int64 = 0
        for digit in (i + 1)...(i + 3) {
            guard (48...57).contains(bytes[digit]) else { return nil }
            fraction = fraction * 10 + Int64(bytes[digit] - 48)
        }
        i += 5
        for _ in 0..<2 {
            let start = i
            while i < min(start + 8, bytes.count), isHex(bytes[i]) { i += 1 }
            guard i > start, i < bytes.count, bytes[i] == 58 else { return nil }
            i += 1
        }
        let keyStart = i
        let limit = min(bytes.count, keyStart + maxKeyBytes + 1)
        guard let levelEnd = tokenEnd(bytes, from: i, limit: limit), levelEnd < limit, bytes[levelEnd] == 58,
            let channelEnd = tokenEnd(bytes, from: levelEnd + 1, limit: limit), channelEnd < limit, bytes[channelEnd] == 58 else { return nil }
        i = channelEnd + 1
        while i < limit, (33...126).contains(bytes[i]) { i += 1 }
        guard i > channelEnd + 1, i - keyStart <= maxKeyBytes,
            i == bytes.count || bytes[i] == 32 || (9...13).contains(bytes[i]) else { return nil }

        let level = bytes[keyStart..<levelEnd]
        let channel = bytes[(levelEnd + 1)..<channelEnd]
        let allowance: Int?
        if !(level.elementsEqual("trace".utf8) || level.elementsEqual("warn".utf8)) || channel.elementsEqual("loaddll".utf8) {
            allowance = nil
        } else if channel.elementsEqual("seh".utf8), bytes[(channelEnd + 1)..<i].elementsEqual("dispatch_exception".utf8) {
            allowance = 1000
        } else {
            allowance = 100
        }
        return Line(stamp: Stamp(milliseconds: seconds * 1000 + fraction, secondDigits: secondDigits),
            key: keyStart..<i, allowance: allowance)
    }

    private static func tokenEnd(_ bytes: UnsafeRawBufferPointer, from start: Int, limit: Int) -> Int? {
        var i = start
        while i < limit {
            let byte = bytes[i]
            guard (97...122).contains(byte) || (65...90).contains(byte) || (48...57).contains(byte)
                || byte == 95 || byte == 45 else { break }
            i += 1
        }
        return i > start ? i : nil
    }

    private static func isHex(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (97...102).contains(byte) || (65...70).contains(byte)
    }
}
