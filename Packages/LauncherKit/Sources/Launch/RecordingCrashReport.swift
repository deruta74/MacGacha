// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore

struct RecordingCrashReport {
    private let fields: [String: Any]

    init?(_ data: Data) {
        guard data.count <= 8 << 20 else { return nil }
        if let fields = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] { self.fields = fields }
        else if let end = data.firstIndex(of: 10),
            let fields = (try? JSONSerialization.jsonObject(with: data.suffix(from: data.index(after: end)))) as? [String: Any] {
            self.fields = fields
        } else { return nil }
    }

    var name: String? { fields["procName"] as? String }
    var exitTime: Date? {
        (fields["procExit"] as? String ?? fields["captureTime"] as? String).flatMap(Self.reportTime)?.date
    }

    func identity(in identities: [ProcessIdentity], names: [ProcessIdentity: String]) -> ProcessIdentity? {
        guard let pid = fields["pid"] as? Int32, pid > 0, let name,
            let start = fields["procLaunch"] as? String, let time = Self.reportTime(start) else { return nil }
        let matches = identities.filter { id in
            id.pid == pid && names[id]?.caseInsensitiveCompare(name) == .orderedSame
                && abs(Double(id.startTime) / 1e6 - time.date.timeIntervalSince1970) <= time.tolerance
        }
        return matches.count == 1 ? matches.first : nil
    }

    private static func reportTime(_ value: String) -> (date: Date, tolerance: Double)? {
        guard value.utf8.count <= 64,
            let match = value.wholeMatch(of: /([0-9]{4}-[0-9]{2}-[0-9]{2})[ T]([0-9]{2}:[0-9]{2}:[0-9]{2})(?:\.([0-9]{1,9}))? ?(Z|[+-][0-9]{2}:?[0-9]{2})/) else { return nil }
        let zone = match.4 == "Z" ? "+0000" : match.4.replacingOccurrences(of: ":", with: "")
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
        guard let seconds = format.date(from: "\(match.1) \(match.2) \(zone)") else { return nil }
        let fraction = match.3.map { Double("0.\($0)") ?? 0 } ?? 0
        return (seconds.addingTimeInterval(fraction), min(0.020, pow(10, -Double(match.3?.count ?? 0))))
    }

    func sanitized(using sanitizer: LogSanitizer) throws -> Data {
        var report: [String: Any] = [:]
        let top = ["procName", "captureTime", "procLaunch", "procExit", "modelCode"]
        report.merge(Self.select(fields, strings: top, sanitizer: sanitizer)) { first, _ in first }
        let groups = [
            "exception": ["type", "signal", "codes", "subtype"],
            "termination": ["namespace", "indicator", "code"],
            "osVersion": ["train", "build", "releaseType"],
        ]
        for (key, allow) in groups {
            if let group = fields[key] as? [String: Any] {
                report[key] = Self.select(group, strings: allow, sanitizer: sanitizer)
            }
        }
        if let index = fields["faultingThread"] as? Int, index >= 0,
            let threads = fields["threads"] as? [[String: Any]], index < threads.count,
            let frames = threads[index]["frames"] as? [[String: Any]] {
            report["faultingThread"] = index
            let images = fields["usedImages"] as? [[String: Any]] ?? []
            report["frames"] = frames.prefix(256).map { frame in
                var result = Self.select(frame, strings: ["symbol", "imageOffset", "symbolLocation"], sanitizer: sanitizer)
                if let index = frame["imageIndex"] as? Int, index >= 0, index < images.count,
                    let name = images[index]["name"] as? String, let image = Self.imageName(name) {
                    result["image"] = sanitizer.sanitize(image)
                }
                return result
            }
        }
        guard !report.isEmpty else { throw LauncherError.io("Crash report has no exportable fields") }
        return try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }

    private static func select(_ fields: [String: Any], strings: [String], sanitizer: LogSanitizer) -> [String: Any] {
        var result: [String: Any] = [:]
        for key in strings {
            if let text = fields[key] as? String, text.utf8.count <= 512, !text.contains(where: { $0.isNewline }) {
                if key == "procName" {
                    if let name = imageName(text) { result[key] = sanitizer.sanitize(name) }
                } else { result[key] = sanitizer.sanitize(text) }
            } else if let value = fields[key] as? NSNumber { result[key] = value }
        }
        return result
    }

    fileprivate static func imageName(_ text: String) -> String? {
        guard text.utf8.count <= 256, !text.contains("%"),
            let leaf = text.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last,
            leaf.wholeMatch(of: /[A-Za-z0-9_.+ -]+/) != nil else { return nil }
        return String(leaf)
    }
}

enum RecordingSampleReport {
    private static let truncation = Data("[MacGacha: sample truncated at 8 MiB]\n".utf8)

    static func bounded(_ bytes: Data) -> Data? {
        guard !bytes.isEmpty, bytes.count <= FreezeCapture.sampleLimit else { return nil }
        guard bytes.count == FreezeCapture.sampleLimit else { return bytes }

        // The pipe retains a prefix. Never let a partial symbol or image path
        // reach the export parser as though it were a complete frame.
        let prefix = bytes.dropLast(truncation.count)
        guard let end = prefix.lastIndex(of: 10),
            let graph = prefix.range(of: Data("Call graph:\n".utf8)),
            graph.lowerBound == prefix.startIndex || prefix[graph.lowerBound - 1] == 10,
            graph.upperBound < end else { return nil }
        var report = Data(prefix[...end])
        report.append(truncation)
        return report
    }

    static func sanitized(_ data: Data, using sanitizer: LogSanitizer) throws -> Data {
        guard data.count <= FreezeCapture.sampleLimit else { throw LauncherError.io("Sample is too large") }
        var stack = false
        var images = false
        var output = Data()
        for bytes in data.split(separator: 10, omittingEmptySubsequences: false) {
            try Task.checkCancellation()
            guard bytes.count <= 2048, let line = String(data: bytes, encoding: .utf8) else { continue }
            if line == "Call graph:" { stack = true; images = false; continue }
            if line == "Binary Images:" { stack = false; images = true; continue }
            if !line.isEmpty, line.first?.isWhitespace == false { stack = false }
            if stack, let match = line.wholeMatch(of: /([ |+!:\t]+[0-9]+ )([^\r\n]+?)\s+\(in ([^)]+)\)(?: \+ [0-9,]+)?(?:\s+\[0x[0-9a-fA-F]+\])?.*/),
                let image = RecordingCrashReport.imageName(String(match.3)) {
                let symbol = match.2.trimmingCharacters(in: .whitespaces)
                guard !symbol.contains("/"), !symbol.contains("\\"), !symbol.contains("%") else { continue }
                output.append(contentsOf: ("\(match.1)\(sanitizer.sanitize(symbol)) (in \(sanitizer.sanitize(image)))\n").utf8)
            } else if images, let match = line.firstMatch(of: /^\s*0x[0-9a-fA-F]+\s*-\s*0x[0-9a-fA-F]+\s+\+?([^<(]+?)\s*(?:\(|<| \/)/),
                let name = RecordingCrashReport.imageName(match.1.trimmingCharacters(in: .whitespaces)) {
                output.append(contentsOf: ("Image: \(sanitizer.sanitize(name))\n").utf8)
            }
        }
        guard !output.isEmpty else { throw LauncherError.io("Sample has no exportable frames or images") }
        if data.suffix(truncation.count) == truncation { output.append(truncation) }
        return output
    }
}
