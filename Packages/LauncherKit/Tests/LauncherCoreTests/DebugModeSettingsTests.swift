// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore
import Testing

@Suite struct DebugModeSettingsTests {
    @Test func legacySettingsDefaultToDisabled() throws {
        let settings = try decode(#"{"sessionLogsEnabled":false}"#)
        #expect(!settings.sessionLogsEnabled)
        #expect(settings.debugMode == DebugModeSettings())
        #expect(!settings.debugMode.enabled)
    }

    @Test func unknownValuesPreserveKnownPreferences() throws {
        let settings = try decode("""
            {"sessionLogsEnabled":false,"debugMode":{"enabled":true,"profile":"future","topics":["future","sound"]}}
            """)
        #expect(!settings.sessionLogsEnabled)
        #expect(settings.debugMode.enabled)
        #expect(settings.debugMode.profile == .standard)
        #expect(settings.debugMode.topics == [.sound])
    }

    @Test func malformedDebugSettingsKeepSessionLogPreference() throws {
        let settings = try decode(#"{"sessionLogsEnabled":false,"debugMode":"future"}"#)
        #expect(!settings.sessionLogsEnabled)
        #expect(settings.debugMode == DebugModeSettings())
    }

    @Test func roundTripEncodesTopicsInOrder() throws {
        var settings = GlobalLaunchSettings(sessionLogsEnabled: false)
        settings.debugMode = DebugModeSettings(enabled: true, profile: .custom,
            topics: [.sound, .errors, .metalHUD], extraChannels: "+relay")
        let data = try JSONEncoder().encode(settings)
        #expect(try JSONDecoder().decode(GlobalLaunchSettings.self, from: data) == settings)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let debug = try #require(object["debugMode"] as? [String: Any])
        #expect(debug["topics"] as? [String] == ["errors", "metalHUD", "sound"])
    }

    @Test(arguments: ["", "+relay", "warn+d3d,err+all,-heap", String(repeating: "a", count: 512)])
    func acceptsValidChannels(text: String) {
        #expect(DebugModeSettings.validChannels(text))
    }

    @Test(arguments: ["+relay +seh", "x=y", "x;y", "x\ny", "é", "+x,,+y", ",+x", "+x,", "+", "-", "bogus+d3d", "err+", "--relay", "warn+d3d+dxgi",
        String(repeating: "a", count: 513)])
    func rejectsInvalidChannels(text: String) {
        #expect(!DebugModeSettings.validChannels(text))
    }

    @Test func profileTopics() {
        let standard: Set<DebugModeSettings.Topic> = [.errors, .libraries, .processes]
        #expect(DebugModeSettings().activeTopics == standard)
        #expect(DebugModeSettings(profile: .graphics).activeTopics == standard.union([.graphics, .metalHUD]))
        #expect(DebugModeSettings(profile: .sound).activeTopics == standard.union([.sound, .systemLog]))
        #expect(DebugModeSettings(profile: .login).activeTopics == standard.union([.services]))
        #expect(DebugModeSettings(profile: .network).activeTopics == standard.union([.network]))
        #expect(DebugModeSettings(profile: .custom, topics: [.input]).activeTopics == [.input])
    }

    private func decode(_ json: String) throws -> GlobalLaunchSettings {
        try JSONDecoder().decode(GlobalLaunchSettings.self, from: Data(json.utf8))
    }
}
