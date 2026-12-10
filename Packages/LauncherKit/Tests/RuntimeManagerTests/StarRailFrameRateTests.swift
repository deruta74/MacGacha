// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import Testing
import LauncherCore
@testable import RuntimeManager

@Suite struct StarRailFrameRateTests {
    @Test func batteryRegistryRewritePreservesUnrelatedTextAndRestoresOnlyMatchingValues() throws {
        let key = #"Software\\Cognosphere\\Star Rail"#
        let unrelated = #"""
        [Software\\different] 987
        "GraphicsSettings_Model_h123"=hex:7b,7d
        """#
        let original = """
        WINE REGISTRY Version 2

        [\(key)] 123
        #time=1
        "GraphicsSettings_Model_h123"=\(binary(#"{"FPS":120,"VSync":false,"Quality":"Custom"}"#))
        "GraphicsSettings_Model_h456"=\(binary(#"{"FPS":90}"#))
        "GraphicsSettings_Model_h789"=\(binary(#"{"FPS":30}"#))
        "Other"=str:"unchanged"

        \(unrelated)

        """
        let plan = try StarRailBatteryRegistry.plan(Data(original.utf8), region: .global, cap: 30)
        #expect(plan.outcome == .applied && plan.previous == ["GraphicsSettings_Model_h123": 120, "GraphicsSettings_Model_h456": 90])
        let capped = String(decoding: try #require(plan.bytes), as: UTF8.self)
        #expect(capped.contains("[\(key)] 123\n#time=1\n"))
        #expect(capped.contains("\"Other\"=str:\"unchanged\"\n\n\(unrelated)\n"))
        #expect(capped.contains("\"GraphicsSettings_Model_h789\"=\(binary(#"{"FPS":30}"#))\n"))
        let gameEdited = capped
            .replacingOccurrences(of: "\"GraphicsSettings_Model_h456\"=\(binary(#"{"FPS":30}"#))",
                with: "\"GraphicsSettings_Model_h456\"=\(binary(#"{"FPS":60}"#))")
        let restored = try #require(try StarRailBatteryRegistry.restoring(Data(gameEdited.utf8), region: .global, cap: 30, previous: plan.previous))
        let values = try #require(try WineRegistryText.parse(String(decoding: restored, as: UTF8.self), maxValueBytes: 4096)["Software\\Cognosphere\\Star Rail"])
        let fps = Dictionary(uniqueKeysWithValues: values.compactMap { value in StarRailFrameRate.currentFPS(value.data).map { (value.name, $0) } })
        #expect(fps == ["GraphicsSettings_Model_h123": 120, "GraphicsSettings_Model_h456": 60, "GraphicsSettings_Model_h789": 30])
        let payload = try #require(values.first?.data)
        #expect(payload.last == 0)
        let json = try #require(try JSONSerialization.jsonObject(with: payload.dropLast()) as? [String: Any])
        #expect(json["VSync"] as? Bool == false && json["Quality"] as? String == "Custom")
    }

    @Test func batteryRegistryRestoreUsesCurrentPayloadAndNeverCreatesMissingValues() throws {
        let original = """
        WINE REGISTRY Version 2
        [Software\\\\miHoYo\\\\崩坏：星穹铁道] 123
        "GraphicsSettings_Model_h123"=\(binary(#"{"FPS":60,"Quality":"Updated"}"#))

        """
        let previous: [String: Double] = ["GraphicsSettings_Model_h123": 90, "GraphicsSettings_Model_h456": 120]
        let restored = try #require(try StarRailBatteryRegistry.restoring(Data(original.utf8), region: .mainlandChina, cap: 60, previous: previous))
        let values = try #require(try WineRegistryText.parse(String(decoding: restored, as: UTF8.self), maxValueBytes: 4096)["Software\\miHoYo\\崩坏：星穹铁道"])
        #expect(values.map(\.name) == ["GraphicsSettings_Model_h123"])
        let payload = try #require(values.first?.data)
        #expect(StarRailFrameRate.currentFPS(payload) == 90)
        let json = try #require(try JSONSerialization.jsonObject(with: payload.dropLast()) as? [String: Any])
        #expect(json["Quality"] as? String == "Updated")
        #expect(try StarRailBatteryRegistry.restoring(restored, region: .mainlandChina, cap: 60, previous: previous) == nil)
    }

    @Test func batteryRegistryRejectsRewriteThatExceedsPayloadLimit() throws {
        let json = #"{"FPS":120,"Path":""# + String(repeating: "/", count: 600_000) + #""}"#
        #expect(json.utf8.count + 1 <= StarRailFrameRate.maximumPayloadBytes)
        let original = """
        WINE REGISTRY Version 2
        [Software\\\\Cognosphere\\\\Star Rail] 123
        "GraphicsSettings_Model_h123"=\(binary(json))

        """
        #expect(throws: LauncherError.self) {
            _ = try StarRailBatteryRegistry.plan(Data(original.utf8), region: .global, cap: 30)
        }
    }

    private func binary(_ json: String) -> String {
        "hex:" + (Array(json.utf8) + [0]).map { String(format: "%02x", $0) }.joined(separator: ",")
    }

    @Test(arguments: [false, true]) func rewritePreservesOtherKeysAndTerminator(terminated: Bool) throws {
        var input = Data(#"{"FPS":60,"EnableVSync":false,"RenderScale":1.0,"Other":{"values":[1,"keep",null]}}"#.utf8)
        if terminated { input.append(0) }
        let output = try #require(StarRailFrameRate.rewrite(input, fps: 120))
        #expect((output.last == 0) == terminated)
        let decoded = try #require(JSONSerialization.jsonObject(with: terminated ? output.dropLast() : output) as? [String: Any])
        var before = try #require(JSONSerialization.jsonObject(with: terminated ? input.dropLast() : input) as? [String: Any])
        before["FPS"] = 120
        #expect(NSDictionary(dictionary: decoded).isEqual(to: before))
    }
    @Test func malformedValueIsReportedAndUntouched() {
        for text in ["not json", #"{"EnableVSync":false}"#, #"{"FPS":false}"#, #"{"FPS":"60"}"#, #"{"FPS":null}"#, "[]"] {
            let input = Data(text.utf8)
            #expect(StarRailFrameRate.rewrite(input, fps: 120) == nil)
            #expect(input == Data(text.utf8))
        }
    }
    @Test func parseQueryFindsAllModelValues() {
        let output = """
        HKEY_CURRENT_USER\\Software\\Cognosphere\\Star Rail
            GraphicsSettings_Model_h1234    REG_BINARY    7b22465053223a36307d00
            Unrelated    REG_BINARY    DEADBEEF
            GraphicsSettings_Model_h5678    REG_BINARY    7B22465053223A3132307D
            GraphicsSettings_Model_h9999    REG_SZ    not binary
        """
        let values = StarRailFrameRate.parseQuery(output)
        #expect(values.map(\.name) == ["GraphicsSettings_Model_h1234", "GraphicsSettings_Model_h5678"])
        #expect(values.map(\.hex) == ["7b22465053223a36307d00", "7B22465053223A3132307D"])
    }
}
