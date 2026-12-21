// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import AppKit
import Diagnostics
import Foundation
import Launch
import LauncherCore
import RuntimeManager
import Testing
@testable import MacGacha

@Suite struct LaunchIssueDraftTests {
    private let system = SystemInfo(macOSVersion: "27.3.0", macOSBuild: "26C62", hardwareModel: "Mac16,1",
        chip: "Apple M4 Pro", memoryBytes: 24 << 30, appVersion: "0.5.1")

    @Test @MainActor func copyUsesOnlyTheVisibleDraftOnAnIsolatedPasteboard() {
        let draft = LaunchIssueDraft(system: system, legacy: false)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        #expect(LaunchIssueSheet.copy(draft, to: board))
        #expect(board.string(forType: .string) == draft.text)
        #expect(board.string(forType: .fileURL) == nil)
    }

    @Test func diagnosticsOnlyUsesSystemFieldsAndLeavesHumanAnswersBlank() throws {
        let draft = LaunchIssueDraft(system: system, legacy: true)
        let query = try parameters(draft)
        #expect(query == [
            "template": "bug_report.yml", "mac": "Mac16,1, Apple M4 Pro, 24 GB",
            "macos": "27.3.0 (26C62)", "version": "0.5.1 (legacy)"
        ])
        #expect(draft.text.contains("24 GB"))
        #expect(!draft.text.contains("What happened?"))
        #expect(draft.choices.isEmpty)
    }

    @Test func freezeUsesTheObservedSessionAndOnlyTemplateTextFields() throws {
        let context = LaunchIssueContext(game: try #require(GameDefinition.find("petit-planet-cn")),
            configuration: try configuration(), problem: .freeze(.worldLoading))
        let draft = LaunchIssueDraft(system: system, legacy: false, context: context)
        let query = try parameters(draft)
        #expect(Set(query.keys) == ["template", "title", "mac", "macos", "version", "game-version", "wine", "what", "settings"])
        #expect(query["macos"] == "26.5.2 (25F80)")
        #expect(query["version"] == "0.5.0 (legacy)")
        #expect(query["title"]?.contains("星布谷地 (Mainland China)") == true)
        #expect(query["game-version"] == "1.2.3")
        #expect(query["wine"] == "MacGacha Wine 11.22, version 1.4")
        #expect(query["what"]?.contains("loading the world") == true)
        #expect(query["settings"]?.contains("D3DMetal") == true)
        #expect(query["settings"]?.contains("Surround 11.22-2") == true)
        #expect(query["settings"]?.contains("D3DMetal 4.0b3 (MacGacha 0.1.2)") == true)
        #expect(draft.choices.map(\.value) == ["星布谷地 (Mainland China)", "D3DMetal", "The game crashes or freezes while playing"])
        for (key, value) in query where key != "template" { #expect(draft.text.contains(value)) }
        for hidden in ["Hidden", "0123456789", "token", "UID", "profile", "/Users/", "unknownPrivateID"] {
            #expect(!draft.text.contains(hidden))
        }
    }

    @Test(arguments: GameDefinition.all)
    func everyEditionHasAnExactFormChoiceAndHI3IncludesItsServer(game: GameDefinition) throws {
        let context = LaunchIssueContext(game: game, configuration: try configuration(), problem: .freeze(.login))
        let draft = LaunchIssueDraft(system: system, legacy: false, context: context)
        let query = try parameters(draft)
        #expect(draft.choices.first?.value.contains(game.region == .global ? "Global" : "Mainland China") == true)
        if let server = game.honkaiImpactServer {
            #expect(query["game-version"] == "1.2.3 (\(server.englishDescription))")
        } else {
            #expect(query["game-version"] == "1.2.3")
        }
        #expect(query["what"]?.contains("login") == true)
    }

    @Test(arguments: [LaunchStage.preflight, .lock, .prepare, .snapshot, .proxy, .spawn, .watch, .restore, .report])
    func failureIncludesTypedStageButNoRawData(stage: LaunchStage) throws {
        let context = LaunchIssueContext(game: try #require(GameDefinition.find("starrail")), configuration: nil,
            gameVersion: "4.7.0", problem: .failure(stage, .unknown))
        let draft = LaunchIssueDraft(system: system, legacy: false, context: context)
        let query = try parameters(draft)
        #expect(query["what"]?.contains(stage.rawValue) == true)
        if stage == .watch {
            #expect(query["title"]?.contains("game process") == true)
            #expect(query["title"]?.contains("watch") == false)
        }
        #expect(query["title"]?.contains("Honkai: Star Rail (Global)") == true)
        #expect(query["game-version"] == "4.7.0")
        #expect(query["version"] == "0.5.1")
        #expect(query["wine"] == nil)
        #expect(query["settings"] == nil)
        #expect(query["checks"] == nil)
    }

    @Test func missingOrMalformedMetadataNeverLeaksOrInventsAValue() throws {
        let bad = SystemInfo(macOSVersion: "27.3 (secret)", macOSBuild: "unknownPrivateID",
            hardwareModel: "Mac16,1\nUser", chip: "Apple M4 &token=bad", memoryBytes: 0, appVersion: "0.5.1?token")
        let config = try configuration(build: "1.0&token=123", wine: "wine-11.22-macgacha-1.4-private", environment: nil)
        let context = LaunchIssueContext(game: try #require(GameDefinition.find("genshin")), configuration: config,
            problem: .freeze(.playing))
        let draft = LaunchIssueDraft(system: bad, legacy: false, context: context)
        let query = try parameters(draft)
        for field in ["mac", "macos", "version", "game-version", "wine", "token"] { #expect(query[field] == nil) }
        for word in ["private", "User", "123", "secret", "token"] { #expect(!draft.text.contains(word)) }
        let old = LaunchIssueDraft(system: system, legacy: false, context: context)
        #expect(try parameters(old)["macos"] == nil)
        #expect(try parameters(old)["version"] == nil)
    }

    @Test func environmentIsVisibleButDoesNotOfferAnUnhelpfulRetry() throws {
        let old = try configuration()
        let current = try configuration(environment: LaunchSystemInfo(system: system, legacy: false).environment)
        #expect(LaunchComparison(previous: old, current: current).changes.isEmpty)
        let rows = LaunchDiagnosticText.changedValues(previous: old, attempted: current)
        #expect(rows.map(\.field) == ["macOS", "macGacha"])
        #expect(rows.first?.previous == "26.5.2 (25F80)")
        #expect(rows.first?.attempted == "27.3.0 (26C62)")
        let legacy = try configuration(environment: nil)
        let display = LaunchDiagnosticText.configurationDisplay(legacy, manifest: nil)
        #expect(display.macOS == String(localized: "Unknown"))
        #expect(display.macGacha == String(localized: "Unknown"))
    }

    @Test func knownPriorVersionsCanBeComparedWithoutSharingIdentifiers() throws {
        let old = try configuration(build: "1.2.2", wine: "wine-11.20-macgacha-1.0",
            environment: LaunchEnvironment(macOSVersion: "26.4.0", macOSBuild: "25D4", appVersion: "0.4.0", legacy: true))
        let context = LaunchIssueContext(game: try #require(GameDefinition.find("zzz")),
            configuration: try configuration(), previous: old, problem: .freeze(.exit))
        let query = try parameters(LaunchIssueDraft(system: system, legacy: false, context: context))
        #expect(query["settings"]?.contains("26.4.0") == true)
        #expect(query["settings"]?.contains("11.20") == true)
        #expect(query["settings"]?.contains("1.2.2") == true)
        #expect(query["settings"]?.contains("unknownPrivateID") == false)
    }

    private func parameters(_ draft: LaunchIssueDraft) throws -> [String: String] {
        let url = try #require(draft.url)
        #expect(url.scheme == "https")
        #expect(url.host == "github.com")
        #expect(url.path == "/deruta74/MacGacha/issues/new")
        #expect(url.absoluteString.utf8.count < 2000)
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let items = try #require(components.queryItems)
        return Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
    }

    private func configuration(build: String = "1.2.3", wine: String = "wine-11.22-macgacha-1.4",
        environment: LaunchEnvironment? = LaunchEnvironment(macOSVersion: "26.5.2", macOSBuild: "25F80", appVersion: "0.5.0", legacy: true)) throws -> LaunchConfiguration {
        var settings = LaunchSettings.defaults(for: "genshin")
        settings.profileSlot = 3
        settings.display = DisplayChoice(id: "AB6B75BE-3FE8-4643-9CB0-57E98AED2D44", name: "/Users/Hidden/token")
        settings.surroundSound = true
        return LaunchConfiguration(gameBuild: build, gameBuildID: "UID0123456789", bundleID: "unknownPrivateID",
            runtimeProfileID: "unknownPrivateID", runtimeDigest: try Digest(algorithm: .sha256, hex: String(repeating: "a", count: 64)),
            componentIDs: [wine, "d3dmetal-4.0b3-macgacha-0.1.2", "unknownPrivateID"],
            compatibilityComponentIDs: [.surroundAudio: "surround-audio-wine-11.22-2", .jadeite: "unknownPrivateID"],
            recipeVersion: 1, settings: settings, gameModeEnabled: true, environment: environment)
    }
}
