// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore
import TestSupport
import Testing

struct LogSanitizerTests {
    @Test func dropsBrowserConsoleTextAndInlinePageSources() throws {
        let sanitizer = LogSanitizer()
        let wine = "109297.780:0020:0024:warn:seh:dispatch_exception "
        let stamp = "~2026-12-30T04:25:13.298+01:00 "
        let page = #"[1230/042513.298:INFO:CONSOLE(1)] "Login for Magnolia", source: data:text/html,<body style="color: red">Orchid</body> (1)"#
        let lines = [page, stamp + page, wine + "\"" + page.replacingOccurrences(of: "\"", with: #"\""#) + #"\n""#,
            #"[1230/042514.500:WARNING:CONSOLE(12)] "Orchid", source: https://example.test/Magnolia"#,
            "Navigation to DaTa:text/plain;charset=utf-8,Magnolia Orchid",
            "open data:;base64,T3JjaGlk", "load data:,Orchid", "source: data: text/plain,Orchid",
            wine + "nav data%253Atext%252Fhtml%252COrchid", "source: javascript:show('Orchid')"]
        for line in lines {
            let clean = sanitizer.sanitize(line)
            #expect(clean.contains("<redacted>"))
            #expect(!clean.contains("Orchid") && !clean.contains("Magnolia") && !clean.contains("T3JjaGlk"))
            #expect(clean == sanitizer.sanitizeSlow(line))
            #expect(sanitizer.sanitize(clean) == clean)
        }
        #expect(sanitizer.sanitize(wine + page).hasPrefix(wine))
        #expect(sanitizer.sanitize(stamp + page).hasPrefix(stamp))
        let gpu = "[1230/042513.460:ERROR:gpu_process_host.cc(974)] GPU process exited unexpectedly: exit_code=-1073741819"
        let ordinary = "metadata: sample frames, data: 12 bytes"
        for line in [gpu, ordinary, wine + "data received"] { #expect(sanitizer.sanitize(line) == line) }
        let input = (lines + [gpu]).joined(separator: "\n")
        let log = String(decoding: try sanitizer.sanitizeDiagnosticLog(Data(input.utf8)), as: UTF8.self)
        #expect(log.contains(gpu))
        #expect(!log.contains("Orchid") && !log.contains("Magnolia") && !log.contains("T3JjaGlk"))
    }

    @Test func protectsConsoleContinuationsAcrossQuotesAndExcerptCuts() throws {
        let stamp = "~2026-12-30T04:25:13.298+01:00 "
        let error = "[1230/042513.460:ERROR:gpu_init.cc(12)] GL is disabled"
        let first = stamp + "[1230/042513.298:INFO:CONSOLE(1)] \"My \"private\" page\r\n"
        let extra = stamp + "\"quoted\" title\r\n"
        let last = stamp + "Hidden name\", source: https://example.test/Account (3)\r\n"
        let next = stamp + "Browser ready\r\n" + stamp + error + "\r\n"
        let input = first + extra + last + next
        for offset in [0, 11, first.utf8.count, first.utf8.count + 4, (first + extra).utf8.count] {
            let log = try copyLog(input, cut: offset)
            for text in ["private", "quoted", "Hidden name", "Account"] { #expect(!log.contains(text)) }
            #expect(log.contains(next))
        }
        let unfinished = first + extra + stamp + "Hidden detail\r\n"
        for fresh in [stamp + error, "109.900:0010:0012:trace:seh:keep ()"] {
            let log = try copyLog(unfinished + fresh + "\n")
            #expect(!log.contains("Hidden detail"))
            #expect(log.contains(fresh))
        }
    }

    @Test func protectsConsoleBeyondTheLookbehindAndAfterRecorderGaps() throws {
        let stamp = "~2026-12-30T04:25:13.298+01:00 "
        let page = stamp + "[1230/042513.298:INFO:CONSOLE(1)] \"Private page\n"
        let continuation = String(repeating: stamp + "Hidden middle name\n", count: 80)
        let last = stamp + "Hidden final name\", source: https://example.test/Account (3)\n"
        let next = stamp + "Browser ready\n"
        let gpu = "[1230/042513.460:ERROR:gpu_init.cc(12)] GL is disabled\n"
        let head = page + continuation
        for offset in [head.utf8.count, head.utf8.count - 7, head.utf8.count - 140] {
            let log = try copyLog(head + last + next, cut: offset)
            #expect(!log.contains("Hidden") && !log.contains("Account"))
            #expect(log.contains(next))
            let unfinished = try copyLog(head + stamp + "Hidden extra name\n" + gpu, cut: offset)
            #expect(!unfinished.contains("Hidden"))
            #expect(unfinished.contains(gpu))
        }
        for marker in ["[… 400 bytes left out …]", "[… 400 bytes dropped by recorder …]"] {
            for prefix in [page, "Some earlier message\n"] {
                let log = try copyLog(prefix + marker + "\n" + last + next)
                #expect(!log.contains("Hidden") && !log.contains("Account"))
                #expect(log.contains(next))
            }
        }
    }

    @Test func protectsOversizedConsoleOpenersAcrossChunksAndCuts() throws {
        let stamp = "~2026-12-30T04:25:13.298+01:00 "
        let first = stamp + "[1230/042513.298:INFO:CONSOLE(1)] \"" + String(repeating: "x", count: 65_536) + "\n"
        let last = stamp + "Private page name\n" + stamp + "Private alias\", source: https://example.test/Account (3)\n"
        let next = stamp + "[1230/042513.460:ERROR:gpu_init.cc(12)] GL is disabled\n"
        for prefix in ["", String(repeating: "x", count: 65_490) + "\n"] {
            let log = prefix + first + last + next
            for offset in [0, prefix.utf8.count + 1, (prefix + first).utf8.count] {
                let clean = try copyLog(log, cut: offset)
                #expect(!clean.contains("Private") && !clean.contains("Account"))
                #expect(clean.contains(next))
            }
            let clean = String(decoding: try LogSanitizer().sanitizeDiagnosticLog(Data(log.utf8)), as: UTF8.self)
            #expect(!clean.contains("Private") && !clean.contains("Account"))
            #expect(clean.contains(next))
        }
    }

    @Test func tracksConsoleOpenersWhenTheLineItselfIsAlreadyWithheld() throws {
        let stamp = "~2026-12-30T04:25:13.298+01:00 "
        let first = stamp + "[1230/042513.298:INFO:CONSOLE(1)] \"Private page\n"
        let last = stamp + "Private name\", source: https://example.test/Account (3)\n"
        let next = stamp + "Browser ready\n"
        for prefix in ["", "日志 🔎 "] {
            let log = try copyLog("password=\n" + prefix + first + last + next)
            #expect(!log.contains("Private") && !log.contains("Account"))
            #expect(log.contains(next))
        }
    }

    @Test func hidesWrappedConsoleMessagesBeforeSavingTheNextBrowserError() throws {
        let stamp = "~2026-12-30T04:25:13.298+01:00 "
        let error = "[1230/042513.460:ERROR:gpu_init.cc(12)] GL is disabled"
        for prefix in ["", stamp] {
            let lines = ["[1230/042513.298:INFO:CONSOLE(1)] \"Private page",
                "Jane's shopping list", "April visit\", source: https://example.test/Account (3)", error]
            let data = Data(lines.map { prefix + $0 }.joined(separator: "\r\n").utf8)
            let log = String(decoding: try LogSanitizer().sanitizeDiagnosticLog(data), as: UTF8.self)
            for text in ["Private page", "shopping list", "April visit", "Account"] { #expect(!log.contains(text)) }
            #expect(log.contains(error))
        }
    }

    @Test(arguments: [#"--pass"word" RoseGarden!"#, "--password\u{00A0}RoseGarden!",
        #"--pass\word RoseGarden!"#, #"["--password", "RoseGarden!"]"#,
        #"argv={L\"--password\", L\"RoseGarden!\"}"#, #"["--access-token","RoseGarden!"]"#,
        "--" + String(repeating: "a", count: 128) + "password RoseGarden!",
        "GST_" + String(repeating: "A", count: 128) + "TOKEN = RoseGarden!"])
    func protectsDumpedArguments(_ input: String) {
        let sanitizer = LogSanitizer()
        let wine = "101.005:0001:0002:trace:process:spawn "
        for prefix in ["", wine] {
            let clean = sanitizer.sanitize(prefix + input)
            #expect(!clean.contains("RoseGarden!"))
            #expect(clean.hasPrefix(prefix))
            #expect(clean == sanitizer.sanitizeSlow(prefix + input))
        }
        #expect(sanitizer.sanitize(wine + "end-secret") == wine + "end-secret")
        let safe = wine + #"["-label", "two words"]"#
        let clean = sanitizer.sanitize(safe)
        #expect(clean.contains("-label") && clean.contains("two words"))
    }

    @Test(arguments: [#"argv = ["--password","#, #"pass --pass"word""#, #"argv[1] = "--access-token""#, "GST_API_KEY = "])
    func protectsPrivateOptionValuesOnFollowingLines(_ flag: String) throws {
        let receipt = "~2026-12-25T05:48:01.123+01:00 "
        for stamp in ["", receipt] {
            let input = stamp + flag + "\n" + stamp + "\n" + stamp + "\"RoseGarden!\"]\n" + stamp + "Browser resumed\n"
            let output = try copyLog(input)
            #expect(!output.contains("RoseGarden!"))
            #expect(output.contains("Browser resumed"))
        }
    }

    @Test(arguments: ["name=\"password\"", "--partial"])
    func splicedTailIgnoresTheHeaderFragmentAndItsNext64Lines(_ fragment: String) throws {
        let head = String(repeating: "head\n", count: 80)
        let input = head + fragment + "\n"
            + String(repeating: "private text\n", count: 61) + "\nlast private line\nstill private\n\nuntyped private paragraph\n\n[Unity] Unity resumed here\n"
        let output = try copyLog(input, cut: head.utf8.count, unity: true)
        #expect(!output.contains("private"))
        #expect(output.contains("Unity resumed here"))
    }

    @Test func aBlankLineInASplicedConsoleMessageDoesNotStartAUnityRecord() throws {
        let head = "[1230/042513.298:INFO:CONSOLE(1)] \"Lost page header"
        let continuation = String(repeating: "Hidden text\n", count: 80)
        let last = "\nPrivate paragraph\nPrivate name\", source: https://example.test/Account (3)\n"
        let next = "\n[Unity] Loaded scene from local assets\n"
        for start in ["", "[1230/042513.298:INFO:CONSOLE(2)] \"Another page\n"] {
            let body = head + "fragment\n" + start + continuation
            let clean = try copyLog(body + last + next, cut: head.utf8.count, unity: true)
            #expect(!clean.contains("Private") && !clean.contains("Account"))
            #expect(clean.contains("[Unity] Loaded scene"))
            let unfinished = try copyLog(body + "\nPrivate paragraph\n", cut: head.utf8.count, unity: true)
            #expect(unfinished.isEmpty)
        }
    }

    @Test func receiptStampDoesNotEndMultipart() throws {
        let receipt = "~2026-12-25T05:48:01.123+01:00 "
        let start = receipt + "Content-Disposition: form-data; name=\"password\"\r\n" + receipt + "\r\n"
        let part = receipt + "Winter Garden!\r\n" + receipt + "Another private line\r\n"
        let next = receipt + "--request-body--\r\n" + receipt + "Browser ready\n"
        let input = start + part + next
        for offset in [0, 12, start.utf8.count, start.utf8.count + 2] {
            let output = try copyLog(input, cut: offset)
            #expect(!output.contains("Winter Garden"))
            #expect(!output.contains("Another private line"))
            #expect(output.contains("Browser ready"))
        }
    }

    @Test func accountRedactionKeepsStructuralTimestampsAndWineHeaders() {
        let trace = LogSanitizer(accountName: "trace")
        let header = "109.900:0010:0012:trace:seh:trace"
        #expect(trace.sanitize(header + " TRACE /tmp/trace") == header + " <redacted> /tmp/<redacted>")
        #expect(trace.sanitizeSlow(header + " TRACE") == header + " <redacted>")
        let year = LogSanitizer(accountName: "2026")
        let receipt = "~2026-12-25T05:48:01.123+01:00 "
        #expect(year.sanitize(receipt + "account 2026") == receipt + "account <redacted>")
        let log = LogSanitizer(accountName: "log")
        #expect(log.sanitizeFileNote("game.log: diagnostic log mentions /tmp/log")
            == "game.log: diagnostic <redacted> mentions /tmp/<redacted>")
        #expect(log.sanitize("game.log appeared at /tmp/log") == "game.<redacted> appeared at /tmp/<redacted>")
    }

    @Test func redactsAccountWordsWithoutChangingExistingPathRules() {
        let sanitizer = LogSanitizer(accountName: "Ada")
        let wine = "109.900:0010:0012:trace:seh:report ADA adaptive ada_code"
        let safe = "109.900:0010:0012:trace:seh:report <redacted> adaptive ada_code"
        #expect(sanitizer.sanitize(wine) == safe)
        #expect(sanitizer.sanitizeSlow(wine) == safe)
        #expect(sanitizer.sanitize("Ada /Users/Ada/Games") == "<redacted> ~/Games")
        #expect(sanitizer.sanitize("name %41da") == "name <redacted>")
        #expect(LogSanitizer(accountName: "WiNe").sanitize("Wine") == "Wine")
        #expect(LogSanitizer(accountName: "ab").sanitize("ab") == "ab")
        #expect(LogSanitizer(accountName: "ann.lee").sanitize("ANN.LEE annZlee") == "<redacted> annZlee")
    }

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

    @Test func recordingPrivacyPreservesWineVocabulary() {
        let sanitizer = LogSanitizer()
        let names = ["client_GetCurrentPadding", "NtQueryInformationProcess", "EnumProcessModulesEx",
            "SAORS_BeginUpdatingAudioObjects", "EXCEPTION_WINE_CXX_EXCEPTION",
            "D3D12_SHADER_CACHE_SUPPORT_AUTOMATIC_DISK_CACHE", "UnitySubsystemManifest.json"]
        for given in names {
            let line = "109.900:0010:0012:trace:seh:dispatch_exception code=e06d7363 (\(given))"
            #expect(sanitizer.sanitize(line).contains(given))
            #expect(sanitizer.sanitize("token=\(given)") == "token=<redacted>")
        }
        let key = "{a45c254e-df1c-4efd-8020-67d146a850e0}"
        let endpoint = "{f5d89104-03b8-4a7e-86e1-4113b77a4060}"
        let output = sanitizer.sanitize("109.900:0010:0012:trace:mmdevapi:read key \(key),14 endpoint {0.0.0.00000000}.\(endpoint)")
        #expect(output.contains(key))
        #expect(output.contains("{0.0.0.00000000}"))
        #expect(!output.contains(endpoint))
        let function = "abcdef1234567890abcdef1234567890"
        #expect(sanitizer.sanitize("109.900:0010:0012:trace:seh:\(function) ()").contains(function))
        let corpus = [
            #"109.900:0010:0012:trace:wininet:HttpSendRequestW L"GET /oauth/callback?code=R4x9Qe.7pZ HTTP/1.1""#,
            "GET /cb%3fother%3dencoded-plain%23private-fragment HTTP/1.1",
            "POST callback?anything=relative-token#relative-fragment HTTP/1.1",
            "Login failed for alice%40example.test",
            #"{"device%5fid":"prefix%22hidden-quote-tail"}"#,
            "Path: /Volumes/Alice%20SSD/Games/Game.exe",
            #"coreaudiod: Default output changed "Alice's AirPods Pro""#,
            #"thermalmonitord: State changed "Alice's private label""#,
        ]
        let result = corpus.map(sanitizer.sanitize).joined(separator: "\n")
        for secret in ["R4x9Qe", "encoded-plain", "private-fragment", "relative-token", "relative-fragment", "alice%40", "alice@", "Alice", "private label", "hidden-quote-tail"] {
            #expect(!result.contains(secret))
        }
        #expect(result.contains("/oauth/callback HTTP"))
        #expect(result.contains("/Volumes/<volume>/Games/Game.exe"))
    }

    @Test func removesNetworkTraceArgumentsAndShortSegmentTokens() {
        let sanitizer = LogSanitizer()
        let fixtures = [
            (#"109.900:0010:0012:trace:wininet:InternetSetCookieW (L"https://account.example.test/", L"login_ticket", L"ReadableCookieValue")"#,
               "ReadableCookieValue"),
            (#"109.900:0010:0012:trace:wininet:HttpAddRequestHeadersW 0x0, L"X-Custom: privateheader", 12, 0"#, "privateheader"),
            (#"109.900:0010:0012:trace:winhttp:WinHttpSetOption 0x0, 2, L"proxycredential", 15"#, "proxycredential"),
            (#"109.900:0010:0012:trace:winhttp:request_SetRequestHeader 0x0, L"X-Trace", L"answersecret""#, "answersecret"),
            (#"109.900:0010:0012:trace:wininet:set_cookie setting cookie L"custom"=L"storedcookie" for domain L"example.test""#, "storedcookie"),
            ("value mQfPzHnLvKrWdXsYtCbAeJuG", "mQfPzHnLvKrWdXsYtCbAeJuG"),
        ]
        for (line, value) in fixtures {
            #expect(!sanitizer.sanitize(line).contains(value))
            #expect(sanitizer.sanitize(line) == sanitizer.sanitizeSlow(line))
        }
        for name in ["NtQueryInformationProcess", "SAORS_BeginUpdatingAudioObjects", "EnumProcessModulesEx"] {
            #expect(sanitizer.sanitize("context \(name)").contains(name))
        }
    }

    @Test func redactsCrackUrlArgumentsAndDetachedWineQueries() {
        let sanitizer = LogSanitizer()
        let code = "G9aD4mP7sW2xV6jR3nQ8kL"
        #expect(code.count == 22)
        let traces = [
            #"109.900:0010:0012:trace:wininet:InternetCrackUrlA "https://example.test/callback": host("example.test") extra("?code=\#(code)")"#,
            #"109.900:0010:0012:trace:wininet:InternetCrackUrlW L"https://example.test/callback": path(L"/callback") extra(L"?code=\#(code)")"#,
            #"109.900:0010:0012:trace:winhttp:WinHttpCrackUrl host(L"example.test") user(L"Alice Example") password(L"short)secret") extra(L"plainfragment")"#,
            #"109.900:0010:0012:trace:seh:report L"?code=\#(code)&mode=on" "# + "'#state=\(code)' keep",
        ]
        for line in traces {
            let result = sanitizer.sanitize(line)
            for secret in [code, "Alice Example", "short)secret", "plainfragment", "mode=on"] {
                #expect(!result.contains(secret))
            }
            #expect(result == sanitizer.sanitizeSlow(line))
        }
        #expect(sanitizer.sanitize(traces[2]).contains(#"host(L"example.test")"#))
        #expect(sanitizer.sanitize(traces[3]).hasSuffix(" keep"))
        let literal = #"109.900:0010:0012:trace:seh:report "?message" "# + "'#comment'"
        #expect(sanitizer.sanitize(literal) == literal)
    }

    @Test func dropsNamedMultipartBodiesInWholeLogsAndAtCuts() throws {
        let before = "Starting upload\n"
        let header = "Content-Disposition: form-data; name=\"custom\"\r\n"
        let body = "\r\nPrivate body value\nSecond private value\n"
        let boundary = "--recorded-boundary--\n"
        let wine = "109.900:0010:0012:trace:seh:keep ()\n"
        let after = "\nUnity resumed here\n"
        let log = before + header + body + boundary + wine + after
        let cuts = [before.utf8.count, (before + header).utf8.count,
            (before + header + "\r\n").utf8.count, before.utf8.count + 8]
        let full = try copyLog(log)
        #expect(full.contains(before))
        #expect(full.contains(boundary))
        #expect(full.contains(wine))
        for cut in cuts {
            let tail = try copyLog(log, cut: cut, unity: true)
            #expect(tail.contains(after.dropFirst()))
            #expect(!tail.contains("Private body value"))
            #expect(!tail.contains("Second private value"))
            #expect(try copyLog(log, cut: cut) == wine + after)
        }
        #expect(!full.contains("Private body value"))
        #expect(!full.contains("Second private value"))

        let capped = try copyLog(header + String(repeating: "Hidden value\n", count: 64) + "Visible after limit\n")
        #expect(!capped.contains("Hidden value"))
        #expect(capped.contains("Visible after limit"))
        let restart = try copyLog(header + body + wine + "Visible after record\n")
        #expect(restart.contains(wine + "Visible after record"))
        #expect(!restart.contains("Private body value"))
        let nested = try copyLog(header + "Content-Disposition: form-data; name=\"nested\"\n" + body + boundary)
        #expect(!nested.contains("nested"))
        #expect(nested.contains(boundary))
        let unnamed = try copyLog("Content-Disposition: attachment; filename=\"demo\"\nVisible attachment detail\n")
        #expect(unnamed.contains("Visible attachment detail"))
    }

    private func copyLog(_ log: String, cut: Int = 0, unity: Bool = false) throws -> String {
        let temp = try TempDir()
        let fs = try ContainedFileSystem(root: temp.url)
        let source = try SafeRelativePath("input"), target = try SafeRelativePath("output")
        let data = Data(log.utf8)
        try fs.writeLaunchAtomically(data, to: source)
        let input = try fs.openForReading(at: source)
        let output = try fs.openForWriting(at: target, truncate: true)
        defer { try? input.close() }
        let range = Int64(cut)..<Int64(data.count)
        if unity {
            _ = try LogSanitizer().copyUnityTail(from: input, to: output, range: range, outputLimit: data.count)
        } else {
            _ = try LogSanitizer().copy(from: input, to: output, range: range, outputLimit: data.count)
        }
        try output.close()
        return String(decoding: try fs.readFile(at: target, maxBytes: data.count), as: UTF8.self)
    }

    @Test func findsRawFormFieldsBeforeDecodingValues() {
        let sanitizer = LogSanitizer()
        let line = "POST body: account=alice%40example.test&password=Blue%20Maple%212026%26color%3dblue&mode=on&%74%6fken=Last%20Private"
        let output = sanitizer.sanitize(line)
        #expect(output.contains("&mode=on&"))
        for secret in ["alice", "Blue", "Maple", "2026", "color", "Last", "Private"] {
            #expect(!output.contains(secret))
        }
        #expect(!sanitizer.sanitize("password=One%20Two%26Three%3dFour").contains("Two"))
        let unescaped = sanitizer.sanitize("POST body: password=Blue Maple&mode=on")
        #expect(!unescaped.contains("Maple"))
        #expect(unescaped.contains("&mode=on"))
        let pathValue = sanitizer.sanitize("POST body: password=/Private%20Path?value=secret&mode=on")
        #expect(!pathValue.contains("Private"))
        #expect(pathValue.contains("&mode=on"))
        #expect(sanitizer.sanitize("https://example.test/?password=Blue%20Maple&other=private") == "https://example.test/")

    }

    @Test func preservesQuotedWinePathsAndKnownLogPrefix() {
        let sanitizer = LogSanitizer()
        let path = #"L"Z:\\Users\\name\\mgzzz\\Games\\MacGacha\\Zenless Zone Zero\\ZenlessZoneZero.exe""#
        let expected = #"L"Z:~\\mgzzz\\Games\\MacGacha\\Zenless Zone Zero\\ZenlessZoneZero.exe""#
        #expect(sanitizer.sanitize(path) == expected)
        #expect(sanitizer.sanitize("yaagl-fsr-framegeneration: enabled") == "yaagl-fsr-framegeneration: enabled")
        #expect(!sanitizer.sanitize("yaagl-fsr-framegeneration: token=secretvalue").contains("secretvalue"))
    }

    @Test func selectedTailWaitsForAnIndependentRecord() throws {
        let temp = try TempDir()
        let fs = try ContainedFileSystem(root: temp.url)
        let prefix = "Authorization: Bearer\n"
        let tail = "  first-fragment\n~2026-12-23T17:58:34.057+01:00   second-fragment\n~2026-12-23T17:58:34.058+01:00 bare-fragment\nthird-fragment\n109.900:0010:0012:trace:seh:keep ()\n"
        let inputPath = try SafeRelativePath("input"), outputPath = try SafeRelativePath("output")
        try fs.writeLaunchAtomically(Data((prefix + tail).utf8), to: inputPath)
        let input = try fs.openForReading(at: inputPath)
        let output = try fs.openForWriting(at: outputPath, truncate: true)
        _ = try LogSanitizer().copy(from: input, to: output,
            range: Int64(prefix.utf8.count)..<Int64(prefix.utf8.count + tail.utf8.count), outputLimit: 1024)
        try output.close()
        let result = String(decoding: try fs.readFile(at: outputPath, maxBytes: 1024), as: UTF8.self)
        #expect(result == "109.900:0010:0012:trace:seh:keep ()\n")
    }

    @Test func wineFastPathMatchesAccountAndNetworkRulesAcrossLevels() {
        for account in ["Rin", "A.B", "Straße", "user"] {
            let sanitizer = LogSanitizer(accountName: account)
            for level in ["trace", "warn", "err", "fixme", "error", "fixmeX"] {
                let header = "  8.023:00fa:03:\(level):"
                for message in [
                    "seh:report RIN before rIn", "seh:report rrrrrrin RIn", "seh:report A.b",
                    "seh:report STRASSE", "seh:report rINg", "seh:report strangeß",
                    "mmdevapi:client_GetCurrentPadding size=48 flags=0x70 frames=12",
                    "wininet:InternetSetCookieW (0x123, cookie, secret)",
                    "winhttp:WinHttpAddRequestHeaders (0x123, secret, 0x12)",
                    "wininet:InternetQueryOption (0x01, 0x03, hidden)",
                    "winhttp:WinHttpSendRequest (0x1234, short, 47, data)",
                    "seh:report badkey=deadbeef uid=293857192"
                ] {
                    let line = header + message
                    #expect(sanitizer.sanitize(line) == sanitizer.sanitizeSlow(line))
                }
            }
        }
    }

    @Test func fastPathMatchesFullSanitization() {
        let sanitizer = LogSanitizer()
        let messages = [
            "client_GetCurrentPadding (0x0000000112345000, 480)",
            "NtQueryInformationProcess (0x0000000123456789, 0x00000000)",
            "active module UnitySubsystemManifest.json",
            "code=e06d7363 (EXCEPTION_WINE_CXX_EXCEPTION)", "flags=0x01 status=0",
            "code=192.0.2.4", "code=deadbeefdeadbeefdeadbeef", "uid=1504875130", "emitted qwertyuiopasdfghjklzxcvbnm987654",
            "peer 192.0.2.4.", "peer ::ffff:192.0.2.4", "contact alice%40example.test",
            "token: EXCEPTION_WINE_CXX_EXCEPTION", "JWT eyJsecret.fragment.signature",
            "access v2_abcdefghijklm12345", "path /Volumes/Private/Games/game.exe"
        ]
        for index in 0..<3000 {
            let line = "\(100 + index).001:0010:0012:trace:seh:dispatch_exception " + messages[index % messages.count]
            #expect(sanitizer.sanitize(line) == sanitizer.sanitizeSlow(line))
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MACGACHA_SANITIZER_BENCHMARK"] == "1"))
    func syntheticWineTraceThroughput() throws {
        let temp = try TempDir()
        let fs = try ContainedFileSystem(root: temp.url)
        let path = try SafeRelativePath("input"), archive = try SafeRelativePath("output")
        let sample = """
            109.001:0010:0012:trace:mmdevapi:client_GetCurrentPadding (0x0000000112345000, 480)
            109.002:0010:0012:trace:seh:dispatch_exception code=e06d7363 (EXCEPTION_WINE_CXX_EXCEPTION)
            109.003:0010:0012:trace:ntdll:NtQueryInformationProcess (0x0000000123456789, 0x00000000)
            109.004:0010:0012:trace:module:EnumProcessModulesEx (0x0000000123456789, 32)
            109.005:0010:0012:trace:mmdevapi:SAORS_BeginUpdatingAudioObjects (0x0000000123456789)

            """
        let block = Data(String(repeating: sample, count: 2048).utf8)
        let file = try fs.openForWriting(at: path, truncate: true)
        let copies = 40
        for _ in 0..<copies { try file.write(contentsOf: block) }
        try file.close()
        let input = try fs.openForReading(at: path)
        let output = try fs.openForWriting(at: archive, truncate: true)
        defer { try? input.close(); try? output.close() }
        let size = copies * block.count
        let start = ContinuousClock.now
        let result = try LogSanitizer().copy(from: input, to: output, range: 0..<Int64(size), outputLimit: size)
        let elapsed = start.duration(to: .now).components
        let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
        let speed = Double(size) / 1e6 / seconds
        print("Wine sanitizer: \(size) bytes in \(seconds) s (\(speed) MB/s)")
        #expect(result.bytes == size)
        #expect(speed >= 20)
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
            ~2026-12-23T17:58:34.056+01:00 possible page continuation
            109.900:0010:0012:trace:seh:resume ()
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
        #expect(!text.contains("possible page continuation"))
        #expect(text.contains("seh:resume ()"))
        #expect(text.contains("keep end"))
        #expect(text.contains("65540 bytes"))
    }
}
