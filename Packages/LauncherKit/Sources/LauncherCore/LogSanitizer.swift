// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Darwin
import Foundation

/// Streaming sanitization for private diagnostic recordings.
public struct LogSanitizer: Sendable {
    private static let lineLimit = 64 << 10
    private static let multipartLineLimit = 64
    private static let multipartLookbehindLimit = 8 << 20
    private let digests: Set<String>

    private let account: NSRegularExpression?
    private let asciiAccount: [UInt8]?
    private static let commonAccounts: Set<String> = ["wine", "game", "user", "users", "admin", "macos",
        "steam", "system", "windows", "unity", "test"]

    public init(knownDigests: Set<String> = [], accountName: String = NSUserName()) {
        let name = accountName.lowercased()
        if name.count >= 3, !Self.commonAccounts.contains(name) {
            let literal = NSRegularExpression.escapedPattern(for: accountName)
            account = try? NSRegularExpression(pattern: "(?i)(?<![\\w])" + literal + "(?![\\w])")
            asciiAccount = name.utf8.allSatisfy { $0 < 128 } ? Array(name.utf8) : nil
        } else {
            account = nil
            asciiAccount = nil
        }
        digests = Set(knownDigests.prefix(64).filter {
            [32, 40, 64, 96, 128].contains($0.utf8.count) && $0.utf8.allSatisfy { byte in
                (48...57).contains(byte) || (65...70).contains(byte) || (97...102).contains(byte)
            }
        }.map { $0.lowercased() })
    }

    // CEF logs page text and sometimes a complete inline document, even
    // through Wine's quoted dispatch_exception copies. Keep only the receipt
    // or Wine header. URL query stripping cannot bound the document itself.
    private static let pageContent = try! NSRegularExpression(
        pattern: #"(?i):console\(|\bjavascript:|\bdata:(?=\S|[ \t]*(?:[,;]|[a-z0-9!#$&^_.+-]++/))"#)
    private static let consoleStart = try! NSRegularExpression(pattern: #"(?i):console\([0-9]+\)\]"#)
    private static let consoleSource = try! NSRegularExpression(pattern: #"(?i)",[ \t]+source:"#)
    private static let cefRecord = try! NSRegularExpression(
        pattern: #"^\[(?:[0-9]+:[0-9]+:)?[0-9]{4}/[0-9]{6}\.[0-9]{3,6}:[A-Z]+:[A-Za-z0-9_.-]+\([0-9]+\)\] "#)
    private static let url = try! NSRegularExpression(
        pattern: #"(?i)(\b[a-z][a-z0-9+.-]{1,20}:(?://|\\/\\/)[^\s"'<>?#]*?)(?:[?#]|%3f|%23)[^\s"'<>]*"#)
    private static let userInfo = try! NSRegularExpression(pattern: #"(?i)(\b[a-z][a-z0-9+.-]{1,20}://)[^/\s"'<>@]+@"#)
    private static let target = try! NSRegularExpression(
        pattern: #"(?i)(?<![a-z0-9:/])(/[^\s"'<>?#]*?)(?:[?#]|%3f|%23)[^\s"'<>]*"#)
    private static let requestTarget = try! NSRegularExpression(
        pattern: #"(?i)(\b(?:GET|HEAD|POST|PUT|PATCH|DELETE|OPTIONS|CONNECT|TRACE)[ \t]+[^\s"'<>?#]+?)(?:[?#]|%3f|%23)[^\s"'<>]*"#)
    private static let volume = try! NSRegularExpression(pattern: #"(?i)/Volumes/[^/\\\r\n"'<>]+"#)
    private static let endpoint = try! NSRegularExpression(
        pattern: #"(?i)(\{0\.0\.[01]\.00000000\}\.?\s*)\{?[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\}?"#)
    private static let guid = try! NSRegularExpression(pattern: #"(?i)^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$"#)
    private static let systemProcess = try! NSRegularExpression(pattern: #"(?i)\b(?:coreaudiod|thermalmonitord)\b"#)
    private static let quoted = try! NSRegularExpression(pattern: #""(?:\\.|[^"\\])*+(?:"|$)|(?<![a-zA-Z])'(?:\\.|[^'\\])*+(?:'|$)"#)
    private static let queryPair = try! NSRegularExpression(pattern: #"[?&#][^=&?#\s]+="#)
    private static let crackArgument = try! NSRegularExpression(
        pattern: #"(?i)L?"(?:\\.|[^"\\])*+(?:"|$)|'(?:\\.|[^'\\])*+(?:'|$)|\b(?:extra|user(?:name)?|pass(?:word)?)[ \t]*\([ \t]*(?:L?"(?:\\.|[^"\\])*+(?:"|$)|'(?:\\.|[^'\\])*+(?:'|$)|\(nil\)|\(null\)|[^)\r\n]+)"#)
    private static let multipartHeader = try! NSRegularExpression(
        pattern: #"(?i)^[ \t]*Content-Disposition[ \t]*:[^;\r\n]*(?:;(?:"(?:\\.|[^"\\\r\n])*+"|[^;"\r\n])*+)*?;[ \t]*name[ \t]*="#)
    private static let multipartBoundary = try! NSRegularExpression(
        pattern: #"^[ \t]*--[a-zA-Z0-9'()+_,./:=?-][a-zA-Z0-9'()+_,./:=? -]{0,69}(?:--)?[ \t]*\r?$"#)
    private static let nslog = try! NSRegularExpression(
        pattern: #"^[0-9]{4}-[0-9]{2}-[0-9]{2}[ T][0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3}(?:[0-9]{3})?(?:[+-][0-9:]{4,5}|Z)? "#)
    private static let home = try! NSRegularExpression(pattern: #"(?i)(?:/|\\+/)(?:Users|home)(?:/|\\+/)[^/\\\r\n"'<>]+"#)
    private static let windowsHome = try! NSRegularExpression(pattern: #"(?i)([a-z]:)?\\+Users\\+[^\\/\r\n"'<>]+"#)
    private static let formKey = try! NSRegularExpression(
        pattern: #"(?i)(?<![a-z0-9_.%-])((?:[a-z0-9_.-]|%(?!3d)[0-9a-f]{2})+)[ \t]*(?:=|%3d)[ \t]*"#)
    private static let traceArgument = try! NSRegularExpression(
        pattern: #"L?"(?:\\.|[^"\\])*+(?:"|$)|\(nil\)|[^,()\s"]+"#)
    private static let requestLine = try! NSRegularExpression(pattern: #"^\s*L?"[A-Z]+ \S+ HTTP/[0-9.]+""#)
    private static let ipv4 = try! NSRegularExpression(pattern: #"(?<![0-9.])(?:[0-9]{1,3}\.){3}[0-9]{1,3}(?![0-9]|\.[0-9])"#)
    private static let ipv6 = try! NSRegularExpression(
        pattern: #"(?i)(?<![0-9a-z.:])(?=[0-9a-f:.]*:[0-9a-f:.]*:)[0-9a-f:.]+(?:%[0-9a-z_.-]+)?(?![0-9a-z.:])"#)
    private static let opaque = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9_+/-])[A-Za-z0-9_+/-]{24,}={0,2}(?![A-Za-z0-9_+/-])"#)
    // Find whole names first so even very long names need just one scan.
    private static let optionName = try! NSRegularExpression(
        pattern: #"(?i)(?<![a-z0-9_])L?(?:--?|GST_|WINE|MTL_|D3DM_|DXMT_|MACGACHA_)[a-z0-9_][a-z0-9_-]*+"#)
    private static let privateName = try! NSRegularExpression(
        pattern: #"(?i)pass|secret|token|ticket|cookie|credential|auth|api[_-]?key|session[_-]?id"#)

    /// Wine may log a command line, an escaped string or an argv array. A
    /// sensitive name anywhere makes the argument boundaries untrustworthy.
    package static func containsPrivateOption(_ input: String, awaitingValue: Bool = false) -> Bool {
        guard input.contains("-") || input.contains("=") || input.contains(":") else { return false }
        let text = input.contains("\"") || input.contains("'") || input.contains("\\")
            ? String(decoding: input.utf8.filter { $0 != 34 && $0 != 39 && $0 != 92 }, as: UTF8.self) : input
        for match in optionName.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let range = Range(match.range, in: text) else { continue }
            let token = text[range]
            let name = String(token.first == "L" || token.first == "l" ? token.dropFirst() : token[...])
            guard matches(privateName, name) || Redactor.isSensitive(String(name.drop(while: { $0 == "-" }))) else { continue }
            if !awaitingValue || text[range.upperBound...].allSatisfy({ $0.isWhitespace || $0 == ":" || $0 == "=" || $0 == "," }) {
                return true
            }
        }
        return false
    }

    private static let openValue = try! NSRegularExpression(
        pattern: #"(?i)(?:token|ticket|password|passwd|secret|session|cookie|auth_?key|authorization|uid|aid|mid|account|device_?id)["']?\s*[:=]\s*(?:(?:bearer|basic)\s*)?["']?\s*$"#)
    private static let receipt = try! NSRegularExpression(
        pattern: #"^~[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3}(?:Z|[+-][0-9]{2}:[0-9]{2}) "#)
    private static let bareValue = try! NSRegularExpression(pattern: #"^[A-Za-z0-9+/=_-]{4,}$"#)
    private static let gap = try! NSRegularExpression(pattern: #"^\[… [0-9]+ bytes (?:left out|dropped by recorder) …\]$"#)

    /// Redacts one complete text line. The streaming interface additionally
    /// protects cut boundaries and multiline values.
    public func sanitize(_ line: String) -> String {
        if safeWineLine(line) { return line }
        return sanitizeSlow(line)
    }

    package func sanitizeSlow(_ line: String) -> String {
        guard line.utf8.count <= Self.lineLimit else { return "[omitted line of \(line.utf8.count) bytes]" }
        let wineHeader = Self.wineHeader(line)
        let header = wineHeader ?? Self.receiptEnd(line) ?? line.startIndex
        let prefix = line[..<header]
        var text = String(line[header...])
        if text.contains(":"), Self.matches(Self.pageContent, text) {
            return prefix + (wineHeader == nil ? "<redacted>" : " <redacted>")
        }
        if let policy = line.utf8.withContiguousStorageIfAvailable({ bytes in
            Self.wineHeader(UnsafeRawBufferPointer(bytes)).flatMap {
                Self.networkPolicy(UnsafeRawBufferPointer(bytes), header: $0)
            }
        }) ?? nil {
            text = Self.redactNetworkArguments(text, policy: policy)
        }
        if wineHeader != nil, text.contains("?") || text.contains("#") || text.contains("%") {
            text = Self.transform(Self.quoted, in: text) { value in
                let body = value.dropFirst()
                let decoded = body.contains("%") ? Self.decodePercent(String(body)) : String(body)
                guard decoded.hasPrefix("?") || decoded.hasPrefix("#"), Self.matches(Self.queryPair, decoded) else { return nil }
                let quote = value.prefix(1)
                return quote + "<redacted>" + quote
            }
        }
        if text.contains("%") || text.contains("&") || text.hasPrefix("POST body:") {
            text = Self.redactFormFields(text)
        }
        text = Self.stripURLSecrets(text)
        if text.contains("%") {
            text = Self.stripURLSecrets(Self.decodePercent(text))
            if Self.matches(Self.pageContent, text) { return prefix + (wineHeader == nil ? "<redacted>" : " <redacted>") }
        }
        if Self.containsPrivateOption(text) { return prefix + (wineHeader == nil ? "<redacted>" : " <redacted>") }
        if text.contains("/") {
            if text.localizedCaseInsensitiveContains("/Volumes/") { text = Self.replace(Self.volume, in: text, with: "/Volumes/<volume>") }
            text = Self.replace(Self.home, in: text, with: "~")
        }
        if text.contains("\\") { text = Self.replace(Self.windowsHome, in: text, with: "$1~") }
        if text.contains("{0.0.") { text = Self.replace(Self.endpoint, in: text, with: "$1<redacted>") }
        if Self.matches(Self.systemProcess, text), text.contains("\"") || text.contains("'") {
            text = Self.replace(Self.quoted, in: text, with: "<redacted>")
        }
        if text.utf8.contains(where: { byte in
            switch byte {
            case 34, 39, 58, 61, 64, 92: true
            default: false
            }
        }) || text.contains("eyJ") || text.contains("v2_") {
            text = Redactor.redactLog(text)
        }
        if text.contains("?") || text.contains("#") { text = Self.stripURLSecrets(text) }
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
        guard text.utf8.count >= 24 else { return prefix + redactAccount(text) }
        let cleaned = Self.transform(Self.opaque, in: text, contextual: { value, range in
            if value == "yaagl-fsr-framegeneration", range.upperBound < text.endIndex,
                text[range.upperBound] == ":" { return nil }
            if digests.contains(value.lowercased()) || Self.isWord(value)
                || (value.hasPrefix("D3D12_") && Self.isWord(value, dropping: 6)) { return nil }
            if range.lowerBound > text.startIndex, range.upperBound < text.endIndex,
                text[text.index(before: range.lowerBound)] == "{", text[range.upperBound] == "}",
                Self.matches(Self.guid, value) { return nil }
            return "<redacted>"
        })
        return prefix + redactAccount(cleaned)
    }

    /// For notes whose filename is emitted by the launcher. The message
    /// still passes through the same sanitizer as other diagnostic text.
    package func sanitizeFileNote(_ line: String) -> String {
        guard let separator = line.range(of: ": ") else { return sanitize(line) }
        let label = line[..<separator.lowerBound]
        guard !label.contains(where: \.isWhitespace),
            label.contains(".") || label.hasPrefix("hang/") || label == "crash/" else { return sanitize(line) }
        return line[..<separator.upperBound] + sanitize(String(line[separator.upperBound...]))
    }

    private static func receiptEnd(_ line: String) -> String.Index? {
        guard line.hasPrefix("~"), let match = receipt.firstMatch(in: line,
            range: NSRange(line.startIndex..., in: line)), let range = Range(match.range, in: line) else { return nil }
        return range.upperBound
    }

    private func redactAccount(_ line: String) -> String {
        guard let account else { return line }
        return Self.replace(account, in: line, with: "<redacted>")
    }

    private func safeWineLine(_ line: String) -> Bool {
        line.utf8.withContiguousStorageIfAvailable { storage in
            let bytes = UnsafeRawBufferPointer(storage)
            guard let header = Self.wineHeader(bytes), Self.safeWine(bytes, header: header) else { return false }
            guard let account else { return true }
            // The Wine fast path only admits ASCII. Unicode case folding can
            // still match an ASCII spelling, so use the regex for such names.
            guard let name = asciiAccount, let first = name.first else {
                return !Self.matches(account, String(decoding: bytes[header.body...], as: UTF8.self))
            }
            let upper = (97...122).contains(first) ? first - 32 : first
            var index = header.body
            while index <= bytes.count - name.count {
                if bytes[index] == first || bytes[index] == upper {
                    var matched = 1
                    while matched < name.count {
                        let byte = bytes[index + matched]
                        let lower = (65...90).contains(byte) ? byte + 32 : byte
                        if lower != name[matched] { break }
                        matched += 1
                    }
                    if matched == name.count { return false }
                }
                index += 1
            }
            return true
        } ?? false
    }

    private static func stripURLSecrets(_ input: String) -> String {
        var text = input
        if text.contains("://") || text.contains(#":\/\/"#) {
            text = replace(url, in: text, with: "$1")
            text = replace(userInfo, in: text, with: "$1")
        }
        if text.contains("?") || text.contains("#") || text.contains("%") {
            text = replace(requestTarget, in: text, with: "$1")
            if text.contains("/") { text = replace(target, in: text, with: "$1") }
        }
        return text
    }

    private static func redactFormFields(_ text: String) -> String {
        var output = ""
        var cursor = text.startIndex
        for match in formKey.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let key = Range(match.range(at: 1), in: text), key.lowerBound >= cursor,
                Redactor.isSensitive(decodePercent(String(text[key]))),
                let field = Range(match.range, in: text) else { continue }
            let start = field.upperBound
            // Find the boundary in the raw input. Neither an encoded space nor
            // an encoded ampersand can terminate a sensitive form value.
            let end = text[start...].firstIndex { $0 == "&" || $0.isNewline } ?? text.endIndex
            let rawField = text[key.lowerBound..<end]
            let afterAmpersand = key.lowerBound > text.startIndex && text[text.index(before: key.lowerBound)] == "&"
            let beforeAmpersand = end < text.endIndex && text[end] == "&"
            guard rawField.contains("%") || afterAmpersand || beforeAmpersand || text.hasPrefix("POST body:") else { continue }
            // Use a URL-safe placeholder until query stripping is complete,
            // so a redacted field cannot introduce a false URL delimiter.
            output += text[cursor..<start] + "REDACTED"
            cursor = end
        }
        if cursor == text.startIndex { return text }
        return output + text[cursor...]
    }

    private enum NetworkPolicy {
        case fromArgument(Int)
        case request
        case payload
        case crackURL
    }

    private static func networkPolicy(_ bytes: UnsafeRawBufferPointer, header: WineHeader) -> NetworkPolicy? {
        guard equals(bytes, header.channel, "wininet") || equals(bytes, header.channel, "winhttp") else { return nil }
        let function = String(decoding: bytes[header.function], as: UTF8.self).lowercased()
        let api = function.last.map { $0 == "a" || $0 == "w" ? String(function.dropLast()) : function } ?? function
        switch api {
        case "internetsetcookie", "internetsetcookieex", "internetgetcookie", "internetgetcookieex",
            "httpaddrequestheaders", "winhttpaddrequestheaders", "winhttpaddrequestheadersex":
            return .fromArgument(1)
        case "internetsetoption", "internetsetoptionex", "internetqueryoption", "winhttpsetoption", "winhttpqueryoption",
            "httpqueryinfo", "winhttpqueryheaders", "winhttp_request_put_option", "request_put_option",
            "winhttp_request_setrequestheader", "request_setrequestheader":
            return .fromArgument(2)
        case "httpsendrequest", "httpsendrequestex", "winhttpsendrequest":
            return .request
        case "internetcrackurl", "winhttpcrackurl":
            return .crackURL
        default:
            if function.contains("cookie") || function.contains("header") || function.contains("option") || function.contains("queryinfo") {
                return .payload
            }
            return nil
        }
    }

    private static func redactNetworkArguments(_ input: String, policy: NetworkPolicy) -> String {
        let index: Int
        switch policy {
        case .payload: return " <redacted>"
        case .crackURL:
            return transform(crackArgument, in: input) { argument in
                // Consume other quoted components as units so their contents
                // cannot be mistaken for a named argument.
                guard let first = argument.first, first != "\"", first != "'", first != "L", first != "l",
                    let open = argument.firstIndex(of: "(") else { return nil }
                return argument[...open] + "<redacted>"
            }
        case .fromArgument(let value): index = value
        case .request:
            // Some Wine builds print the HTTP request line as a single string.
            if matches(requestLine, input) { return input }
            index = 1
        }
        let arguments = traceArgument.matches(in: input, range: NSRange(input.startIndex..., in: input))
        guard arguments.count > index, let range = Range(arguments[index].range, in: input) else {
            return input.trimmingCharacters(in: .whitespaces).isEmpty ? input : " <redacted>"
        }
        return input[..<range.lowerBound] + "<redacted>" + (input.hasSuffix(")") ? ")" : "")
    }

    private static func decodePercent(_ original: String) -> String {
        var bytes = Array(original.utf8)
        for _ in 0..<4 {
            var decoded: [UInt8] = []
            var index = 0
            while index < bytes.count {
                if bytes[index] == 37, index + 2 < bytes.count,
                    let high = hex(bytes[index + 1]), let low = hex(bytes[index + 2]) {
                    // Normalize encoded content without opening a new quoted
                    // field or injecting a line break into a structured log.
                    switch high << 4 | low {
                    case 0, 10, 13, 34, 39: decoded.append(95)
                    case 92: decoded.append(contentsOf: [92, 92])
                    case let value: decoded.append(value)
                    }
                    index += 3
                } else {
                    decoded.append(bytes[index])
                    index += 1
                }
            }
            if decoded.count == bytes.count { return String(decoding: decoded, as: UTF8.self) }
            bytes = decoded
        }
        return "<redacted>"
    }

    private static func hex(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 48...57: byte - 48
        case 65...70: byte - 55
        case 97...102: byte - 87
        default: nil
        }
    }

    private static func isWord(_ value: String, dropping prefix: Int = 0) -> Bool {
        var text = value
        return text.withUTF8 { buffer in
            let bytes = UnsafeRawBufferPointer(buffer)
            return isWord(UnsafeRawBufferPointer(rebasing: bytes.dropFirst(prefix)))
        }
    }

    private static func isWord(_ bytes: UnsafeRawBufferPointer) -> Bool {
        var segments = 0
        var letters = 0
        var previousLower = false
        var upperRun = 0
        var inWord = false
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            index += 1
            switch byte {
            case 65...90:
                if !inWord || previousLower { segments += 1 }
                inWord = true
                upperRun += 1
                previousLower = false
                letters += 1
            case 97...122:
                if !inWord || upperRun > 1 { segments += 1 }
                inWord = true
                upperRun = 0
                previousLower = true
                letters += 1
            case 95:
                inWord = false
                upperRun = 0
                previousLower = false
            default: return false
            }
        }
        return inWord && segments > 1 && letters >= 3 * segments
    }

    private struct WineHeader {
        let body: Int
        let channel: Range<Int>
        let function: Range<Int>
    }

    private static func wineHeader(_ line: String) -> String.Index? {
        guard let offset = line.utf8.withContiguousStorageIfAvailable({ wineHeader(UnsafeRawBufferPointer($0)) }) ?? nil else { return nil }
        return line.utf8.index(line.utf8.startIndex, offsetBy: offset.body)
    }

    // All ranges refer to the current line. Compare fixed ASCII tokens in
    // place instead of constructing a slice and a UTF-8 iterator per token.
    private static func equals(_ bytes: UnsafeRawBufferPointer, _ range: Range<Int>, _ token: StaticString) -> Bool {
        guard range.count == token.utf8CodeUnitCount, range.lowerBound >= 0, range.upperBound <= bytes.count,
            let start = bytes.baseAddress else { return false }
        return memcmp(start.advanced(by: range.lowerBound), token.utf8Start, range.count) == 0
    }

    private static func wineHeader(_ bytes: UnsafeRawBufferPointer) -> WineHeader? {
        var i = 0
        while i < bytes.count, i < 4, bytes[i] == 32 { i += 1 }
        let timeStart = i
        while i < bytes.count, i - timeStart < 13, (48...57).contains(bytes[i]) { i += 1 }
        guard i > timeStart, i + 4 < bytes.count, bytes[i] == 46,
            (48...57).contains(bytes[i + 1]), (48...57).contains(bytes[i + 2]), (48...57).contains(bytes[i + 3]),
            bytes[i + 4] == 58 else { return nil }
        i += 5
        for _ in 0..<2 {
            let start = i
            while i < bytes.count, i - start < 8, hex(bytes[i]) != nil { i += 1 }
            guard i > start, i < bytes.count, bytes[i] == 58 else { return nil }
            i += 1
        }
        let level = i
        while i < bytes.count, i - level < 5, (97...122).contains(bytes[i]) { i += 1 }
        guard i < bytes.count, bytes[i] == 58,
            equals(bytes, level..<i, "trace") || equals(bytes, level..<i, "warn") ||
            equals(bytes, level..<i, "err") || equals(bytes, level..<i, "fixme") else { return nil }
        i += 1
        let channel = i
        while i < bytes.count, i - channel < 128, identifier(bytes[i]) { i += 1 }
        guard i > channel, i < bytes.count, bytes[i] == 58 else { return nil }
        let channelRange = channel..<i
        i += 1
        let function = i
        while i < bytes.count, i - function < 256, identifier(bytes[i]) || [36, 45, 46, 58, 63, 64].contains(bytes[i]) { i += 1 }
        guard i > function, i == bytes.count || bytes[i] == 32 || bytes[i] == 9 else { return nil }
        return WineHeader(body: i, channel: channelRange, function: function..<i)
    }

    private static func identifier(_ byte: UInt8) -> Bool {
        switch byte {
        case 48...57, 65...90, 95, 97...122: true
        default: false
        }
    }

    private static let numericFields: [StaticString] = ["code", "flags", "hr", "pid", "tid", "size", "frames"]

    // Reject punctuation that opens an address, quoted string, assignment or
    // path. Check the remaining words for opaque and structured token shapes.
    private static func safeWine(_ bytes: UnsafeRawBufferPointer, header: WineHeader) -> Bool {
        guard bytes.count <= lineLimit, networkPolicy(bytes, header: header) == nil else { return false }
        var run = header.body
        var dots = 0
        var i = header.body
        while i < bytes.count {
            let byte = bytes[i]
            if byte == 61 {
                guard numericFields.contains(where: { equals(bytes, run..<i, $0) }) else { return false }
                var end = i + 1
                if end + 1 < bytes.count, bytes[end] == 48, bytes[end + 1] == 120 { end += 2 }
                let number = end
                while end < bytes.count, hex(bytes[end]) != nil { end += 1 }
                guard end > number, end - i < 24,
                    end == bytes.count || bytes[end] == 32 || bytes[end] == 44 || bytes[end] == 41 else { return false }
                i = end
                run = end
                dots = 0
                continue
            }
            if byte == 45, i + 1 < bytes.count,
                bytes[i + 1] == 45 || (65...90).contains(bytes[i + 1]) || (97...122).contains(bytes[i + 1]) { return false }
            if identifier(byte) || byte == 45 || byte == 43 {
                if byte == 101, i + 2 < bytes.count, bytes[i + 1] == 121, bytes[i + 2] == 74 { return false }
                if byte == 118, i + 2 < bytes.count, bytes[i + 1] == 50, bytes[i + 2] == 95 { return false }
            } else {
                if i - run >= 24, !isWord(UnsafeRawBufferPointer(rebasing: bytes[run..<i])) { return false }
                run = i + 1
                switch byte {
                case 46:
                    dots += 1
                    if dots >= 3 { return false }
                case 9, 32, 40, 41, 42, 44, 59, 91, 93: dots = 0
                default: return false
                }
            }
            i += 1
        }
        return i - run < 24 || isWord(UnsafeRawBufferPointer(rebasing: bytes[run..<i]))
    }

    private static func matches(_ regex: NSRegularExpression, _ text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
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
        try process(from: input, to: output, range: range, outputLimit: outputLimit,
            dropFirst: dropFirst, includeFinalLine: includeFinalLine)
    }

    package func copyUnityTail(from input: FileHandle, to output: FileHandle, range: Range<Int64>,
        outputLimit: Int) throws -> CopyResult {
        try process(from: input, to: output, range: range, outputLimit: outputLimit, dropFirst: true,
            unityTail: true)
    }

    /// Ordinary session and Unity excerpts already have a bounded snapshot
    /// with multiline JSON redacted. Apply the recording rules to that same
    /// snapshot before Diagnostics selects any head, tail or line budget.
    package func sanitizeDiagnosticLog(_ data: Data) throws -> Data {
        var stream = Stream(sanitizer: self, output: nil, limit: 64 << 20, skipFirst: false, seekingRecord: false, unityTail: false)
        var result = Data()
        func append(_ line: String) {
            result.append(contentsOf: line.utf8)
            result.append(10)
        }
        var start = data.startIndex
        while start < data.endIndex, !stream.exhausted {
            try Task.checkCancellation()
            let end = data[start...].firstIndex(of: 10) ?? data.endIndex
            try stream.accept(data[start..<end], length: end - start)
            try stream.deliver(append)
            start = end + 1
        }
        try stream.flush()
        guard !stream.exhausted else { throw LauncherError.io("Optional log exceeds safe redaction limit") }
        try stream.deliver(append)
        if data.last != 10, result.last == 10 { result.removeLast() }
        return result
    }

    package func records(from input: FileHandle, size: Int64, deadline: ContinuousClock.Instant,
        retainedBytes: (Int) -> Void = { _ in }, consume: (String) throws -> Void) throws {
        try withoutActuallyEscaping(retainedBytes) { observer in
            _ = try process(from: input, to: nil, range: 0..<size, outputLimit: .max, deadline: deadline,
                retainedBytes: observer, consume: consume)
        }
    }

    private func process(from input: FileHandle, to output: FileHandle?, range: Range<Int64>, outputLimit: Int,
        dropFirst: Bool = false, includeFinalLine: Bool = false, unityTail: Bool = false, deadline: ContinuousClock.Instant? = nil,
        retainedBytes: ((Int) -> Void)? = nil, consume: (String) throws -> Void = { _ in }) throws -> CopyResult {
        guard range.lowerBound >= 0, outputLimit >= 0 else { throw LauncherError.io("Invalid log selection") }
        var stream = Stream(sanitizer: self, output: output, limit: outputLimit, skipFirst: dropFirst,
            seekingRecord: range.lowerBound > 0 || dropFirst, unityTail: unityTail)
        let start = try stream.prepareCut(in: input, at: range.lowerBound)
        try input.seek(toOffset: UInt64(start))
        var remaining = range.upperBound - start
        var line = Data()
        var lineBytes = 0
        while remaining > 0, !stream.exhausted {
            try Task.checkCancellation()
            if let deadline, ContinuousClock.now >= deadline { throw LauncherError.io("Recording text scan timed out") }
            guard let chunk = try input.read(upToCount: Int(min(64 << 10, remaining))), !chunk.isEmpty else {
                throw LauncherError.io("Log changed during sanitization")
            }
            remaining -= Int64(chunk.count)
            var start = chunk.startIndex
            while start < chunk.endIndex, !stream.exhausted {
                let end = chunk[start...].firstIndex(of: 10) ?? chunk.endIndex
                lineBytes += end - start
                // Retain the header even if the rest of this chunk exceeds the line budget.
                if line.count < Self.lineLimit {
                    line.append(chunk[start..<min(end, start + Self.lineLimit - line.count)])
                }
                if let retainedBytes { retainedBytes(line.count + chunk.count + stream.retainedBytes) }
                guard end < chunk.endIndex else { break }
                try stream.accept(line, length: lineBytes)
                if output == nil { try stream.deliver(consume) }
                lineBytes = 0
                line.removeAll(keepingCapacity: true)
                start = end + 1
            }
        }
        if includeFinalLine, lineBytes > 0, !stream.exhausted { try stream.accept(line, length: lineBytes) }
        try stream.flush()
        if output == nil { try stream.deliver(consume) }
        return CopyResult(bytes: stream.written, exhaustedBudget: stream.exhausted)
    }

    private struct Stream {
        let sanitizer: LogSanitizer
        let output: FileHandle?
        let limit: Int
        var skipFirst: Bool
        var seekingRecord: Bool
        let unityTail: Bool
        private var afterBlank = false
        var written = 0
        var exhausted = false
        private var pending: String?
        private var continued = false
        private var mayFold = false
        private var compositeDepth = 0
        private var quotedContinuation = false
        private enum ConsoleContext { case clear, unknown, message }
        private var console: ConsoleContext = .clear
        private var multipartRemaining = 0
        private var outputBuffer = Data()
        private var records: [String] = []
        var retainedBytes: Int { (pending?.utf8.count ?? 0) + outputBuffer.count + records.reduce(0) { $0 + $1.utf8.count } }

        mutating func deliver(_ consume: (String) throws -> Void) throws {
            for record in records { try consume(record) }
            records.removeAll(keepingCapacity: true)
        }

        init(sanitizer: LogSanitizer, output: FileHandle?, limit: Int, skipFirst: Bool, seekingRecord: Bool, unityTail: Bool) {
            self.sanitizer = sanitizer
            self.output = output
            self.limit = limit
            self.skipFirst = skipFirst
            self.seekingRecord = seekingRecord
            self.unityTail = unityTail
        }

        /// Recover multipart and console context at an excerpt cut. Read
        /// a partial first line whole so its header can be seen.
        mutating func prepareCut(in input: FileHandle, at cut: Int64) throws -> Int64 {
            guard cut > 0 else { return cut }
            if unityTail {
                // The collector splices the last 24 MiB onto an unrelated
                // head. Even a blank line may still belong to a multipart
                // header lost in that gap. Allow a real boundary to end it.
                multipartRemaining = LogSanitizer.multipartLineLimit
                console = .unknown
                return cut
            }
            let limit = Int(min(cut, Int64(LogSanitizer.multipartLookbehindLimit)))
            var count = min(64 << 10, limit)
            while true {
                try Task.checkCancellation()
                let offset = cut - Int64(count)
                try input.seek(toOffset: UInt64(offset))
                guard let context = try input.read(upToCount: count), context.count == count else {
                    throw LauncherError.io("Log changed during sanitization")
                }
                var start = context.endIndex
                var firstSelectedLine = context.startIndex
                var complete = false
                for index in 0..<(LogSanitizer.multipartLineLimit + 2) {
                    guard let newline = context[..<start].lastIndex(of: 10) else { break }
                    if index == 0 { firstSelectedLine = newline + 1 }
                    start = newline
                    complete = index == LogSanitizer.multipartLineLimit + 1
                }
                if offset > 0, !complete, count < limit {
                    count = min(count * 2, limit)
                    continue
                }
                // Physical lines have their own receipt stamps, even in the middle of
                // unbounded page text. Replay from an unknown state unless we saw byte zero.
                console = complete || offset > 0 ? .unknown : .clear
                if !complete, offset > 0 {
                    // An oversized line can exhaust the byte budget. Treat
                    // the unknown prefix as a part until a safe restart.
                    multipartRemaining = LogSanitizer.multipartLineLimit
                    guard start < context.endIndex else {
                        skipFirst = true
                        return cut
                    }
                }
                var cursor = complete || offset > 0 ? start + 1 : context.startIndex
                while cursor < firstSelectedLine, let newline = context[cursor..<firstSelectedLine].firstIndex(of: 10) {
                    if newline - cursor <= LogSanitizer.lineLimit {
                        observeSkippedLine(String(decoding: context[cursor..<newline], as: UTF8.self))
                    } else {
                        observeOversizedLine(context[cursor..<newline])
                        if multipartRemaining > 0 { multipartRemaining -= 1 }
                    }
                    cursor = newline + 1
                }
                let startOfLine = offset + Int64(firstSelectedLine)
                skipFirst = skipFirst || startOfLine < cut
                return startOfLine
            }
        }

        mutating func accept(_ data: Data, length: Int) throws {
            if length > LogSanitizer.lineLimit { observeOversizedLine(data) }
            if skipFirst {
                skipFirst = false
                // A spliced line fragment cannot establish a multipart boundary.
                if unityTail { return }
                if length <= LogSanitizer.lineLimit, let raw = String(data: data, encoding: .utf8) {
                    observeSkippedLine(raw)
                } else if multipartRemaining > 0 {
                    multipartRemaining -= 1
                }
                return
            }
            let raw: String
            if length > LogSanitizer.lineLimit { raw = "[omitted line of \(length) bytes]" }
            else {
                guard !data.contains(0), let text = String(data: data, encoding: .utf8) else {
                    throw LauncherError.io("Diagnostic log is not UTF-8 text")
                }
                raw = text
            }
            let multipartBody = dropsMultipart(raw)
            if raw.hasPrefix("[… "), Self.matches(LogSanitizer.gap, raw) {
                pending = nil
                try emit(raw)
                seekingRecord = true
                afterBlank = false
                continued = false
                mayFold = false
                compositeDepth = 0
                quotedContinuation = false
                // A dropped region may itself contain the beginning of a console message.
                console = .unknown
                return
            }
            // Other redaction rules may suppress the opener before it can
            // be emitted. Its continuation must still be tracked.
            let consoleStart = observeConsoleStart(raw)
            let consoleBody = !consoleStart && dropsConsoleContinuation(raw)
            if multipartBody { return }
            if seekingRecord {
                if unityTail {
                    let blank = raw.isEmpty || raw == "\r"
                    let startsParagraph = afterBlank && !continued && Self.hasBody(raw[...])
                        && !Self.matches(LogSanitizer.bareValue, raw)
                    afterBlank = blank
                    if !startsParagraph || consoleBody {
                        // An empty line does not end a value explicitly opened
                        // in the skipped part of this paragraph.
                        if !blank { continued = Self.opensValue(raw) }
                        return
                    }
                } else {
                    guard !consoleBody, Self.independentRecord(raw) else { return }
                }
                seekingRecord = false
            } else if consoleBody { return }
            // A complete Wine header cannot be part of the preceding opaque word.
            let fast = sanitizer.safeWineLine(raw)
            if fast, !continued, !quotedContinuation, compositeDepth <= 0 {
                if let pending { try emit(pending) }
                pending = raw
                mayFold = false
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
                continued = Self.receiptBody(raw).allSatisfy(\.isWhitespace)
                return
            }
            let body = Self.receiptBody(raw)
            if mayFold, body.first?.isWhitespace == true || Self.matches(LogSanitizer.bareValue, String(body)) { return }
            mayFold = false
            let safe = sanitizer.sanitize(next)
            let changes = safe != raw && safe.contains("<redacted>")
            if consoleStart {
                pending = safe
                return
            }
            if changes, let last = raw.lastIndex(where: { $0 == ":" || $0 == "=" }) {
                let value = raw[raw.index(after: last)...].trimmingCharacters(in: .whitespacesAndNewlines)
                if value.hasPrefix("{") || value.hasPrefix("[") { compositeDepth = max(0, Self.bracketDelta(value)) }
                if let first = value.first, first == "\"" || first == "'", !value.dropFirst().contains(first) {
                    quotedContinuation = true
                }
            }
            mayFold = changes
            continued = compositeDepth <= 0 && !quotedContinuation && (Self.opensValue(raw)
                || (changes && (raw.hasSuffix("\\") || LogSanitizer.containsPrivateOption(raw, awaitingValue: true))))
            pending = safe
        }

        private mutating func observeOversizedLine(_ data: Data) {
            let header = String(decoding: data.prefix(LogSanitizer.lineLimit), as: UTF8.self)
            // The omitted part can include the source delimiter. Only a later
            // verified boundary can safely resume output.
            if Self.matches(LogSanitizer.consoleStart, header) { console = .message }
        }

        private mutating func observeSkippedLine(_ raw: String) {
            if raw.hasPrefix("[… "), Self.matches(LogSanitizer.gap, raw) {
                console = .unknown
                return
            }
            let multipart = dropsMultipart(raw)
            if !observeConsoleStart(raw), !multipart { _ = dropsConsoleContinuation(raw) }
        }

        private mutating func observeConsoleStart(_ raw: String) -> Bool {
            // A CEF console opener always ends in a closing bracket. Check its
            // UTF-8 byte before invoking the regex on every Wine trace line.
            var line = raw
            let possibleOpener = line.withUTF8 { bytes in
                guard let base = bytes.baseAddress else { return false }
                return memchr(base, 93, bytes.count) != nil
            }
            guard possibleOpener, Self.matches(LogSanitizer.consoleStart, raw) else { return false }
            console = Self.matches(LogSanitizer.consoleSource, raw) ? .clear : .message
            return true
        }

        private mutating func dropsConsoleContinuation(_ raw: String) -> Bool {
            guard console != .clear else { return false }
            if unityTail, console == .unknown {
                // A blank line alone can be part of page text. Resume at a
                // tagged Unity paragraph or a complete form boundary only
                // when we have not already seen a specific console opener.
                if (afterBlank && !continued && raw.hasPrefix("[Unity] "))
                    || (raw.hasPrefix("--") && Self.matches(LogSanitizer.multipartBoundary, raw)) {
                    console = .clear
                    return false
                }
            }
            // The recorder timestamps every physical line. Page text can
            // itself contain quotes. CEF appends a source field at the end.
            if LogSanitizer.wineHeader(raw) != nil || Self.matches(LogSanitizer.nslog, raw)
                || Self.matches(LogSanitizer.cefRecord, String(Self.receiptBody(raw))) {
                console = .clear
                return false
            }
            if Self.matches(LogSanitizer.consoleSource, raw) { console = .clear }
            return true
        }

        private mutating func dropsMultipart(_ raw: String) -> Bool {
            var text = raw
            let possibleHeader = text.withUTF8 { bytes in
                guard let base = bytes.baseAddress else { return false }
                return memchr(base, 59, bytes.count) != nil && memchr(base, 61, bytes.count) != nil
            } && raw.range(of: "Content-Disposition", options: .caseInsensitive) != nil
            guard possibleHeader || multipartRemaining > 0 else { return false }
            let body = Self.multipartBody(raw)
            if multipartRemaining > 0 {
                // Receipt timestamps also prefix untimed, multiword form values.
                let independent = LogSanitizer.receiptEnd(raw) == nil && Self.independentRecord(raw)
                guard Self.matches(LogSanitizer.multipartBoundary, String(body)) || independent else {
                    if possibleHeader, Self.matches(LogSanitizer.multipartHeader, String(body)) {
                        multipartRemaining = LogSanitizer.multipartLineLimit
                    } else { multipartRemaining -= 1 }
                    return true
                }
                multipartRemaining = 0
            }
            if possibleHeader, Self.matches(LogSanitizer.multipartHeader, String(body)) {
                multipartRemaining = LogSanitizer.multipartLineLimit
                afterBlank = false
            }
            return false
        }

        private static func multipartBody(_ raw: String) -> Substring {
            if let header = LogSanitizer.wineHeader(raw) { return raw[header...] }
            if let match = LogSanitizer.nslog.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)),
                let range = Range(match.range, in: raw) { return raw[range.upperBound...] }
            return receiptBody(raw)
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

        private static func independentRecord(_ line: String) -> Bool {
            if line.hasPrefix("["), Self.matches(LogSanitizer.cefRecord, line) { return true }
            if let header = LogSanitizer.wineHeader(line) {
                return hasBody(line[header...].dropFirst())
            }
            for format in [LogSanitizer.receipt, LogSanitizer.nslog] {
                if let match = format.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
                    let range = Range(match.range, in: line) {
                    let body = line[range.upperBound...]
                    return hasBody(body) && !Self.matches(LogSanitizer.bareValue, String(body))
                }
            }
            return false
        }

        private static func opensValue(_ line: String) -> Bool {
            (line.contains(":") || line.contains("=")) && matches(LogSanitizer.openValue, line)
        }

        private static func hasBody(_ text: Substring) -> Bool {
            guard let first = text.first else { return false }
            return !first.isWhitespace && first != "\\" && first != "\"" && first != "'"
        }

        private static func receiptBody(_ line: String) -> Substring {
            line[(LogSanitizer.receiptEnd(line) ?? line.startIndex)...]
        }

        private static func isOpaqueByte(_ byte: UInt8) -> Bool {
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
                || byte == 43 || byte == 45 || byte == 47 || byte == 61 || byte == 95
        }

        mutating func flush() throws {
            if let pending, !exhausted { try emit(pending) }
            pending = nil
            if let output, !outputBuffer.isEmpty { try output.write(contentsOf: outputBuffer) }
        }

        private mutating func emit(_ line: String) throws {
            let count = line.utf8.count + 1
            guard count <= limit - written else { exhausted = true; return }
            written += count
            guard let output else { records.append(line); return }
            outputBuffer.append(contentsOf: line.utf8)
            outputBuffer.append(10)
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
        transform(regex, in: text, contextual: { value, _ in replacement(value) })
    }

    private static func transform(_ regex: NSRegularExpression, in text: String,
        contextual replacement: (String, Range<String.Index>) -> String?) -> String {
        let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
        guard !matches.isEmpty else { return text }
        var output = ""
        var cursor = text.startIndex
        for match in matches {
            guard let range = Range(match.range, in: text), let value = replacement(String(text[range]), range) else { continue }
            output += text[cursor..<range.lowerBound]
            output += value
            cursor = range.upperBound
        }
        if cursor == text.startIndex { return text }
        output += text[cursor...]
        return output
    }
}
