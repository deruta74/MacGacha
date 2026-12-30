// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore
import RuntimeManager
import Testing
@testable import Launch

@Suite struct IssueFormTests {
    /// Match the committed GitHub template offline. Its text inputs use stable
    /// IDs, while users must select the displayed dropdown values verbatim.
    @Test func issueDraftMatchesTheRepositoryForm() throws {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        let fs = try ContainedFileSystem(root: root)
        let bytes = try fs.readFile(at: SafeRelativePath(".github/ISSUE_TEMPLATE/bug_report.yml"), maxBytes: 64 << 10)
        let form = String(decoding: bytes, as: UTF8.self)
        let environment = LaunchEnvironment(macOSVersion: "27.3", macOSBuild: "26C62", appVersion: "0.5.1", legacy: false)
        let problems: [LaunchIssueContext.Problem] = FreezeStage.allCases.map { .freeze($0) } +
            [.failure(.prepare, .runtime), .failure(.restore, .unknown)]
        for game in GameDefinition.all {
            for backend in [RuntimeBackend.dxmt, .d3dmetal] {
                var settings = LaunchSettings.defaults(for: game.id)
                settings.backend = backend
                let config = LaunchConfiguration(gameBuild: "1.0.0", bundleID: "runtime", runtimeProfileID: "profile",
                    runtimeDigest: try Digest(algorithm: .sha256, hex: String(repeating: "a", count: 64)),
                    componentIDs: ["wine-11.22-macgacha-1.4"], compatibilityComponentIDs: [:],
                    recipeVersion: 1, settings: settings, environment: environment)
                for problem in problems {
                    let context = LaunchIssueContext(game: game, configuration: config, problem: problem)
                    let draft = LaunchIssueDraft(hardwareModel: "Mac16,1", chip: "Apple M4", memoryBytes: 24 << 30,
                        current: environment, context: context)
                    let url = try #require(draft.url)
                    #expect(url.query?.contains("template=bug_report.yml") == true)
                    #expect(draft.fields.count == 8)
                    #expect(draft.choices.count == 3)
                    for field in (draft.fields + draft.choices) where field.id != "title" {
                        let block = try #require(form.components(separatedBy: "\n  - type: ").first {
                            $0.contains("\n    id: \(field.id)\n")
                        })
                        #expect(block.contains("label: \(field.label)\n"))
                        if block.hasPrefix("dropdown\n") {
                            #expect(draft.choices.contains { $0.id == field.id })
                            #expect(block.contains("- \(field.value)\n") || block.contains("- \"\(field.value)\"\n"))
                        } else {
                            #expect(block.hasPrefix("input\n") || block.hasPrefix("textarea\n"))
                        }
                    }
                }
            }
        }
    }
}
