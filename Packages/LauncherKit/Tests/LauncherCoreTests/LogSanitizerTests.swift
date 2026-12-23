// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore
import TestSupport
import Testing

struct LogSanitizerTests {
    @Test func redactsPlantedCorpusAndKeepsDiagnosticFields() {
        let digest = String(repeating: "a", count: 64)
        let sanitizer = LogSanitizer(knownDigests: [digest])
        let corpus = [
            "https://example.test/play?weird=secret-query#secret-fragment",
            "https://example.test/play#fragment-only",
            #"{"uid":1504875130,"aid":552219,"device_id":"json-device","mid":"private-mid","account":"json-account"}"#,
            #"{"device\u005fid":"escaped-device"}"#,
            "uid=1504875130&aid=private-aid&authkey=form-auth-key&ltoken=form-token",
            "Authorization: Bearer header-secret",
            "e-mail private.person@example.test /Users/Jane Doe/folder C:\\Users\\Private User\\file",
            "IPv4 9.8.7.6. IPv6 2001:db8::beef mapped ::ffff:9.8.7.6",
            "raw qwertyuiopasdfghjklzxcvbnm987654 and deadbeefdeadbeefdeadbeef",
            "102.000:0010:0012:err:seh:raise_exception c0000005 in game.dll at 0x0000000123456789 \(digest)",
            "~2026-12-23T17:58:34.057+01:00 127.0.0.1 ::1 [::1] 66.67",
        ]
        let result = corpus.map(sanitizer.sanitize).joined(separator: "\n")
        for secret in ["secret-query", "secret-fragment", "fragment-only", "1504875130", "552219", "json-device",
            "private-mid", "json-account", "escaped-device", "private-aid", "form-auth-key", "form-token", "header-secret",
            "private.person@", "Jane Doe", "Private User", "9.8.7.6", "2001:db8::beef",
            "qwertyuiopasdfghjklzxcvbnm987654", "deadbeefdeadbeefdeadbeef"] {
            #expect(!result.contains(secret))
        }
        for useful in ["c0000005", "game.dll", "0x0000000123456789", digest,
            "17:58:34.057+01:00", "127.0.0.1", "[::1]", "66.67"] {
            #expect(result.contains(useful))
        }
    }

    @Test func drainsFragmentedLinesAndDropsBothSidesOfCuts() throws {
        let temp = try TempDir()
        let fs = try ContainedFileSystem(root: temp.url)
        let source = try SafeRelativePath("input")
        let data = Data(("""
            keep beginning
            authkey=
                folded-value
            [… 431 bytes left out …]
            tail-secret-fragment
            stable
            ~2026-12-23T17:58:34.057+01:00 Authorization: Bearer fragmentA
            ~2026-12-23T17:58:34.058+01:00 fragmentB
            raw-secret aBcDeFgHiJkLm
            NoPqRsTuVwXyZ end-secret
            """ + "\n" + String(repeating: "x", count: 65_520) + " uid=hidden-fragment\n"
                + "keep end\n" + "uid=final-fragment").utf8)
        try fs.writeLaunchAtomically(data, to: source)
        let input = try fs.openForReading(at: source)
        let output = try fs.openForWriting(at: SafeRelativePath("output"), truncate: true)
        let sanitizer = LogSanitizer()
        _ = try sanitizer.copy(from: input, to: output, range: 0..<Int64(data.count), outputLimit: data.count)
        try output.close()
        let text = String(decoding: try fs.readFile(at: SafeRelativePath("output"), maxBytes: data.count), as: UTF8.self)
        for value in ["folded-value", "tail-secret-fragment", "fragmentA", "fragmentB", "aBcDeFgHiJkLm", "NoPqRsTuVwXyZ", "hidden-fragment", "final-fragment"] {
            #expect(!text.contains(value))
        }
        #expect(text.contains("keep beginning"))
        #expect(text.contains("keep end"))
        #expect(text.contains("65540 bytes"))
    }
}
