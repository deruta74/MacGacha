// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import Testing
import LauncherCore
import DownloadEngine
import RuntimeManager
import TestSupport
@testable import Launch

@Suite struct WinePrefixResetTests {
    @Test func requestRemovesMarkersOfTheEditionOnly() async throws {
        let temp = try TempDir(), paths = AppPaths(root: temp.url), fs = try ContainedFileSystem(root: temp.url)
        let own = ["petit-planet-dxmt", "petit-planet-d3dmetal-wine-12", "petit-planet-dxmt-without-registry"]
        let untouched = ["petit-planet-cn-dxmt", "petit-planet-other", ".petit-planet-dxmt", "genshin-dxmt"]
        let marker = GameDataTransfer.markerName, keep = Data("keep".utf8)
        for name in own + untouched {
            try fs.writeAtomically(Data("marker".utf8), to: SafeRelativePath("Prefixes/\(name)/\(marker)"))
            try fs.writeAtomically(keep, to: SafeRelativePath("Prefixes/\(name)/drive_c/keep"))
        }
        let registry = try SafeRelativePath("Prefixes/petit-planet-dxmt/user.reg")
        try fs.writeAtomically(keep, to: registry)

        let resetter = WinePrefixResetter(paths: paths, inspector: ResetIdleInspector())
        #expect(try await resetter.requestGameDataCopy(game: "petit-planet", profile: .primary) == 0)
        #expect(try await resetter.requestGameDataCopy(game: "petit-planet", profile: .primary) == 0)

        for name in own { #expect(try fs.itemType(at: SafeRelativePath("Prefixes/\(name)/\(marker)")) == nil) }
        for name in untouched { #expect(try fs.itemType(at: SafeRelativePath("Prefixes/\(name)/\(marker)")) == .regularFile) }
        for name in own + untouched { #expect(try fs.readFile(at: SafeRelativePath("Prefixes/\(name)/drive_c/keep"), maxBytes: 100) == keep) }
        #expect(try fs.readFile(at: registry, maxBytes: 100) == keep)
    }

    @Test func requestReportsOlderPrefixCount() async throws {
        let temp = try TempDir(), paths = AppPaths(root: temp.url), fs = try ContainedFileSystem(root: temp.url)
        let log = EventLog(directory: paths.logs)
        let resetter = WinePrefixResetter(paths: paths, inspector: ResetIdleInspector(), log: log)
        #expect(try await resetter.requestGameDataCopy(game: "petit-planet", profile: .primary) == 0)
        for name in ["petit-planet-dxmt", "petit-planet-d3dmetal", "petit-planet-dxmt-wine-12", "petit-planet-cn-dxmt"] {
            try fs.writeAtomically(Data("registry".utf8), to: SafeRelativePath("Prefixes/\(name)/user.reg"))
        }
        try fs.createDirectory(at: SafeRelativePath("Prefixes/petit-planet-d3dmetal-directory/user.reg"))
        try fs.createSymbolicLink(at: SafeRelativePath("Prefixes/petit-planet-dxmt-linked-registry/user.reg"), target: "../petit-planet-dxmt/user.reg")
        try fs.createSymbolicLink(at: SafeRelativePath("Prefixes/petit-planet-dxmt-linked-prefix"), target: "petit-planet-cn-dxmt")
        let cnMarker = try SafeRelativePath("Prefixes/petit-planet-cn-dxmt/\(GameDataTransfer.markerName)")
        try fs.writeAtomically(Data("marker".utf8), to: cnMarker)

        #expect(try await resetter.requestGameDataCopy(game: "petit-planet", profile: .primary) == 2)
        #expect(try fs.itemType(at: cnMarker) == .regularFile)

        await log.flush()
        let data = try Data(contentsOf: paths.logs.appendingPathComponent("macgacha.log"))
        let events = try data.split(separator: 0x0A).map { try JSONDecoder().decode(EventLog.Record.self, from: $0) }
        #expect(events.map(\.category) == ["gameData", "gameData"])
        #expect(events.map(\.metadata) == [
            ["outcome": "requested", "sources": "0", "values": "0", "albumEntries": "0"],
            ["outcome": "requested", "sources": "2", "values": "0", "albumEntries": "0"],
        ])
    }

    @Test func prefixCountReadsWithoutRemovingMarkersOrTakingTheSession() async throws {
        let temp = try TempDir(), paths = AppPaths(root: temp.url), fs = try ContainedFileSystem(root: temp.url)
        let resetter = WinePrefixResetter(paths: paths, inspector: ResetIdleInspector())
        #expect(try await resetter.gameDataPrefixCount(game: "petit-planet", profile: .primary) == 0)
        for name in ["petit-planet-dxmt", "petit-planet-d3dmetal-wine-12", "petit-planet-cn-dxmt", "genshin-dxmt"] {
            try fs.writeAtomically(Data("registry".utf8), to: SafeRelativePath("Prefixes/\(name)/user.reg"))
        }
        try fs.createDirectory(at: SafeRelativePath("Prefixes/petit-planet-dxmt-empty"))
        let marker = try SafeRelativePath("Prefixes/petit-planet-dxmt/\(GameDataTransfer.markerName)")
        try fs.writeAtomically(Data("marker".utf8), to: marker)
        let lock = try InstallLock(fs: fs, path: SafeRelativePath("Games/petit-planet/.session.lock"))
        defer { withExtendedLifetime(lock) {} }

        #expect(try await resetter.gameDataPrefixCount(game: "petit-planet", profile: .primary) == 2)
        #expect(try await resetter.gameDataPrefixCount(game: "petit-planet-cn", profile: .primary) == 1)
        #expect(try fs.itemType(at: marker) == .regularFile)
    }

    @Test(arguments: ["launch-session.json", "move-journal.json", ".session.lock"])
    func requestRefusesWithJournalOrHeldSession(file: String) async throws {
        let temp = try TempDir(), paths = AppPaths(root: temp.url), fs = try ContainedFileSystem(root: temp.url)
        let marker = try SafeRelativePath("Prefixes/petit-planet-dxmt/\(GameDataTransfer.markerName)")
        try fs.writeAtomically(Data("marker".utf8), to: marker)
        let exclusion = try SafeRelativePath("Games/petit-planet/\(file)")
        let lock: InstallLock?
        if file == ".session.lock" { lock = try InstallLock(fs: fs, path: exclusion) }
        else { lock = nil; try fs.writeAtomically(Data("malformed".utf8), to: exclusion) }
        defer { withExtendedLifetime(lock) {} }

        await #expect(throws: LauncherError.self) {
            try await WinePrefixResetter(paths: paths, inspector: ResetIdleInspector()).requestGameDataCopy(game: "petit-planet", profile: .primary)
        }
        #expect(try fs.itemType(at: marker) == .regularFile)
    }

    @Test func requestDoesNotDeleteDirectoryNamedLikeMarker() async throws {
        let temp = try TempDir(), paths = AppPaths(root: temp.url), fs = try ContainedFileSystem(root: temp.url)
        let child = try SafeRelativePath("Prefixes/petit-planet-dxmt/\(GameDataTransfer.markerName)/keep")
        let bytes = Data("keep".utf8)
        try fs.writeAtomically(bytes, to: child)

        await #expect(throws: LauncherError.self) {
            try await WinePrefixResetter(paths: paths, inspector: ResetIdleInspector()).requestGameDataCopy(game: "petit-planet", profile: .primary)
        }
        #expect(try fs.readFile(at: child, maxBytes: 100) == bytes)
    }

    @Test func resetPreviewSharesEditionOwnershipWithResetAndRefusesNewPrefixes() async throws {
        let temp = try TempDir(), paths = AppPaths(root: temp.url), fs = try ContainedFileSystem(root: temp.url)
        let resetter = WinePrefixResetter(paths: paths, inspector: ResetIdleInspector())
        let empty = try await resetter.preview(game: "genshin")
        #expect(empty.profileSlots.isEmpty)
        #expect(empty.allocatedBytes == 0)
        let entries = try ["genshin-old", "genshin-profile2-dxmt", "genshin-profile2-d3dmetal",
            ".macgacha-retired-genshin-profile10-dxmt"].map { try SafeRelativePath("Prefixes/\($0)") }
        for entry in entries {
            try fs.writeAtomically(Data(repeating: 1, count: 8192), to: SafeRelativePath("\(entry)/user.reg"))
        }
        try fs.writeAtomically(Data(repeating: 1, count: 32768), to: SafeRelativePath("Prefixes/genshin-cn-profile3-dxmt/user.reg"))
        let preview = try await resetter.preview(game: "genshin")
        #expect(preview.profileSlots == ["1", "2", "10"])
        #expect(preview.allocatedBytes == (try fs.allocatedBytes(at: entries)))
        let extra = try SafeRelativePath("Prefixes/genshin-profile4-dxmt")
        try fs.createDirectory(at: extra)
        await #expect(throws: LauncherError.self) { try await resetter.reset(game: "genshin", preview: preview) }
        for entry in entries + [extra] { #expect(try fs.itemType(at: entry) == .directory) }
        try await resetter.reset(game: "genshin", preview: resetter.preview(game: "genshin"))
        #expect(try await resetter.preview(game: "genshin").profileSlots.isEmpty)
        #expect(try await resetter.preview(game: "genshin-cn").profileSlots == ["3"])
    }

    @Test func removesOnlyExactEditionPrefixesAndPreservesOtherData() async throws {
        let temp = try TempDir(), paths = AppPaths(root: temp.url), fs = try ContainedFileSystem(root: temp.url)
        let removed = ["Prefixes/genshin-dxmt", "Prefixes/genshin-old-bundle",
                       "Prefixes/genshin-profile2-dxmt", "Prefixes/genshin-profile9-d3dmetal"]
        let kept = ["Prefixes/genshin-cn-dxmt/keep", "Prefixes/genshin-cn-profile2-dxmt/keep",
                    "Prefixes/zzz-dxmt/keep", "Games/genshin/record.json", "Games/genshin/recovery/keep",
                    "launch-settings.json", "game/ScreenShot/photo"]
        for path in removed.map({ $0 + "/keep" }) + kept {
            try fs.writeAtomically(Data("saved".utf8), to: SafeRelativePath(path))
        }
        try await WinePrefixResetter(paths: paths, inspector: ResetIdleInspector()).reset(game: "genshin")
        for path in removed {
            #expect(try fs.itemType(at: SafeRelativePath(path)) == nil)
        }
        for path in kept {
            #expect(try fs.readFile(at: SafeRelativePath(path), maxBytes: 100) == Data("saved".utf8))
        }
    }

    @Test(arguments: ["Games/genshin/launch-session.json", "Games/genshin/move-journal.json"])
    func durableJournalBlocksEvenWhenUnreadable(path: String) async throws {
        let temp = try TempDir(), paths = AppPaths(root: temp.url), fs = try ContainedFileSystem(root: temp.url)
        try fs.createDirectory(at: SafeRelativePath("Prefixes/genshin-dxmt"))
        try fs.writeAtomically(Data("malformed".utf8), to: SafeRelativePath(path))
        await #expect(throws: LauncherError.self) { try await WinePrefixResetter(paths: paths, inspector: ResetIdleInspector()).reset(game: "genshin") }
        #expect(try fs.itemType(at: SafeRelativePath("Prefixes/genshin-dxmt")) == .directory)
    }

    @Test(arguments: ["Games/genshin/.session.lock", "Prefixes/.macgacha-prefix-genshin-dxmt.lock"])
    func heldExclusionBlocksDeletion(path: String) async throws {
        let temp = try TempDir(), paths = AppPaths(root: temp.url), fs = try ContainedFileSystem(root: temp.url)
        try fs.createDirectory(at: SafeRelativePath("Prefixes/genshin-dxmt"))
        let lock = try InstallLock(fs: fs, path: SafeRelativePath(path))
        defer { withExtendedLifetime(lock) {} }
        await #expect(throws: LauncherError.self) { try await WinePrefixResetter(paths: paths, inspector: ResetIdleInspector()).reset(game: "genshin") }
        #expect(try fs.itemType(at: SafeRelativePath("Prefixes/genshin-dxmt")) == .directory)
    }

    @Test(arguments: [false, true]) func liveOrUncertainWinePreservesEveryPrefix(uncertain: Bool) async throws {
        let temp = try TempDir(), paths = AppPaths(root: temp.url), fs = try ContainedFileSystem(root: temp.url)
        for name in ["genshin-dxmt", "genshin-d3dmetal"] { try fs.createDirectory(at: SafeRelativePath("Prefixes/\(name)")) }
        let inspector = ResetIdleInspector { prefix in
            if uncertain { throw LauncherError.io("Unknown process state") }
            return prefix.hasSuffix("-dxmt") ? [InspectedProcess(identity: ProcessIdentity(pid: 123, startTime: 456), executablePath: "/fake/wine", arguments: [])] : []
        }
        await #expect(throws: LauncherError.self) { try await WinePrefixResetter(paths: paths, inspector: inspector).reset(game: "genshin") }
        for name in ["genshin-dxmt", "genshin-d3dmetal"] { #expect(try fs.itemType(at: SafeRelativePath("Prefixes/\(name)")) == .directory) }
    }

    @Test func escapingPrefixIsRejectedAndTargetsSurvive() async throws {
        let temp = try TempDir(), outside = try TempDir(), fs = try ContainedFileSystem(root: temp.url)
        let target = try ContainedFileSystem(root: outside.url)
        try target.writeAtomically(Data("saved".utf8), to: SafeRelativePath("keep"))
        try fs.createSymbolicLink(at: SafeRelativePath("Prefixes/genshin-dxmt"), target: outside.url.path)
        await #expect(throws: LauncherError.self) { try await WinePrefixResetter(paths: AppPaths(root: temp.url), inspector: ResetIdleInspector()).reset(game: "genshin") }
        #expect(try target.readFile(at: SafeRelativePath("keep"), maxBytes: 100) == Data("saved".utf8))
    }

    @Test func invalidWineNamespaceBlocksResetWithoutProcesses() async throws {
        let temp = try TempDir(), namespace = try TempDir(), fs = try ContainedFileSystem(root: temp.url)
        try fs.createDirectory(at: SafeRelativePath("Prefixes/genshin-dxmt"))
        // A private Wine namespace must be mode 0700. Uncertain ownership is busy.
        let reset = WinePrefixResetter(paths: AppPaths(root: temp.url), inspector: ResetIdleInspector(), wineServerRoot: namespace.url)
        await #expect(throws: LauncherError.self) { try await reset.reset(game: "genshin") }
        #expect(try fs.itemType(at: SafeRelativePath("Prefixes/genshin-dxmt")) == .directory)
    }

    @Test func componentRemovalBlocksResetAndPinsSurviveUntilDeletion() async throws {
        let temp = try TempDir(), paths = AppPaths(root: temp.url), fs = try ContainedFileSystem(root: temp.url)
        let record = try InstalledComponent(kind: .wine, version: "1", installedAt: Date(), source: .download)
        try fs.writeAtomically(JSONEncoder().encode(record), to: SafeRelativePath("Runtimes/wine/1/.macgacha-component.json"))
        try fs.createDirectory(at: SafeRelativePath("Prefixes/genshin-dxmt"))
        do {
            let lock = try InstallLock(fs: fs, path: SafeRelativePath("Runtimes/.pin-wine-1.lock"))
            defer { withExtendedLifetime(lock) {} }
            await #expect(throws: LauncherError.self) { try await WinePrefixResetter(paths: paths, inspector: ResetIdleInspector()).reset(game: "genshin") }
        }
        let reset = WinePrefixResetter(paths: paths, inspector: ResetIdleInspector(), beforeReset: {
            #expect(throws: LauncherError.self) { try InstallLock(fs: fs, path: SafeRelativePath("Runtimes/.pin-wine-1.lock")) }
            #expect(throws: LauncherError.self) { try SessionLock.acquire(paths: paths, game: "genshin") }
        })
        try await reset.reset(game: "genshin")
        #expect(try fs.itemType(at: SafeRelativePath("Prefixes/genshin-dxmt")) == nil)
        let released = try InstallLock(fs: fs, path: SafeRelativePath("Runtimes/.pin-wine-1.lock"))
        withExtendedLifetime(released) {}
    }

    @Test func cancellationBeforeDeletionPreservesPrefix() async throws {
        let temp = try TempDir(), paths = AppPaths(root: temp.url), fs = try ContainedFileSystem(root: temp.url)
        try fs.createDirectory(at: SafeRelativePath("Prefixes/genshin-dxmt"))
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await WinePrefixResetter(paths: paths, inspector: ResetIdleInspector()).reset(game: "genshin")
        }
        await #expect(throws: (any Error).self) { try await task.value }
        #expect(try fs.itemType(at: SafeRelativePath("Prefixes/genshin-dxmt")) == .directory)
    }

    @Test func resetIsIdempotentAndNextPreparationRecreatesPrefix() async throws {
        let temp = try TempDir(), paths = AppPaths(root: temp.url), fs = try ContainedFileSystem(root: temp.url)
        let reset = WinePrefixResetter(paths: paths, inspector: ResetIdleInspector())
        let manager = PrefixManager(paths: paths, runner: FakeProcessRunner(), inspector: ResetIdleInspector())
        let binary = try SafeRelativePath("Runtimes/fake/bin/wine")
        try fs.writeAtomically(Data("fake".utf8), to: binary)
        _ = try await manager.createPrefix(game: "genshin", backend: .dxmt, wineBinary: binary.resolved(against: paths.root))
        try await reset.reset(game: "genshin")
        try await reset.reset(game: "genshin")
        _ = try await manager.createPrefix(game: "genshin", backend: .dxmt, wineBinary: binary.resolved(against: paths.root))
        #expect(try fs.itemType(at: SafeRelativePath("Prefixes/genshin-dxmt/.macgacha-prefix.json")) == .regularFile)
    }
}

private struct ResetIdleInspector: ProcessInspector {
    var inspect: @Sendable (String) throws -> [InspectedProcess] = { _ in [] }
    func isAlive(_ id: ProcessIdentity) -> Bool { false }
    func processes(environmentContains key: String, value: String, scope: ProcessInspectionScope) throws -> [InspectedProcess] { try inspect(value) }
}

extension WinePrefixResetTests {
    @Test func manualCopyOnlyTouchesSelectedProfile() async throws {
        let temp = try TempDir(), paths = AppPaths(root: temp.url), fs = try ContainedFileSystem(root: temp.url)
        // The picker has switched to slot two while the durable preference is still slot one.
        try LaunchSettingsStore(paths: paths).save(.defaults(for: "genshin"), for: "genshin")
        let selected = ["genshin-profile2-dxmt", "genshin-profile2-d3dmetal"]
        let others = ["genshin-dxmt", "genshin-profile3-dxmt", "genshin-cn-profile2-dxmt"]
        for name in selected + others {
            for file in ["user.reg", GameDataTransfer.markerName] {
                try fs.writeAtomically(Data("test".utf8), to: SafeRelativePath("Prefixes/\(name)/\(file)"))
            }
        }
        let resetter = WinePrefixResetter(paths: paths, inspector: ResetIdleInspector())
        #expect(try await resetter.gameDataPrefixCount(game: "genshin", profile: .second) == 2)
        #expect(try await resetter.requestGameDataCopy(game: "genshin", profile: .second) == 1)
        for name in selected + others {
            let marker = try SafeRelativePath("Prefixes/\(name)/\(GameDataTransfer.markerName)")
            #expect(try fs.itemType(at: marker) == (others.contains(name) ? .regularFile : nil))
        }
    }
}
