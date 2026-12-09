// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import Testing
@testable import RuntimeManager

@Suite struct GameDataTransferTests {
    private let key = #"Software\miHoYo\PetitPlanet"#
    private let album15 = "UserLocalData_111_20015_h2202574280"
    private let album27 = "UserLocalData_111_20027_h2202574306"
    private let album38 = "UserLocalData_111_20038_h2202574343"

    @Test(arguments: [
        ("petit-planet-d3dmetal-wine11.22mg1.2-gptk4.0b3-macgacha0.1.2", "petit-planet", true),
        ("genshin-d3dmetal", "genshin", true),
        ("hi3-jp-dxmt-wine11.22mg1.1-dxmt0.80", "hi3-jp", true),
        ("hi3-dxmt", "hi3", true),
        ("petit-planet-cn-d3dmetal-x", "petit-planet", false),
        ("hi3-jp-dxmt-x", "hi3", false),
        (".petit-planet-d3dmetal-retired", "petit-planet", false),
        ("petit-planet-other", "petit-planet", false),
        ("petit-planet-d3dmetallic", "petit-planet", false),
        ("petit-planet-dxmtish-x", "petit-planet", false),
    ])
    func sourceNamesExcludeOtherEditions(name: String, gameID: String, expected: Bool) {
        #expect(GameDataTransfer.isSourcePrefixName(name, gameID: gameID) == expected)
    }

    @Test func addsOnlyMissingValues() throws {
        let added = WineRegistryValue(name: "B", type: 4, data: Data([3, 0, 0, 0]))
        let plan = try plan(current: [key: [value("A", "1")]], sources: [
            source([key: [value("A", "2"), added]]),
        ])
        #expect(plan.additions == [key: [added]])
        #expect(plan.valueCount == 1)
        #expect(plan.albumEntryCount == 0)
    }

    @Test func takesGameKeysOfAnyCompanyAndSDKOnly() throws {
        let included = [
            #"Software\Cognosphere\PetitPlanet"#,
            #"software\Cognosphere\petitplanet\settings"#,
            #"Software\miHoYoSDK\x"#,
        ]
        let excluded = [
            #"Software\Wine\Fonts"#, #"Software\miHoYo\Genshin Impact"#,
            #"Software\miHoYoSDKExtra\x"#, #"Software\miHoYo\PetitPlanet2"#,
            #"System\miHoYo\PetitPlanet"#, #"Software\\PetitPlanet"#,
        ]
        let values = [value("A", "1")]
        let plan = try plan(sources: [
            source(Dictionary(uniqueKeysWithValues: (included + excluded).map { ($0, values) })),
        ])
        #expect(plan.additions == Dictionary(uniqueKeysWithValues: included.map { ($0, values) }))
    }

    @Test func neverCarriesWebViewRenderValues() throws {
        let allowed = value("Renderer", "keep")
        let plan = try plan(sources: [source([key: [
            value("MIHOYOSDK_WEBVIEW_RENDER_METHOD_h1", "skip"),
            value("HOYO_WEBVIEW_RENDER_METHOD_ABTEST_1", "skip"),
            value("webview_render_method", "skip"),
            allowed,
        ]])])
        #expect(plan.additions == [key: [allowed]])
    }

    @Test func newestSourceWins() throws {
        let sources = [
            source([key: [value("B", "old"), value("C", "only in old")]], seconds: 1),
            source([key: [value("B", "new")]], seconds: 2),
        ]
        for order in [sources, Array(sources.reversed())] {
            let plan = try plan(sources: order)
            #expect(plan.additions == [key: [value("B", "new"), value("C", "only in old")]])
            #expect(plan.valueCount == 2)
        }
    }

    @Test func caseInsensitiveMatchesUseCurrentKeyAndSourceValueSpelling() throws {
        let sourceKey = key.lowercased()
        let plan = try plan(current: [key: [value("A", "current")]], sources: [
            source([sourceKey: [value("a", "old"), value("b", "new")]], seconds: 2),
            source([key: [value("B", "older"), value("C", "only in old")]], seconds: 1),
        ])
        #expect(plan.additions == [key: [value("b", "new"), value("C", "only in old")]])
    }

    @Test func productNamesUseRegistryComponentsNotGraphemes() throws {
        let cnPath = "Software\\\u{301}Company\\星布谷地\\Settings"
        let values = [value("A", "1")]
        let plan = try GameDataTransfer.plan(
            current: [:], sources: [source([cnPath: values])], product: "星布谷地", albumPhotoExists: nil
        )
        #expect(plan.additions == [cnPath: values])
    }

    @Test func albumMergesByIDWithPhotoFilter() throws {
        let plan = try plan(current: [key: [
            value(album38, "[3]", nul: true), value(album15, #"{"3":"c"}"#, nul: true),
        ]], sources: [source([key: [
            value(album38, "[1,2,3]"),
            value(album15, #"{"1":"a","2":"b"}"#),
            value(album27, #"{"1":{"taskId":7,"taskPhotoIndex":1}}"#, nul: true),
        ]])], photos: ["111": ["1", "3"]])
        #expect(plan.additions == [key: [
            value(album38, "[3,1]", nul: true),
            value(album15, #"{"3":"c","1":"a"}"#, nul: true),
            value(album27, #"{"1":{"taskId":7,"taskPhotoIndex":1}}"#, nul: true),
        ]])
        #expect(plan.valueCount == 0)
        #expect(plan.albumEntryCount == 3)
    }

    @Test func albumSkipsOtherAccounts() throws {
        let other = "UserLocalData_222_20015_h2202574280"
        let current = [key: [value(other, #"{"3":"c"}"#)]]
        let sources = [source([key: [value(album15, #"{"1":"a","2":"b"}"#)]])]
        #expect(try plan(current: current, sources: sources, photos: ["222": ["1", "2"]]).isEmpty)
        let plan = try plan(current: current, sources: sources, photos: ["111": ["1"], "222": ["2"]])
        #expect(plan.additions == [key: [value(album15, #"{"1":"a"}"#)]])
        #expect(plan.albumEntryCount == 1)
    }

    @Test func albumWrongShapeIsLeftUntouched() throws {
        let allowed = value("B", "keep")
        let plan = try plan(current: [key: [
            value(album38, "[3]"), value(album15, "not json"),
        ]], sources: [source([key: [
            value(album38, #"{"1":"a"}"#),
            value(album15, #"{"1":"a"}"#),
            value(album27, #"{"1":true}"#, type: 1),
            allowed,
        ]])], photos: ["111": ["1"]])
        #expect(plan.additions == [key: [allowed]])
        #expect(plan.albumEntryCount == 0)
    }

    @Test func albumMatchesCaseAndKeepsSourceNUL() throws {
        let sourceName = album38.uppercased()
        let plan = try plan(current: [key: [value(album38, "[3]")]], sources: [
            source([key.lowercased(): [value(sourceName, "[1]", nul: true)]]),
        ], photos: ["111": ["1"]])
        #expect(plan.additions == [key: [value(sourceName, "[3,1]", nul: true)]])
        #expect(plan.albumEntryCount == 1)
    }

    @Test(arguments: [true, false])
    func albumKeepsNULOnlyFromContributingOlderSource(olderPhotoExists: Bool) throws {
        let plan = try plan(current: [key: [value(album38, "[3]")]], sources: [
            source([key: [value(album38, "[1]", nul: true)]], seconds: 1),
            source([key: [value(album38, "[2]")]], seconds: 2),
        ], photos: ["111": olderPhotoExists ? ["1", "2"] : ["2"]])
        let expected = olderPhotoExists ? value(album38, "[3,2,1]", nul: true) : value(album38, "[3,2]")
        #expect(plan.additions == [key: [expected]])
        #expect(plan.albumEntryCount == (olderPhotoExists ? 2 : 1))
    }

    @Test func onlyDecimalObjectKeysAreCarriedAndRejectedSourcesDoNotChooseSpelling() throws {
        let newerKey = key.lowercased()
        let plan = try plan(sources: [
            source([newerKey: [value(album15, #"{"../1":"not a photo ID"}"#)]], seconds: 2),
            source([key: [value(album15, #"{"1":"photo","":"not a photo ID"}"#)]], seconds: 1),
        ], photos: ["111": ["../1", "1", ""]])
        #expect(plan.additions == [key: [value(album15, #"{"1":"photo"}"#)]])
        #expect(plan.albumEntryCount == 1)
    }

    @Test func albumKeepsObjectOrderAndExactLargeIDs() throws {
        let largeID = "9007199254740993"
        let plan = try plan(current: [key: [
            value(album15, #" { "9": "a, } \"keep\"", "4": "b" } "#),
            value(album38, "[9007199254740992]"),
        ]], sources: [source([key: [
            value(album15, #"{"2": {"x": [1, 2]}, "9":"replace?", "\u0031":"c"}"#),
            value(album38, "[\(largeID),9007199254740992,\(largeID)]"),
        ]])], photos: ["111": ["1", "2", "4", "9", largeID]])
        #expect(plan.additions == [key: [
            value(album15, #"{"9":"a, } \"keep\"","4":"b","2":{"x":[1,2]},"\u0031":"c"}"#),
            value(album38, "[9007199254740992,\(largeID)]"),
        ]])
        #expect(plan.albumEntryCount == 3)
    }

    @Test func albumCombinesSourcesInRecencyOrderAndUsesOrdinaryRuleWhenDisabled() throws {
        let newest = value(album27, #"{"2":"new","3":"gone"}"#, nul: true)
        let older = value(album27, #"{"1":"old","2":"older"}"#)
        let sources = [source([key: [older]], seconds: 1), source([key: [newest]], seconds: 2)]
        let albumPlan = try plan(sources: sources, photos: ["111": ["1", "2"]])
        #expect(albumPlan.additions == [key: [value(album27, #"{"2":"new","1":"old"}"#, nul: true)]])
        #expect(albumPlan.albumEntryCount == 2)
        #expect(albumPlan.valueCount == 0)

        let ordinaryPlan = try plan(sources: sources)
        #expect(ordinaryPlan.additions == [key: [newest]])
        #expect(ordinaryPlan.valueCount == 1)
        #expect(ordinaryPlan.albumEntryCount == 0)
    }

    @Test(arguments: ["[true]", "[1.0]", "[1e0]", "[1,]", #"["1"]"#])
    func invalidAlbumIDsDoNotReplaceValidOlderData(invalid: String) throws {
        let plan = try plan(sources: [
            source([key: [value(album38, "[1]")]], seconds: 1),
            source([key: [value(album38, invalid)]], seconds: 2),
        ], photos: ["111": ["1"]])
        #expect(plan.additions == [key: [value(album38, "[1]")]])
        #expect(plan.albumEntryCount == 1)
    }

    @Test func mergedValueStaysWithinRegistryValueBudget() throws {
        let large = String(repeating: "a", count: 600_000)
        let plan = try plan(current: [key: [value(album15, #"{"1":"\#(large)"}"#)]], sources: [
            source([key: [value(album15, #"{"2":"\#(large)"}"#)]], seconds: 2),
            source([key: [value(album15, #"{"3":"small"}"#)]], seconds: 1),
        ], photos: ["111": ["2", "3"]])
        #expect(plan.additions == [key: [value(album15, #"{"1":"\#(large)","3":"small"}"#)]])
        #expect(plan.albumEntryCount == 1)
    }

    @Test func distinctWineValueNamesDoNotCollapseThroughUnicodeExpansion() throws {
        let plan = try plan(current: [key: [value("MASSE", "current"), value("é", "current")]], sources: [
            source([key: [value("Maße", "old"), value("e\u{301}", "old")]]),
        ])
        #expect(plan.additions[key]?.map(\.data) == [Data("old".utf8), Data("old".utf8)])
        #expect(plan.valueCount == 2)
    }

    @Test(arguments: [false, true]) func wineLowercaseMatchingPreservesCurrentValue(existingKeyUsesOtherCase: Bool) throws {
        let currentKey = key + "\\\u{1F88}"
        let sourceKey = existingKeyUsesOtherCase ? key + "\\\u{1F80}" : currentKey
        let result = try plan(current: [currentKey: [value("\u{1F88}", "current")]], sources: [
            source([sourceKey: [value("\u{1F80}", "old")]]),
        ])
        #expect(result.isEmpty)
    }

    @Test func idempotent() throws {
        let current = [key: [value(album38, "[3]"), value("A", "current")]]
        let sources = [source([key: [value(album38, "[1,3]"), value("B", "new")]])]
        let photos: [String: Set<String>] = ["111": ["1", "3"]]
        let first = try plan(current: current, sources: sources, photos: photos)
        #expect(!first.isEmpty)
        let applied = [key: [value("A", "current")] + (first.additions[key] ?? [])]
        #expect(try plan(current: applied, sources: sources, photos: photos).isEmpty)
    }

    private func value(_ name: String, _ bytes: String, type: UInt32 = 3, nul: Bool = false) -> WineRegistryValue {
        WineRegistryValue(name: name, type: type, data: Data((nul ? bytes + "\0" : bytes).utf8))
    }

    private func source(_ values: [String: [WineRegistryValue]], seconds: TimeInterval = 1) -> GameDataSource {
        GameDataSource(name: "petit-planet-d3dmetal-\(seconds)", modified: Date(timeIntervalSince1970: seconds), values: values)
    }

    private func plan(
        current: [String: [WineRegistryValue]] = [:],
        sources: [GameDataSource],
        photos: [String: Set<String>]? = nil
    ) throws -> GameDataPlan {
        let exists: ((String, String) -> Bool)? = photos.map { accounts in
            { account, id in accounts[account]?.contains(id) == true }
        }
        return try GameDataTransfer.plan(current: current, sources: sources, product: "PetitPlanet", albumPhotoExists: exists)
    }
}
