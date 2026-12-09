// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import Testing
@testable import RuntimeManager

@Suite struct WineRegistryTextTests {
    private let key = #"Software\miHoYo\星布谷地"#
    private let header = "WINE REGISTRY Version 2"

    @Test(arguments: [false, true]) func retainedBudgetCountsUTF8KeyAndValueNames(longKey: Bool) throws {
        let key = longKey ? "éé" : "é"
        let name = longKey ? "a" : "éé"
        let text = "\(header)\n[\(key)]\n\"\(name)\"=hex:01"
        let cost = key.utf8.count + name.utf8.count + 1
        #expect(try WineRegistryText.parse(text, maxValueBytes: 1, maxRetainedValueBytes: cost)[key]?.count == 1)
        #expect(throws: WineRegistryText.ParseError.retainedValueBudgetExceeded) {
            try WineRegistryText.parse(text, maxValueBytes: 1, maxRetainedValueBytes: cost - 1)
        }
    }

    @Test func parsesStringsDwordsAndHexWithContinuations() throws {
        let values = try #require(WineRegistryText.parse([
            header,
            #"[Software\\miHoYo\\\x661f\x5e03\x8c37\x5730] 1796772140"#,
            "#time=1dc67d8206b5640",
            #""a"="x\"y\\z""#,
            #""b"=dword:0000002a"#,
            #""c"=hex:01,02,\"#,
            "  03",
            #""d"=str(2):"%TEMP%""#,
            #""e"=hex(7):41,00,00,00,00,00"#,
            #"@="def""#,
        ].joined(separator: "\n"), maxValueBytes: 128)[key])
        #expect(values == [
            value("a", 1, [120, 0, 34, 0, 121, 0, 92, 0, 122, 0, 0, 0]),
            value("b", 4, [42, 0, 0, 0]),
            value("c", 3, [1, 2, 3]),
            value("d", 2, [37, 0, 84, 0, 69, 0, 77, 0, 80, 0, 37, 0, 0, 0]),
            value("e", 7, [65, 0, 0, 0, 0, 0]),
            value("", 1, [100, 0, 101, 0, 102, 0, 0, 0]),
        ])
    }

    @Test func parsesEscapedUnicodeKeyNames() throws {
        let parsed = try WineRegistryText.parse([
            header,
            #"[Software\\miHoYo\\\x661f\x5e03\x8c37\x5730] 1796772140"#,
            #""\x5e03\xd83d\xde00"="\x41\n\r\t\0🙂""#,
        ].joined(separator: "\r\n"), maxValueBytes: 16)
        #expect(parsed == [key: [value("布😀", 1, [65, 0, 10, 0, 13, 0, 9, 0, 0, 0, 61, 216, 66, 222, 0, 0])]])
    }

    @Test(arguments: [true, false])
    func rejectsCanonicallyEquivalentSectionPaths(firstSectionHasValue: Bool) {
        let text = [
            header,
            "[Software\\\\é]",
            firstSectionHasValue ? "@=hex:01" : "",
            "[Software\\\\e\u{301}]",
            "@=hex:02",
        ].joined(separator: "\n")
        #expect(throws: WineRegistryText.ParseError.canonicallyEquivalentKeyPath) {
            _ = try WineRegistryText.parse(text, maxValueBytes: 16)
        }
    }

    @Test(arguments: [UInt32(1), 2, 7])
    func normalizesHexStringsWithinTheByteLimit(type: UInt32) throws {
        let text = [
            header,
            "[Software]",
            "\"unterminated\"=hex(\(type)):41,00",
            "\"terminated\"=hex(\(type)):41,00,00,00",
            "\"odd\"=hex(\(type)):41,00,01",
            "\"empty\"=hex(\(type)):",
            #""binary"=hex:41,00,01"#,
        ].joined(separator: "\n")
        let empty = value("empty", type, [0, 0])
        let binary = value("binary", 3, [65, 0, 1])
        #expect(try WineRegistryText.parse(text, maxValueBytes: 4) == ["Software": [
            value("unterminated", type, [65, 0, 0, 0]),
            value("terminated", type, [65, 0, 0, 0]),
            empty,
            binary,
        ]])
        #expect(try WineRegistryText.parse(text, maxValueBytes: 3) == ["Software": [empty, binary]])
    }

    @Test func skipsOversizedValuesOnly() throws {
        let parsed = try WineRegistryText.parse([
            header,
            "[Software]",
            #""before"=hex:01,02,03,04"#,
            #""big hex"=hex:01,02,03,04,\"#,
            #"  05,\"#,
            "  06",
            #""big string"="ab""#,
            #""after"="a""#,
        ].joined(separator: "\n"), maxValueBytes: 4)
        #expect(parsed == ["Software": [value("before", 3, [1, 2, 3, 4]), value("after", 1, [97, 0, 0, 0])]])
    }

    @Test func keyFilterKeepsOnlyGameAndSDKSubtrees() throws {
        let unrelatedPayload = String(repeating: "a", count: 1 << 18)
        let text = [
            header,
            #"[Software\\miHoYo\\Star Rail]"#,
            "@=hex:01",
            #"[Software\\Other Vendor\\Other Game]"#,
            "\"unrelated\"=\"\(unrelatedPayload)\"",
            #"[software\\Cognosphere\\STAR RAIL\\Settings]"#,
            "@=hex:02",
            #"[Software\\miHoYoSDK\\Device]"#,
            "@=hex:03",
            #"[Software\\miHoYo\\Star Rails]"#,
            "@=hex:04",
        ].joined(separator: "\n")
        let parsed = try WineRegistryText.parse(text, maxValueBytes: 1 << 20,
            keyFilter: GameDataTransfer.gameKeyFilter(for: "Star Rail"))
        #expect(parsed == [
            #"Software\miHoYo\Star Rail"#: [value("", 3, [1])],
            #"software\Cognosphere\STAR RAIL\Settings"#: [value("", 3, [2])],
            #"Software\miHoYoSDK\Device"#: [value("", 3, [3])],
        ])
    }

    @Test func valueNamesIgnorePayloadsAndPreserveDistinctWineSpellings() throws {
        let text = [
            header,
            "[Software]",
            "@=",
            #""bad\"hex" = hex:zz"#,
            #""oversized"=hex:ab,cd,ef,\"#,
            "  00",
            "\"é\"=other:00",
            "\"e\u{301}\"=other:00",
            #""not an assignment""#,
            "[invalid section",
            #""orphaned"=hex:11"#,
        ].joined(separator: "\n")
        let names = try WineRegistryText.valueNames(text)
        #expect(Set(names.keys) == ["Software"])
        #expect(names["Software"]?.map { Array($0.utf16) } == ["", "bad\"hex", "oversized", "é", "e\u{301}"].map { Array($0.utf16) })
    }

    @Test func rejectsMalformedHeaderlessText() {
        #expect(throws: (any Error).self) {
            _ = try WineRegistryText.parse("[Software]\n@=hex:00", maxValueBytes: 16)
        }
    }

    @Test func importFileRoundTrips() throws {
        let parsed = try WineRegistryText.parse([
            header,
            #"[Software\\miHoYo\\\x661f\x5e03\x8c37\x5730] 1796772140"#,
            #""a"="x""#,
            #""b"=dword:0000002a"#,
            #""name\"with\\escapes"=hex(2a):"# + Array(repeating: "ab", count: 80).joined(separator: ","),
            #"@="def""#,
        ].joined(separator: "\n"), maxValueBytes: 128)
        let file = try WineRegistryText.importFile(parsed)
        #expect(Array(file.prefix(2)) == [0xff, 0xfe])
        let decoded = try #require(String(data: file.dropFirst(2), encoding: .utf16LittleEndian))
        #expect(decoded.hasPrefix("Windows Registry Editor Version 5.00\r\n\r\n"))
        #expect(decoded.contains("[HKEY_CURRENT_USER\\\(key)]\r\n"))
        #expect(decoded.contains("\"b\"=dword:0000002a\r\n"))
        #expect(decoded.contains("\"a\"=hex(1):78,00,00,00\r\n"))
        #expect(decoded.contains("@=hex(1):64,00,65,00,66,00,00,00\r\n"))
        #expect(decoded.contains(#""name\"with\\escapes"=hex(2a):"#))
        #expect(decoded.contains(",\\\r\n  "))
        let body = decoded.dropFirst("Windows Registry Editor Version 5.00\r\n\r\n".count)
            .replacingOccurrences(of: "[HKEY_CURRENT_USER\\\(key)]", with: #"[Software\\miHoYo\\星布谷地]"#)
        #expect(try WineRegistryText.parse(header + "\r\n" + body, maxValueBytes: 128) == parsed)
    }

    @Test func skipsMalformedValuesAndDoesNotReuseThePreviousKey() throws {
        let parsed = try WineRegistryText.parse([
            header,
            #""orphan"=hex:ff"#,
            "[Software]",
            #""unknown"=other:ff"#,
            #""broken"=hex:01,zz,\"#,
            "  ff",
            #""bad dword"=dword:100000000"#,
            #""bad raw dword"=hex(4):01"#,
            #""bad string"="\x""#,
            #""dangling continuation"=hex:01,\"#,
            #""raw dword"=hex(4):78,56,34,12"#,
            #""empty binary"=hex:"#,
            "[not a complete section",
            #""also orphaned"=hex:11"#,
            "[Software]",
            #""keep"=hex(ffffffff):ff"#,
        ].joined(separator: "\n"), maxValueBytes: 16)
        #expect(parsed == ["Software": [value("raw dword", 4, [120, 86, 52, 18]),
            value("empty binary", 3, []), value("keep", UInt32.max, [255])]])
    }

    @Test func importFileKeepsNamesFromInjectingRegistryLines() throws {
        let file = try WineRegistryText.importFile([
            "Software": [value("keep", 3, [1]), value("unsafe\r\n[HKEY_CURRENT_USER\\Injected]", 3, [2])],
        ])
        let text = try #require(String(data: file.dropFirst(2), encoding: .utf16LittleEndian))
        #expect(text.contains("\"keep\"=hex(3):01\r\n"))
        #expect(text.contains(#""unsafe\r\n[HKEY_CURRENT_USER\\Injected]"=hex(3):02"#))
        #expect(!text.contains("\n[HKEY_CURRENT_USER\\Injected]"))
    }

    @Test(arguments: ["\n", "\r", "\r\n", "\0"])
    func importFileRejectsUnrepresentableKeyPaths(separator: String) {
        #expect(throws: WineRegistryText.ImportError.unrepresentableKeyPath) {
            _ = try WineRegistryText.importFile([
                "Software": [value("keep", 3, [1])],
                "Software\(separator)[HKEY_CURRENT_USER\\Injected]": [value("x", 3, [3])],
            ])
        }
    }

    @Test(arguments: ["\u{2028}", "\u{2029}", "\u{0085}"])
    func importFilePreservesUnicodeSeparatorsInKeyPaths(separator: String) throws {
        let parsed = try WineRegistryText.parse([
            header,
            "[Software\\\\before\(separator)after]",
            "@=hex:01",
        ].joined(separator: "\n"), maxValueBytes: 16)
        let file = try WineRegistryText.importFile(parsed)
        let decoded = try #require(String(data: file.dropFirst(2), encoding: .utf16LittleEndian))
        #expect(decoded.contains("[HKEY_CURRENT_USER\\Software\\before\(separator)after]\r\n@=hex(3):01\r\n"))
    }

    @Test func parsesWineMultiStringAndBracketedKey() throws {
        let parsed = try WineRegistryText.parse([
            header,
            #"[Software\\a\[b\]] 123"#,
            #""list"=str(7):"a\0b\0""#,
            #""short hex escape"=str:"\xa!""#,
        ].joined(separator: "\n"), maxValueBytes: 16)
        #expect(parsed == [#"Software\a[b]"#: [
            value("list", 7, [97, 0, 0, 0, 98, 0, 0, 0, 0, 0]),
            value("short hex escape", 1, [10, 0, 33, 0, 0, 0]),
        ]])
    }

    private func value(_ name: String, _ type: UInt32, _ bytes: [UInt8]) -> WineRegistryValue {
        WineRegistryValue(name: name, type: type, data: Data(bytes))
    }
}
