// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore
import Synchronization
import TestSupport
import Testing
@testable import RuntimeManager

private let registryEditor = #"C:\windows\system32\reg.exe"#

struct PetitPlanetBrowserTests {
    private let key = #"HKCU\Software\Wine\AppDefaults\ZFGameBrowser.exe\DllOverrides"#
    private let binary = URL(fileURLWithPath: "/wine")

    @Test(arguments: ["missing", "present", "conflict", "unreadable", "writeFailed", "notPersisted", "malformed"])
    func onlyCreatesAndVerifiesAnAbsentPerBrowserOverride(_ scenario: String) async throws {
        let wrote = Mutex(false)
        let query = [registryEditor, "query", key, "/v", "vulkan-1"]
        let write = [registryEditor, "add", key, "/v", "vulkan-1", "/t", "REG_SZ", "/d", "native,builtin", "/f"]
        let runner = FakeProcessRunner { call in
            if call.arguments == write {
                wrote.withLock { $0 = true }
                return ProcessResult(exitCode: scenario == "writeFailed" ? 1 : 0, stdout: Data(), stderr: Data())
            }
            #expect(call.arguments == query)
            let value: String
            switch scenario {
            case "unreadable": return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("Access denied".utf8))
            case "malformed": value = "other    REG_SZ    native,builtin"
            case "conflict": value = "vulkan-1    REG_SZ    builtin"
            case "present": value = "vulkan-1    REG_SZ    native,builtin"
            default:
                guard wrote.withLock({ $0 }), scenario != "notPersisted" else {
                    return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("reg: Unable to find the specified registry value\r\n".utf8))
                }
                value = "vulkan-1    REG_SZ    native,builtin"
            }
            return ProcessResult(exitCode: 0, stdout: Data("\r\nHKEY_CURRENT_USER\\Software\r\n    \(value)\r\n".utf8), stderr: Data())
        }
        let temp = try TempDir(), prefix = try ContainedFileSystem(root: temp.url)
        let useLoader = try await PetitPlanetBrowser.configure(prefix: prefix, enabled: true, runner: runner, binary: binary,
            environment: ["WINEPREFIX": "/private-test"])
        #expect((useLoader == .native) == ["missing", "present"].contains(scenario))
        let expected = ["missing", "notPersisted"].contains(scenario) ? [query, write, query] :
            scenario == "writeFailed" ? [query, write] : [query]
        #expect(runner.invocations.map(\.arguments) == expected)
        #expect(runner.invocations.allSatisfy { $0.environment["WINEPREFIX"] == "/private-test" })
    }

    @Test(arguments: ["installed", "preexisting", "edited", "retry", "removed"])
    func restoreOnlyOurOwnUnchangedValue(_ scenario: String) async throws {
        let temp = try TempDir(), fs = try ContainedFileSystem(root: temp.url)
        let value = Mutex<String?>(scenario == "preexisting" ? "native,builtin" : nil)
        let failures = Mutex(scenario == "retry" ? 1 : 0)
        let runner = FakeProcessRunner { call in
            #expect(call.arguments[2] == key)
            #expect(call.arguments[4] == "vulkan-1")
            switch call.arguments[1] {
            case "add": value.withLock { $0 = "native,builtin" }
            case "delete":
                if failures.withLock({ n in if n > 0 { n -= 1; return true }; return false }) {
                    return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("Access denied".utf8))
                }
                value.withLock { $0 = nil }
            case "query":
                if let current = value.withLock({ $0 }) {
                    return ProcessResult(exitCode: 0, stdout: Data("   vulkan-1 REG_SZ    \(current)\r\n".utf8), stderr: Data())
                }
                return ProcessResult(exitCode: 1, stdout: Data(), stderr: Data("reg: Unable to find the specified registry key\r\n".utf8))
            default: Issue.record("Unexpected Wine call")
            }
            return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
        }
        func use(_ enabled: Bool) async throws -> Bool {
            let result = try await PetitPlanetBrowser.configure(prefix: fs, enabled: enabled, runner: runner, binary: binary, environment: [:])
            try result.didPersist(in: fs)
            return result == .native
        }
        #expect(try await use(true))
        if scenario == "edited" { value.withLock { $0 = "builtin" } }
        if scenario == "removed" { value.withLock { $0 = nil } }
        #expect(try await !use(false))
        if scenario == "retry" { #expect(try await !use(false)) }
        let expected = scenario == "preexisting" ? "native,builtin" : scenario == "edited" ? "builtin" : nil
        #expect(value.withLock { $0 } == expected)
        let calls = runner.invocations.count
        #expect(try await !use(false))
        #expect(runner.invocations.count == calls)
    }

    @Test func cancellationIsNotABrowserFallback() async throws {
        let temp = try TempDir(), prefix = try ContainedFileSystem(root: temp.url)
        let runner = FakeProcessRunner { _ in throw LauncherError.cancelled }
        await #expect(throws: LauncherError.cancelled) {
            _ = try await PetitPlanetBrowser.configure(prefix: prefix, enabled: true, runner: runner, binary: binary, environment: [:])
        }
    }

    @Test func requiresOneCompleteGlobalOrMainlandChinaBrowserBuild() {
        let global = [895_792, 823_088, 3_999_536, 106]
        let mainland = [895_776, 823_072, 3_999_520, 106]
        let names = ["ZFGameBrowser.exe", "vulkan-1.dll", "vk_swiftshader.dll", "vk_swiftshader_icd.json"]
        for mask in 0..<8 {
            let recognized = PetitPlanetBrowser.matchesKnownBuild { name, size, _ in
                guard let i = names.firstIndex(of: name) else { return false }
                return size == (mask & (1 << i) == 0 ? global[i] : mainland[i])
            }
            #expect(recognized == (mask == 0 || mask == 7))
        }
        for missing in names {
            #expect(!PetitPlanetBrowser.matchesKnownBuild { name, _, _ in name != missing })
        }
    }

    @Test func missingOrChangedFilesKeepBothHides() throws {
        let temp = try TempDir(), fs = try ContainedFileSystem(root: temp.url)
        #expect(try !PetitPlanetBrowser.recognizes(in: temp.url))
        try fs.createDirectory(at: SafeRelativePath("PetitPlanet_Data/Plugins/x86_64"))
        try fs.writeLaunchAtomically(Data(repeating: 0, count: 823_088), to: PetitPlanetBrowser.loader)
        #expect(try !PetitPlanetBrowser.recognizes(in: temp.url))
    }

    @Test(.timeLimit(.minutes(3)), .enabled(if: ProcessInfo.processInfo.environment["MACGACHA_LIVE_WINE"]?.isEmpty == false &&
        ProcessInfo.processInfo.environment["MACGACHA_PETIT_BROWSER_FIXTURE"]?.isEmpty == false))
    func preparedBrowserOverrideSurvivesWineRestartAndCanBeRemoved() async throws {
        let env = ProcessInfo.processInfo.environment
        let wine = URL(fileURLWithPath: try #require(env["MACGACHA_LIVE_WINE"]))
        let source = URL(fileURLWithPath: try #require(env["MACGACHA_PETIT_BROWSER_FIXTURE"]))
        let temp = try TempDir(), home = try TempDir(), paths = AppPaths(root: temp.url)
        try ContainedFileSystem(root: home.url).createDirectory(at: SafeRelativePath("tmp"))
        let runner = IsolatedShellFolderRunner(home: home.url)
        let manager = PrefixManager(paths: paths, runner: runner)
        let game = "petit-planet-cn-profile2"
        // Exercise Play's bundle path, including winecfg and the runtime digest.
        let bundle = try InstalledRuntimeBundle(id: SafeIdentifier("browser-fixture"),
            root: wine.deletingLastPathComponent().deletingLastPathComponent(), wineBinary: wine,
            digest: Digest(algorithm: .sha256, hex: String(repeating: "a", count: 64)), source: .download)
        let prefix = try manager.prefixURL(game: game, bundle: bundle.id)
        let server = wine.deletingLastPathComponent().appendingPathComponent("wineserver")
        let environment = PrefixManager.preparationEnvironment(prefix: prefix)
        let preparation = LaunchPreparation(paths: paths, runner: runner)
        var result: Result<Void, any Error>
        do {
            _ = try await manager.createPrefix(game: game, bundle: bundle)
            for policy in [PetitPlanetBrowserPolicy.preferNative, .preferNative, .restore] {
                let outcome = try await preparation.ensure(prefix: prefix, wineBinary: wine, request: .init(
                    retina: false, steamShim: nil, dxmtExtras: [], nvidiaKeys: false, petitPlanetBrowser: policy,
                    gameData: .init(gameID: game, product: "星布谷地", installRoot: source, albumDataDirectory: nil)))
                #expect(outcome.nativeBrowserVulkan == (policy == .preferNative))
                let query = try await runner.run(wine, arguments: [registryEditor, "query", key, "/v", "vulkan-1"],
                    environment: environment, currentDirectory: nil)
                #expect(query.exitCode == (policy == .preferNative ? 0 : 1))
                #expect(String(decoding: query.stdout, as: UTF8.self).contains("native,builtin") == (policy == .preferNative))
                _ = try await runner.run(server, arguments: ["-w"], environment: environment, currentDirectory: nil)
            }
            result = .success(())
        } catch { result = .failure(error) }
        try await Task.detached {
            _ = try await runner.run(server, arguments: ["-k"], environment: environment, currentDirectory: nil)
            _ = try await runner.run(server, arguments: ["-w"], environment: environment, currentDirectory: nil)
        }.value
        try result.get()
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MACGACHA_PETIT_BROWSER_FIXTURE"] != nil))
    func matchesVerifiedBrowserFilesAndRejectsChangedBytes() throws {
        let path = try #require(ProcessInfo.processInfo.environment["MACGACHA_PETIT_BROWSER_FIXTURE"])
        let source = try ContainedFileSystem(root: URL(fileURLWithPath: path))
        let temp = try TempDir(), fs = try ContainedFileSystem(root: temp.url)
        try fs.createDirectory(at: SafeRelativePath("PetitPlanet_Data/Plugins/x86_64"))
        for name in ["ZFGameBrowser.exe", "vulkan-1.dll", "vk_swiftshader.dll", "vk_swiftshader_icd.json"] {
            let path = try SafeRelativePath("PetitPlanet_Data/Plugins/x86_64/\(name)")
            try fs.writeLaunchAtomically(source.readFile(at: path, maxBytes: 5_000_000), to: path)
        }
        #expect(try PetitPlanetBrowser.recognizes(in: temp.url))
        var bytes = try fs.readFile(at: PetitPlanetBrowser.loader, maxBytes: 900_000)
        bytes[10] ^= 1
        try fs.writeLaunchAtomically(bytes, to: PetitPlanetBrowser.loader)
        #expect(try !PetitPlanetBrowser.recognizes(in: temp.url))
    }
}
