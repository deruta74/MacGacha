// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import Synchronization
import Testing
import LauncherCore
import DownloadEngine
import GameLibrary
import HoYoPlayAPI
import Launch
import RuntimeManager
@testable import MacGacha

@Suite @MainActor struct AppModelRegionTests {
    @Test(arguments: ["zh_CN", "en_CN", "en_US", "zh_Hans_US", "zh_Hant_TW", "zh_Hant_HK"])
    func initialRegionUsesTerritoryNotLanguage(identifier: String) {
        let model = model(locale: Locale(identifier: identifier))
        #expect(model.region == (identifier.hasSuffix("_CN") ? .mainlandChina : .global))
        #expect(model.regionIsBeta == (model.region == .mainlandChina))
    }

    @Test func regionPersistsAndOverridesLaterLocaleChanges() throws {
        let name = "MacGacha-RegionTests-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let first = model(defaults: defaults, locale: Locale(identifier: "en_CN"))
        #expect(first.region == .mainlandChina)
        #expect(defaults.string(forKey: "region") == Region.mainlandChina.rawValue)
        let second = model(defaults: defaults, locale: Locale(identifier: "en_US"))
        #expect(second.region == .mainlandChina)
        second.region = .global
        #expect(defaults.string(forKey: "region") == Region.global.rawValue)
        #expect(model(defaults: defaults, locale: Locale(identifier: "zh_CN")).region == .global)
    }

    @Test func invalidStoredRegionFallsBackToLocale() throws {
        let name = "MacGacha-InvalidRegion-\(UUID())", defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("unknown", forKey: "region")
        #expect(model(defaults: defaults, locale: Locale(identifier: "zh_CN")).region == .mainlandChina)
        #expect(defaults.string(forKey: "region") == Region.mainlandChina.rawValue)
    }

    @Test func visibleGamesHaveEditionNamesOrderAndSharedTints() throws {
        let model = model()
        #expect(LauncherGame.all.map(\.id) == GameDefinition.all.map(\.id))
        #expect(model.visibleGames.map(\.id) == ["genshin", "starrail", "zzz"] + HonkaiImpactServer.allCases.map(\.rawValue) + ["petit-planet"])
        #expect(model.launcherCards.map(\.id) == [
            "genshin", "starrail", "zzz", "hi3", "petit-planet", "honkai-nexus-anima"
        ])
        model.region = .mainlandChina
        #expect(model.visibleGames.map(\.id) == ["genshin-cn", "starrail-cn", "zzz-cn", "hi3-cn", "petit-planet-cn"])
        #expect(model.launcherCards.map(\.id) == [
            "genshin-cn", "starrail-cn", "zzz-cn", "hi3-cn", "petit-planet-cn", "honkai-nexus-anima-cn"
        ])
        let card = try #require(model.launcherCards.last)
        #expect(card.name == "崩坏：因缘精灵" && card.region == .mainlandChina)
        #expect(GameDefinition.find(card.id) == nil)
        #expect(model.visibleGames.allSatisfy { $0.region == .mainlandChina })
        for cn in model.visibleGames {
            let global = try #require(LauncherGame.games(in: .global).first { $0.id == String(cn.id.dropLast(3)) })
            #expect(global.tint == cn.tint && global.deepTint == cn.deepTint)
        }
        #expect(model.visibleGames[0].name == "原神")
        #expect(model.visibleGames[1].name == "崩坏：星穹铁道")
        #expect(model.visibleGames[2].name == "绝区零")
        #expect(model.visibleGames[3].name == "崩坏3")
        #expect(model.visibleGames[4].name == "星布谷地")
    }

    @Test func legacyHonkaiImpactSelectionMigratesBeforeTheRailLoads() throws {
        let name = "MacGacha-HI3Selection-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("honkai-impact-3rd", forKey: AppModel.selectedGameKey)
        let first = model(defaults: defaults)
        #expect(defaults.string(forKey: AppModel.selectedGameKey) == "hi3")
        #expect(first.selectedHonkaiServer == .europeAmericas)
        #expect(defaults.string(forKey: AppModel.honkaiServerKey) == "hi3")
        #expect(first.visibleGames.contains { $0.id == defaults.string(forKey: AppModel.selectedGameKey) })
        defaults.set("petit-planet", forKey: AppModel.selectedGameKey)
        let relaunch = model(defaults: defaults)
        #expect(defaults.string(forKey: AppModel.selectedGameKey) == "petit-planet")
        #expect(relaunch.visibleGames.contains { $0.id == "petit-planet" })
        #expect(CatalogGame(rawValue: "petit-planet") == nil)
    }

    @Test func petitPlanetAdvancesFromItsPreRegistrationBackground() async throws {
        let name = "MacGacha-PetitPlanetBackground-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("petit-planet", forKey: "selectedGame")
        defaults.set("second", forKey: "lastBackgroundID.petit-planet")

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        defer { try? FileManager.default.removeItem(at: directory) }
        // Pre-registration cached two catalog cards and did not record an edition registry.
        try await BlockingIO.run {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let fs = try ContainedFileSystem(root: directory)
            let png = Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])
            var assets: [String: [String: Any]] = [:]
            let backgrounds = try ["first", "second", "third"].map { id in
                let url = "https://fastcdn.hoyoverse.com/\(id).png"
                var hash = StreamingHasher(.sha256)
                hash.update(Data(url.utf8))
                let file = hash.finalize().hex + ".png"
                try fs.writeAtomically(png, to: SafeRelativePath(file))
                assets[url] = ["file": file, "fetchedAt": 1]
                return ["id": id, "background": url]
            }
            let index: [String: Any] = [
                "fetchedAt": 1, "language": "en-us", "region": "global", "catalogCardCount": 2,
                "games": ["petit-planet": ["reservationOpen": true, "backgrounds": backgrounds]],
                "assets": assets
            ]
            try fs.writeAtomically(JSONSerialization.data(withJSONObject: index), to: SafeRelativePath("art-index.json"))
        }

        let provider = GameArtService(cacheDirectory: directory, http: RegionHTTP())
        let model = model(defaults: defaults, art: [.global: provider])
        await model.loadGameArt()
        let selected = try #require(defaults.string(forKey: AppModel.selectedGameKey))
        let card = model.launcherGame(for: selected)
        #expect(card.id == "petit-planet")
        #expect(defaults.string(forKey: "lastBackgroundID.petit-planet") == "second")
        let art = try #require(model.launcherArt(for: card.id))
        #expect(art.backgrounds.map(\.id) == ["first", "second", "third"])
        #expect(art.backgrounds.allSatisfy { $0.image != nil })
        let store = UserDefaultsBackgroundSelectionStore(defaults: defaults)
        let session = BackgroundSelectionSession(store: store)
        var selection = BackgroundSelection(clock: ContinuousClock(), session: session)
        selection.update(region: .global, gameID: card.id, backgrounds: art.backgrounds, animated: true, reduceMotion: false)
        #expect(selection.slides?.current.id == "third")
        #expect(defaults.string(forKey: "lastBackgroundID.petit-planet") == "third")
        #expect(store.lastShownID(for: "petit-planet-cn") == nil)
    }

    @Test(arguments: [false, true])
    func legacyHonkaiBackgroundMigratesIndependentlyOfSelectedGame(hasCurrent: Bool) throws {
        let name = "MacGacha-HI3Background-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("starrail", forKey: AppModel.selectedGameKey)
        let store = UserDefaultsBackgroundSelectionStore(defaults: defaults)
        store.setLastShownID("first", for: "honkai-impact-3rd")
        if hasCurrent { store.setLastShownID("second", for: "hi3") }
        let model = model(defaults: defaults)
        #expect(defaults.string(forKey: AppModel.selectedGameKey) == "starrail")
        #expect(store.lastShownID(for: "hi3") == (hasCurrent ? "second" : "first"))
        let slides = ["first", "second", "third"].map { GameBackground(id: $0, image: URL(filePath: "/inert/\($0).png")) }
        model.applyArt(["hi3": GameArt(backgrounds: slides)], in: .global)
        let art = try #require(model.launcherArt(for: "hi3"))
        var selection = BackgroundSelection(clock: ContinuousClock(), session: BackgroundSelectionSession(store: store))
        selection.update(region: .global, gameID: "hi3", backgrounds: art.backgrounds, animated: true, reduceMotion: false)
        #expect(selection.slides?.current.id == (hasCurrent ? "third" : "second"))
        #expect(store.lastShownID(for: "honkai-impact-3rd") == "first")
    }

    @Test func honkaiServerStatusShowsLaunchPreparationAfterSwitching() throws {
        let model = model()
        let record = GameRecord(installPath: URL(filePath: "/inert/hi3-jp"), ownership: .created,
            executable: try SafeRelativePath("BH3.exe"),
            installed: InstalledBuild(tag: "9.1.0", buildID: "synthetic", categories: [], voices: []),
            installIdentity: FileSystemIdentity(volumeUUID: nil, device: 1, inode: 2))
        model.setGameRecord("hi3-jp", record)
        #expect(model.honkaiServers.first { $0.server == .japan }?.status == .installed)
        model.selectHonkaiServer(.japan)
        model.launchSlotOwner = "hi3-jp"
        model.launchStates["hi3-jp"] = .starting(.preflight)
        model.selectHonkaiServer(.korea)
        #expect(model.selectedHonkaiServer == .korea)
        #expect(model.honkaiServers.first { $0.server == .japan }?.status == .inProgress)
        #expect(model.honkaiServers.first { $0.server == .korea }?.status == nil)
        #expect(model.launchSlotOwner == "hi3-jp")
        model.launchStates["hi3-jp"] = .running
        #expect(model.honkaiServers.first { $0.server == .japan }?.status == .playing)
    }

    @Test func honkaiServerListUsesTheOnlyInstalledServerAndKeepsOneCard() throws {
        let model = model()
        #expect(model.honkaiServers.map(\.id) == ["hi3", "hi3-jp", "hi3-kr", "hi3-sea", "hi3-tw"])
        #expect(model.honkaiServers.map(\.description) == ["Europe & Americas Servers", "JP Server", "KR Server", "SEA Server", "Traditional Chinese Server"])
        #expect(model.selectedHonkaiServer == .europeAmericas)
        let japan = try #require(GameDefinition.find("hi3-jp"))
        let korea = try #require(GameDefinition.find("hi3-kr"))
        func installed(_ game: GameDefinition) throws -> GameRecord {
            GameRecord(installPath: URL(filePath: "/inert/\(game.id)"), ownership: .created,
                executable: try SafeRelativePath(game.executableName),
                installed: InstalledBuild(tag: "9.1.0", buildID: "synthetic", categories: [], voices: []),
                installIdentity: FileSystemIdentity(volumeUUID: nil, device: 1, inode: 2))
        }
        model.setGameRecord(japan.id, try installed(japan))
        #expect(model.selectedHonkaiServer == .japan)
        #expect(model.honkaiServers.filter(\.isInstalled).map(\.id) == [japan.id])
        #expect(model.launcherGame(for: "hi3").id == japan.id)
        #expect(model.launcherCards.map(\.id) == ["genshin", "starrail", "zzz", japan.id, "petit-planet", "honkai-nexus-anima"])
        model.setGameRecord(korea.id, try installed(korea))
        #expect(model.selectedHonkaiServer == .europeAmericas)
        model.selectHonkaiServer(.korea)
        #expect(model.launcherGame(for: "hi3").id == korea.id)
        let selection = self.model()
        selection.setGameRecord(japan.id, try installed(japan))
        selection.rememberHonkaiServer(for: selection.launcherGame(for: "hi3").id)
        selection.setGameRecord(japan.id, nil)
        #expect(selection.selectedHonkaiServer == .japan)
    }

    @Test(arguments: HonkaiImpactServer.allCases)
    func globalSelectionRemembersTheSpecificHonkaiServer(server: HonkaiImpactServer) throws {
        let name = "MacGacha-HI3Server-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("invalid", forKey: AppModel.honkaiServerKey)
        defaults.set(server.rawValue, forKey: AppModel.selectedGameKey)
        let first = model(defaults: defaults)
        #expect(first.selectedHonkaiServer == server)
        #expect(first.launcherGame(for: server.rawValue).id == server.rawValue)
        first.selectHonkaiServer(.traditionalChinese)
        #expect(defaults.string(forKey: AppModel.selectedGameKey) == "hi3-tw")
        defaults.set("genshin", forKey: AppModel.selectedGameKey)
        let second = model(defaults: defaults)
        #expect(second.selectedHonkaiServer == .traditionalChinese)
        #expect(second.launcherGame(for: "genshin").id == "genshin")
    }

    @Test func mainlandHonkaiSelectionDoesNotChangeTheGlobalServerPreference() throws {
        let name = "MacGacha-CN-HI3-\(UUID())", defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(Region.mainlandChina.rawValue, forKey: "region")
        defaults.set("hi3-cn", forKey: AppModel.selectedGameKey)
        defaults.set("hi3-jp", forKey: AppModel.honkaiServerKey)
        let model = model(defaults: defaults)
        model.rememberHonkaiServer(for: "hi3-cn")
        #expect(model.selectedHonkaiServer == .japan)
        #expect(model.honkaiServers.map(\.id) == ["hi3", "hi3-jp", "hi3-kr", "hi3-sea", "hi3-tw"])
        #expect(model.launcherGame(for: "hi3-cn").id == "hi3-cn")
        #expect(model.editionDisplayName(model.launcherGame(for: "hi3-cn")) == "崩坏3")
        model.selectHonkaiServer(.korea)
        #expect(defaults.string(forKey: AppModel.honkaiServerKey) == "hi3-kr")
        #expect(defaults.string(forKey: AppModel.selectedGameKey) == "hi3-cn")
        model.region = .global
        #expect(model.launcherCards.map(\.id) == ["genshin", "starrail", "zzz", "hi3-kr", "petit-planet", "honkai-nexus-anima"])
    }

    @Test func mainlandHonkaiContentDoesNotFallBackToGlobal() {
        let date = Date(timeIntervalSinceReferenceDate: 10_000)
        let model = model(eventsNow: { date })
        let globalArt = GameArt(icon: URL(filePath: "/global-hi3"))
        let mainlandArt = GameArt(icon: URL(filePath: "/mainland-hi3"))
        let catalogArt = GameArt(icon: URL(filePath: "/mainland-nexus"))
        model.applyArt(["hi3": globalArt], in: .global)
        let globalEvent = GameEvent(title: "Global only", date: "", link: nil)
        let global = GameEventsSnapshot(posts: [globalEvent], region: .global, language: .enUS, fetchedAt: date)
        model.applyEvents(["hi3": global, "honkai-nexus-anima": global, "honkai-nexus-anima-cn": global], in: .global)
        #expect(model.launcherEvents(for: "honkai-nexus-anima").isEmpty)
        #expect(model.launcherArt(for: "hi3-cn") == nil)
        #expect(model.launcherEvents(for: "hi3-cn").isEmpty)
        #expect(model.launcherEvents(for: "honkai-nexus-anima-cn").isEmpty)

        model.region = .mainlandChina
        model.applyArt(["hi3-cn": mainlandArt, "honkai-nexus-anima-cn": catalogArt], in: .mainlandChina)
        let mainlandEvent = GameEvent(title: "Mainland only", date: "", link: nil)
        let mainland = GameEventsSnapshot(posts: [mainlandEvent], region: .mainlandChina, language: .zhCN, fetchedAt: date)
        model.applyEvents(["hi3-cn": mainland, "honkai-nexus-anima-cn": mainland], in: .mainlandChina)
        #expect(model.launcherArt(for: "hi3-cn") == mainlandArt)
        #expect(model.launcherArt(for: "honkai-nexus-anima-cn") == catalogArt)
        #expect(model.launcherEvents(for: "hi3-cn") == [mainlandEvent])
        #expect(model.launcherEvents(for: "honkai-nexus-anima-cn").isEmpty)
    }

    @Test func honkaiSelectionUsesServerArtworkAndCachedDescriptionsWithFallbacks() throws {
        let model = model()
        let defaultIcon = URL(filePath: "/shared-icon")
        let defaultBackground = GameBackground(id: "europe", image: URL(filePath: "/europe-background"))
        let japanBackground = GameBackground(id: "japan", image: URL(filePath: "/japan-background"))
        model.applyArt(["hi3": GameArt(icon: defaultIcon, backgrounds: [defaultBackground]),
            "hi3-jp": GameArt(backgrounds: [japanBackground])], in: .global, honkaiDescriptions: ["hi3-jp": "日本サーバー"])
        #expect(model.honkaiServers.first { $0.server == .japan }?.description == "日本サーバー")
        #expect(model.honkaiServers.first { $0.server == .korea }?.description == "KR Server")
        #expect(model.launcherArt(for: "hi3-jp")?.backgrounds == [japanBackground])
        #expect(model.launcherArt(for: "hi3-jp")?.icon == defaultIcon)
        #expect(model.launcherArt(for: "hi3-tw")?.backgrounds == [defaultBackground])
        let game = try #require(LauncherGame.all.first { $0.id == "hi3-jp" })
        #expect(model.editionDisplayName(game).contains("日本サーバー"))
        let event = GameEvent(title: "Europe", date: "", link: nil)
        let date = Date()
        model.applyEvents(["hi3": GameEventsSnapshot(posts: [event], region: .global, language: .enUS, fetchedAt: date),
            "hi3-jp": GameEventsSnapshot(posts: [], region: .global, language: .enUS, fetchedAt: date)], in: .global)
        #expect(model.launcherEvents(for: "hi3-jp").isEmpty)
        #expect(model.launcherEvents(for: "hi3-tw") == [event])
    }

    @Test(arguments: [OtherRegionActivity.downloading, .updating, .verifying, .playing, .restoring])
    func otherRegionActivityFollowsReservation(kind: OtherRegionActivity) {
        let model = model()
        switch kind {
        case .downloading, .updating, .verifying:
            model.gameOperation = GameOperationToken(id: "genshin-cn", generation: UUID(), kind: kind)
        case .playing:
            model.launchSlotOwner = "genshin-cn"; model.liveLaunchGames.insert("genshin-cn")
            model.launchStates["genshin-cn"] = .running
        case .restoring:
            model.launchSlotOwner = "genshin-cn"; model.knownEndedLaunchGames.insert("genshin-cn")
            model.launchStates["genshin-cn"] = .recoveryNeeded("pending")
        }
        #expect(model.otherRegionActivity?.game.id == "genshin-cn")
        #expect(model.otherRegionActivity?.kind == kind)
        model.region = .mainlandChina
        #expect(model.otherRegionActivity == nil)
        model.region = .global
        #expect(model.otherRegionActivity?.kind == kind)
    }

    @Test func verificationPhaseAndVerifiedEndOverrideEarlierActivity() {
        let model = model()
        model.gameOperation = GameOperationToken(id: "genshin-cn", generation: UUID(), kind: .updating)
        model.setGameState("genshin-cn", GameState(status: .installed(tag: "1"),
            activity: .working(.verifying, fraction: nil, bytesPerSecond: nil)))
        #expect(model.otherRegionActivity?.kind == .verifying)
        model.gameOperation = nil
        model.launchSlotOwner = "genshin-cn"; model.launchStates["genshin-cn"] = .running
        model.knownEndedLaunchGames.insert("genshin-cn")
        #expect(model.otherRegionActivity?.kind == .restoring)
    }

    @Test(arguments: [OtherRegionActivity.downloading, .updating, .verifying])
    func switchingRegionDoesNotCancelAnOperation(kind: OtherRegionActivity) async throws {
        let services = RegionGameServices(), model = model(services: services)
        await model.start()
        switch kind {
        case .downloading: model.installGame("genshin", voices: [], at: root, approved: true)
        case .updating: model.updateGame("genshin")
        default: model.verifyGame("genshin")
        }
        await services.operationStarted.wait()
        let token = model.gameOperation
        model.region = .mainlandChina
        await model.regionLoadTasks[.mainlandChina]?.value
        #expect(model.gameOperation == token)
        #expect(model.otherRegionActivity?.game.id == "genshin")
        #expect(model.otherRegionActivity?.kind == kind)
        #expect(await services.cancellations == 0)
        await services.completeOperation()
        await model.gameTask?.value
        #expect(model.otherRegionActivity == nil)
    }

    @Test func remoteRefreshIsLazyAndThrottledPerRegionWhileRecordsCoverEveryEdition() async {
        let services = RegionGameServices(), model = model(services: services)
        await model.start()
        #expect(Set(await services.statusReads) == Set(GameDefinition.inRegion(.global).map(\.id)))
        #expect(Set(await services.recordReads) == Set(GameDefinition.all.map(\.id)))
        #expect(model.gameRecord("genshin-cn") != nil)
        model.region = .mainlandChina
        await model.regionLoadTasks[.mainlandChina]?.value
        #expect(Set(await services.statusReads) == Set(GameDefinition.all.map(\.id)))
        #expect(model.games["starrail-cn"]?.status == .installed(tag: "1.0"))
        model.region = .global
        await model.regionLoadTasks[.global]?.value
        #expect(await services.statusReads.count == GameDefinition.all.count)
    }

    @Test func artLoadsBothCachesButRefreshesOnlySelectedRegionAndKeepsBoth() async {
        let global = RegionArt(id: "genshin"), cn = RegionArt(id: "genshin-cn")
        let model = model(art: [.global: global, .mainlandChina: cn])
        #expect(Set(model.gameArt.keys) == ["genshin", "genshin-cn"])
        await model.loadGameArt()
        #expect(global.refreshes == 1 && cn.refreshes == 0)
        #expect(global.hydrations == 1 && cn.hydrations == 1)
        #expect(model.gameArt["genshin"]?.background == global.fresh)
        model.region = .mainlandChina
        await model.loadGameArt()
        #expect(cn.refreshes == 1)
        #expect(model.gameArt["genshin-cn"]?.background == cn.fresh)
        #expect(model.gameArt["genshin"]?.background == global.fresh)
    }

    @Test func lateArtFromPreviousRegionCannotEraseCurrentRegionArt() async {
        let gate = RegionSignal(), entered = RegionSignal()
        let global = RegionArt(id: "genshin", gate: gate, entered: entered), cn = RegionArt(id: "genshin-cn")
        let model = model(art: [.global: global, .mainlandChina: cn])
        let first = Task { await model.loadGameArt() }
        await entered.wait()
        model.region = .mainlandChina
        await model.loadGameArt()
        #expect(model.gameArt["genshin-cn"]?.background == cn.fresh)
        await gate.signal(); await first.value
        #expect(model.gameArt["genshin"]?.background == global.fresh)
        #expect(model.gameArt["genshin-cn"]?.background == cn.fresh)
    }

    @Test func liveAdaptersNeverRequestCNMetadataUntilCNIsSelected() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Region-Network-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = AppPaths(root: root.appendingPathComponent("app")), http = RegionHTTP()
        let store = GameRecordStore(directory: paths.games)
        for game in GameDefinition.all {
            let install = root.appendingPathComponent(game.id)
            try await BlockingIO.run {
                let fs = try ContainedFileSystem(root: root)
                try fs.createDirectory(at: SafeRelativePath(game.id))
            }
            let record = GameRecord(installPath: install, ownership: .created, executable: try SafeRelativePath(game.executableName),
                installed: InstalledBuild(tag: "1.0", buildID: "old", categories: [], voices: []),
                installIdentity: FileSystemIdentity(volumeUUID: nil, device: 1, inode: 1))
            try await store.save(record, for: game.id)
        }
        let art: [Region: any GameArtProviding] = Dictionary(uniqueKeysWithValues: Region.allCases.map {
            ($0, GameArtService(cacheDirectory: root.appendingPathComponent("cache"), region: $0, http: http))
        })
        let model = AppModel(paths: paths, manifest: try RuntimeManifest(components: []), services: PreviewRuntimeServices(),
            defaults: nil, artServices: art, gameServices: LiveGameServices(paths: paths, http: http), locale: Locale(identifier: "en_US"))
        await model.start(); await model.loadGameArt()
        #expect(!http.requests.isEmpty)
        #expect(http.requests.allSatisfy { $0.host == Region.global.hypAPIHost })
        model.region = .mainlandChina
        await model.regionLoadTasks[.mainlandChina]?.value
        #expect(http.requests.contains { $0.host == Region.mainlandChina.hypAPIHost })
    }

    #if DEBUG
    @Test func regionDebugFlagOverridesSelectionWithoutChangingPreference() throws {
        let name = "MacGacha-DebugRegionOnly-\(UUID())", defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(Region.global.rawValue, forKey: "region")
        defaults.set("cn", forKey: "MacGachaDebugRegion")
        #expect(model(defaults: defaults).region == .mainlandChina)
        #expect(defaults.string(forKey: "region") == Region.global.rawValue)
    }

    @Test(arguments: ["playing", "launching", "launchFailed", "recoveryNeeded", "progress", "busy", "ready"])
    func debugRegionAndStatesUseVisibleGames(state: String) throws {
        let name = "MacGacha-DebugRegion-\(UUID())", defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("cn", forKey: "MacGachaDebugRegion")
        defaults.set(state, forKey: "MacGachaDebugGameState")
        defaults.set(true, forKey: "MacGachaDebugRecoveryNotice")
        let model = try #require(AppModel.debugPreview(defaults: defaults))
        #expect(model.region == .mainlandChina)
        #expect(model.visibleGames.allSatisfy { $0.region == .mainlandChina })
        #expect(model.launchStates.keys.allSatisfy { $0.hasSuffix("-cn") })
        #expect(model.launchSlotOwner.map { $0.hasSuffix("-cn") } ?? true)
        #expect(model.recoveryNotices.first?.game == "starrail-cn")
    }
    #endif

    private var root: URL { URL(fileURLWithPath: "/inert/RegionTests") }
    private func model(defaults: UserDefaults? = nil, locale: Locale = Locale(identifier: "en_US"),
        services: any GameServices = RegionGameServices(), art: [Region: any GameArtProviding] = [:],
        eventsNow: @escaping @Sendable () -> Date = Date.init) -> AppModel {
        AppModel(paths: AppPaths(root: root), manifest: try? RuntimeManifest(components: []), services: PreviewRuntimeServices(),
            defaults: defaults, artServices: art, gameServices: services, locale: locale, eventsNow: eventsNow)
    }
}

private actor RegionSignal {
    private var signaled = false
    private var waits: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        guard !signaled else { return }
        await withCheckedContinuation { waits.append($0) }
    }
    func signal() { signaled = true; let pending = waits; waits = []; for wait in pending { wait.resume() } }
}

private actor RegionGameServices: GameServices {
    let operationStarted = RegionSignal()
    private var continuation: GameEventStream.Continuation?
    private(set) var statusReads: [String] = [], recordReads: [String] = []
    private(set) var cancellations = 0
    func start() async { }
    func waitUntilIdle(_ id: String) async throws {}
    func checkForUpdate(_ id: String) async throws -> GameStatus { status(id) }
    func status(_ id: String) -> GameStatus { statusReads.append(id); return .installed(tag: "1.0") }
    func record(_ id: String) throws -> GameRecord? {
        recordReads.append(id)
        return GameRecord(installPath: URL(fileURLWithPath: "/inert/\(id)"), ownership: .created,
            executable: try SafeRelativePath("Game.exe"), installed: InstalledBuild(tag: "1.0", buildID: "1", categories: [], voices: []),
            installIdentity: FileSystemIdentity(volumeUUID: nil, device: 1, inode: 1))
    }
    func estimate(_ id: String, voices: Set<String>, at location: URL) throws -> GameEstimate { throw LauncherError.cancelled }
    func install(_ id: String, voices: Set<String>, at location: URL, approved: Bool) async -> GameEventStream { await open() }
    func adopt(_ id: String, folder: URL, voices: Set<String>) async -> GameEventStream { await open() }
    func update(_ id: String, approved: Bool) async -> GameEventStream { await open() }
    func resume(_ id: String, approved: Bool) async -> GameEventStream { await open() }
    func verify(_ id: String, mode: Verifier.Mode) async -> GameEventStream { await open() }
    func setVoices(_ id: String, _ voices: Set<String>) async -> GameEventStream { await open() }
    func uninstall(_ id: String) async throws { }
    private func open() async -> GameEventStream {
        let pair = GameEventStream.makeStream()
        continuation = pair.continuation
        pair.continuation.onTermination = { [weak self] reason in
            if case .cancelled = reason { Task { await self?.cancelled() } }
        }
        await operationStarted.signal()
        return pair.stream
    }
    private func cancelled() { cancellations += 1 }
    func completeOperation() { continuation?.yield(.phase(.completed)); continuation?.finish(); continuation = nil }
}

private final class RegionArt: GameArtProviding, Sendable {
    let id: String, fresh: URL
    private let gate: RegionSignal?, entered: RegionSignal?
    private let counts = Mutex((hydrations: 0, refreshes: 0))
    init(id: String, gate: RegionSignal? = nil, entered: RegionSignal? = nil) {
        self.id = id; self.gate = gate; self.entered = entered; fresh = URL(fileURLWithPath: "/fixture/\(id)-fresh.png")
    }
    var hydrations: Int { counts.withLock { $0.hydrations } }
    var refreshes: Int { counts.withLock { $0.refreshes } }
    func cached() -> [String: GameArt] { [id: GameArt(background: URL(fileURLWithPath: "/fixture/\(id)-cached.png"))] }
    func loadCached() async -> [String: GameArt] { counts.withLock { $0.hydrations += 1 }; return cached() }
    func refresh() async -> [String: GameArt] {
        counts.withLock { $0.refreshes += 1 }; await entered?.signal(); await gate?.wait()
        return [id: GameArt(background: fresh)]
    }
}

private final class RegionHTTP: HTTPClient, Sendable {
    func post(_ url: URL) async throws -> (HTTPResponseHead, HTTPBody) {
        throw LauncherError.io("Unexpected POST")
    }

    private let urls = Mutex<[URL]>([])
    var requests: [URL] { urls.withLock { $0 } }
    func get(_ url: URL, byteRangeFrom offset: Int64?) async throws -> (HTTPResponseHead, HTTPBody) {
        urls.withLock { $0.append(url) }; throw LauncherError.transport("offline fixture")
    }
}
