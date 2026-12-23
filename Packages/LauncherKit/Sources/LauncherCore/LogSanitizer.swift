// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Darwin
import Foundation

/// Streaming sanitization for private diagnostic recordings.
public struct LogSanitizer: Sendable {
    private static let lineLimit = 64 << 10
    private let digests: Set<String>

    public init(knownDigests: Set<String> = []) {
        digests = Set(knownDigests.prefix(64).filter {
            [32, 40, 64, 96, 128].contains($0.utf8.count) && $0.utf8.allSatisfy { byte in
                (48...57).contains(byte) || (65...70).contains(byte) || (97...102).contains(byte)
            }
        }.map { $0.lowercased() })
    }

    private static let url = try! NSRegularExpression(
        pattern: #"(?i)(\b[a-z][a-z0-9+.-]{1,20}:(?://|\\/\\/)[^\s"'<>?#]*?)(?:[?#]|%3f|%23)[^\s"'<>]*"#)
    private static let userInfo = try! NSRegularExpression(pattern: #"(?i)(\b[a-z][a-z0-9+.-]{1,20}://)[^/\s"'<>@]+@"#)
    private static let home = try! NSRegularExpression(pattern: #"(?i)(?:/|\\+/)(?:Users|home)(?:/|\\+/)[^/\\\r\n"'<>]+"#)
    private static let windowsHome = try! NSRegularExpression(pattern: #"(?i)(?:[a-z]:)?\\+Users\\+[^\\/\r\n"'<>]+"#)
    private static let ipv4 = try! NSRegularExpression(pattern: #"(?<![0-9.])(?:[0-9]{1,3}\.){3}[0-9]{1,3}(?![0-9]|\.[0-9])"#)
    private static let ipv6 = try! NSRegularExpression(
        pattern: #"(?i)(?<![0-9a-z.:])(?=[0-9a-f:.]*:[0-9a-f:.]*:)[0-9a-f:.]+(?:%[0-9a-z_.-]+)?(?![0-9a-z.:])"#)
    private static let opaque = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9_+/-])[A-Za-z0-9_+/-]{24,}={0,2}(?![A-Za-z0-9_+/-])"#)
    private static let openValue = try! NSRegularExpression(
        pattern: #"(?i)(?:token|ticket|password|passwd|secret|session|cookie|auth_?key|authorization|uid|aid|mid|account|device_?id)["']?\s*[:=]\s*(?:(?:bearer|basic)\s*)?["']?\s*$"#)
    private static let receipt = try! NSRegularExpression(
        pattern: #"^~[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3}(?:Z|[+-][0-9]{2}:[0-9]{2}) "#)
    private static let bareValue = try! NSRegularExpression(pattern: #"^[A-Za-z0-9+/=_-]{4,}$"#)
    private static let gap = try! NSRegularExpression(pattern: #"^\[… [0-9]+ bytes (?:left out|dropped by recorder) …\]$"#)

    /// Redacts one complete text line. The streaming interface additionally
    /// protects cut boundaries and multiline values.
    public func sanitize(_ line: String) -> String {
        guard line.utf8.count <= Self.lineLimit else { return "[omitted line of \(line.utf8.count) bytes]" }
        var text = line
        if text.contains("://") || text.contains(#":\/\/"#) {
            text = Self.replace(Self.url, in: text, with: "$1")
            text = Self.replace(Self.userInfo, in: text, with: "$1")
        }
        if text.contains("/") { text = Self.replace(Self.home, in: text, with: "~") }
        if text.contains("\\") { text = Self.replace(Self.windowsHome, in: text, with: "~") }
        if text.utf8.contains(where: { byte in
            switch byte {
            case 34, 39, 58, 61, 64, 92: true
            default: false
            }
        }) || text.contains("eyJ") || text.contains("v2_") {
            text = Redactor.redactLog(text)
        }
        if text.contains("://") { text = Self.replace(Self.url, in: text, with: "$1") }
        if text.contains(":") {
            text = Self.transform(Self.ipv6, in: text) { value in
                let address = value.split(separator: "%", maxSplits: 1).first.map(String.init) ?? value
                let host = address.hasSuffix(".") ? String(address.dropLast()) : address
                var parsed = in6_addr()
                guard inet_pton(AF_INET6, host, &parsed) == 1 else { return nil }
                let local = withUnsafeBytes(of: &parsed) { bytes in
                    (bytes.prefix(15).allSatisfy { $0 == 0 } && bytes[15] == 1)
                        || (bytes.prefix(10).allSatisfy { $0 == 0 } && bytes[10] == 255 && bytes[11] == 255 && bytes[12] == 127)
                }
                return local ? nil : "<redacted>" + (address.hasSuffix(".") ? "." : "")
            }
        }
        if text.contains(".") {
            text = Self.transform(Self.ipv4, in: text) { value in
                let octets = value.split(separator: ".").compactMap { UInt8($0) }
                return octets.count == 4 && octets.first != 127 ? "<redacted>" : nil
            }
        }
        guard text.utf8.count >= 24 else { return text }
        return Self.transform(Self.opaque, in: text) { digests.contains($0.lowercased()) ? nil : "<redacted>" }
    }

    public struct CopyResult: Sendable {
        public let bytes: Int
        public let exhaustedBudget: Bool

        package init(bytes: Int, exhaustedBudget: Bool) {
            self.bytes = bytes
            self.exhaustedBudget = exhaustedBudget
        }
    }

    /// The input range is a byte selection. A selected tail skips any first
    /// partial line and an unterminated last line is discarded at every cut.
    public func copy(from input: FileHandle, to output: FileHandle, range: Range<Int64>, outputLimit: Int,
        dropFirst: Bool = false, includeFinalLine: Bool = false) throws -> CopyResult {
        guard range.lowerBound >= 0, outputLimit >= 0 else { throw LauncherError.io("Invalid log selection") }
        var partial = dropFirst
        if range.lowerBound > 0, !partial {
            try input.seek(toOffset: UInt64(range.lowerBound - 1))
            partial = try input.read(upToCount: 1) != Data([10])
        }
        try input.seek(toOffset: UInt64(range.lowerBound))
        var remaining = range.upperBound - range.lowerBound
        var stream = Stream(sanitizer: self, output: output, limit: outputLimit, skipFirst: partial)
        var line = Data()
        var lineBytes = 0
        while remaining > 0, !stream.exhausted {
            try Task.checkCancellation()
            guard let chunk = try input.read(upToCount: Int(min(64 << 10, remaining))), !chunk.isEmpty else {
                throw LauncherError.io("Log changed during sanitization")
            }
            remaining -= Int64(chunk.count)
            var start = chunk.startIndex
            while start < chunk.endIndex, !stream.exhausted {
                let end = chunk[start...].firstIndex(of: 10) ?? chunk.endIndex
                lineBytes += end - start
                if lineBytes <= Self.lineLimit { line.append(chunk[start..<end]) }
                guard end < chunk.endIndex else { break }
                try stream.accept(line, length: lineBytes)
                lineBytes = 0
                line.removeAll(keepingCapacity: true)
                start = end + 1
            }
        }
        if includeFinalLine, lineBytes > 0, !stream.exhausted { try stream.accept(line, length: lineBytes) }
        try stream.flush()
        return CopyResult(bytes: stream.written, exhaustedBudget: stream.exhausted)
    }

    /// Crash reports are already read into bounded memory for identity checks.
    /// Sanitize them directly so temporary storage never contains a raw copy.
    package func copy(report data: Data, to output: FileHandle, outputLimit: Int) throws -> CopyResult {
        var stream = Stream(sanitizer: self, output: output, limit: outputLimit, skipFirst: false)
        var start = data.startIndex
        while start < data.endIndex, !stream.exhausted {
            try Task.checkCancellation()
            let end = data[start...].firstIndex(of: 10) ?? data.endIndex
            let line = data[start..<end]
            try stream.accept(line, length: line.count)
            start = end + 1
        }
        try stream.flush()
        return CopyResult(bytes: stream.written, exhaustedBudget: stream.exhausted)
    }

    private struct Stream {
        let sanitizer: LogSanitizer
        let output: FileHandle
        let limit: Int
        var skipFirst: Bool
        var written = 0
        var exhausted = false
        private var pending: String?
        private var continued = false
        private var mayFold = false
        private var compositeDepth = 0
        private var quotedContinuation = false
        private var outputBuffer = Data()

        init(sanitizer: LogSanitizer, output: FileHandle, limit: Int, skipFirst: Bool) {
            self.sanitizer = sanitizer
            self.output = output
            self.limit = limit
            self.skipFirst = skipFirst
        }

        mutating func accept(_ data: Data, length: Int) throws {
            if skipFirst { skipFirst = false; return }
            let raw: String
            if length > LogSanitizer.lineLimit { raw = "[omitted line of \(length) bytes]" }
            else {
                guard !data.contains(0), let text = String(data: data, encoding: .utf8) else {
                    throw LauncherError.io("Diagnostic log is not UTF-8 text")
                }
                raw = text
            }
            if raw.hasPrefix("[… "), Self.matches(LogSanitizer.gap, raw) {
                pending = nil
                try emit(raw)
                skipFirst = true
                continued = false
                mayFold = false
                compositeDepth = 0
                quotedContinuation = false
                return
            }
            let next = try emitPending(before: raw)
            pending = nil
            if compositeDepth > 0 {
                compositeDepth += Self.bracketDelta(raw)
                return
            }
            if quotedContinuation {
                if raw.contains("\"") || raw.contains("'") { quotedContinuation = false }
                return
            }
            if continued {
                // Drop a detached or folded value, including blank lines before it.
                continued = raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                return
            }
            let body = Self.receiptBody(raw)
            if mayFold, body.first?.isWhitespace == true || Self.matches(LogSanitizer.bareValue, String(body)) { return }
            mayFold = false
            let safe = sanitizer.sanitize(next)
            let changes = safe != raw && safe.contains("<redacted>")
            if changes, let last = raw.lastIndex(where: { $0 == ":" || $0 == "=" }) {
                let value = raw[raw.index(after: last)...].trimmingCharacters(in: .whitespacesAndNewlines)
                if value.hasPrefix("{") || value.hasPrefix("[") { compositeDepth = max(0, Self.bracketDelta(value)) }
                if let first = value.first, first == "\"" || first == "'", !value.dropFirst().contains(first) {
                    quotedContinuation = true
                }
            }
            mayFold = changes
            continued = ((raw.contains(":") || raw.contains("=")) && Self.matches(LogSanitizer.openValue, raw))
                || (changes && raw.hasSuffix("\\"))
            pending = safe
        }

        /// A wrapped opaque value can be below the per-line threshold on both
        /// sides. Keep one line of lookbehind so neither fragment is published.
        private mutating func emitPending(before next: String) throws -> String {
            guard let pending else { return next }
            let suffix = pending.utf8.reversed().prefix(while: Self.isOpaqueByte).count
            let body = Self.receiptBody(next)
            let prefix = body.utf8.prefix(while: Self.isOpaqueByte).count
            let delimiter = body.utf8.dropFirst(prefix).first
            if suffix >= 8, prefix >= 8, suffix + prefix >= 24, delimiter != 58 {
                try emit(String(decoding: pending.utf8.dropLast(suffix), as: UTF8.self) + "<redacted>")
                let receipt = next[..<body.startIndex]
                return receipt + "<redacted>" + String(decoding: body.utf8.dropFirst(prefix), as: UTF8.self)
            }
            try emit(pending)
            return next
        }

        private static func receiptBody(_ line: String) -> Substring {
            guard line.hasPrefix("~"), let match = LogSanitizer.receipt.firstMatch(in: line,
                range: NSRange(line.startIndex..., in: line)), let range = Range(match.range, in: line) else { return line[...] }
            return line[range.upperBound...]
        }

        private static func isOpaqueByte(_ byte: UInt8) -> Bool {
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
                || byte == 43 || byte == 45 || byte == 47 || byte == 61 || byte == 95
        }

        mutating func flush() throws {
            if let pending, !exhausted { try emit(pending) }
            pending = nil
            if !outputBuffer.isEmpty { try output.write(contentsOf: outputBuffer) }
        }

        private mutating func emit(_ line: String) throws {
            let count = line.utf8.count + 1
            guard count <= limit - written else { exhausted = true; return }
            outputBuffer.append(contentsOf: line.utf8)
            outputBuffer.append(10)
            written += count
            if outputBuffer.count >= 64 << 10 {
                try output.write(contentsOf: outputBuffer)
                outputBuffer.removeAll(keepingCapacity: true)
            }
        }

        private static func matches(_ expression: NSRegularExpression, _ text: String) -> Bool {
            expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
        }

        private static func bracketDelta(_ text: String) -> Int {
            var depth = 0
            for byte in text.utf8 {
                if byte == 123 || byte == 91 { depth += 1 }
                if byte == 125 || byte == 93 { depth -= 1 }
            }
            return depth
        }
    }

    private static func replace(_ regex: NSRegularExpression, in text: String, with template: String) -> String {
        regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template)
    }

    private static func transform(_ regex: NSRegularExpression, in text: String, replacement: (String) -> String?) -> String {
        let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
        guard !matches.isEmpty else { return text }
        var output = ""
        var cursor = text.startIndex
        for match in matches {
            guard let range = Range(match.range, in: text), let value = replacement(String(text[range])) else { continue }
            output += text[cursor..<range.lowerBound]
            output += value
            cursor = range.upperBound
        }
        if cursor == text.startIndex { return text }
        output += text[cursor...]
        return output
    }
}
