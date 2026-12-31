// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import Testing
import LauncherCore
import RuntimeManager
import TestSupport
@testable import Launch

@Suite struct SurroundSettingsTests {
    @Test func legacyDefaultsAndPerEditionRoundTrip() async throws {
        let old = try JSONDecoder().decode(LaunchSettings.self, from: Data(#"{"backend":"d3dmetal"}"#.utf8))
        #expect(!old.surroundSound && !old.surroundSystemSpatial)
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as? [String: Any]
        #expect(encoded?["surroundSystemSpatial"] as? Bool == false)
        #expect(!old.surroundLowLatency && old.surroundFocusedLeadMs == nil && old.surroundUnfocusedLeadMs == nil)
        #expect(encoded?["surroundLowLatency"] as? Bool == false)
        #expect(encoded?["surroundFocusedLeadMs"] is NSNull && encoded?["surroundUnfocusedLeadMs"] is NSNull)
        let bytes = Data(#"{"backend":"d3dmetal","surroundFocusedLeadMs":-1,"surroundUnfocusedLeadMs":5000}"#.utf8)
        let bounded = try JSONDecoder().decode(LaunchSettings.self, from: bytes)
        #expect(bounded.surroundFocusedLeadMs == 60 && bounded.surroundUnfocusedLeadMs == 1000)
        for game in GameDefinition.all { #expect(!LaunchSettings.defaults(for: game.id).surroundSound) }
        try await BlockingIO.run {
            let temp = try TempDir(), store = LaunchSettingsStore(paths: AppPaths(root: temp.url))
            var chosen = LaunchSettings.defaults(for: "genshin"); chosen.surroundSound = true
            chosen.surroundSystemSpatial = true
            chosen.surroundLowLatency = true
            chosen.surroundFocusedLeadMs = 125
            chosen.surroundUnfocusedLeadMs = 220
            let dump = String(describing: chosen)
            #expect(dump.contains("surroundLowLatency: true"))
            #expect(dump.contains("surroundFocusedLeadMs: Optional(125)"))
            #expect(dump.contains("surroundUnfocusedLeadMs: Optional(220)"))
            #expect(String(describing: chosen).contains("surroundSystemSpatial: true"))
            try store.save(chosen, for: "genshin")
            #expect(try store.load("genshin") == chosen)
            #expect(try !store.load("genshin-cn").surroundSound)
            #expect(try !store.load("genshin-cn").surroundSystemSpatial)
            #expect(try JSONDecoder().decode(LaunchSettings.self, from: JSONEncoder().encode(chosen)) == chosen)
        }
    }

    @Test(arguments: GameDefinition.all, [RuntimeBackend.dxmt, .d3dmetal])
    func eligibilityAndRequirementsShareOneRule(game: GameDefinition, backend: RuntimeBackend) throws {
        let eligible = (game.family == .genshin || game.family == .zzz) && backend == .d3dmetal
        #expect(LaunchResolver.offersSurroundSound(game.id, backend: backend, runtimeBundleID: SurroundAudio.bundleID,
            operatingSystemVersion: macOS26) == eligible)
        #expect(!LaunchResolver.offersSurroundSound(game.id, backend: backend, runtimeBundleID: "other", operatingSystemVersion: macOS26))
        let recipe = try #require(Recipes.recipe(for: game.id))
        var settings = LaunchSettings.defaults(for: game.id); settings.backend = backend; settings.compatibilityPatches = false
        #expect(!LaunchResolver.requiredComponents(recipe: recipe, settings: settings, runtimeBundleID: SurroundAudio.bundleID,
            operatingSystemVersion: macOS26).contains(.surroundAudio))
        settings.surroundSound = true
        #expect(LaunchResolver.requiredComponents(recipe: recipe, settings: settings, runtimeBundleID: SurroundAudio.bundleID,
            operatingSystemVersion: macOS26).contains(.surroundAudio) == eligible)
    }
}
