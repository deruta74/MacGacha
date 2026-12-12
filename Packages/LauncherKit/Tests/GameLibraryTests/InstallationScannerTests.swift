// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import Synchronization
import Testing
import LauncherCore
@testable import GameLibrary

@Suite struct InstallationScannerTests {
    @Test func defaultRootsFindBottlesAndLauncherFolders() async throws {
        let tree = try DiscoveryTree()
        defer { tree.remove() }
        let crossover = try tree.game("Home/Library/Application Support/CrossOver/Bottles/HoYo/drive_c/Program Files/Game",
            "StarRail.exe", metadata: "game_biz=hkrpg_global\ngame_version=4.7.0")
        let whisky = try tree.game("Home/Library/Containers/com.isaacmarovitz.Whisky/Bottles/UUID/drive_c/Game",
            "YuanShen.exe")
        _ = try tree.game("Home/Library/Application Support/CrossOver/Bottles/NotInDrive/Other/Game", "YuanShen.exe")
        let yaagl = try tree.game("Home/Library/Application Support/Yaagl Honkai Global/Game", "BH3.exe")
        try Data("jp_official".utf8).write(to: yaagl.appendingPathComponent("pkg_area_name"))
        let homeGame = try tree.game("Home/Games/Manual", "GenshinImpact.exe")
        let volumeGame = try tree.game("External/Games/Game", "ZenlessZoneZero.exe", metadata: "game_biz=nap_cn")
        let roots = InstallationScanner.defaultRoots(home: tree.url("Home"), volumes: [tree.url("External")])
        let result = try await InstallationScanner(roots: roots).scan()

        #expect(!result.truncated)
        #expect(result.candidates.count == 5)
        #expect(result.candidates.contains(.init(gameID: "starrail", folder: crossover, source: .crossOver, version: "4.7.0")))
        #expect(result.candidates.contains(.init(gameID: "genshin-cn", folder: whisky, source: .whisky, version: nil)))
        #expect(result.candidates.contains(.init(gameID: "hi3-jp", folder: yaagl, source: .yaagl, version: nil)))
        #expect(result.candidates.contains(.init(gameID: "genshin", folder: homeGame, source: .folder, version: nil)))
        #expect(result.candidates.contains(.init(gameID: "zzz-cn", folder: volumeGame, source: .folder, version: nil)))
    }

    @Test func mixedCaseEvidenceAgreesWithFreshAdoptionChecks() async throws {
        let tree = try DiscoveryTree()
        defer { tree.remove() }
        let folder = try tree.game("Games/Petit Planet", "petitplanet.exe")
        try Data("game_biz=hyg_cn".utf8).write(to: folder.appendingPathComponent("CONFIG.INI"))
        try Data("1.2.3".utf8).write(to: folder.appendingPathComponent("GAME_VERSION"))
        let result = try await tree.scanner().scan()
        #expect(result.candidates == [.init(gameID: "petit-planet-cn", folder: folder, source: .folder, version: "1.2.3")])
        let cn = try #require(GameDefinition.find("petit-planet-cn"))
        let global = try #require(GameDefinition.find("petit-planet"))
        let fs = try ContainedFileSystem(root: folder)
        #expect(throws: Never.self) { try AdoptEditionValidator.validate(cn, in: fs) }
        #expect(throws: LauncherError.gameEditionMismatch) { try AdoptEditionValidator.validate(global, in: fs) }
        try Data("channel=14".utf8).write(to: folder.appendingPathComponent("CONFIG.INI"))
        #expect(throws: LauncherError.gameDistributionUnsupported) { try AdoptEditionValidator.validate(cn, in: fs) }
    }

    @Test func mixedCaseMarkersCannotHideConflictsOrLinks() async throws {
        let tree = try DiscoveryTree()
        defer { tree.remove() }
        let cn = try tree.game("Games/CN", "PetitPlanet.exe")
        try Data("biz=hyg_cn".utf8).write(to: cn.appendingPathComponent("CONFIG.INI"))
        let bad = try tree.game("Games/Unsupported", "PetitPlanet.exe")
        try Data("cps=bilibili_PC".utf8).write(to: bad.appendingPathComponent("Config.INI"))
        _ = try tree.game("Games/Two games", "PetitPlanet.exe")
        _ = try tree.game("Games/Two games", "starrail.EXE")
        _ = try tree.game("Games/Link", "PetitPlanet.exe")
        try tree.link("Games/Link/CoNfIg.InI", to: cn.appendingPathComponent("CONFIG.INI"))
        let hi3 = try tree.game("Games/HI3", "BH3.exe")
        try Data("jp_official".utf8).write(to: hi3.appendingPathComponent("PKG_AREA_NAME"))
        let result = try await tree.scanner().scan()
        #expect(!result.truncated)
        #expect(result.candidates.map(\.gameID) == ["hi3-jp", "petit-planet-cn"])
        #expect(Set(result.candidates.map(\.folder)) == [cn, hi3])
    }

    @Test func standardRootsRetainAllRealCaseVariants() async throws {
        let tree = try DiscoveryTree()
        defer { tree.remove() }
        let base = "Home/Library/Application Support"
        _ = try tree.game("\(base)/CrossOver/Bottles/First/drive_c/First", "GenshinImpact.exe")
        _ = try tree.game("\(base)/crossover/bottles/Second/DRIVE_C/Second", "GenshinImpact.exe")
        _ = try tree.game("Home/Library/Containers/com.isaacmarovitz.whisky/BOTTLES/B/Drive_C/Third", "GenshinImpact.exe")
        _ = try tree.game("Disk/games/Fourth", "GenshinImpact.exe")
        _ = try tree.game("Disk/Other/Fifth", "GenshinImpact.exe")
        let bottle = "\(base)/crossover/bottles/Linked"
        _ = try tree.directory(bottle)
        try tree.link("\(bottle)/DRIVE_C", to: tree.url("Disk/Other"))
        let roots = InstallationScanner.defaultRoots(home: tree.url("Home"), volumes: [tree.url("Disk")])
        let result = try await InstallationScanner(roots: roots).scan()
        #expect(!result.truncated)
        #expect(result.candidates.count == 4)
        let sources = Dictionary(grouping: result.candidates, by: \.source)
        #expect(sources[.crossOver]?.map { $0.folder.lastPathComponent }.sorted() == ["First", "Second"])
        #expect(sources[.whisky]?.map { $0.folder.lastPathComponent } == ["Third"])
        #expect(sources[.folder]?.map { $0.folder.lastPathComponent } == ["Fourth"])
        for candidate in result.candidates {
            #expect(FileManager.default.fileExists(atPath: candidate.folder.appendingPathComponent("GenshinImpact.exe").path))
        }
    }

    @Test func incompleteDirectoryDoesNotSkipEditionEvidence() async throws {
        let tree = try DiscoveryTree()
        defer { tree.remove() }
        let folder = try tree.game("Games/Partial", "PetitPlanet.exe")
        try Data("game_biz=hyg_cn".utf8).write(to: folder.appendingPathComponent("CONFIG.INI"))
        let scanner = InstallationScanner(roots: tree.roots("Games/Partial"), limits: .init(maximumEntries: 1))
        let result = try await scanner.scan()
        #expect(result.truncated && result.candidates.isEmpty)
        let complete = try await InstallationScanner(roots: tree.roots("Games/Partial"), limits: .init(maximumEntries: 2)).scan()
        #expect(!complete.truncated)
        #expect(complete.candidates.map(\.gameID) == ["petit-planet-cn"])
    }

    @Test func caseCollisionsAreNotResolvedByListingOrder() async throws {
        let tree = try DiscoveryTree()
        defer { tree.remove() }
        let folder = try tree.game("Games/Metadata", "PetitPlanet.exe", metadata: "game_biz=hyg_global")
        guard !FileManager.default.fileExists(atPath: folder.appendingPathComponent("CONFIG.INI").path) else { return }
        try Data("game_biz=hyg_cn".utf8).write(to: folder.appendingPathComponent("CONFIG.INI"))
        _ = try tree.game("Games/Images", "PetitPlanet.exe")
        _ = try tree.game("Games/Images", "petitplanet.exe")
        let result = try await tree.scanner().scan()
        #expect(result.candidates.isEmpty)
        let fs = try ContainedFileSystem(root: folder)
        let global = try #require(GameDefinition.find("petit-planet"))
        #expect(throws: LauncherError.gameEditionUnknown) { try AdoptEditionValidator.validate(global, in: fs) }
    }

    @Test func sharedExecutablesUseAdoptEvidence() async throws {
        let tree = try DiscoveryTree()
        defer { tree.remove() }
        let ambiguous = try tree.game("Games/Ambiguous", "StarRail.exe")
        try Data("4.7.0\n".utf8).write(to: ambiguous.appendingPathComponent("game_version"))
        let regional = try tree.game("Games/Regional", "StarRail.exe")
        try Data(#"{"game_version":{"game_biz":"hkrpg_cn","version":"4.8.0"}}"#.utf8)
            .write(to: regional.appendingPathComponent("game_version"))
        _ = try tree.game("Games/Bilibili", "StarRail.exe", metadata: "cps=bilibili_PC")
        _ = try tree.game("Games/Conflict", "StarRail.exe", metadata: "game_biz=hk4e_global")
        _ = try tree.game("Games/ConflictingMarkers", "StarRail.exe", metadata: "game_biz=hkrpg_global\ngame_biz=hkrpg_cn")
        let result = try await tree.scanner().scan()
        #expect(!result.truncated)
        #expect(result.candidates.count == 3)
        #expect(result.candidates.filter { $0.folder == ambiguous }.map(\.gameID).sorted() == ["starrail", "starrail-cn"])
        #expect(result.candidates.filter { $0.folder == ambiguous }.allSatisfy { $0.version == "4.7.0" })
        #expect(result.candidates.filter { $0.folder == regional } == [
            .init(gameID: "starrail-cn", folder: regional, source: .folder, version: "4.8.0")
        ])
    }

    @Test func selectedFolderIncludesItselfAndHonorsScanLimits() async throws {
        let tree = try DiscoveryTree()
        defer { tree.remove() }
        let selected = try tree.game("Custom", "GenshinImpact.exe")
        _ = try tree.game("Custom/Nested", "YuanShen.exe")
        let roots: [InstallationScanner.ScanRoot] = [.init(selectedFolder: selected)]
        let shallow = try await InstallationScanner(roots: roots, limits: .init(maximumDepth: 0)).scan()
        #expect(shallow.truncated)
        #expect(shallow.candidates == [.init(gameID: "genshin", folder: selected, source: .folder, version: nil)])
        let partial = try await InstallationScanner(roots: roots, limits: .init(maximumEntries: 1)).scan()
        #expect(partial.truncated && partial.candidates.isEmpty)
    }

    @Test func unavailableSelectedFolderThrowsWhileOptionalRootsAreSkipped() async throws {
        let tree = try DiscoveryTree()
        defer { tree.remove() }
        let game = try tree.game("Outside/Game", "GenshinImpact.exe")
        try tree.link("Link", to: tree.url("Outside"))
        for url in [tree.url("Link/Game"), tree.url("Missing"), game.appendingPathComponent("GenshinImpact.exe")] {
            let selected = InstallationScanner(roots: [.init(selectedFolder: url)])
            await #expect(throws: LauncherError.self) { _ = try await selected.scan() }
            let optional = try await InstallationScanner(roots: [.init(url: url, source: .folder)]).scan()
            #expect(optional.candidates.isEmpty && !optional.truncated)
        }
    }

    @Test func depthIncludesTheBoundaryAndContinuesToOtherRoots() async throws {
        let tree = try DiscoveryTree()
        defer { tree.remove() }
        let edge = try tree.game("Games/a/b/c/d/e/f/g/h", "YuanShen.exe")
        _ = try tree.game("Games/a/b/c/d/e/f/g/h/i", "GenshinImpact.exe")
        let other = try tree.game("Other", "GenshinImpact.exe")
        let result = try await InstallationScanner(roots: tree.roots("Games", "Other")).scan()
        #expect(result.truncated)
        #expect(Set(result.candidates.map(\.folder)) == [edge, other])
    }

    @Test func skipsLinksIncludingRootAncestorsAndMetadata() async throws {
        let tree = try DiscoveryTree()
        defer { tree.remove() }
        let outside = try tree.game("Outside/Game", "GenshinImpact.exe")
        let real = try tree.game("Games/Real", "YuanShen.exe")
        let unsafe = try tree.game("Games/Unsafe", "YuanShen.exe")
        let linkOnly = try tree.directory("Games/LinkOnly")
        try tree.link("Games/Shortcut", to: outside)
        try tree.link("LinkedAncestor", to: tree.url("Outside"))
        try tree.link("Games/Unsafe/config.ini", to: outside.appendingPathComponent("GenshinImpact.exe"))
        try tree.link("Games/LinkOnly/GenshinImpact.exe", to: outside.appendingPathComponent("GenshinImpact.exe"))
        let result = try await InstallationScanner(roots: tree.roots("Games", "LinkedAncestor", "LinkedAncestor/Game")).scan()
        #expect(!result.truncated)
        #expect(result.candidates.map(\.folder) == [real])
        #expect(!result.candidates.contains { $0.folder == unsafe || $0.folder == linkOnly })
    }

    @Test func recordedSymlinkAncestorIsNotFollowed() async throws {
        let tree = try DiscoveryTree()
        defer { tree.remove() }
        let recorded = try tree.game("Games/Recorded", "StarRail.exe")
        try tree.link("RecordedAlias", to: tree.url("Games"))
        let result = try await InstallationScanner(roots: tree.roots("Games"),
            recordedInstallURLs: [tree.url("RecordedAlias/Recorded")]).scan()
        #expect(result.candidates == [
            .init(gameID: "starrail", folder: recorded, source: .folder, version: nil),
            .init(gameID: "starrail-cn", folder: recorded, source: .folder, version: nil)
        ])
        #expect(!result.truncated)
    }

    @Test func recordedLocationIsSkippedAcrossOverlappingRoots() async throws {
        let tree = try DiscoveryTree()
        defer { tree.remove() }
        let recorded = try tree.game("Games/Recorded", "StarRail.exe")
        let new = try tree.game("Games/New", "GenshinImpact.exe")
        let result = try await InstallationScanner(roots: [
            .init(url: new, source: .whisky), .init(url: tree.url("Games"), source: .folder)
        ], recordedInstallURLs: [recorded]).scan()
        #expect(result.candidates == [
            .init(gameID: "genshin", folder: new, source: .whisky, version: nil)
        ])
        #expect(!result.truncated)
    }

    @Test func entryLimitIsSharedAndKeepsEarlierMatches() async throws {
        let tree = try DiscoveryTree()
        defer { tree.remove() }
        let first = try tree.game("First", "GenshinImpact.exe")
        _ = try tree.game("Second", "YuanShen.exe")
        let roots = tree.roots("First", "Second")
        let capped = try await InstallationScanner(roots: roots, limits: .init(maximumEntries: 1)).scan()
        #expect(capped.truncated)
        #expect(capped.candidates.map(\.folder) == [first])
        let exact = try await InstallationScanner(roots: roots, limits: .init(maximumEntries: 2)).scan()
        #expect(!exact.truncated)
        #expect(exact.candidates.count == 2)
    }

    @Test func deadlineIsDrivenByTheInjectedMonotonicClock() async throws {
        let tree = try DiscoveryTree()
        defer { tree.remove() }
        let first = try tree.game("First", "GenshinImpact.exe")
        _ = try tree.game("Second", "YuanShen.exe")
        let instant = ContinuousClock.now, calls = Mutex(0)
        let result = try await InstallationScanner(roots: tree.roots("First", "Second"), now: {
            calls.withLock { count in
                count += 1
                // Advance after checking the first root and its one executable.
                return count <= 5 ? instant : instant.advanced(by: .seconds(10))
            }
        }).scan()
        #expect(result.truncated)
        #expect(result.candidates.map(\.folder) == [first])
    }

    @Test func discoveryEventContainsOnlyCounts() async throws {
        let tree = try DiscoveryTree()
        defer { tree.remove() }
        _ = try tree.game("PrivateGameFolder", "GenshinImpact.exe", metadata: "game_version=7.2.0")
        let logs = tree.url("Logs"), log = EventLog(directory: logs)
        let result = try await InstallationScanner(roots: tree.roots("PrivateGameFolder"), log: log).scan()
        #expect(result.candidates.count == 1)
        await log.flush()
        let data = try Data(contentsOf: logs.appendingPathComponent("macgacha.log"))
        let event = try JSONDecoder().decode(EventLog.Record.self, from: data)
        #expect(event.category == "discovery")
        #expect(event.metadata == ["roots": "1", "candidates": "1", "truncated": "false"])
        #expect(!String(decoding: data, as: UTF8.self).contains("PrivateGameFolder"))
    }

    @Test func cancellationDuringTraversalThrowsInsteadOfReturningPartialResults() async throws {
        let tree = try DiscoveryTree()
        defer { tree.remove() }
        _ = try tree.game("Games", "GenshinImpact.exe")
        let instant = ContinuousClock.now, calls = Mutex(0)
        let scanner = InstallationScanner(roots: tree.roots("Games"), now: {
            let shouldCancel = calls.withLock { count in count += 1; return count == 4 }
            if shouldCancel { withUnsafeCurrentTask { $0?.cancel() } }
            return instant
        })
        let worker = Task { try await scanner.scan() }
        await #expect(throws: CancellationError.self) { try await worker.value }
    }
}

struct DiscoveryTree {
    private let root: URL
    init() throws {
        let temporary = ProcessInfo.processInfo.environment["MACGACHA_SCAN_TEST_ROOT"].map {
            URL(filePath: $0, directoryHint: .isDirectory)
        } ?? FileManager.default.temporaryDirectory
        let canonical = try #require(temporary.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath)
        root = URL(filePath: canonical, directoryHint: .isDirectory)
            .appendingPathComponent("discovery-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func url(_ path: String) -> URL { root.appendingPathComponent(path, isDirectory: true) }
    func roots(_ paths: String...) -> [InstallationScanner.ScanRoot] { paths.map { .init(url: url($0), source: .folder) } }
    func scanner() -> InstallationScanner { InstallationScanner(roots: roots("Games")) }

    func directory(_ path: String) throws -> URL {
        let folder = url(path)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    func game(_ path: String, _ executable: String, metadata: String? = nil) throws -> URL {
        let folder = try directory(path)
        try Data().write(to: folder.appendingPathComponent(executable))
        if let metadata { try Data(metadata.utf8).write(to: folder.appendingPathComponent("config.ini")) }
        return folder
    }

    func link(_ path: String, to target: URL) throws {
        try FileManager.default.createSymbolicLink(at: url(path), withDestinationURL: target)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}
