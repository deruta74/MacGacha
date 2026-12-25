// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore
import RuntimeManager
import TestSupport
import Testing
@testable import Launch

@Suite struct LaunchOptionsTests {
    @Test func unknownRowsAndChoicesRoundTrip() throws {
        let json = #"{"d3dmetal":{"nextRow":"nextChoice","sync":"nextSync","broken":false},"dxmt":{"gpu":"amd"},"arguments":42,"variables":"WINE_TEST=1"}"#
        var options = try JSONDecoder().decode(LaunchOptions.self, from: Data(json.utf8))
        #expect(options.d3dmetal == ["nextRow": "nextChoice", "sync": "nextSync"])
        #expect(options.arguments.isEmpty)
        #expect(options.variables == "WINE_TEST=1")
        options.setChoice(nil, for: .gpu, backend: .dxmt)
        #expect(options.choice(.gpu, for: .dxmt) == nil)
        options.setChoice("automatic", for: .sync, backend: .dxmt)
        #expect(options.choice(.sync, for: .dxmt) == nil)
        #expect(try JSONDecoder().decode(LaunchOptions.self, from: JSONEncoder().encode(options)) == options)
        #expect(LaunchOptions().isDefault)
        #expect(!options.isDefault)
    }

    @Test(arguments: [
        "WINEDEBUG", "WINEPREFIX", "WINELOADER", "WINELOADERNOEXEC", "WINESERVER", "WINESERVERSOCKET",
        "WINEDLLOVERRIDES", "WINEDLLPATH", "WINEDLLPATH32", "WINEDLLDIR", "WINEPRELOAD", "WINEBUILDDIR",
        "WINEDATADIR", "WINEHOMEDIR", "WINECONFIGDIR", "WINEARCH", "WINEUSERNAME", "WINEUSERLOCALE",
        "WINEUNIXCP", "WINE_MSYNC_TEST_ENABLE", "D3DM_NVNGX_PATH", "D3DM_EXE_OVERRIDE", "D3DM_NO_WINDOW",
        "D3DM_VENDOR_ID", "D3DM_DEVICE_ID", "DXMT_CONFIG_FILE", "DXMT_CAPTURE_PATH", "DXMT_LOG_LEVEL",
        "DXMT_SHADER_CACHE_PATH", "MTL_HUD_ENABLED", "MTL_CAPTURE_ENABLED", "MACGACHA_SURROUND",
        "MACGACHA_FSR_UPSCALER", "GST_PLUGIN_PATH", "GST_REGISTRY", "GST_REGISTRY_1_0", "GST_DEBUG_FILE",
        "WINEESYNC", "MACGACHA_D3DMETAL_NATIVE_DISPLAY_ROUTING", "ROSETTA_ADVERTISE_AVX"
    ])
    func reservedVariablesAreCaseInsensitive(name: String) throws {
        let mixed = name.enumerated().map { $0.offset.isMultiple(of: 2) ? $0.element.lowercased() : String($0.element) }.joined()
        let expected: LaunchOptionProblem = name == "ROSETTA_ADVERTISE_AVX" ? .ownedByRow(mixed) : .refusedName(mixed)
        #expect(try variableProblem("\(mixed)=1", backend: .dxmt) == expected)
    }

    @Test func variableBoundsAndNames() throws {
        #expect(LaunchOptions.validateVariables("WINE_TEST=a=b\r\n\r\nDXMT_CONFIG=d3d11.defuseFma=true") == nil)
        #expect(LaunchOptions.validateVariables("WINE_TEST=1\nBad-Name=2") == .syntax(line: 2))
        #expect(try variableProblem("PATH=/tmp", backend: .dxmt) == .unknownName("PATH"))
        #expect(LaunchOptions.validateVariables("WINE_UTF=\u{0}") == .syntax(line: 1))
        #expect(LaunchOptions.validateVariables("WINE_TEST=" + String(repeating: "a", count: 1024)) == nil)
        #expect(LaunchOptions.validateVariables("WINE_TEST=" + String(repeating: "a", count: 1025)) == .tooLong(line: 1))
        #expect(LaunchOptions.validateVariables("DXMT_TEST=" + String(repeating: "a", count: 259)) == nil)
        #expect(try variableProblem("DxMt_TEST=" + String(repeating: "a", count: 260), backend: .dxmt) == .tooLong(line: 1))
        #expect(try variableProblem("DXMT_CONFIG=missingEquals", backend: .dxmt) == .syntax(line: 1))
        #expect(LaunchOptions.validateVariables(Array(repeating: "WINE_TEST=1", count: 33).joined(separator: "\n")) == .tooMany)
    }

    @Test func contextualProblemsDoNotRejectStoredAssignments() throws {
        let temp = try TempDir()
        let store = LaunchOptionsStore(paths: AppPaths(root: temp.url))
        let options = LaunchOptions(variables: "PATH=/tmp\nD3DM_MAX_FPS=1.5\nDXMT_SHADER_CACHE=0")
        try store.save(options, for: "genshin")
        #expect(try store.load("genshin") == options)
        #expect(try variableProblem("D3DM_MAX_FPS=1.5", backend: .d3dmetal) == .syntax(line: 1))
        #expect(try variableProblem("dXmT_ShAdEr_CaChE=0", backend: .dxmt) == .ownedByRow("dXmT_ShAdEr_CaChE"))
        #expect(try variableProblem("DXMT_CONFIG=dxgi.forceSDR=true", backend: .d3dmetal) == .otherBackend("DXMT_CONFIG"))
        #expect(try variableProblem("D3DM_LOD_BIAS=1", backend: .dxmt) == .otherBackend("D3DM_LOD_BIAS"))
    }

    private func variableProblem(_ text: String, backend: RuntimeBackend) throws -> LaunchOptionProblem? {
        var settings = LaunchSettings.defaults(for: "genshin")
        settings.backend = backend
        return try LaunchResolver.launchOptionProblems(LaunchOptions(variables: text),
            recipe: #require(Recipes.recipe(for: "genshin")), settings: settings).variables
    }

    @Test func argumentQuotingAndBounds() throws {
        let command = #"-label 'two words' "say \"hi\"" empty"" "" two\ words 'literal\backslash'"#
        #expect(LaunchOptions.validateArguments(command) == .refusedArgument(#"literal\backslash"#))
        #expect(try LaunchOptions.parsedArguments(#"-label 'two words' "say \"hi\"" empty"" "" two\ words"#)
            == ["-label", "two words", #"say "hi""#, "empty", "", "two words"])
        #expect(LaunchOptions.validateArguments("'unclosed") == .syntax(line: 1))
        #expect(LaunchOptions.validateArguments("ends\\") == .syntax(line: 1))
        #expect(LaunchOptions.validateArguments("one\ntwo") == .syntax(line: 1))
        #expect(LaunchOptions.validateArguments(String(repeating: "a", count: 512)) == nil)
        #expect(LaunchOptions.validateArguments(String(repeating: "a", count: 513)) == .tooLong(line: 1))
        #expect(LaunchOptions.validateArguments(Array(repeating: "one", count: 17).joined(separator: " ")) == .tooMany)
    }

    @Test(arguments: ["--", "-mOnItOr=1", "--LOGfile", "-use-D3D12", "Game.EXE",
        "--run=helper.exe", "/tmp/game", "x=../secret", #"C:\temp\file"#, "@file", "~/file", "%TEMP%"])
    func reservedArguments(argument: String) {
        let quoted = "'\(argument)'"
        #expect(LaunchOptions.validateArguments(quoted) == .refusedArgument(argument))
    }

    @Test func storeBoundsAndContainment() throws {
        let temp = try TempDir()
        let paths = AppPaths(root: temp.url)
        let store = LaunchOptionsStore(paths: paths)
        let game = "genshin"
        #expect(try store.load(game).isDefault)
        let options = LaunchOptions(d3dmetal: ["future": "value"], arguments: "-safe")
        try store.save(options, for: game)
        #expect(try store.load(game) == options)
        let fs = try ContainedFileSystem(root: paths.root)
        let file = try SafeRelativePath("LaunchOptions/genshin.json")
        try fs.writeAtomically(Data(repeating: 0, count: 65_537), to: file)
        #expect(throws: (any Error).self) { try store.load(game) }
        try fs.writeAtomically(Data("[".utf8), to: file)
        #expect(throws: (any Error).self) { try store.load(game) }
        #expect(throws: (any Error).self) { try store.load("../genshin") }
        try store.save(LaunchOptions(), for: game)
        #expect(try store.load(game).isDefault)
    }
}
