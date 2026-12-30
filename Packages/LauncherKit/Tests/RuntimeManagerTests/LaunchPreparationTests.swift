// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import Darwin
import Synchronization
import Testing
import LauncherCore
import TestSupport
@testable import RuntimeManager

private let registryEditor = #"C:\windows\system32\reg.exe"#

@Suite(.timeLimit(.minutes(1))) struct LaunchPreparationTests {
    @Test func revisionThreeMigratesToFontProvisioning() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PreparationFixture(root: temp.url)
            try fixture.setRevision(3)
            try await fixture.preparer(FakeProcessRunner()).ensure(prefix: fixture.prefix, wineBinary: fixture.wine, request: fixture.request())
            #expect(try fixture.revision() == 4)
            try fixture.expectFontCopies()
        }
    }

    @Test func freshPreparationInstallsOnlyArialAndTahoma() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PreparationFixture(root: temp.url)
            try await fixture.preparer(FakeProcessRunner()).ensure(prefix: fixture.prefix, wineBinary: fixture.wine, request: fixture.request())
            try fixture.expectFontCopies()
            #expect(try fixture.fs.contentsOfDirectory(at: PreparationFixture.fontsPath).map { $0.components.last! }.sorted()
                == ["arial.ttf", "tahoma.ttf"])
        }
    }

    @Test func fontProvisioningPreservesIdenticalAndDifferentFiles() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PreparationFixture(root: temp.url)
            let audit = PreparationPersistenceAudit()
            let preparer = fixture.preparer(FakeProcessRunner(), fileOps: audit)
            try await preparer.ensure(prefix: fixture.prefix, wineBinary: fixture.wine, request: fixture.request())
            try fixture.expectFontCopies()
            let publications = ["publish arial.ttf", "publish tahoma.ttf"]
            #expect(audit.events.filter { publications.contains($0) } == publications)
            try await preparer.ensure(prefix: fixture.prefix, wineBinary: fixture.wine, request: fixture.request())
            #expect(audit.events.filter { publications.contains($0) } == publications)

            let custom = Data("custom font".utf8)
            try fixture.fs.writeAtomically(custom, to: PreparationFixture.fontPath("tahoma.ttf"))
            try fixture.setRevision(3)
            try await preparer.ensure(prefix: fixture.prefix, wineBinary: fixture.wine, request: fixture.request())
            #expect(audit.events.filter { publications.contains($0) } == publications)
            #expect(try fixture.fs.readFile(at: PreparationFixture.fontPath("arial.ttf"), maxBytes: 1024)
                == PreparationFixture.fontBytes("Arial.ttf"))
            #expect(try fixture.fs.readFile(at: PreparationFixture.fontPath("tahoma.ttf"), maxBytes: 1024) == custom)
            #expect(try fixture.revision() == 4)
        }
    }

    @Test(arguments: [true, false]) func fontDestinationSymlinkIsRefused(ancestor: Bool) async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PreparationFixture(root: temp.url)
            let target = ancestor ? fixture.fontSourceDirectory.path : fixture.fontSourceDirectory.appendingPathComponent("Arial.ttf").path
            let link = try ancestor ? PreparationFixture.fontsPath : PreparationFixture.fontPath("arial.ttf")
            try fixture.fs.createSymbolicLink(at: link, target: target)
            await #expect(throws: LauncherError.self) {
                try await fixture.preparer(FakeProcessRunner()).ensure(prefix: fixture.prefix, wineBinary: fixture.wine, request: fixture.request())
            }
            #expect(try fixture.fs.itemType(at: link, allowingLeafSymlink: true) == .other)
            #expect(try fixture.fs.readFile(at: SafeRelativePath("FontSources/Arial.ttf"), maxBytes: 1024)
                == PreparationFixture.fontBytes("Arial.ttf"))
            #expect(try fixture.revision() == nil)
        }
    }

    @Test(arguments: ["missing", "oversized", "unreadable"]) func unavailableFontDoesNotBlockPreparation(source: String) async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PreparationFixture(root: temp.url)
            let arial = try SafeRelativePath("FontSources/Arial.ttf")
            try fixture.fs.removeFile(at: arial)
            if source == "oversized" {
                try fixture.fs.writeAtomically(Data(repeating: 1, count: (16 << 20) + 1), to: arial)
            } else if source == "unreadable" {
                try fixture.fs.createSymbolicLink(at: arial, target: "Tahoma.ttf")
            }
            let log = EventLog(directory: fixture.paths.logs)
            let runner = FakeProcessRunner()
            try await fixture.preparer(runner, log: log).ensure(prefix: fixture.prefix, wineBinary: fixture.wine, request: fixture.request())
            #expect(runner.invocations.last?.arguments == ["-w"])
            #expect(try fixture.revision() == 4)
            #expect(try fixture.fs.itemType(at: PreparationFixture.fontPath("arial.ttf")) == nil)
            #expect(try fixture.fs.readFile(at: PreparationFixture.fontPath("tahoma.ttf"), maxBytes: 1024)
                == PreparationFixture.fontBytes("Tahoma.ttf"))
            await log.flush()
            let data = try fixture.fs.readFile(at: SafeRelativePath("Logs/macgacha.log"), maxBytes: 4096)
            let events = try data.split(separator: 10).map { try JSONDecoder().decode(EventLog.Record.self, from: Data($0)) }
            let event = try #require(events.first)
            #expect(events.count == 1)
            #expect(event.level == .warning)
            #expect(event.metadata == ["font": "arial.ttf"])
            #expect(!event.message.contains("/"))
        }
    }

    @Test func skippedFontIsCopiedOnceItsSourceReturns() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PreparationFixture(root: temp.url)
            let arial = try SafeRelativePath("FontSources/Arial.ttf")
            try fixture.fs.removeFile(at: arial)
            let preparer = fixture.preparer(FakeProcessRunner())
            try await preparer.ensure(prefix: fixture.prefix, wineBinary: fixture.wine, request: fixture.request())
            #expect(try fixture.revision() == 4)
            #expect(try fixture.fs.itemType(at: PreparationFixture.fontPath("arial.ttf")) == nil)

            try fixture.fs.writeAtomically(PreparationFixture.fontBytes("Arial.ttf"), to: arial)
            try await preparer.ensure(prefix: fixture.prefix, wineBinary: fixture.wine, request: fixture.request())
            try fixture.expectFontCopies()
        }
    }

    @Test func cancelledFontCopyDoesNotPublishFontOrRevision() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PreparationFixture(root: temp.url)
            let audit = PreparationPersistenceAudit(cancelOnFontWrite: true)
            let preparer = fixture.preparer(FakeProcessRunner(), fileOps: audit)
            let task = Task { try await preparer.ensure(prefix: fixture.prefix, wineBinary: fixture.wine, request: fixture.request()) }
            await #expect(throws: LauncherError.cancelled) { try await task.value }
            #expect(audit.events.contains("cancel font write"))
            #expect(try fixture.fs.contentsOfDirectory(at: PreparationFixture.fontsPath).isEmpty)
            #expect(try fixture.revision() == nil)
        }
    }

    @Test func revisionTwoMigratesToWindowsProfileProvisioning() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PreparationFixture(root: temp.url)
            var marker = try fixture.marker()
            marker["provisioningRevision"] = 2
            try fixture.fs.writeAtomically(JSONSerialization.data(withJSONObject: marker),
                to: SafeRelativePath("Prefixes/genshin-dxmt/.macgacha-prefix.json"))
            let runner = FakeProcessRunner()
            try await fixture.preparer(runner).ensure(prefix: fixture.prefix, wineBinary: fixture.wine, request: PreparationRequest(retina: false, steamShim: nil, dxmtExtras: [], nvidiaKeys: false, windowsVersion: .win11))
            #expect(runner.invocations.contains { $0.arguments == [registryEditor, "add", "HKCU\\Software\\Wine", "/v", "Version", "/t", "REG_SZ", "/d", "win11", "/f"] })
            #expect(runner.invocations.last?.arguments == ["-w"])
            #expect(try fixture.revision() == LaunchPreparation.provisioningRevision)
        }
    }

    @Test(arguments: ["version", "wait", "sync"], [Int?.none, 2])
    func windowsVersionFailureDoesNotPublishRevision(failure: String, revision: Int?) async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PreparationFixture(root: temp.url)
            var marker = try fixture.marker()
            marker["provisioningRevision"] = revision
            try fixture.fs.writeAtomically(JSONSerialization.data(withJSONObject: marker),
                to: SafeRelativePath("Prefixes/genshin-dxmt/.macgacha-prefix.json"))
            let runner = FakeProcessRunner { call in
                if (failure == "version" && call.arguments.contains("win11")) ||
                    (failure == "wait" && call.arguments == ["-w"]) {
                    return ProcessResult(exitCode: 7, stdout: Data(), stderr: Data("failed".utf8))
                }
                return preparationSuccess()
            }
            let preparer = LaunchPreparation(paths: fixture.paths, runner: runner,
                fileOps: PreparationPersistenceAudit(failedLeaf: failure == "sync" ? "prefix" : nil), inspector: IdlePrefixInspector(),
                fontSourceDirectory: fixture.fontSourceDirectory)
            await #expect(throws: LauncherError.self) {
                try await preparer.ensure(prefix: fixture.prefix, wineBinary: fixture.wine,
                    request: PreparationRequest(retina: false, steamShim: nil, dxmtExtras: [], nvidiaKeys: false, windowsVersion: .win11))
            }
            #expect(try fixture.revision() == revision)
            let retry = FakeProcessRunner()
            let request = PreparationRequest(retina: false, steamShim: nil, dxmtExtras: [], nvidiaKeys: false, windowsVersion: .win11)
            try await fixture.preparer(retry).ensure(prefix: fixture.prefix, wineBinary: fixture.wine, request: request)
            #expect(try fixture.revision() == LaunchPreparation.provisioningRevision)
            #expect(retry.invocations.contains { $0.arguments.contains("win11") })
            let next = FakeProcessRunner()
            try await fixture.preparer(next).ensure(prefix: fixture.prefix, wineBinary: fixture.wine, request: request)
            #expect(next.invocations.contains { $0.arguments.contains("win11") })
            #expect(next.invocations.last?.arguments == ["-w"])
        }
    }

    @Test(arguments: [Region.global, .mainlandChina]) func allMatchingValuesAreRewritten(region: Region) async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PreparationFixture(root: temp.url)
            let key = region == .global ? "HKCU\\Software\\Cognosphere\\Star Rail" : "HKCU\\Software\\miHoYo\\崩坏：星穹铁道"
            let hex = frameRateHex(60)
            let runner = FakeProcessRunner { call in
                if call.arguments.prefix(2) == [registryEditor, "query"] {
                    #expect(call.arguments == [registryEditor, "query", key])
                    return ProcessResult(exitCode: 0, stdout: Data("    GraphicsSettings_Model_h1    REG_BINARY    \(hex)\n    GraphicsSettings_Model_h2    REG_BINARY    \(hex)\n".utf8), stderr: Data())
                }
                return preparationSuccess()
            }
            let result = try await fixture.preparer(runner).ensure(prefix: fixture.prefix, wineBinary: fixture.wine,
                request: PreparationRequest(retina: false, steamShim: nil, dxmtExtras: [], nvidiaKeys: false,
                    starRailFrameRate: .unlock120, starRailRegion: region))
            #expect(result.starRailFrameRate == .applied)
            let writes = runner.invocations.filter { $0.arguments.prefix(3) == [registryEditor, "add", key] }
            #expect(writes.count == 2)
            #expect(writes.compactMap { frameRateFPS($0.arguments) } == [120, 120])
            #expect(runner.invocations.last?.arguments == ["-w"])
            #expect(try fixture.revision() == LaunchPreparation.provisioningRevision)
        }
    }
    @Test func missingValueWritesNothing() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PreparationFixture(root: temp.url), runner = FakeProcessRunner()
            let result = try await fixture.preparer(runner).ensure(prefix: fixture.prefix, wineBinary: fixture.wine,
                request: PreparationRequest(retina: false, steamShim: nil, dxmtExtras: [], nvidiaKeys: false, starRailFrameRate: .unlock120))
            #expect(result.starRailFrameRate == .missing)
            #expect(!runner.invocations.contains { $0.arguments.contains("GraphicsSettings_Model_h1") })
        }
    }
    @Test(arguments: [30, 60, 120]) func switchOffRestoresSixtyOnlyFromOneTwenty(stored: Int) async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PreparationFixture(root: temp.url)
            let runner = FakeProcessRunner { call in
                call.arguments.prefix(2) == [registryEditor, "query"] ? ProcessResult(exitCode: 0,
                    stdout: Data("    GraphicsSettings_Model_h1    REG_BINARY    \(frameRateHex(stored))\n".utf8), stderr: Data()) : preparationSuccess()
            }
            let result = try await fixture.preparer(runner).ensure(prefix: fixture.prefix, wineBinary: fixture.wine,
                request: PreparationRequest(retina: false, steamShim: nil, dxmtExtras: [], nvidiaKeys: false, starRailFrameRate: .restore))
            #expect(result.starRailFrameRate == (stored == 120 ? .applied : .unchanged))
            let writes = runner.invocations.filter { $0.arguments.prefix(2) == [registryEditor, "add"] && $0.arguments.contains("GraphicsSettings_Model_h1") }
            #expect(writes.count == (stored == 120 ? 1 : 0))
            if let write = writes.first { #expect(frameRateFPS(write.arguments) == 60) }
        }
    }
    @Test(arguments: ["6e6f74206a736f6e00", "7b7d00", "GG"]) func malformedValueIsReportedAndUntouched(hex: String) async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PreparationFixture(root: temp.url)
            let runner = FakeProcessRunner { call in
                call.arguments.prefix(2) == [registryEditor, "query"] ? ProcessResult(exitCode: 0,
                    stdout: Data("    GraphicsSettings_Model_h1    REG_BINARY    \(hex)\n".utf8), stderr: Data()) : preparationSuccess()
            }
            let result = try await fixture.preparer(runner).ensure(prefix: fixture.prefix, wineBinary: fixture.wine,
                request: PreparationRequest(retina: false, steamShim: nil, dxmtExtras: [], nvidiaKeys: false, starRailFrameRate: .unlock120))
            #expect(result.starRailFrameRate == .unreadable)
            #expect(!runner.invocations.contains { $0.arguments.prefix(2) == [registryEditor, "add"] && $0.arguments.contains("GraphicsSettings_Model_h1") })
            #expect(runner.invocations.last?.arguments == ["-w"])
        }
    }
    @Test(arguments: ["6e6f74206a736f6e00", "7b7d00", "GG", "writeFailure"], [false, true])
    func mixedFrameRateFailureTakesPrecedence(failure: String, failedValueFirst: Bool) async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PreparationFixture(root: temp.url)
            let key = "HKCU\\Software\\Cognosphere\\Star Rail"
            let good = "    GraphicsSettings_Model_h1    REG_BINARY    \(frameRateHex(60))\n"
            let bad = "    GraphicsSettings_Model_h2    REG_BINARY    \(failure == "writeFailure" ? frameRateHex(60) : failure)\n"
            let runner = FakeProcessRunner { call in
                if call.arguments.prefix(2) == [registryEditor, "query"] {
                    return ProcessResult(exitCode: 0, stdout: Data((failedValueFirst ? bad + good : good + bad).utf8), stderr: Data())
                }
                if failure == "writeFailure", call.arguments.contains("GraphicsSettings_Model_h2") {
                    return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("reg: Access is denied".utf8))
                }
                return preparationSuccess()
            }
            let result = try await fixture.preparer(runner).ensure(prefix: fixture.prefix, wineBinary: fixture.wine,
                request: PreparationRequest(retina: false, steamShim: nil, dxmtExtras: [], nvidiaKeys: false, starRailFrameRate: .unlock120))
            #expect(result.starRailFrameRate == .unreadable)
            let writes = runner.invocations.filter { $0.arguments.prefix(3) == [registryEditor, "add", key] }
            let goodWrite = try #require(writes.first { $0.arguments.contains("GraphicsSettings_Model_h1") })
            #expect(frameRateFPS(goodWrite.arguments) == 120)
            #expect(writes.count == (failure == "writeFailure" ? 2 : 1))
            #expect(runner.invocations.last?.arguments == ["-w"])
            #expect(try fixture.revision() == LaunchPreparation.provisioningRevision)
        }
    }
    @Test func frameRateRewriteRunsPerLaunchAndIsIdempotent() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PreparationFixture(root: temp.url), stored = Mutex(60)
            let runner = FakeProcessRunner { call in
                if call.arguments.prefix(2) == [registryEditor, "query"] {
                    return ProcessResult(exitCode: 0, stdout: Data("    GraphicsSettings_Model_h1    REG_BINARY    \(frameRateHex(stored.withLock { $0 }))\n".utf8), stderr: Data())
                }
                if let fps = frameRateFPS(call.arguments) { stored.withLock { $0 = fps } }
                return preparationSuccess()
            }
            let request = PreparationRequest(retina: false, steamShim: nil, dxmtExtras: [], nvidiaKeys: false, starRailFrameRate: .unlock120)
            #expect(try await fixture.preparer(runner).ensure(prefix: fixture.prefix, wineBinary: fixture.wine, request: request).starRailFrameRate == .applied)
            #expect(try await fixture.preparer(runner).ensure(prefix: fixture.prefix, wineBinary: fixture.wine, request: request).starRailFrameRate == .unchanged)
            #expect(runner.invocations.filter { $0.arguments.prefix(2) == [registryEditor, "query"] }.count == 2)
            #expect(runner.invocations.filter { $0.arguments.contains("GraphicsSettings_Model_h1") }.count == 1)
        }
    }
    @Test(arguments: ["missing", "denied", "queryFailure", "writeFailure"])
    func frameRateFailureNeverBlocksPreparation(scenario: String) async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PreparationFixture(root: temp.url)
            let runner = FakeProcessRunner { call in
                if call.arguments.prefix(2) == [registryEditor, "query"] {
                    if scenario == "queryFailure" { throw LauncherError.io("injected query failure") }
                    if scenario == "missing" { return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("reg: The system was unable to find the specified registry key or value".utf8)) }
                    if scenario == "denied" { return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("reg: Access is denied".utf8)) }
                    return ProcessResult(exitCode: 0, stdout: Data("    GraphicsSettings_Model_h1    REG_BINARY    \(frameRateHex(60))\n".utf8), stderr: Data())
                }
                if scenario == "writeFailure", call.arguments.contains("GraphicsSettings_Model_h1") {
                    return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("reg: Access is denied".utf8))
                }
                return preparationSuccess()
            }
            let outcome = try await fixture.preparer(runner).ensure(prefix: fixture.prefix, wineBinary: fixture.wine,
                request: PreparationRequest(retina: false, steamShim: nil, dxmtExtras: [], nvidiaKeys: false, starRailFrameRate: .unlock120))
            #expect(outcome.starRailFrameRate == (scenario == "missing" ? .missing : .unreadable))
            #expect(runner.invocations.last?.arguments == ["-w"])
        }
    }
    @Test func cancelledFrameRateQueryStillCancelsPreparation() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PreparationFixture(root: temp.url)
            let runner = FakeProcessRunner { call in
                if call.arguments.prefix(2) == [registryEditor, "query"] { throw LauncherError.cancelled }
                return preparationSuccess()
            }
            await #expect(throws: LauncherError.cancelled) {
                try await fixture.preparer(runner).ensure(prefix: fixture.prefix, wineBinary: fixture.wine,
                    request: PreparationRequest(retina: false, steamShim: nil, dxmtExtras: [], nvidiaKeys: false, starRailFrameRate: .unlock120))
            }
            #expect(runner.invocations.last?.arguments.prefix(2) == [registryEditor, "query"])
        }
    }
    @Test(arguments: [Region.global, .mainlandChina]) func savedWebViewRenderMethodIsClearedEveryLaunch(region: Region) async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PreparationFixture(root: temp.url)
            let key = region == .global ? "HKCU\\Software\\miHoYo\\ZenlessZoneZero" : "HKCU\\Software\\miHoYo\\绝区零"
            let listing = """
                HKEY_CURRENT_USER\\Software\\miHoYo\\???
                    MIHOYOSDK_WEBVIEW_RENDER_METHOD_h1573598267    REG_DWORD    0x1
                    HOYO_WEBVIEW_RENDER_METHOD_ABTEST_h12345    REG_DWORD    0x2
                    HOYO_WEBVIEW_RENDER_METHOD_ABTEST_h12345    REG_DWORD    0x2
                    HOYO_WEBVIEW_RENDER_METHOD_ABTEST_    REG_DWORD    0x2
                    Screenmanager Resolution Width_h182942802    REG_DWORD    0x780
                    MIHOYOSDK_WEBVIEW_RENDER_METHOD_h1573598267x    REG_DWORD    0x1

                """
            let runner = FakeProcessRunner { call in
                if call.arguments.prefix(2) == [registryEditor, "query"] {
                    #expect(call.arguments == [registryEditor, "query", key])
                    return ProcessResult(exitCode: 0, stdout: Data(listing.utf8), stderr: Data())
                }
                return preparationSuccess()
            }
            let request = PreparationRequest(retina: false, steamShim: nil, dxmtExtras: [], nvidiaKeys: false, webViewRenderReset: region)
            for _ in 0..<2 {
                _ = try await fixture.preparer(runner).ensure(prefix: fixture.prefix, wineBinary: fixture.wine, request: request)
            }
            let deletes = runner.invocations.filter { $0.arguments.prefix(3) == [registryEditor, "delete", key] }.map(\.arguments)
            let once = [[registryEditor, "delete", key, "/v", "MIHOYOSDK_WEBVIEW_RENDER_METHOD_h1573598267", "/f"],
                [registryEditor, "delete", key, "/v", "HOYO_WEBVIEW_RENDER_METHOD_ABTEST_h12345", "/f"]]
            #expect(deletes == once + once)
            #expect(runner.invocations.last?.arguments == ["-w"])
        }
    }
    @Test(arguments: ["missing", "queryFailure", "deleteFailure"]) func webViewResetNeverBlocksTheLaunch(scenario: String) async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PreparationFixture(root: temp.url)
            let runner = FakeProcessRunner { call in
                if call.arguments.prefix(2) == [registryEditor, "query"] {
                    switch scenario {
                    case "missing": return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("reg: Unable to find the specified registry key\n".utf8))
                    case "queryFailure": throw LauncherError.io("query failed")
                    default: return ProcessResult(exitCode: 0, stdout: Data("    MIHOYOSDK_WEBVIEW_RENDER_METHOD_h1573598267    REG_DWORD    0x1\n".utf8), stderr: Data())
                    }
                }
                if call.arguments.prefix(2) == [registryEditor, "delete"], call.arguments.contains("/v"), call.arguments.contains("MIHOYOSDK_WEBVIEW_RENDER_METHOD_h1573598267") {
                    return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("access denied".utf8))
                }
                return preparationSuccess()
            }
            _ = try await fixture.preparer(runner).ensure(prefix: fixture.prefix, wineBinary: fixture.wine,
                request: PreparationRequest(retina: false, steamShim: nil, dxmtExtras: [], nvidiaKeys: false, webViewRenderReset: .mainlandChina))
            #expect(runner.invocations.last?.arguments == ["-w"])
            #expect(try fixture.revision() == LaunchPreparation.provisioningRevision)
        }
    }
    @Test func cancelledWebViewQueryStillCancelsPreparation() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PreparationFixture(root: temp.url)
            let runner = FakeProcessRunner { call in
                if call.arguments.prefix(2) == [registryEditor, "query"] { throw LauncherError.cancelled }
                return preparationSuccess()
            }
            await #expect(throws: LauncherError.cancelled) {
                try await fixture.preparer(runner).ensure(prefix: fixture.prefix, wineBinary: fixture.wine,
                    request: PreparationRequest(retina: false, steamShim: nil, dxmtExtras: [], nvidiaKeys: false, webViewRenderReset: .global))
            }
        }
    }
    @Test func unrequestedRegistryWorkaroundsAreSkipped() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PreparationFixture(root: temp.url), runner = FakeProcessRunner()
            _ = try await fixture.preparer(runner).ensure(prefix: fixture.prefix, wineBinary: fixture.wine,
                request: PreparationRequest(retina: false, steamShim: nil, dxmtExtras: [], nvidiaKeys: false))
            #expect(!runner.invocations.contains { $0.arguments.contains { $0.contains("miHoYo") } })
            #expect(!runner.invocations.contains { $0.arguments.contains(wpfKey) })
        }
    }

    @Test(arguments: [String?.none, "REG_DWORD    0x0", "REG_SZ    1", "REG_DWORD    0x00000001"])
    func wpfSoftwareRenderingWritesOnlyMissingOrDifferentValues(initialValue: String?) async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PreparationFixture(root: temp.url)
            let stored = Mutex(initialValue)
            let query = [registryEditor, "query", wpfKey, "/v", "DisableHWAcceleration"]
            let write = [registryEditor, "add", wpfKey, "/v", "DisableHWAcceleration", "/t", "REG_DWORD", "/d", "1", "/f"]
            let runner = FakeProcessRunner { call in
                if call.arguments == query {
                    guard let value = stored.withLock({ $0 }) else {
                        return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("reg: Unable to find the specified registry key\r\n".utf8))
                    }
                    let listing = "\r\nHKEY_CURRENT_USER\\Software\\Microsoft\\Avalon.Graphics\r\n    disablehwacceleration    \(value)\r\n\r\n"
                    return ProcessResult(exitCode: 0, stdout: Data(listing.utf8), stderr: Data())
                }
                if call.arguments == write { stored.withLock { $0 = "REG_DWORD    0x1" } }
                return preparationSuccess()
            }
            let request = PreparationRequest(retina: false, steamShim: nil, dxmtExtras: [], nvidiaKeys: false, wpfSoftwareRendering: true)
            for _ in 0..<2 {
                let result = try await fixture.preparer(runner).ensure(prefix: fixture.prefix, wineBinary: fixture.wine, request: request)
                #expect(!result.wpfSoftwareRenderingFailed)
                #expect(runner.invocations.last?.arguments == ["-w"])
            }
            let calls = runner.invocations.filter { $0.arguments.contains(wpfKey) }
            let expected = initialValue == "REG_DWORD    0x00000001" ? [query, query] : [query, write, query]
            #expect(calls.map(\.arguments) == expected)
            #expect(calls.allSatisfy { $0.environment["WINEPREFIX"] == fixture.prefix.path })
        }
    }

    @Test(arguments: ["queryDenied", "writeDenied", "writeThrows"])
    func wpfRegistryFailureNeverBlocksPreparation(scenario: String) async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PreparationFixture(root: temp.url)
            let runner = FakeProcessRunner { call in
                guard call.arguments.contains(wpfKey) else { return preparationSuccess() }
                if call.arguments.prefix(2) == [registryEditor, "query"], scenario != "queryDenied" {
                    return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("reg: Unable to find the specified registry value".utf8))
                }
                if scenario == "writeThrows" { throw LauncherError.io("write failed") }
                return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("reg: Access is denied".utf8))
            }
            let request = PreparationRequest(retina: false, steamShim: nil, dxmtExtras: [], nvidiaKeys: false, wpfSoftwareRendering: true)
            let result = try await fixture.preparer(runner).ensure(prefix: fixture.prefix, wineBinary: fixture.wine, request: request)
            #expect(result.wpfSoftwareRenderingFailed)
            let writes = runner.invocations.filter { $0.arguments.prefix(3) == [registryEditor, "add", wpfKey] }
            #expect(writes.count == (scenario == "queryDenied" ? 0 : 1))
            #expect(runner.invocations.last?.arguments == ["-w"])
            #expect(try fixture.revision() == LaunchPreparation.provisioningRevision)
        }
    }

    @Test(arguments: ["query", "add"]) func cancelledWPFRegistryCommandStillCancelsPreparation(command: String) async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PreparationFixture(root: temp.url)
            let runner = FakeProcessRunner { call in
                guard call.arguments.contains(wpfKey) else { return preparationSuccess() }
                if call.arguments.prefix(2) == [registryEditor, command] { throw LauncherError.cancelled }
                return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("reg: Unable to find the specified registry value".utf8))
            }
            let request = PreparationRequest(retina: false, steamShim: nil, dxmtExtras: [], nvidiaKeys: false, wpfSoftwareRendering: true)
            await #expect(throws: LauncherError.cancelled) {
                try await fixture.preparer(runner).ensure(prefix: fixture.prefix, wineBinary: fixture.wine, request: request)
            }
            #expect(runner.invocations.last?.arguments.prefix(3) == [registryEditor, command, wpfKey])
            #expect(try fixture.revision() == nil)
        }
    }

    @Test(arguments: [false, true]) func crypt32RegistryPolicyIsScopedAndUsesPersistenceBarrier(enabled: Bool) async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PreparationFixture(root: temp.url)
            let runner = FakeProcessRunner()
            let request = PreparationRequest(retina: false, steamShim: nil, dxmtExtras: [], nvidiaKeys: false, crypt32Native: enabled)
            try await fixture.preparer(runner).ensure(prefix: fixture.prefix, wineBinary: fixture.wine, request: request)
            let arguments = runner.invocations.map(\.arguments)
            let override = [registryEditor, "add", "HKCU\\Software\\Wine\\DllOverrides", "/v", "crypt32", "/t", "REG_SZ", "/d", "native,builtin", "/f"]
            #expect(arguments.contains(override) == enabled)
            #expect(arguments.last == ["-w"])
        }
    }

    @Test(arguments: ["drive_c", "drive_c/users", "drive_c/users/player"], [false, true])
    func unsafeProfileAncestorsFailBeforeWine(ancestor: String, symlink: Bool) async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), outside = try TempDir(), fixture = try await PreparationFixture(root: temp.url)
            let target = try ContainedFileSystem(root: outside.url)
            try target.writeAtomically(Data("untouched".utf8), to: SafeRelativePath("sentinel"))
            let path = try SafeRelativePath("Prefixes/genshin-dxmt/\(ancestor)")
            try fixture.fs.removeItem(at: path)
            if symlink { try fixture.fs.createSymbolicLink(at: path, target: outside.url.path) }
            else { try fixture.fs.writeAtomically(Data("unexpected file".utf8), to: path) }
            let runner = FakeProcessRunner()
            await #expect(throws: LauncherError.self) {
                try await fixture.preparer(runner).ensure(prefix: fixture.prefix, wineBinary: fixture.wine, request: fixture.request())
            }
            #expect(runner.invocations.isEmpty)
            #expect(try fixture.revision() == nil)
            #expect(try fixture.fs.itemType(at: path, allowingLeafSymlink: true) == (symlink ? .other : .regularFile))
            #expect(try target.readFile(at: SafeRelativePath("sentinel"), maxBytes: 100) == Data("untouched".utf8))
        }
    }

    @Test(arguments: [false, true]) func occupiedOrUncertainPrefixIsBusy(incomplete: Bool) async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PreparationFixture(root: temp.url)
            let runner = FakeProcessRunner()
            let inspector = ShellFolderInspector(prefix: fixture.prefix, incomplete: incomplete)
            let preparer = LaunchPreparation(paths: fixture.paths, runner: runner, fileOps: SystemFileOps(), inspector: inspector,
                fontSourceDirectory: fixture.fontSourceDirectory)
            do {
                try await preparer.ensure(prefix: fixture.prefix, wineBinary: fixture.wine, request: fixture.request())
                Issue.record("Occupied or uncertain prefix was accepted")
            } catch LauncherError.busy { } catch { throw error }
            #expect(runner.invocations.isEmpty)
            #expect(try fixture.revision() == nil)
        }
    }

    @Test func directorySwappedBeforeUnlinkIsNeverRemoved() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), home = try TempDir(), fixture = try await PreparationFixture(root: temp.url)
            let desktop = try SafeRelativePath("Prefixes/genshin-dxmt/drive_c/users/player/Desktop")
            try fixture.fs.createSymbolicLink(at: desktop, target: home.url.path)
            let runner = FakeProcessRunner()
            let preparer = fixture.preparer(runner, fileOps: ShellFolderDirectorySwap())
            await #expect(throws: LauncherError.self) {
                try await preparer.ensure(prefix: fixture.prefix, wineBinary: fixture.wine, request: fixture.request())
            }
            #expect(try fixture.fs.readFile(at: SafeRelativePath("\(desktop)/sentinel"), maxBytes: 100) == Data("keep directory".utf8))
            #expect(runner.invocations.isEmpty)
            #expect(try fixture.revision() == nil)
        }
    }

    @Test func revisionOneMigratesAndEveryRunRepairsShellFolders() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), home = try TempDir(), fixture = try await PreparationFixture(root: temp.url)
            var marker = try fixture.marker(); marker["provisioningRevision"] = 1
            try fixture.fs.writeAtomically(JSONSerialization.data(withJSONObject: marker), to: SafeRelativePath("Prefixes/genshin-dxmt/.macgacha-prefix.json"))
            let folder = try SafeRelativePath("Prefixes/genshin-dxmt/drive_c/users/player/Desktop")
            try fixture.fs.createSymbolicLink(at: folder, target: home.url.path)
            let runner = FakeProcessRunner()
            try await fixture.preparer(runner).ensure(prefix: fixture.prefix, wineBinary: fixture.wine, request: fixture.request())
            #expect(LaunchPreparation.provisioningRevision == 4)
            #expect(try fixture.revision() == LaunchPreparation.provisioningRevision)
            #expect(try fixture.fs.itemType(at: folder) == .directory)
            #expect(runner.invocations.contains { $0.arguments == [registryEditor, "add", "HKCU\\Software\\Wine\\DllOverrides", "/v", "winemenubuilder.exe", "/t", "REG_SZ", "/d", "", "/f"] })
            for (value, name) in PrefixShellFolders.registryValues {
                #expect(runner.invocations.contains { $0.arguments == [registryEditor, "add", "HKCU\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\User Shell Folders", "/v", value, "/t", "REG_EXPAND_SZ", "/d", "%USERPROFILE%\\" + name, "/f"] })
            }
            // A later Wine-created profile/link is repaired even at current revision.
            let later = try SafeRelativePath("Prefixes/genshin-dxmt/drive_c/users/another/Desktop")
            try fixture.fs.createSymbolicLink(at: later, target: home.url.path)
            let second = FakeProcessRunner()
            try await fixture.preparer(second).ensure(prefix: fixture.prefix, wineBinary: fixture.wine, request: fixture.request())
            #expect(try fixture.fs.itemType(at: later) == .directory)
            #expect(second.invocations.count == 2)
        }
    }

    @Test func disabledSessionLogsStillPublishPrefixMarker() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PreparationFixture(root: temp.url)
            try GlobalLaunchSettingsStore(paths: fixture.paths).save(GlobalLaunchSettings(sessionLogsEnabled: false))
            try await fixture.preparer(FakeProcessRunner()).ensure(prefix: fixture.prefix, wineBinary: fixture.wine,
                request: fixture.request())
            #expect(try fixture.revision() == LaunchPreparation.provisioningRevision)
            #expect(try !GlobalLaunchSettingsStore(paths: fixture.paths).load().sessionLogsEnabled)
        }
    }

    @Test(arguments: [["system.reg", "user.reg", "userdef.reg"], ["user.reg"], []])
    func registryWaitAndSyncPrecedeMarker(registryFiles: [String]) async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PreparationFixture(root: temp.url)
            let audit = PreparationPersistenceAudit()
            let runner = FakeProcessRunner { call in
                #expect(try fixture.revision() == nil)
                if call.executable.lastPathComponent == "wineserver" {
                    #expect(call.executable == fixture.wine.deletingLastPathComponent().appendingPathComponent("wineserver"))
                    #expect(call.arguments == ["-w"])
                    #expect(call.environment["WINEPREFIX"] == fixture.prefix.path)
                    #expect(call.environment["WINEDEBUG"] == "-all")
                    audit.record("wineserver -w")
                    // Registry files appear when the server saves on exit.
                    for name in registryFiles {
                        try fixture.fs.writeAtomically(Data(name.utf8), to: SafeRelativePath("Prefixes/genshin-dxmt/\(name)"))
                    }
                    audit.record("wineserver exited")
                } else { audit.record("registry " + call.arguments.joined(separator: " ")) }
                return preparationSuccess()
            }
            let preparer = fixture.preparer(runner, fileOps: audit)
            try await preparer.ensure(prefix: fixture.prefix, wineBinary: fixture.wine,
                request: PreparationRequest(retina: true, steamShim: nil, dxmtExtras: [], nvidiaKeys: true))
            let commands = runner.invocations.filter { $0.executable == fixture.wine }.map { "registry " + $0.arguments.joined(separator: " ") }
            #expect(commands.count == 14)
            let expected = ["publish arial.ttf", "publish tahoma.ttf"] + commands + ["wineserver -w", "wineserver exited"]
                + registryFiles.map { "fsync " + $0 } + ["write marker", "fullsync marker", "publish marker"]
            #expect(audit.events.filter { $0 != "fsync prefix" } == expected)
            let beforeMarker = audit.events.prefix { $0 != "write marker" }
            #expect(beforeMarker.last == "fsync prefix")
            #expect(try fixture.revision() == LaunchPreparation.provisioningRevision)
        }
    }

    @Test func timedOutRegistryWriteJoinsBeforeRetryingPreparation() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PreparationFixture(root: temp.url)
            let entered = TestEvent(), never = TestEvent(), joined = Mutex(false)
            let runner = FakeProcessRunner { call in
                guard call.arguments.first == registryEditor, call.arguments.contains("RetinaMode") else {
                    return preparationSuccess()
                }
                defer { joined.withLock { $0 = true } }
                entered.signal()
                try await never.wait()
                return preparationSuccess()
            }
            let preparer = LaunchPreparation(paths: fixture.paths, runner: runner, fileOps: SystemFileOps(),
                timeoutWait: { _ in try await entered.wait() }, inspector: IdlePrefixInspector(),
                fontSourceDirectory: fixture.fontSourceDirectory)
            await #expect(throws: LauncherError.io("Process timed out")) {
                try await preparer.ensure(prefix: fixture.prefix, wineBinary: fixture.wine, request: fixture.request())
            }
            #expect(joined.withLock { $0 })
            #expect(try fixture.revision() == nil)
            #expect(!runner.invocations.contains { $0.executable.lastPathComponent == "wineserver" })
            try await fixture.preparer(FakeProcessRunner()).ensure(prefix: fixture.prefix, wineBinary: fixture.wine, request: fixture.request())
            #expect(try fixture.revision() == LaunchPreparation.provisioningRevision)
        }
    }

    @Test func timedOutWineserverWaitCancelsAndJoinsBeforeThrowing() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PreparationFixture(root: temp.url)
            let entered = TestEvent(), never = TestEvent(), cancelled = TestEvent()
            let runner = FakeProcessRunner { call in
                if call.executable.lastPathComponent == "wineserver" {
                    defer { cancelled.signal() }
                    entered.signal(); try await never.wait()
                }
                return preparationSuccess()
            }
            let preparer = LaunchPreparation(paths: fixture.paths, runner: runner, fileOps: SystemFileOps(), timeoutWait: { timeout in
                #expect(timeout == .seconds(60))
                try await entered.wait() // Fire the deadline only once the wait has started.
            }, inspector: IdlePrefixInspector(), fontSourceDirectory: fixture.fontSourceDirectory)
            await #expect(throws: LauncherError.io("Process timed out")) {
                try await preparer.ensure(prefix: fixture.prefix, wineBinary: fixture.wine, request: fixture.request())
            }
            try await cancelled.wait()
            #expect(try fixture.revision() == nil)
            // Cancellation cleanup and the prefix lease finish before returning.
            try await fixture.preparer(FakeProcessRunner()).ensure(prefix: fixture.prefix, wineBinary: fixture.wine, request: fixture.request())
            #expect(try fixture.revision() == LaunchPreparation.provisioningRevision)
        }
    }

    @Test(arguments: ["system.reg", "user.reg", "userdef.reg", "prefix"])
    func registrySyncFailureLeavesRevisionUnset(failedLeaf: String) async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PreparationFixture(root: temp.url)
            let runner = FakeProcessRunner { call in
                if call.executable.lastPathComponent == "wineserver" {
                    for name in ["system.reg", "user.reg", "userdef.reg"] {
                        try fixture.fs.writeAtomically(Data(name.utf8), to: SafeRelativePath("Prefixes/genshin-dxmt/\(name)"))
                    }
                }
                return preparationSuccess()
            }
            let audit = PreparationPersistenceAudit(failedLeaf: failedLeaf)
            let preparer = fixture.preparer(runner, fileOps: audit)
            await #expect(throws: LauncherError.self) {
                try await preparer.ensure(prefix: fixture.prefix, wineBinary: fixture.wine,
                    request: PreparationRequest(retina: false, steamShim: nil, dxmtExtras: [], nvidiaKeys: false))
            }
            #expect(try fixture.revision() == nil)
            #expect(!audit.events.contains("write marker"))
        }
    }

    @Test func retriesBrowserRestoreAfterAnUnpersistedRegistryDeletion() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PreparationFixture(root: temp.url, game: "petit-planet")
            let prefix = try ContainedFileSystem(root: fixture.prefix)
            let native = Mutex(false), deletions = Mutex(0), failSave = Mutex(true)
            let runner = FakeProcessRunner { call in
                if call.arguments == ["-w"], deletions.withLock({ $0 }) == 1, failSave.withLock({ $0 }) {
                    return ProcessResult(exitCode: 7, stdout: Data(), stderr: Data("registry wait failed".utf8))
                }
                guard call.arguments.contains("vulkan-1") else { return preparationSuccess() }
                switch call.arguments[1] {
                case "query":
                    if native.withLock({ $0 }) {
                        return ProcessResult(exitCode: 0, stdout: Data("vulkan-1 REG_SZ native,builtin\r\n".utf8), stderr: Data())
                    }
                    return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("reg: Unable to find the specified registry value".utf8))
                case "add": native.withLock { $0 = true }
                case "delete":
                    native.withLock { $0 = false }
                    deletions.withLock { $0 += 1 }
                default: Issue.record("Unexpected browser command")
                }
                return preparationSuccess()
            }
            _ = try await PetitPlanetBrowser.configure(prefix: prefix, enabled: true, runner: runner,
                binary: fixture.wine, environment: [:])
            let prepare = fixture.preparer(runner)
            let request = PreparationRequest(retina: false, steamShim: nil, dxmtExtras: [], nvidiaKeys: false,
                petitPlanetBrowser: .restore, gameData: .init(gameID: "petit-planet", product: "PetitPlanet",
                    installRoot: temp.url, albumDataDirectory: nil))
            await #expect(throws: LauncherError.self) {
                try await prepare.ensure(prefix: fixture.prefix, wineBinary: fixture.wine, request: request)
            }
            #expect(!native.withLock { $0 })
            // The next Wine process reloads the old user.reg from disk.
            failSave.withLock { $0 = false }
            native.withLock { $0 = true }
            try await prepare.ensure(prefix: fixture.prefix, wineBinary: fixture.wine, request: request)
            #expect(!native.withLock { $0 })
            #expect(deletions.withLock { $0 } == 2)
            let calls = runner.invocations.filter { $0.arguments.contains("vulkan-1") }.count
            try await prepare.ensure(prefix: fixture.prefix, wineBinary: fixture.wine, request: request)
            #expect(runner.invocations.filter { $0.arguments.contains("vulkan-1") }.count == calls)
        }
    }

    @Test func failedWineserverWaitLeavesRevisionUnset() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PreparationFixture(root: temp.url)
            let runner = FakeProcessRunner { call in
                call.executable.lastPathComponent == "wineserver"
                    ? ProcessResult(exitCode: 7, stdout: Data(), stderr: Data("registry wait failed".utf8))
                    : preparationSuccess()
            }
            await #expect(throws: LauncherError.self) {
                try await fixture.preparer(runner).ensure(prefix: fixture.prefix, wineBinary: fixture.wine, request: fixture.request())
            }
            #expect(try fixture.revision() == nil)
        }
    }
    @Test func fullyPreparedPrefixNeverInstallsThirdPartyCertificates() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PreparationFixture(root: temp.url)
            let runner = FakeProcessRunner()
            try await fixture.preparer(runner).ensure(prefix: fixture.prefix, wineBinary: fixture.wine,
                request: PreparationRequest(retina: true, steamShim: fixture.shim, dxmtExtras: ["winemetal.dll", "nvngx.dll"], nvidiaKeys: true))
            #expect(try fixture.revision() == LaunchPreparation.provisioningRevision)
            // Account for every Wine command: a .reg import would conceal its
            // registry keys from the command log, so prohibit imports as well.
            #expect(runner.invocations.count == 15)
            for call in runner.invocations where call.executable == fixture.wine {
                #expect(call.arguments.prefix(2) == [registryEditor, "add"] || call.arguments.prefix(2) == [registryEditor, "delete"])
                let command = call.arguments.joined(separator: " ").uppercased()
                #expect(!command.contains("SYSTEMCERTIFICATES\\ROOT"))
                #expect(!command.contains("SYSTEMCERTIFICATES\\CA"))
                for thumbprint in ["F09065E2D57F005BBD975DDCF9EB63F570764F17", "D5115FFECE7A5DBFB8F1648C4CAE7085EFE676EE"] {
                    #expect(!command.contains(thumbprint))
                }
            }
        }
    }
    @Test func freshPrefixGetsEverything() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PreparationFixture(root: temp.url)
            let runner = FakeProcessRunner()
            try await fixture.preparer(runner).ensure(prefix: fixture.prefix, wineBinary: fixture.wine, request: fixture.request())
            #expect(runner.invocations.first?.arguments.contains("ProxyEnable") == true)
            #expect(runner.invocations.map(\.arguments).contains([registryEditor, "add", "HKCU\\Software\\Microsoft\\Windows\\CurrentVersion\\Internet Settings", "/v", "ProxyEnable", "/t", "REG_DWORD", "/d", "0", "/f"]))
            for value in ["ProxyServer", "ProxyOverride"] {
                #expect(runner.invocations.contains { $0.arguments == [registryEditor, "delete", "HKCU\\Software\\Microsoft\\Windows\\CurrentVersion\\Internet Settings", "/v", value, "/f"] })
            }
            #expect(runner.invocations.contains { $0.arguments == [registryEditor, "add", "HKCU\\Software\\Wine\\Mac Driver", "/v", "RetinaMode", "/t", "REG_SZ", "/d", "n", "/f"] })
            for call in runner.invocations {
                if call.arguments == ["-w"] {
                    #expect(call.executable == fixture.wine.deletingLastPathComponent().appendingPathComponent("wineserver"))
                } else { #expect(call.executable == fixture.wine) }
                #expect(call.environment["WINEPREFIX"] == fixture.prefix.path)
                #expect(call.environment["WINEDEBUG"] == "-all")
            }
            for (source, destination) in PreparationFixture.shimDestinations {
                #expect(try fixture.fs.readFile(at: SafeRelativePath("Prefixes/genshin-dxmt/drive_c/windows/\(destination)"), maxBytes: 100) == Data(source.utf8))
            }
            #expect(try fixture.revision() == LaunchPreparation.provisioningRevision)
        }
    }

    @Test func existingM1PrefixUpgrades() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PreparationFixture(root: temp.url)
            var before = try fixture.marker()
            for key in ["state", "game", "bundleID", "runtimeDigest"] { before.removeValue(forKey: key) }
            try fixture.fs.writeAtomically(JSONSerialization.data(withJSONObject: before), to: SafeRelativePath("Prefixes/genshin-dxmt/.macgacha-prefix.json"))
            #expect(before["provisioningRevision"] == nil)
            let runner = FakeProcessRunner()
            try await fixture.preparer(runner).ensure(prefix: fixture.prefix, wineBinary: fixture.wine, request: fixture.request())
            #expect(!runner.invocations.contains { $0.arguments.contains("wineboot") })
            #expect(try fixture.marker()["createdAt"] as? String == before["createdAt"] as? String)
            #expect(try fixture.revision() == LaunchPreparation.provisioningRevision)
            // PrefixManager still accepts the updated schema-1 marker.
            let prefixRunner = FakeProcessRunner()
            _ = try await PrefixManager(paths: fixture.paths, runner: prefixRunner, inspector: IdlePrefixInspector()).createPrefix(game: "genshin", backend: .dxmt, wineBinary: fixture.wine)
            #expect(prefixRunner.invocations.isEmpty)
            #expect(try fixture.revision() == LaunchPreparation.provisioningRevision)
        }
    }

    @Test func secondRunOnlyAppliesPerLaunchState() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PreparationFixture(root: temp.url)
            try await fixture.preparer(FakeProcessRunner()).ensure(prefix: fixture.prefix, wineBinary: fixture.wine, request: fixture.request())
            let runner = FakeProcessRunner()
            try await fixture.preparer(runner).ensure(prefix: fixture.prefix, wineBinary: fixture.wine, request: fixture.request(retina: true))
            #expect(runner.invocations.count == 2)
            #expect(runner.invocations[0].arguments.suffix(3) == ["/d", "y", "/f"])
            #expect(runner.invocations[1].arguments == ["-w"])
            #expect(try fixture.revision() == LaunchPreparation.provisioningRevision)
        }
    }

    @Test(arguments: ["ProxyEnable", "ProxyServer", "ProxyOverride", "RetinaMode", "FullPath"])
    func interruptedRunCompletesNextTime(failure: String) async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PreparationFixture(root: temp.url)
            let runner = FakeProcessRunner { call in
                call.arguments.contains(failure) ? ProcessResult(exitCode: 9, stdout: Data(), stderr: Data("Access denied".utf8)) : preparationSuccess()
            }
            await #expect(throws: LauncherError.self) {
                try await fixture.preparer(runner).ensure(prefix: fixture.prefix, wineBinary: fixture.wine, request: fixture.request(nvidia: true))
            }
            #expect(try fixture.revision() == nil)
            let retry = FakeProcessRunner()
            try await fixture.preparer(retry).ensure(prefix: fixture.prefix, wineBinary: fixture.wine, request: fixture.request(nvidia: true))
            #expect(retry.invocations.first?.arguments.contains("ProxyEnable") == true)
            #expect(try fixture.revision() == LaunchPreparation.provisioningRevision)
        }
    }

    @Test func absentProxyValuesAreSuccessfulDeletes() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PreparationFixture(root: temp.url)
            let runner = FakeProcessRunner { call in
                call.arguments.prefix(2) == [registryEditor, "delete"] ? ProcessResult(exitCode: 1, stdout: Data("reg: Unable to find the specified registry value\n".utf8), stderr: Data()) : preparationSuccess()
            }
            try await fixture.preparer(runner).ensure(prefix: fixture.prefix, wineBinary: fixture.wine, request: fixture.request())
            #expect(try fixture.revision() == LaunchPreparation.provisioningRevision)
        }
    }

    @Test func registryDeleteAccessDeniedIsFailure() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PreparationFixture(root: temp.url)
            let runner = FakeProcessRunner { call in
                call.arguments.prefix(2) == [registryEditor, "delete"] ? ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("reg: Access is denied".utf8)) : preparationSuccess()
            }
            await #expect(throws: LauncherError.self) {
                try await fixture.preparer(runner).ensure(prefix: fixture.prefix, wineBinary: fixture.wine, request: fixture.request())
            }
            #expect(try fixture.revision() == nil)
        }
    }

    @Test(arguments: ["steam64.exe", "winemetal.dll"])
    func missingRequiredCopyNeverPublishesRevision(name: String) async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PreparationFixture(root: temp.url)
            let source = name == "steam64.exe" ? "Runtimes/shim/\(name)" : "Runtimes/bundle/lib/wine/x86_64-windows/\(name)"
            try fixture.fs.removeFile(at: SafeRelativePath(source))
            await #expect(throws: LauncherError.self) {
                try await fixture.preparer(FakeProcessRunner()).ensure(prefix: fixture.prefix, wineBinary: fixture.wine,
                    request: PreparationRequest(retina: false, steamShim: fixture.shim, dxmtExtras: ["winemetal.dll"], nvidiaKeys: false))
            }
            #expect(try fixture.revision() == nil)
        }
    }

    @Test func nvidiaKeysAndDXMTExtrasMatchYaagl() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PreparationFixture(root: temp.url)
            let runner = FakeProcessRunner()
            let request = PreparationRequest(retina: false, steamShim: nil, dxmtExtras: ["winemetal.dll", "nvngx.dll"], nvidiaKeys: true)
            try await fixture.preparer(runner).ensure(prefix: fixture.prefix, wineBinary: fixture.wine, request: request)
            for key in ["HKLM\\SOFTWARE\\NVIDIA Corporation\\Global", "HKLM\\SYSTEM\\ControlSet001\\Services\\nvlddmkm"] {
                #expect(runner.invocations.contains { $0.arguments == [registryEditor, "add", key, "/v", "{41FCC608-8496-4DEF-B43E-7D9BD675A6FF}", "/t", "REG_BINARY", "/d", "1", "/f"] })
            }
            #expect(runner.invocations.contains { $0.arguments == [registryEditor, "add", "HKLM\\SOFTWARE\\NVIDIA Corporation\\Global\\NGXCore", "/v", "FullPath", "/t", "REG_SZ", "/d", "C:\\Windows\\System32", "/f"] })
            for name in request.dxmtExtras {
                #expect(try fixture.fs.readFile(at: SafeRelativePath("Prefixes/genshin-dxmt/drive_c/windows/system32/\(name)"), maxBytes: 100) == Data(name.utf8))
            }
        }
    }

    @Test func runtimeTreeUntouched() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PreparationFixture(root: temp.url)
            let before = try preparationTreeDigest(fixture.fs, at: SafeRelativePath("Runtimes/bundle"))
            try await fixture.preparer(FakeProcessRunner()).ensure(prefix: fixture.prefix, wineBinary: fixture.wine,
                request: PreparationRequest(retina: true, steamShim: fixture.shim, dxmtExtras: ["winemetal.dll", "nvngx.dll"], nvidiaKeys: true))
            #expect(try preparationTreeDigest(fixture.fs, at: SafeRelativePath("Runtimes/bundle")) == before)
        }
    }

    @Test(arguments: ["../escape.dll", "/tmp/escape.dll", "other/escape.dll"])
    func unsafeExtrasAreRejected(name: String) async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PreparationFixture(root: temp.url)
            await #expect(throws: LauncherError.self) {
                try await fixture.preparer(FakeProcessRunner()).ensure(prefix: fixture.prefix, wineBinary: fixture.wine,
                    request: PreparationRequest(retina: false, steamShim: nil, dxmtExtras: [name], nvidiaKeys: false))
            }
            #expect(try fixture.revision() == nil)
        }
    }

    @Test func symlinkDestinationIsRejectedWithoutTouchingTarget() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PreparationFixture(root: temp.url)
            try fixture.fs.writeAtomically(Data("untouched".utf8), to: SafeRelativePath("outside"))
            try fixture.fs.createSymbolicLink(at: SafeRelativePath("Prefixes/genshin-dxmt/drive_c/windows/system32/steam.exe"), target: "../../../../../outside")
            await #expect(throws: LauncherError.self) {
                try await fixture.preparer(FakeProcessRunner()).ensure(prefix: fixture.prefix, wineBinary: fixture.wine, request: fixture.request())
            }
            #expect(try fixture.fs.readFile(at: SafeRelativePath("outside"), maxBytes: 100) == Data("untouched".utf8))
            #expect(try fixture.revision() == nil)
        }
    }

    @Test func steamExeOnlyComponentIsSupported() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PreparationFixture(root: temp.url)
            for name in ["lsteamclient64.dll", "lsteamclient32.dll"] { try fixture.fs.removeFile(at: SafeRelativePath("Runtimes/shim/\(name)")) }
            try await fixture.preparer(FakeProcessRunner()).ensure(prefix: fixture.prefix, wineBinary: fixture.wine, request: fixture.request())
            #expect(try fixture.revision() == LaunchPreparation.provisioningRevision)
            #expect(try fixture.fs.size(at: SafeRelativePath("Prefixes/genshin-dxmt/drive_c/windows/system32/steam.exe")) != nil)
        }
    }

    @Test func cancelledPreparationLeavesRevisionUnset() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PreparationFixture(root: temp.url)
            let entered = TestEvent(), release = TestEvent()
            let runner = FakeProcessRunner { _ in entered.signal(); try await release.wait(); return preparationSuccess() }
            let worker = Task { try await fixture.preparer(runner).ensure(prefix: fixture.prefix, wineBinary: fixture.wine, request: fixture.request()) }
            try await entered.wait(); worker.cancel()
            await #expect(throws: LauncherError.cancelled) { try await worker.value }
            #expect(try fixture.revision() == nil)
            try await fixture.preparer(FakeProcessRunner()).ensure(prefix: fixture.prefix, wineBinary: fixture.wine, request: fixture.request())
            #expect(try fixture.revision() == LaunchPreparation.provisioningRevision)
        }
    }
}

extension LaunchPreparationTests {
    @Test func transferImportsPlannedValuesOnceAndWritesMarker() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await GameDataPreparationFixture(root: temp.url)
            let original = try fixture.writeRegistry()
            let source = try fixture.writeSource()
            let imports = Mutex([String]())
            let audit = PreparationPersistenceAudit()
            let runner = FakeProcessRunner { call in
                if let file = try fixture.importText(call) { imports.withLock { $0.append(file) } }
                if call.arguments == ["-w"], imports.withLock({ !$0.isEmpty }), !audit.events.contains("game data flushed") {
                    try fixture.writeRegistry("[software\\\\MIHOYO\\\\genshin impact]\n\"sEtTiNg\"=dword:00000001")
                    audit.record("game data flushed")
                }
                return preparationSuccess()
            }
            let log = EventLog(directory: fixture.base.paths.logs)
            let outcome = try await fixture.prepare(runner, log: log, fileOps: audit)
            #expect(outcome.gameData == .done(values: 1, album: 0))
            let eventsAtPublication = audit.events.drop(while: { $0 != "game data flushed" }).prefix(4)
            #expect(Array(eventsAtPublication) == ["game data flushed", "fsync user.reg", "fsync prefix", "publish game data marker"])
            let commands = runner.invocations
            #expect(commands.first?.executable == fixture.base.wine.deletingLastPathComponent().appendingPathComponent("wineserver"))
            #expect(commands.first?.arguments == ["-w"])
            #expect(commands.dropFirst().first?.executable == fixture.base.wine)
            #expect(commands.dropFirst().first?.environment["WINEPREFIX"] == fixture.base.prefix.path)
            #expect(commands.dropFirst().first?.arguments.last?.hasPrefix(#"C:\windows\temp\macgacha-game-data-"#) == true)
            #expect(commands.last?.arguments == ["-w"])
            let file = try #require(imports.withLock { $0.first })
            #expect(file.contains(#"[HKEY_CURRENT_USER\Software\miHoYo\Genshin Impact]"#))
            #expect(file.contains(#""Setting"=dword:00000001"#))
            #expect(try fixture.marker()["revision"] as? Int == 1)
            #expect(try fixture.marker()["outcome"] as? String == "done")
            #expect(try fixture.marker()["sources"] as? [String] == ["genshin-d3dmetal-older"])
            let date = try #require(try fixture.marker()["date"] as? String)
            #expect(ISO8601DateFormatter().date(from: date) != nil)
            let backups = try fixture.backups()
            #expect(backups.count == 1)
            let backup = try #require(backups.first)
            #expect(backup.components.last?.wholeMatch(of: /user-[0-9]{8}T[0-9]{6}(\.[0-9]+)?Z\.reg/) != nil)
            #expect(try fixture.fs.readFile(at: backup, maxBytes: 4096) == original)
            #expect(try fixture.base.fs.readFile(at: fixture.sourcePath(), maxBytes: 4096) == source)
            #expect(try fixture.fs.contentsOfDirectory(at: fixture.temporaryDirectory).isEmpty)
            await log.flush()
            let bytes = try fixture.base.fs.readFile(at: SafeRelativePath("Logs/macgacha.log"), maxBytes: 4096)
            let events = try bytes.split(separator: 10).map { try JSONDecoder().decode(EventLog.Record.self, from: Data($0)) }
            #expect(events.filter { $0.category == "gameData" }.map(\.metadata) ==
                [["outcome": "done", "sources": "1", "values": "1", "albumEntries": "0"]])
            #expect(!String(decoding: bytes, as: UTF8.self).contains("genshin-d3dmetal-older"))
        }
    }

    @Test func secondLaunchDoesNotImportAgain() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await GameDataPreparationFixture(root: temp.url)
            try fixture.writeRegistry()
            try fixture.writeSource()
            #expect(try await fixture.prepare(fixture.runnerPersisting()).gameData == .done(values: 1, album: 0))
            let second = FakeProcessRunner()
            #expect(try await fixture.prepare(second).gameData == .skipped)
            #expect(second.invocations.map(\.arguments).filter { $0 == ["-w"] }.count == 1)
            #expect(!second.invocations.contains { $0.arguments.starts(with: [registryEditor, "import"]) })
            #expect(try fixture.backups().count == 1)
        }
    }

    @Test(arguments: [false, true]) func noSourceWritesNoSourceMarker(unrelatedEdition: Bool) async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await GameDataPreparationFixture(root: temp.url,
                game: unrelatedEdition ? "petit-planet" : "genshin")
            try fixture.writeRegistry()
            if unrelatedEdition {
                try fixture.writeSource(name: "petit-planet-cn-d3dmetal-older")
            }
            let runner = FakeProcessRunner()
            #expect(try await fixture.prepare(runner).gameData == .noSource)
            #expect(!runner.invocations.contains { $0.arguments.starts(with: [registryEditor, "import"]) })
            #expect(try fixture.marker()["outcome"] as? String == "noSource")
            #expect(try fixture.marker()["sources"] as? [String] == [])
            #expect(try fixture.backups().isEmpty)
        }
    }

    @Test func failedImportLeavesNoMarker() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await GameDataPreparationFixture(root: temp.url)
            try fixture.writeRegistry()
            try fixture.writeSource()
            let failure = FakeProcessRunner { call in
                if try fixture.importText(call) != nil { return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data()) }
                return preparationSuccess()
            }
            #expect(try await fixture.prepare(failure).gameData == .failed)
            #expect(try fixture.fs.itemType(at: fixture.markerPath) == nil)
            #expect(try fixture.fs.contentsOfDirectory(at: fixture.temporaryDirectory).isEmpty)
            #expect(try fixture.base.revision() == LaunchPreparation.provisioningRevision)
            let retry = fixture.runnerPersisting()
            #expect(try await fixture.prepare(retry).gameData == .done(values: 1, album: 0))
            #expect(retry.invocations.filter { $0.arguments.starts(with: [registryEditor, "import"]) }.count == 1)
        }
    }

    @Test func successfulImportWithMissingValueLeavesNoMarker() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await GameDataPreparationFixture(root: temp.url)
            try fixture.writeRegistry()
            try fixture.writeSource(value: [#""Setting"=dword:00000001"#, #""Missing"=hex:01"#].joined(separator: "\n"))
            let runner = FakeProcessRunner { call in
                if let text = try fixture.importText(call) {
                    #expect(text.contains(#""Setting"=dword:00000001"#))
                    #expect(text.contains(#""Missing"=hex(3):01"#))
                    try fixture.writeRegistry(#""Setting"=dword:00000001"#)
                }
                return preparationSuccess()
            }
            #expect(try await fixture.prepare(runner).gameData == .failed)
            #expect(try fixture.fs.itemType(at: fixture.markerPath) == nil)
            #expect(try fixture.fs.contentsOfDirectory(at: fixture.temporaryDirectory).isEmpty)
            #expect(try fixture.backups().count == 1)
            #expect(try fixture.base.revision() == LaunchPreparation.provisioningRevision)
        }
    }

    @Test func failedPostImportWaitLeavesNoMarkerAndAllowsRetry() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await GameDataPreparationFixture(root: temp.url)
            try fixture.writeRegistry()
            try fixture.writeSource()
            let previousWasImport = Mutex(false)
            let failure = FakeProcessRunner { call in
                let followsImport = previousWasImport.withLock { previous in
                    let followsImport = previous
                    previous = call.arguments.starts(with: [registryEditor, "import"])
                    return followsImport
                }
                if followsImport && call.arguments == ["-w"] {
                    #expect(call.executable == fixture.base.wine.deletingLastPathComponent().appendingPathComponent("wineserver"))
                    #expect(call.environment["WINEPREFIX"] == fixture.base.prefix.path)
                    let marker = try fixture.fs.itemType(at: fixture.markerPath)
                    #expect(marker == nil)
                    return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data())
                }
                return preparationSuccess()
            }
            #expect(try await fixture.prepare(failure).gameData == .failed)
            #expect(try fixture.fs.itemType(at: fixture.markerPath) == nil)
            #expect(try fixture.fs.contentsOfDirectory(at: fixture.temporaryDirectory).isEmpty)
            #expect(try fixture.base.revision() == LaunchPreparation.provisioningRevision)
            let retry = fixture.runnerPersisting()
            #expect(try await fixture.prepare(retry).gameData == .done(values: 1, album: 0))
            #expect(retry.invocations.filter { $0.arguments.starts(with: [registryEditor, "import"]) }.count == 1)
        }
    }

    @Test func transferWaitsForWineserverBeforeParsing() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await GameDataPreparationFixture(root: temp.url)
            try fixture.writeRegistry()
            try fixture.writeSource()
            let runner = FakeProcessRunner { call in
                if call.arguments == ["-w"] { try fixture.writeRegistry(#""Setting"=dword:00000002"#) }
                return preparationSuccess()
            }
            #expect(try await fixture.prepare(runner).gameData == .done(values: 0, album: 0))
            #expect(try fixture.marker()["outcome"] as? String == "done")
            #expect(try fixture.marker()["sources"] as? [String] == ["genshin-d3dmetal-older"])
            #expect(!runner.invocations.contains { $0.arguments.starts(with: [registryEditor, "import"]) })
            #expect(try fixture.backups().isEmpty)
        }
    }

    @Test(arguments: [false, true]) func cancellationStopsPreparation(duringImport: Bool) async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await GameDataPreparationFixture(root: temp.url)
            try fixture.writeRegistry()
            try fixture.writeSource()
            let entered = TestEvent(), release = TestEvent()
            let runner = FakeProcessRunner { call in
                if duringImport ? call.arguments.starts(with: [registryEditor, "import"]) : call.arguments == ["-w"] {
                    entered.signal()
                    try await release.wait()
                }
                return preparationSuccess()
            }
            let worker = Task { try await fixture.prepare(runner) }
            try await entered.wait()
            worker.cancel()
            await #expect(throws: LauncherError.cancelled) { try await worker.value }
            #expect(try fixture.fs.itemType(at: fixture.markerPath) == nil)
            #expect(try fixture.fs.contentsOfDirectory(at: fixture.temporaryDirectory).isEmpty)
            #expect(try fixture.base.revision() == nil)
        }
    }

    @Test(arguments: ["missing", "invalid", "oversized"]) func unusableCurrentRegistryDoesNotImport(problem: String) async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await GameDataPreparationFixture(root: temp.url)
            try fixture.writeSource()
            if problem == "invalid" {
                try fixture.fs.writeAtomically(Data("not a registry".utf8), to: fixture.userRegistry)
            } else if problem == "oversized" {
                try fixture.fs.writeAtomically(Data(count: (64 << 20) + 1), to: fixture.userRegistry)
            }
            let runner = FakeProcessRunner()
            #expect(try await fixture.prepare(runner).gameData == .failed)
            #expect(try fixture.fs.itemType(at: fixture.markerPath) == nil)
            #expect(!runner.invocations.contains { $0.arguments.starts(with: [registryEditor, "import"]) })
            #expect(try fixture.backups().isEmpty)
        }
    }

    @Test(arguments: [false, true]) func undecodedCurrentValueStillOccupiesItsName(oversized: Bool) async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await GameDataPreparationFixture(root: temp.url)
            let payload = oversized ? "\"" + String(repeating: "a", count: 1 << 19) + "\"" : "hex:zz"
            try fixture.writeRegistry("[software\\\\MIHOYO\\\\genshin impact]\n\"sEtTiNg\"=\(payload)")
            try fixture.writeSource()
            let runner = FakeProcessRunner()
            #expect(try await fixture.prepare(runner).gameData == .done(values: 0, album: 0))
            #expect(!runner.invocations.contains { $0.arguments.starts(with: [registryEditor, "import"]) })
            #expect(try fixture.backups().isEmpty)
        }
    }

    @Test func undecodedCurrentAlbumIsNotReplaced() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await GameDataPreparationFixture(root: temp.url, game: "petit-planet")
            try fixture.writeRegistry(#""userlocaldata_123_20038_h1"=hex:zz"#)
            try fixture.writeSource(name: "petit-planet-d3dmetal-older",
                value: #""UserLocalData_123_20038_h1"=hex:5b,31,5d"#)
            let album = "Games/Synthetic/PetitPlanet_Data/Persistent/PhData/123"
            try fixture.base.fs.writeAtomically(Data([1]), to: SafeRelativePath("\(album)/1.tn"))
            let runner = FakeProcessRunner()
            #expect(try await fixture.prepare(runner).gameData == .done(values: 0, album: 0))
            #expect(!runner.invocations.contains { $0.arguments.starts(with: [registryEditor, "import"]) })
        }
    }

    @Test func overBudgetTransferIsNotImportedOrMarked() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await GameDataPreparationFixture(root: temp.url)
            try fixture.writeRegistry()
            try fixture.writeSource(value: fixture.largeValues(count: 9), modified: 2)
            try fixture.writeSource(name: "genshin-dxmt-extra", value: fixture.largeValues(count: 8, startingAt: 10), modified: 1)
            let runner = FakeProcessRunner()
            #expect(try await fixture.prepare(runner).gameData == .failed)
            #expect(!runner.invocations.contains { $0.arguments.starts(with: [registryEditor, "import"]) })
            #expect(try fixture.fs.itemType(at: fixture.markerPath) == nil)
            #expect(try fixture.backups().isEmpty)
        }
    }

    @Test(arguments: [false, true]) func oversizedNewestSourcePreventsTransfer(hasOlderSource: Bool) async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await GameDataPreparationFixture(root: temp.url)
            try fixture.writeRegistry((1...16).map { "\"Setting\($0)\"=hex:" }.joined(separator: "\n"))
            try fixture.writeSource(name: "genshin-dxmt-oversized", value: fixture.largeValues() + "\n" + #""Extra"=hex:01"#, modified: 2)
            if hasOlderSource { try fixture.writeSource(modified: 1) }
            let runner = FakeProcessRunner()
            #expect(try await fixture.prepare(runner).gameData == .failed)
            #expect(!runner.invocations.contains { $0.arguments.starts(with: [registryEditor, "import"]) })
            #expect(try fixture.fs.itemType(at: fixture.markerPath) == nil)
            #expect(try fixture.backups().isEmpty)
        }
    }

    @Test func combinedSourceBudgetPreventsTransfer() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await GameDataPreparationFixture(root: temp.url)
            try fixture.writeRegistry((1...16).map { "\"Setting\($0)\"=hex:" }.joined(separator: "\n"))
            let nearBudget = fixture.largeValues(shortBy: 1024)
            try fixture.writeSource(name: "genshin-dxmt-newest", value: nearBudget, modified: 3)
            try fixture.writeSource(name: "genshin-d3dmetal-second", value: nearBudget, modified: 2)
            let older = "\"More\"=\"" + String(repeating: "a", count: 1024) + "\""
            try fixture.writeSource(name: "genshin-dxmt-would-exceed", value: older, modified: 1)
            let runner = FakeProcessRunner()
            #expect(try await fixture.prepare(runner).gameData == .failed)
            #expect(!runner.invocations.contains { $0.arguments.starts(with: [registryEditor, "import"]) })
            #expect(try fixture.fs.itemType(at: fixture.markerPath) == nil)
            #expect(try fixture.backups().isEmpty)
        }
    }

    @Test func tooManyEmptyValuesPreventsTransfer() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await GameDataPreparationFixture(root: temp.url)
            try fixture.writeRegistry()
            try fixture.writeSource(value: (0...65_536).map { "\"Empty\($0)\"=hex:" }.joined(separator: "\n"))
            let runner = FakeProcessRunner()
            #expect(try await fixture.prepare(runner).gameData == .failed)
            #expect(!runner.invocations.contains { $0.arguments.starts(with: [registryEditor, "import"]) })
            #expect(try fixture.fs.itemType(at: fixture.markerPath) == nil)
            #expect(try fixture.backups().isEmpty)
        }
    }

    @Test func oversizedSerializedImportIsNotWrittenOrMarked() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await GameDataPreparationFixture(root: temp.url)
            try fixture.writeRegistry()
            // Eleven MiB of data fits the retained budget but needs more than 64 MiB as UTF-16 hex.
            try fixture.writeSource(value: fixture.largeValues(count: 11))
            let runner = FakeProcessRunner()
            #expect(try await fixture.prepare(runner).gameData == .failed)
            #expect(!runner.invocations.contains { $0.arguments.starts(with: [registryEditor, "import"]) })
            #expect(try fixture.fs.itemType(at: fixture.markerPath) == nil)
            #expect(try fixture.backups().isEmpty)
        }
    }

    @Test func sourceDiscoveryUsesTheNewestSixteenRegularRegistries() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await GameDataPreparationFixture(root: temp.url)
            try fixture.writeRegistry()
            let names = (0...16).map { "genshin-d3dmetal-fixture-\($0)" }
            for (index, name) in names.enumerated() {
                try fixture.writeSource(name: name)
                let url = try fixture.sourcePath(name).resolved(against: fixture.base.paths.root)
                try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(index + 1))], ofItemAtPath: url.path)
            }
            let external = try SafeRelativePath("RegistryOutsidePrefixes")
            try fixture.base.fs.writeAtomically(Data("not Wine registry".utf8), to: external)
            try fixture.base.fs.createDirectory(at: SafeRelativePath("Prefixes/genshin-dxmt-linked-file"))
            try fixture.base.fs.createSymbolicLink(at: fixture.sourcePath("genshin-dxmt-linked-file"),
                target: external.resolved(against: fixture.base.paths.root).path)
            try fixture.base.fs.createSymbolicLink(at: SafeRelativePath("Prefixes/genshin-dxmt-linked-dir"),
                target: fixture.base.prefix.path)
            #expect(try await fixture.prepare(fixture.runnerPersisting()).gameData == .done(values: 1, album: 0))
            #expect(try fixture.marker()["sources"] as? [String] == Array(names.dropFirst().reversed()))
        }
    }

    @Test(arguments: ["unchanged", "wrong-type", "truncated"])
    func skippedAlbumMergeDoesNotSuppressTheNextAttempt(_ failure: String) async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await GameDataPreparationFixture(root: temp.url, game: "petit-planet")
            let existing = #""UserLocalData_123_20038_h1"=hex:5b,31,5d"#
            let merged = #""UserLocalData_123_20038_h1"=hex:5b,31,2c,32,5d"#
            try fixture.writeRegistry(existing)
            try fixture.writeSource(name: "petit-planet-d3dmetal-older",
                value: #""UserLocalData_123_20038_h1"=hex:5b,32,5d"#)
            let thumbnail = try SafeRelativePath("Games/Synthetic/PetitPlanet_Data/Persistent/PhData/123/2.tn")
            try fixture.base.fs.writeAtomically(Data([1]), to: thumbnail)
            let stale = switch failure {
            case "wrong-type": #""UserLocalData_123_20038_h1"=dword:00000001"#
            case "truncated": #""UserLocalData_123_20038_h1"=hex:5b,31,2c,32"#
            default: existing
            }
            // reg.exe reports success. The old name alone must not certify the new payload.
            #expect(try await fixture.prepare(fixture.runnerPersisting(stale)).gameData == .failed)
            #expect(try fixture.fs.itemType(at: fixture.markerPath) == nil)
            #expect(try fixture.backups().count == 1)
            if failure == "unchanged" {
                let retry = fixture.runnerPersisting(merged)
                #expect(try await fixture.prepare(retry).gameData == .done(values: 0, album: 1))
                #expect(retry.invocations.filter { $0.arguments.starts(with: [registryEditor, "import"]) }.count == 1)
                #expect(try fixture.fs.itemType(at: fixture.markerPath) == .regularFile)
            }
        }
    }

    @Test func albumImportRequiresContainedRegularThumbnails() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await GameDataPreparationFixture(root: temp.url, game: "petit-planet")
            try fixture.writeRegistry()
            try fixture.writeSource(name: "petit-planet-d3dmetal-older",
                value: #""UserLocalData_123_20038_h1"=hex:5b,31,2c,32,2c,33,2c,2d,34,5d"#)
            let album = "Games/Synthetic/PetitPlanet_Data/Persistent/PhData/123"
            try fixture.base.fs.writeAtomically(Data([1]), to: SafeRelativePath("\(album)/1.tn"))
            let external = try SafeRelativePath("ExternalThumbnail")
            try fixture.base.fs.writeAtomically(Data([2]), to: external)
            try fixture.base.fs.createSymbolicLink(at: SafeRelativePath("\(album)/2.tn"),
                target: external.resolved(against: fixture.base.paths.root).path)
            try fixture.base.fs.createDirectory(at: SafeRelativePath("\(album)/3.tn"))
            try fixture.base.fs.writeAtomically(Data([4]), to: SafeRelativePath("\(album)/-4.tn"))
            let runner = FakeProcessRunner { call in
                if let text = try fixture.importText(call) {
                    #expect(text.contains(#""UserLocalData_123_20038_h1"=hex(3):5b,31,5d"#))
                    try fixture.writeRegistry(#""UserLocalData_123_20038_h1"=hex:5b,31,5d"#)
                }
                return preparationSuccess()
            }
            #expect(try await fixture.prepare(runner).gameData == .done(values: 0, album: 1))
        }
    }

    @Test func albumThumbnailLookupFailurePreventsTransfer() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await GameDataPreparationFixture(root: temp.url, game: "petit-planet")
            try fixture.writeRegistry()
            try fixture.writeSource(name: "petit-planet-d3dmetal-older",
                value: #""UserLocalData_123_20038_h1"=hex:5b,31,2c,32,5d"#)
            let runner = FakeProcessRunner()
            let outcome = try await fixture.prepare(runner, thumbnailLookup: { _, path in
                if path.components.last == "1.tn" { return .regularFile }
                #expect(path.components.last == "2.tn")
                throw LauncherError.fileSystemFailure("Injected thumbnail lookup failure")
            })
            #expect(outcome.gameData == .failed)
            #expect(!runner.invocations.contains { $0.arguments.starts(with: [registryEditor, "import"]) })
            #expect(try fixture.fs.itemType(at: fixture.markerPath) == nil)
            #expect(try fixture.backups().isEmpty)
        }
    }

    @Test func backupRetentionKeepsThreeAndLeavesOtherFilesAlone() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await GameDataPreparationFixture(root: temp.url)
            try fixture.writeRegistry()
            try fixture.writeSource()
            for day in 1...3 {
                try fixture.fs.writeAtomically(Data([UInt8(day)]),
                    to: SafeRelativePath(".macgacha-game-data-backup/user-2000010\(day)T000000Z.reg"))
            }
            try fixture.fs.writeAtomically(Data(), to: SafeRelativePath(".macgacha-game-data-backup/keep.txt"))
            #expect(try await fixture.prepare(fixture.runnerPersisting()).gameData == .done(values: 1, album: 0))
            let names = try fixture.backups().compactMap { $0.components.last }
            #expect(names.count == 4)
            #expect(names.contains("keep.txt"))
            #expect(!names.contains("user-20000101T000000Z.reg"))
            #expect(names.contains("user-20000102T000000Z.reg"))
            #expect(names.contains("user-20000103T000000Z.reg"))
        }
    }
}

private struct GameDataPreparationFixture {
    let base: PreparationFixture
    let fs: ContainedFileSystem
    let game: String
    let installation: URL
    let userRegistry = try! SafeRelativePath("user.reg")
    let markerPath = try! SafeRelativePath(".macgacha-game-data.json")
    let temporaryDirectory = try! SafeRelativePath("drive_c/windows/temp")

    init(root: URL, game: String = "genshin") async throws {
        base = try await PreparationFixture(root: root, game: game)
        fs = try ContainedFileSystem(root: base.prefix)
        self.game = game
        installation = root.appendingPathComponent("Games/Synthetic", isDirectory: true)
        try base.fs.createDirectory(at: SafeRelativePath("Games/Synthetic"))
        try fs.createDirectory(at: temporaryDirectory)
    }

    func prepare(_ runner: FakeProcessRunner, log: EventLog? = nil, fileOps: any FileOps = SystemFileOps(),
        thumbnailLookup: GameDataTransfer.ThumbnailLookup? = nil) async throws -> PreparationOutcome {
        let request = PreparationRequest(retina: false, steamShim: nil, dxmtExtras: [], nvidiaKeys: false,
            gameData: GameDataTransferRequest(gameID: game, product: game == "genshin" ? "Genshin Impact" : "PetitPlanet",
                installRoot: installation, albumDataDirectory: game == "genshin" ? nil : "PetitPlanet_Data/Persistent/PhData"))
        return try await base.preparer(runner, fileOps: fileOps, log: log, thumbnailLookup: thumbnailLookup)
            .ensure(prefix: base.prefix, wineBinary: base.wine, request: request)
    }

    @discardableResult func writeRegistry(_ value: String = "") throws -> Data {
        let bytes = registry(value)
        try fs.writeAtomically(bytes, to: userRegistry)
        return bytes
    }

    @discardableResult func writeSource(name: String = "genshin-d3dmetal-older", value: String = #""Setting"=dword:00000001"#,
        modified: TimeInterval? = nil) throws -> Data {
        let bytes = registry(value)
        try base.fs.writeAtomically(bytes, to: sourcePath(name))
        if let modified { try setSourceDate(name, modified: modified) }
        return bytes
    }

    func setSourceDate(_ name: String, modified: TimeInterval) throws {
        let url = try sourcePath(name).resolved(against: base.paths.root)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: modified)], ofItemAtPath: url.path)
    }

    func largeValues(count: Int = 16, startingAt: Int = 1, shortBy: Int = 0) -> String {
        let oneMiB = (1 << 19) - 1
        return (1...count).map { index in
            let payload = String(repeating: "a", count: oneMiB - (index == count ? shortBy / 2 : 0))
            return "\"Setting\(startingAt + index - 1)\"=\"\(payload)\""
        }.joined(separator: "\n")
    }

    func runnerPersisting(_ values: String = #""Setting"=dword:00000001"#) -> FakeProcessRunner {
        FakeProcessRunner { call in
            if call.arguments.starts(with: [registryEditor, "import"]) { try writeRegistry(values) }
            return preparationSuccess()
        }
    }

    func sourcePath(_ name: String = "genshin-d3dmetal-older") throws -> SafeRelativePath {
        try SafeRelativePath("Prefixes/\(name)/user.reg")
    }

    func importText(_ call: FakeProcessRunner.Invocation) throws -> String? {
        guard call.arguments.starts(with: [registryEditor, "import"]) else { return nil }
        let argument = try #require(call.arguments.last)
        let filename = try #require(argument.split(separator: "\\").last)
        let data = try fs.readFile(at: SafeRelativePath("\(temporaryDirectory)/\(filename)"), maxBytes: 4096)
        #expect(data.starts(with: [0xff, 0xfe]))
        return String(data: data.dropFirst(2), encoding: .utf16LittleEndian)
    }

    func marker() throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: fs.readFile(at: markerPath, maxBytes: 4096)) as? [String: Any])
    }

    func backups() throws -> [SafeRelativePath] {
        let path = try SafeRelativePath(".macgacha-game-data-backup")
        guard try fs.itemType(at: path) != nil else { return [] }
        return try fs.contentsOfDirectory(at: path)
    }

    private func registry(_ values: String) -> Data {
        let product = game == "genshin" ? "Genshin Impact" : "PetitPlanet"
        return Data("WINE REGISTRY Version 2\n\n[Software\\\\miHoYo\\\\\(product)] 1\n\(values)\n".utf8)
    }
}

private let wpfKey = "HKCU\\Software\\Microsoft\\Avalon.Graphics"

private struct PreparationFixture: Sendable {
    let paths: AppPaths, fs: ContainedFileSystem, wine: URL, prefix: URL, shim: URL
    var fontSourceDirectory: URL { paths.root.appendingPathComponent("FontSources", isDirectory: true) }
    static let fontsPath = try! SafeRelativePath("Prefixes/genshin-dxmt/drive_c/windows/Fonts")
    static let shimDestinations = [("steam64.exe", "system32/steam.exe"), ("steam32.exe", "syswow64/steam.exe"),
        ("lsteamclient64.dll", "system32/lsteamclient.dll"), ("lsteamclient32.dll", "syswow64/lsteamclient.dll")]
    init(root: URL, game: String = "genshin") async throws {
        paths = AppPaths(root: root); fs = try ContainedFileSystem(root: root)
        wine = root.appendingPathComponent("Runtimes/bundle/bin/wine")
        shim = root.appendingPathComponent("Runtimes/shim")
        try fs.writeAtomically(Data("wine".utf8), to: SafeRelativePath("Runtimes/bundle/bin/wine"))
        try fs.writeAtomically(Data("wineserver".utf8), to: SafeRelativePath("Runtimes/bundle/bin/wineserver"))
        for (source, _) in Self.shimDestinations { try fs.writeAtomically(Data(source.utf8), to: SafeRelativePath("Runtimes/shim/\(source)")) }
        for name in ["winemetal.dll", "nvngx.dll"] { try fs.writeAtomically(Data(name.utf8), to: SafeRelativePath("Runtimes/bundle/lib/wine/x86_64-windows/\(name)")) }
        for name in ["Arial.ttf", "Tahoma.ttf", "Arial Unicode.ttf"] {
            try fs.writeAtomically(Self.fontBytes(name), to: SafeRelativePath("FontSources/\(name)"))
        }
        prefix = try await PrefixManager(paths: paths, runner: FakeProcessRunner(), inspector: IdlePrefixInspector()).createPrefix(game: game, backend: .dxmt, wineBinary: wine)
        try fs.createDirectory(at: SafeRelativePath("Prefixes/\(prefix.lastPathComponent)/drive_c/windows/system32"))
    }
    func request(retina: Bool = false, nvidia: Bool = false) -> PreparationRequest {
        PreparationRequest(retina: retina, steamShim: shim, dxmtExtras: [], nvidiaKeys: nvidia)
    }
    func preparer(_ runner: any ProcessRunner, fileOps: any FileOps = SystemFileOps(), log: EventLog? = nil,
        thumbnailLookup: GameDataTransfer.ThumbnailLookup? = nil) -> LaunchPreparation {
        LaunchPreparation(paths: paths, runner: runner, fileOps: fileOps, inspector: IdlePrefixInspector(),
            fontSourceDirectory: fontSourceDirectory, log: log, thumbnailLookup: thumbnailLookup)
    }
    static func fontPath(_ name: String) throws -> SafeRelativePath { try SafeRelativePath("\(fontsPath)/\(name)") }
    static func fontBytes(_ name: String) -> Data { Data("\(name) fixture".utf8) }
    func expectFontCopies() throws {
        for name in ["Arial.ttf", "Tahoma.ttf"] {
            #expect(try fs.readFile(at: Self.fontPath(name.lowercased()), maxBytes: 1024) == Self.fontBytes(name))
        }
    }
    func setRevision(_ revision: Int) throws {
        var marker = try marker()
        marker["provisioningRevision"] = revision
        try fs.writeAtomically(JSONSerialization.data(withJSONObject: marker),
            to: SafeRelativePath("Prefixes/genshin-dxmt/.macgacha-prefix.json"))
    }
    func marker() throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: fs.readFile(at: SafeRelativePath("Prefixes/genshin-dxmt/.macgacha-prefix.json"), maxBytes: 16_384)) as! [String: Any]
    }
    func revision() throws -> Int? { try marker()["provisioningRevision"] as? Int }
}

private func preparationSuccess() -> ProcessResult { ProcessResult(exitCode: 0, stdout: Data(), stderr: Data()) }
private func preparationTreeDigest(_ fs: ContainedFileSystem, at path: SafeRelativePath) throws -> Digest {
    var hash = StreamingHasher(.sha256)
    func visit(_ path: SafeRelativePath) throws {
        hash.update(Data(path.description.utf8))
        if try fs.itemType(at: path) == .directory {
            for child in try fs.contentsOfDirectory(at: path).sorted(by: { $0.description < $1.description }) { try visit(child) }
        } else { try fs.readFile(at: path) { hash.update($0) } }
    }
    try visit(path)
    return hash.finalize()
}

private final class PreparationPersistenceAudit: FileOps, Sendable {
    private let log = Mutex([String]())
    private let failedLeaf: String?
    private let cancelOnFontWrite: Bool
    init(failedLeaf: String? = nil, cancelOnFontWrite: Bool = false) {
        self.failedLeaf = failedLeaf; self.cancelOnFontWrite = cancelOnFontWrite
    }
    var events: [String] { log.withLock { $0 } }
    func record(_ event: String) { log.withLock { $0.append(event) } }
    func write(_ descriptor: Int32, bytes: UnsafeRawBufferPointer) throws -> Int {
        if cancelOnFontWrite, Data(bytes) == PreparationFixture.fontBytes("Arial.ttf") {
            record("cancel font write")
            withUnsafeCurrentTask { $0?.cancel() }
        }
        if String(decoding: bytes, as: UTF8.self).contains("\"provisioningRevision\"") { record("write marker") }
        return try SystemFileOps().write(descriptor, bytes: bytes)
    }
    func synchronize(_ descriptor: Int32, durable: Bool) throws {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard buffer.withUnsafeMutableBufferPointer({ fcntl(descriptor, F_GETPATH, $0.baseAddress!) }) == 0 else {
            throw LauncherError.io("Cannot inspect persistence test descriptor")
        }
        let path = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        let leaf = URL(fileURLWithPath: path).lastPathComponent
        if ["system.reg", "user.reg", "userdef.reg"].contains(leaf) {
            #expect(!durable)
            record("fsync " + leaf)
        } else if leaf == "genshin-dxmt" { record("fsync prefix") }
        else if leaf == ".macgacha-prefix.pending" { #expect(durable); record("fullsync marker") }
        if failedLeaf == leaf || failedLeaf == "prefix" && leaf == "genshin-dxmt" { throw LauncherError.io("Injected registry sync failure") }
        try SystemFileOps().synchronize(descriptor, durable: durable)
    }
    func rename(from source: String, in sourceDirectory: Int32, to destination: String, in destinationDirectory: Int32, exclusive: Bool) throws {
        if destination == ".macgacha-prefix.json" { record("publish marker") }
        if destination == ".macgacha-game-data.json" { record("publish game data marker") }
        if ["arial.ttf", "tahoma.ttf"].contains(destination) {
            #expect(exclusive)
            record("publish " + destination)
        }
        try SystemFileOps().rename(from: source, in: sourceDirectory, to: destination, in: destinationDirectory, exclusive: exclusive)
    }
    func unlink(_ name: String, in directory: Int32, isDirectory: Bool) throws {
        try SystemFileOps().unlink(name, in: directory, isDirectory: isDirectory)
    }
}

private struct ShellFolderInspector: ProcessInspector {
    let prefix: URL
    var incomplete = false
    func isAlive(_ id: ProcessIdentity) -> Bool { true }
    func processes(environmentContains key: String, value: String, scope: ProcessInspectionScope) throws -> [InspectedProcess] {
        #expect(key == "WINEPREFIX")
        #expect(value == prefix.path)
        if incomplete { throw ProcessInspectionError.incompleteScan }
        return [InspectedProcess(identity: ProcessIdentity(pid: 123, startTime: 456),
            executablePath: "/runtime/bin/wine", arguments: ["Game.exe"])]
    }
}

private struct ShellFolderDirectorySwap: FileOps {
    func write(_ descriptor: Int32, bytes: UnsafeRawBufferPointer) throws -> Int {
        try SystemFileOps().write(descriptor, bytes: bytes)
    }
    func synchronize(_ descriptor: Int32, durable: Bool) throws {
        try SystemFileOps().synchronize(descriptor, durable: durable)
    }
    func rename(from source: String, in sourceDirectory: Int32, to destination: String, in destinationDirectory: Int32, exclusive: Bool) throws {
        try SystemFileOps().rename(from: source, in: sourceDirectory, to: destination, in: destinationDirectory, exclusive: exclusive)
    }
    func unlink(_ name: String, in directory: Int32, isDirectory: Bool) throws {
        #expect(!isDirectory)
        // Swap a populated real directory in at the exact unlink boundary.
        #expect(unlinkat(directory, name, 0) == 0)
        #expect(mkdirat(directory, name, 0o700) == 0)
        let fd = openat(directory, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        try #require(fd >= 0); defer { close(fd) }
        let file = openat(fd, "sentinel", O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        try #require(file >= 0); defer { close(file) }
        try SystemFileOps().writeAll(Data("keep directory".utf8), to: file)
        try SystemFileOps().unlink(name, in: directory, isDirectory: isDirectory)
    }
}

extension LaunchPreparationTests {
    @Test(arguments: [false, true]) func aliasedWineServerLockRefusesPreparation(trailingSlash: Bool) async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PreparationFixture(root: temp.url)
            let pinned = try fixture.fs.pinDirectoryIfPresent(at: SafeRelativePath("Prefixes/genshin-dxmt"))
            let prefixFS = try #require(pinned)
            let serverRoot = temp.url.appendingPathComponent("servers")
            let server = try WineServerProbe.directoryName(for: prefixFS)
            try fixture.fs.createDirectory(at: SafeRelativePath("servers/\(server)"))
            let lockPath = try SafeRelativePath("servers/\(server)/lock")
            try fixture.fs.writeAtomically(Data(), to: lockPath)
            try fixture.fs.createSymbolicLink(at: SafeRelativePath("prefix-alias"), target: fixture.prefix.path)
            let spelling = trailingSlash ? fixture.prefix.path + "/" : temp.url.appendingPathComponent("prefix-alias").path
            let desktop = try SafeRelativePath("Prefixes/genshin-dxmt/drive_c/users/player/Desktop")
            try fixture.fs.createSymbolicLink(at: desktop, target: "/synthetic/home/Desktop")
            let ready = temp.url.appendingPathComponent("ready"), event = try FileAppearanceEvent(ready)
            let harness = Bundle(for: WineServerHarnessToken.self).bundleURL.deletingLastPathComponent().appendingPathComponent("CrashHarness")
            let child = try SystemProcessSpawner().spawn(harness,
                arguments: ["hold-wine-server-lock", temp.url.path, lockPath.description, ready.path, temp.url.appendingPathComponent("release").path],
                environment: ["WINEPREFIX": spelling], currentDirectory: temp.url, output: .discard)
            var reaped = false
            defer {
                if !reaped {
                    _ = kill(-child.pid, SIGKILL); _ = kill(child.pid, SIGKILL)
                    var status: Int32 = 0
                    while waitpid(child.pid, &status, 0) < 0 && errno == EINTR { }
                }
            }
            try await event.wait()
            let runner = FakeProcessRunner()
            // Model the exact-string scan omitting the aliased/trailing-slash value.
            let preparer = LaunchPreparation(paths: fixture.paths, runner: runner, fileOps: SystemFileOps(),
                inspector: IdlePrefixInspector(), wineServerRoot: serverRoot, fontSourceDirectory: fixture.fontSourceDirectory)
            await #expect(throws: LauncherError.busy("Wine is using this prefix")) {
                try await preparer.ensure(prefix: fixture.prefix, wineBinary: fixture.wine, request: fixture.request())
            }
            #expect(runner.invocations.isEmpty)
            #expect(try fixture.fs.itemType(at: desktop, allowingLeafSymlink: true) == .other)
            #expect(try fixture.revision() == nil)
            try #require(kill(child.pid, SIGKILL) == 0)
            var status: Int32 = 0, result: pid_t
            repeat { result = waitpid(child.pid, &status, 0) } while result < 0 && errno == EINTR
            try #require(result == child.pid); reaped = true
            #expect(try WineServerProbe(root: serverRoot).isIdle(prefix: prefixFS))
        }
    }

    @Test func staleWineServerDirectoryIsIdleAndUnreadableDirectoryIsBusy() async throws {
        try await BlockingIO.run {
            let temp = try TempDir(), fixture = try await PreparationFixture(root: temp.url)
            let pinned = try fixture.fs.pinDirectoryIfPresent(at: SafeRelativePath("Prefixes/genshin-dxmt"))
            let prefixFS = try #require(pinned)
            let name = try WineServerProbe.directoryName(for: prefixFS)
            let server = try SafeRelativePath("servers/\(name)")
            try fixture.fs.createDirectory(at: server)
            let serverRoot = temp.url.appendingPathComponent("servers")
            #expect(try WineServerProbe(root: serverRoot).isIdle(prefix: prefixFS))
            let serverURL = server.resolved(against: temp.url)
            try #require(chmod(serverURL.path, 0) == 0)
            defer { chmod(serverURL.path, 0o700) }
            let runner = FakeProcessRunner()
            let preparer = LaunchPreparation(paths: fixture.paths, runner: runner, fileOps: SystemFileOps(),
                inspector: IdlePrefixInspector(), wineServerRoot: serverRoot, fontSourceDirectory: fixture.fontSourceDirectory)
            do {
                try await preparer.ensure(prefix: fixture.prefix, wineBinary: fixture.wine, request: fixture.request())
                Issue.record("Unreadable server directory was accepted")
            } catch LauncherError.busy { }
            #expect(runner.invocations.isEmpty)
            #expect(try fixture.revision() == nil)
        }
    }
}

private final class WineServerHarnessToken { }

private func frameRateHex(_ fps: Int) -> String {
    (Data("{\"FPS\":\(fps),\"EnableVSync\":false}".utf8) + Data([0])).map { String(format: "%02x", $0) }.joined()
}
private func frameRateFPS(_ arguments: [String]) -> Int? {
    guard let index = arguments.firstIndex(of: "/d"), arguments.indices.contains(index + 1) else { return nil }
    let bytes = Array(arguments[index + 1].utf8)
    guard bytes.count.isMultiple(of: 2) else { return nil }
    var data = Data()
    for i in stride(from: 0, to: bytes.count, by: 2) {
        guard let value = UInt8(String(decoding: bytes[i...i+1], as: UTF8.self), radix: 16) else { return nil }
        data.append(value)
    }
    if data.last == 0 { data.removeLast() }
    return (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["FPS"] as? Int
}
