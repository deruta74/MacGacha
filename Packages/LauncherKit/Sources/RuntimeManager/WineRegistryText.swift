// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation

struct WineRegistryValue: Equatable, Sendable {
    let name: String
    let type: UInt32
    let data: Data
}

enum WineRegistryText {
    enum ParseError: Error {
        case invalidHeader
        case canonicallyEquivalentKeyPath
        case retainedValueBudgetExceeded
    }

    enum ImportError: Error {
        case unrepresentableKeyPath
        case byteLimitExceeded
    }

    private typealias Scalars = Substring.UnicodeScalarView
    private static let hexDigits = Array("0123456789abcdef".unicodeScalars)

    static func parse(_ text: String, maxValueBytes: Int, maxRetainedValueBytes: Int = .max, maxRetainedValues: Int = .max,
        keyFilter: ((String) -> Bool)? = nil) throws -> [String: [WineRegistryValue]] {
        var remaining = maxRetainedValueBytes
        var remainingValues = maxRetainedValues
        var result: [String: [WineRegistryValue]] = [:]
        try scan(text, keyFilter: keyFilter) { key, name, line, lines in
            if let value = readValue(name: name, line: &line, lines: &lines, limit: maxValueBytes) {
                let bytes = value.retainedBytes + (result[key] == nil ? key.utf8.count : 0)
                guard remainingValues > 0, bytes <= remaining else { throw ParseError.retainedValueBudgetExceeded }
                remainingValues -= 1
                remaining -= bytes
                result[key, default: []].append(value)
            }
        }
        return result
    }

    static func retainedBytes(_ values: [String: [WineRegistryValue]]) -> Int {
        values.reduce(0) { total, key in
            key.value.reduce(total + key.key.utf8.count) { $0 + $1.retainedBytes }
        }
    }

    static func valueNames(_ text: String, keyFilter: ((String) -> Bool)? = nil) throws -> [String: [String]] {
        // Wine distinguishes some names that a Swift Set<String> would coalesce.
        var result: [String: [String]] = [:]
        try scan(text, keyFilter: keyFilter) { key, name, _, _ in
            result[key, default: []].append(name)
        }
        return result
    }

    /// Replace only selected existing binary payloads, preserving all other text,
    /// including key metadata, value names and untouched continuation lines.
    static func replacingBinaryValues(in text: String, keyFilter: @escaping (String) -> Bool, nameFilter: (String) -> Bool,
        maxValueBytes: Int, replace: (String, Data?) throws -> Data?) throws -> Data? {
        var output = Data()
        var copiedThrough = text.startIndex
        try scan(text, keyFilter: keyFilter) { _, name, line, lines in
            guard nameFilter(name) else { return }
            let start = line.startIndex
            let value = readValue(name: name, line: &line, lines: &lines, limit: maxValueBytes)
            guard let bytes = try replace(name, value.flatMap({ $0.type == 3 ? $0.data : nil })) else { return }
            output.append(contentsOf: text.utf8[copiedThrough..<start])
            output.append(contentsOf: "hex:".utf8)
            for (offset, byte) in bytes.enumerated() {
                if offset > 0 {
                    output.append(0x2c)
                    if offset.isMultiple(of: 24) { output.append(contentsOf: "\\\n  ".utf8) }
                }
                output.append(UInt8(hexDigits[Int(byte >> 4)].value))
                output.append(UInt8(hexDigits[Int(byte & 15)].value))
            }
            copiedThrough = line.endIndex
        }
        guard copiedThrough != text.startIndex else { return nil }
        output.append(contentsOf: text.utf8[copiedThrough...])
        return output
    }

    private static func scan(_ text: String, keyFilter: ((String) -> Bool)?,
        visitValue: (String, String, inout Scalars, inout Scalars) throws -> Void) throws {
        var lines = text.unicodeScalars[...]
        guard let header = nextLine(&lines), header.elementsEqual("WINE REGISTRY Version 2".unicodeScalars) else {
            throw ParseError.invalidHeader
        }
        var seenKeys: Set<String> = []
        var key: String?
        while var line = nextLine(&lines) {
            skipSpaces(&line)
            if line.first == "[" {
                line.removeFirst()
                guard let path = readName(&line, endingAt: "]"), keyFilter?(path) != false else {
                    key = nil
                    continue
                }
                key = path
                // Swift equates canonical spellings that Wine stores as distinct keys.
                let seen = seenKeys.insert(path)
                guard seen.inserted || seen.memberAfterInsert.unicodeScalars.elementsEqual(path.unicodeScalars) else {
                    throw ParseError.canonicallyEquivalentKeyPath
                }
            } else if let key, let name = readValueName(&line) {
                try visitValue(key, name, &line, &lines)
            }
        }
    }

    static func importFile(_ values: [String: [WineRegistryValue]], maxBytes: Int = .max) throws -> Data {
        var file = ImportOutput(maxBytes: maxBytes)
        try file.append("Windows Registry Editor Version 5.00\r\n\r\n")
        for key in values.keys.sorted() {
            // Regedit treats only CR and LF as line breaks and has no key-header escape for NUL.
            guard !key.unicodeScalars.contains(where: { $0 == "\r" || $0 == "\n" || $0 == "\0" }) else {
                throw ImportError.unrepresentableKeyPath
            }
            guard let entries = values[key], !entries.isEmpty else { continue }
            let path = key.isEmpty ? "HKEY_CURRENT_USER" : "HKEY_CURRENT_USER\\\(key)"
            try file.append("[\(path)]\r\n")
            for value in entries where !value.name.unicodeScalars.contains("\0") {
                let prefix = value.name.isEmpty ? "@=" : "\"\(escapedName(value.name))\"="
                if value.type == 4 {
                    guard value.data.count == 4 else { continue }
                    let digits = value.data.reversed().flatMap { [hexDigits[Int($0 >> 4)], hexDigits[Int($0 & 15)]] }
                    let hex = String(String.UnicodeScalarView(digits))
                    try file.append("\(prefix)dword:\(hex)\r\n")
                } else {
                    try writeHex(value.data, prefix: "\(prefix)hex(\(String(value.type, radix: 16))):", to: &file)
                }
            }
            try file.append("\r\n")
        }
        return file.bytes
    }

    private struct ImportOutput {
        var bytes = Data([0xff, 0xfe])
        let maxBytes: Int

        mutating func append(_ line: String) throws {
            let units = line.utf16
            guard maxBytes >= bytes.count, units.count <= (maxBytes - bytes.count) / 2 else {
                throw ImportError.byteLimitExceeded
            }
            bytes.append(WineRegistryText.utf16LE(units))
        }
    }

    private static func nextLine(_ lines: inout Scalars) -> Scalars? {
        guard !lines.isEmpty else { return nil }
        let end = lines.firstIndex(of: "\n") ?? lines.endIndex
        var line = lines[..<end]
        lines = end == lines.endIndex ? lines[end...] : lines[lines.index(after: end)...]
        if line.last == "\r" { line.removeLast() }
        return line
    }

    private static func readValueName(_ line: inout Scalars) -> String? {
        let name: String
        switch line.popFirst() {
        case "@": name = ""
        case "\"":
            guard let decoded = readName(&line, endingAt: "\"") else { return nil }
            name = decoded
        default: return nil
        }
        skipSpaces(&line)
        guard line.popFirst() == "=" else { return nil }
        return name
    }

    private static func readValue(name: String, line: inout Scalars, lines: inout Scalars, limit: Int) -> WineRegistryValue? {
        skipSpaces(&line)

        if consume("\"", in: &line) || consume("str:\"", in: &line) {
            return readString(name: name, type: 1, from: &line, limit: limit)
        }
        if consume("str(2):\"", in: &line) {
            return readString(name: name, type: 2, from: &line, limit: limit)
        }
        if consume("str(7):\"", in: &line) {
            return readString(name: name, type: 7, from: &line, limit: limit)
        }
        if consume("dword:", in: &line) {
            guard limit >= 4, let number = readHex(&line, digits: 8), atEnd(&line) else { return nil }
            var littleEndian = number.littleEndian
            return WineRegistryValue(name: name, type: 4, data: withUnsafeBytes(of: &littleEndian) { Data($0) })
        }
        let type: UInt32
        if consume("hex:", in: &line) {
            type = 3
        } else {
            guard consume("hex(", in: &line), let code = readHex(&line, digits: 8),
                  consume("):", in: &line) else { return nil }
            type = code
        }
        guard var data = readHexBytes(&line, lines: &lines, limit: limit) else { return nil }
        switch type {
        case 1, 2, 7:
            guard data.count.isMultiple(of: 2) else { return nil }
            // Match the UTF-16 terminator Regedit adds on import without exceeding the byte budget.
            if !data.suffix(2).elementsEqual([0, 0]) {
                guard limit - data.count >= 2 else { return nil }
                data.append(contentsOf: [0, 0])
            }
        case 4:
            guard data.count == 4 else { return nil }
        default: break
        }
        return WineRegistryValue(name: name, type: type, data: data)
    }

    private static func readString(name: String, type: UInt32, from line: inout Scalars, limit: Int) -> WineRegistryValue? {
        guard limit >= 2, var units = readEscaped(&line, endingAt: "\"", limit: limit / 2 - 1),
              atEnd(&line) else { return nil }
        units.append(0)
        return WineRegistryValue(name: name, type: type, data: utf16LE(units))
    }

    private static func readName(_ line: inout Scalars, endingAt end: Unicode.Scalar) -> String? {
        guard let units = readEscaped(&line, endingAt: end, limit: .max), !units.contains(0) else { return nil }
        return String(validating: units, as: UTF16.self)
    }

    private static func readEscaped(_ line: inout Scalars, endingAt end: Unicode.Scalar, limit: Int) -> [UInt16]? {
        var units: [UInt16] = []
        while let scalar = line.popFirst() {
            if scalar == end { return units }
            guard units.count < limit else { return nil }
            if scalar == "\\" {
                guard let escape = line.popFirst(), let unit = readEscape(escape, in: &line) else { return nil }
                units.append(unit)
            } else {
                let encoded = scalar.utf16
                guard encoded.count <= limit - units.count else { return nil }
                units.append(contentsOf: encoded)
            }
        }
        return nil
    }

    private static func readEscape(_ escape: Unicode.Scalar, in line: inout Scalars) -> UInt16? {
        switch escape {
        case "\\", "\"", "[", "]": UInt16(escape.value)
        case "a": 7
        case "b": 8
        case "t": 9
        case "n": 10
        case "v": 11
        case "f": 12
        case "r": 13
        case "e": 27
        case "x": readHex(&line, digits: 4).map(UInt16.init)
        case "0"..."7": readOctal(escape, in: &line)
        default: nil
        }
    }

    private static func readOctal(_ first: Unicode.Scalar, in line: inout Scalars) -> UInt16 {
        var value = UInt16(first.value - 48)
        for _ in 0..<2 {
            guard let digit = line.first, ("0"..."7").contains(digit) else { break }
            line.removeFirst()
            value = value * 8 + UInt16(digit.value - 48)
        }
        return value
    }

    private static func readHex(_ line: inout Scalars, digits: Int) -> UInt32? {
        var value: UInt32 = 0
        for index in 0..<digits {
            guard let scalar = line.first else { return index == 0 ? nil : value }
            let digit: UInt32
            switch scalar {
            case "0"..."9": digit = scalar.value - 48
            case "a"..."f": digit = scalar.value - 87
            case "A"..."F": digit = scalar.value - 55
            default: return index == 0 ? nil : value
            }
            line.removeFirst()
            value = value * 16 + digit
        }
        return value
    }

    private static func readHexBytes(_ line: inout Scalars, lines: inout Scalars, limit: Int) -> Data? {
        guard limit >= 0 else { return nil }
        var data = Data()
        if atEnd(&line) { return data }
        while let byte = readHex(&line, digits: 2) {
            guard data.count < limit else { return nil }
            data.append(UInt8(byte))
            if atEnd(&line) { return data }
            guard line.popFirst() == "," else { return nil }
            skipSpaces(&line)
            if consume("\\", in: &line) {
                // A dangling continuation must not eat the next value or section.
                var following = lines
                guard atEnd(&line), var next = nextLine(&following) else { return nil }
                skipSpaces(&next)
                var firstByte = next
                guard readHex(&firstByte, digits: 2) != nil else { return nil }
                lines = following
                line = next
            }
        }
        return nil
    }

    private static func skipSpaces(_ line: inout Scalars) {
        while line.first == " " || line.first == "\t" { line.removeFirst() }
    }

    private static func atEnd(_ line: inout Scalars) -> Bool {
        skipSpaces(&line)
        return line.isEmpty
    }

    private static func consume(_ prefix: String, in line: inout Scalars) -> Bool {
        let scalars = prefix.unicodeScalars
        guard line.starts(with: scalars) else { return false }
        line.removeFirst(scalars.count)
        return true
    }

    private static func escapedName(_ name: String) -> String {
        var escaped = ""
        for scalar in name.unicodeScalars {
            switch scalar {
            case "\\": escaped += "\\\\"
            case "\"": escaped += "\\\""
            case "\r": escaped += "\\r"
            case "\n": escaped += "\\n"
            default: escaped.unicodeScalars.append(scalar)
            }
        }
        return escaped
    }

    private static func writeHex(_ data: Data, prefix: String, to file: inout ImportOutput) throws {
        var line = prefix
        var column = prefix.utf16.count
        for (offset, byte) in data.enumerated() {
            line.unicodeScalars.append(hexDigits[Int(byte >> 4)])
            line.unicodeScalars.append(hexDigits[Int(byte & 15)])
            if offset < data.count - 1 {
                line.append(",")
                column += 3
                if column >= 77 {
                    line += "\\\r\n"
                    try file.append(line)
                    line = "  "
                    column = 2
                }
            }
        }
        line += "\r\n"
        try file.append(line)
    }

    private static func utf16LE(_ units: some Collection<UInt16>) -> Data {
        units.map(\.littleEndian).withUnsafeBytes { Data($0) }
    }
}

private extension WineRegistryValue {
    var retainedBytes: Int { name.utf8.count + data.count }
}
