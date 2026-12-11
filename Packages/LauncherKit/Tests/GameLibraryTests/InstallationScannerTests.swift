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

private struct DiscoveryTree {
    private let root: URL
    init() throws {
        let temporary = FileManager.default.temporaryDirectory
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
