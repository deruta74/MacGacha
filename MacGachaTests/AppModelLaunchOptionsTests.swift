// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import Launch
import LauncherCore
import RuntimeManager
import Testing
@testable import MacGacha

@Suite(.timeLimit(.minutes(1))) @MainActor struct AppModelLaunchOptionsTests {
    @Test func savedOptionsLoadOnlyWhenEnabledAndResetSerializesWithEdits() async throws {
        let model = try fixture()
        defer { try? FileManager.default.removeItem(at: model.paths.root) }
        let store = LaunchOptionsStore(paths: model.paths)
        let saved = LaunchOptions(d3dmetal: ["avx": "on", "future": "value"])
        try store.save(saved, for: "genshin")
        try store.save(saved, for: "genshin-cn")
        #expect(model.launchOptions(for: "genshin").isDefault)
        #expect(!model.hasChangedLaunchOptions("genshin"))

        model.debugMode = DebugModeSettings(enabled: true)
        await model.launchOptionState.loadTask?.value
        #expect(model.launchOptions(for: "genshin") == saved)
        #expect(model.hasChangedLaunchOptions("genshin"))
        var edited = model.launchOptions(for: "genshin")
        edited.arguments = "-popupwindow"
        try model.saveLaunchOptions(edited, for: "genshin")
        try await model.flushLaunchSettings()
        #expect(try store.load("genshin") == edited)

        edited.arguments = "-force-vulkan"
        try model.saveLaunchOptions(edited, for: "genshin")
        model.resetLaunchOptions(for: "genshin")
        try await model.flushLaunchSettings()
        #expect(try store.load("genshin").isDefault)
        #expect(try store.load("genshin-cn") == saved)
        #expect(!model.hasChangedLaunchOptions("genshin"))
        model.debugMode = DebugModeSettings(enabled: false)
        #expect(!model.hasChangedLaunchOptions("genshin-cn"))
        try await model.flushLaunchSettings()
    }

    @Test func invalidSaveLeavesDurableAndObservableOptionsIntact() async throws {
        let model = try fixture()
        defer { try? FileManager.default.removeItem(at: model.paths.root) }
        let initial = LaunchOptions(d3dmetal: ["metal4": "off"])
        model.debugMode = DebugModeSettings(enabled: true)
        try model.saveLaunchOptions(initial, for: "zzz")
        try await model.flushLaunchSettings()
        #expect(model.launchOptionRows(for: "zzz").contains { $0.row == .metal4 && $0.needsNewerRuntime })
        #expect(!model.hasChangedLaunchOptions("zzz"))
        let owned = LaunchOptions(variables: "d3dm_mtl4=0")
        #expect(model.launchOptionProblems(arguments: "'unfinished", variables: owned.variables, for: "zzz").arguments == .syntax(line: 1))
        #expect(model.launchOptionProblems(arguments: "", variables: owned.variables, for: "zzz").variables == .ownedByRow("d3dm_mtl4"))
        try model.saveLaunchOptions(owned, for: "zzz")
        try await model.flushLaunchSettings()
        #expect(!model.hasChangedLaunchOptions("zzz"))
        #expect(throws: LaunchOptionProblem.refusedArgument("-monitor")) {
            try model.saveLaunchOptions(LaunchOptions(arguments: "-monitor 1"), for: "zzz")
        }
        #expect(model.launchOptions(for: "zzz") == owned)
        #expect(try LaunchOptionsStore(paths: model.paths).load("zzz") == owned)
    }

    @Test func draftProblemsReflectRowsAndCurrentFrameLimitWithoutBlockingSave() async throws {
        let model = try fixture()
        defer { try? FileManager.default.removeItem(at: model.paths.root) }
        var settings = model.launchSettings(for: "zzz")
        settings.backend = .dxmt
        settings.frameLimit = 60
        try model.saveLaunchSettings(settings, for: "zzz")
        let options = LaunchOptions(dxmt: ["shaderCache": "off"], variables:
            "DXMT_CONFIG=example=" + String(repeating: "a", count: 240) + "\nWINE_TEST=ok")
        model.debugMode = DebugModeSettings(enabled: true)
        try model.saveLaunchOptions(options, for: "zzz")
        #expect(model.launchOptionProblems(arguments: "", variables: options.variables, for: "zzz").variables == .configTooLong)
        #expect(model.launchOptionProblems(arguments: "", variables: "PATH=example", for: "zzz").variables == .unknownName("PATH"))
        #expect(model.hasChangedLaunchOptions("zzz"))
        settings.frameLimit = nil
        try model.saveLaunchSettings(settings, for: "zzz")
        #expect(model.launchOptionProblems(arguments: "", variables: options.variables, for: "zzz").variables == nil)
        try await model.flushLaunchSettings()
        #expect(try LaunchOptionsStore(paths: model.paths).load("zzz") == options)
    }

    @Test func installedCapabilitiesMakeSavedRowsEffective() async throws {
        let catalogFile = try #require(Bundle(for: LaunchOptionsTestResources.self)
            .url(forResource: "runtime-catalog", withExtension: "json"))
        let manifest = try JSONDecoder().decode(RuntimeCatalog.self, from: Data(contentsOf: catalogFile)).manifest
        let bundle = try #require(manifest.defaultBundle(for: .d3dmetal))
        let model = try fixture(manifest: manifest)
        defer { try? FileManager.default.removeItem(at: model.paths.root) }
        let runtime = model.paths.runtimes.appendingPathComponent("options-runtime")
        let fs = try ContainedFileSystem(root: model.paths.root)
        let graphics = try #require(manifest.components.first { bundle.components.contains($0.id) && $0.kind == .d3dmetal })
        let graphicsRoot = RuntimeStore(paths: model.paths).installURL(for: graphics)
        let marker = try SafeRelativePath(String(graphicsRoot.path.dropFirst(model.paths.root.path.count + 1)) + "/share/macgacha/launch-options.json")
        try fs.writeAtomically(Data(#"{"schema":1,"variables":["D3DM_MTL4"]}"#.utf8), to: marker)
        let installed = InstalledRuntimeBundle(id: bundle.id, root: runtime,
            wineBinary: runtime.appendingPathComponent("bin/wine"),
            digest: try Digest(algorithm: .sha256, hex: String(repeating: "a", count: 64)), source: .download)
        model.debugMode = DebugModeSettings(enabled: true)
        try model.saveLaunchOptions(LaunchOptions(d3dmetal: ["metal4": "off"]), for: "zzz")
        #expect(!model.hasChangedLaunchOptions("zzz"))
        let record = try InstalledComponent(kind: .d3dmetal, version: graphics.version.rawValue, installedAt: Date(), source: .download)
        model.debugRuntimeState(installed: [record], bundles: [bundle.id.rawValue: installed], working: [:])
        await model.launchOptionState.runtimeTask?.value
        #expect(model.launchOptionRows(for: "zzz").contains { $0.row == .metal4 && !$0.needsNewerRuntime })
        #expect(model.hasChangedLaunchOptions("zzz"))
        try await model.flushLaunchSettings()
    }

    private func fixture(manifest: RuntimeManifest? = nil) throws -> AppModel {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MacGacha-LaunchOptions-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return AppModel(paths: AppPaths(root: root), manifest: try manifest ?? RuntimeManifest(components: []),
            services: PreviewRuntimeServices(), defaults: nil)
    }
}

private final class LaunchOptionsTestResources {}
