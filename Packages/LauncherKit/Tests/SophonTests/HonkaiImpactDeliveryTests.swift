// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import DownloadEngine
import Foundation
import Testing
import LauncherCore
import Sophon

@Test func selectsTheRequestedServerWhenGamesShareABiz() async throws {
    let api = DeliveryAPI(http: deliveryHTTP(branches: branchesJSON(otherBiz: "test_global"),
        config: configJSON(otherBiz: "test_global")))
    let branch = try await api.branch(biz: "test_global", gameID: "test-id")
    let config = try await api.config(biz: "test_global", gameID: "test-id")
    #expect(branch.gameID == "test-id")
    #expect(config.executable.description == "bin/Test.exe")
    await #expect(throws: LauncherError.io("delivery branch unavailable")) {
        try await api.branch(biz: "test_global", gameID: "missing")
    }
}

@Test(arguments: HonkaiImpactServer.allCases)
func honkaiImpactDeliveryHostsAreExactAndGlobalOnly(server: HonkaiImpactServer) throws {
    let host = server.deliveryHost
    #expect(DeliveryHostPolicy.allows(try #require(URL(string: "https://\(host)/manifest"))))
    #expect(!DeliveryHostPolicy.allows(try #require(URL(string: "https://\(host)/manifest")), region: .mainlandChina))
    for address in ["https://sub.\(host)/", "https://\(host).example.invalid/", "http://\(host)/",
         "https://user@\(host)/", "https://\(host):8443/"] {
        #expect(!DeliveryHostPolicy.allows(try #require(URL(string: address))))
    }
}

@Test func honkaiImpactChinaDeliveryHostIsExactAndRegional() throws {
    let host = "autopatchcn.bh3.com"
    for address in ["https://\(host)/manifest", "https://\(host):443/chunk"] {
        let url = try #require(URL(string: address))
        #expect(DeliveryHostPolicy.allows(url, region: .mainlandChina))
        #expect(!DeliveryHostPolicy.allows(url, region: .global))
    }
    for address in ["https://sub.\(host)/", "https://\(host).example.invalid/", "http://\(host)/",
         "https://user@\(host)/", "https://\(host):8443/"] {
        #expect(!DeliveryHostPolicy.allows(try #require(URL(string: address)), region: .mainlandChina))
    }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MACGACHA_LIVE_HI3"] == "1"), .timeLimit(.minutes(10)))
func honkaiImpactGlobalWindowsManifests() async throws {
    let http = DeliveryHostPolicy.makeHTTPClient()
    defer { http.invalidate() }
    let api = DeliveryAPI(http: http)
    let areaPath = try SafeRelativePath("pkg_area_name")
    var areaDigests: Set<Digest> = []
    for server in HonkaiImpactServer.allCases {
        let definition = try #require(GameDefinition.find(server.rawValue))
        let branches = try await api.branches(biz: definition.biz, gameID: server.gameID)
        let branch = branches.main
        let config = try await api.config(biz: definition.biz, gameID: server.gameID)
        #expect(branch.gameID == server.gameID)
        #expect(config.executable.description == "BH3.exe")
        #expect(!config.enableLdiff)
        let voiceCount = branch.categories.filter(\.isAudio).count
        #expect(voiceCount == 0)
        let build = try await api.build(branch)
        #expect(build.tag == branch.tag)
        let categories = try SophonPlanner.selectCategories(branch, build: build, voices: [])
        #expect(categories.count == build.categories.count)
        var target: [PlannedCategory] = []
        for category in categories {
            let manifest = try await api.manifest(category).manifest
            target.append(PlannedCategory(category: category, manifest: manifest))
        }
        let plan = try SophonPlanner.fullPlan(id: SafeIdentifier(server.rawValue), target: target)
        #expect(plan.files.contains { $0.path == config.executable })
        let marker = try #require(plan.files.first { $0.path == areaPath })
        var digest = StreamingHasher(.md5)
        digest.update(Data(server.packageName.utf8))
        #expect(marker.digest == digest.finalize())
        areaDigests.insert(marker.digest)
        print("\(server.rawValue): \(branch.tag), \(categories.count) manifests, \(voiceCount) voice categories, pkg_area_name verified, pre-download offered: \(branches.preDownload != nil)")
        if server == .europeAmericas {
            if let directory = ProcessInfo.processInfo.environment["MACGACHA_HI3_ADOPT_EVIDENCE"] {
                let fs = try ContainedFileSystem(root: URL(fileURLWithPath: directory, isDirectory: true))
                let bytes = try await BlockingIO.run { try fs.pinRoot().readFile(at: areaPath, maxBytes: 256) }
                #expect(bytes == Data(server.packageName.utf8))
                print("Local Europe & Americas area marker matches its manifest")
            }
            if let directory = ProcessInfo.processInfo.environment["MACGACHA_HI3_INSTALLATION"] {
                let fs = try ContainedFileSystem(root: URL(fileURLWithPath: directory, isDirectory: true))
                let report = try await Verifier().verify(fs: fs, files: plan.files.map(ManifestFile.init))
                print("Verified \(report.checkedFiles) files and \(report.checkedBytes) bytes")
                #expect(report.problems.isEmpty)
            }
        }
    }
    #expect(areaDigests.count == HonkaiImpactServer.allCases.count)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MACGACHA_LIVE_HI3"] == "1"), .timeLimit(.minutes(10)))
func honkaiImpactMainlandChinaWindowsManifests() async throws {
    let region = Region.mainlandChina
    let game = try #require(GameDefinition.find("hi3-cn"))
    let http = DeliveryHostPolicy.makeHTTPClient(region: region)
    defer { http.invalidate() }
    let api = DeliveryAPI(http: http, region: region)
    let branch = try await api.branches(biz: game.biz, gameID: game.gameID).main
    let config = try await api.config(biz: game.biz, gameID: game.gameID)
    #expect(branch.gameID == "osvnlOc0S8")
    #expect(config.executable.description == "BH3.exe" && !config.enableLdiff)
    #expect(branch.categories.allSatisfy { !$0.isAudio && $0.inFullScenario })
    let build = try await api.build(branch)
    let categories = try SophonPlanner.selectCategories(branch, build: build, voices: [])
    #expect(build.tag == branch.tag)
    #expect(categories.count == 2 && Set(categories.map(\.matchingField)) == ["asb", "game"])
    var target: [PlannedCategory] = []
    for category in categories {
        #expect(category.manifestPrefix.host == "autopatchcn.bh3.com" && category.chunkPrefix.host == "autopatchcn.bh3.com")
        let manifest = try await api.manifest(category).manifest
        target.append(PlannedCategory(category: category, manifest: manifest))
    }
    let plan = try SophonPlanner.fullPlan(id: SafeIdentifier(game.id), target: target)
    #expect(plan.files.contains { $0.path == config.executable })
    print("\(game.id): \(branch.tag), \(categories.count) full manifests, no game chunks requested")
}
