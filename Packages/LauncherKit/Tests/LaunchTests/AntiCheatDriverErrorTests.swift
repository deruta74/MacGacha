// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import Testing
@testable import LauncherCore
import TestSupport
@testable import Launch

struct AntiCheatDriverErrorTests {
    private static let start = Date(timeIntervalSince1970: 1_795_000_000) // 2026-11-17T08:26:40Z

    private static func log(at date: Date, message: String = "initDriver Failed: Error [4,1114,0].") -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        // The game writes local time first, then UTC with a trailing space.
        return "[Local_Time]2026-01-01 00:00:00.000\r\n[UTC_Time]\(formatter.string(from: date)) \r\n\(message)\r\n"
    }

    @Test func freshDriverFailureMatches() {
        #expect(AntiCheatDriverError.matches(Self.log(at: Self.start.addingTimeInterval(9)), since: Self.start))
        // A game clock a moment behind ours still counts.
        #expect(AntiCheatDriverError.matches(Self.log(at: Self.start.addingTimeInterval(-1)), since: Self.start))
    }

    @Test func staleOrUnrelatedLogsDoNotMatch() {
        #expect(!AntiCheatDriverError.matches(Self.log(at: Self.start.addingTimeInterval(-60)), since: Self.start))
        #expect(!AntiCheatDriverError.matches(Self.log(at: Self.start.addingTimeInterval(5), message: "something else"), since: Self.start))
        #expect(!AntiCheatDriverError.matches("initDriver Failed: Error [4,1114,0].", since: Self.start))
        #expect(!AntiCheatDriverError.matches("[UTC_Time]not a date\ninitDriver Failed", since: Self.start))
        #expect(!AntiCheatDriverError.matches("", since: Self.start))
    }

    @Test(arguments: [false, true]) func freshDriverErrorSelectsNetworkCause(hasRedirect: Bool) async throws {
        let f = try await ManagerFixture.make(), events = ManagerEvents()
        let matches = HostsFileInspector.inspect(contents: Data(":: sdk.mihoyo.com".utf8))
        let manager = f.manager(inspectHostsFile: { _ in hasRedirect ? matches : nil })
        let consumer = await f.consume(manager, events: events)
        await events.waitForRunning()
        try await f.writeDriverError(Self.log(at: Date()))
        try await f.end(manager); await consumer.value
        let failure = try #require(await events.values.compactMap { if case .failed(let value) = $0 { value } else { nil } }.first)
        #expect(failure.stage == .watch)
        #expect(failure.cause == (hasRedirect ? .hostsFileRedirect : .antiCheatOffline))
        #expect(failure.diagnosis?.reason == .network)
        #expect(failure.hostsFileRedirects == (hasRedirect ? matches : nil))
    }

    @Test(arguments: ["globaldp-prod-os01.starrails.com", "sdk.mihoyo.com", "dispatch.yuanshen.com"])
    func genshinDriverErrorUsesOnlyRelevantRedirects(host: String) async throws {
        let (note, reported) = try await genshinDriverFailure(hosts: [host])
        #expect(reported.cause == (host == "globaldp-prod-os01.starrails.com" ? .antiCheatOffline : .hostsFileRedirect))
        #expect(reported.diagnosis?.reason == .network)
        #expect(note.entries.map(\.host) == [host])
        #expect(reported.hostsFileRedirects == note)
    }

    @Test func genshinLaunchDisplaysRelevantRedirectBeforeTruncation() async throws {
        let other = (0..<64).map { "a\($0).starrails.com" }
        let genshin = "z.yuanshen.com"
        let (note, failure) = try await genshinDriverFailure(hosts: other + [genshin])
        #expect(note.entries.map(\.host) == [genshin] + other.sorted().prefix(63))
        #expect(note.totalCount == 65)
        #expect(failure.hostsFileRedirects == note)
    }

    private func genshinDriverFailure(hosts: [String]) async throws -> (HostsFileRedirects, LaunchFailure) {
        let f = try await ManagerFixture.make()
        let game = try #require(GameDefinition.find("genshin"))
        let file = f.temp.url.appendingPathComponent("hosts")
        let inspector = HostsFileInspector(file: file)
        let manager = f.manager(inspectHostsFile: { await inspector.inspect(prioritizing: $0) })
        try await BlockingIO.run {
            try ContainedFileSystem(root: f.temp.url).writeAtomically(Data((":: " + hosts.joined(separator: " ")).utf8),
                to: SafeRelativePath("hosts"))
            try ContainedFileSystem(root: f.installRoot).writeAtomically(Data(), to: SafeRelativePath(game.executableName))
            var settings = LaunchSettings.defaults(for: game.id)
            settings.compatibilityPatches = false
            try LaunchSettingsStore(paths: f.paths).save(settings, for: game.id)
        }
        let process = InspectedProcess(identity: f.gameProcess.identity, executablePath: "/wine/\(game.executableName)", arguments: [])
        f.inspector.update { $0.processes = [process] }

        var note: HostsFileRedirects?, failure: LaunchFailure?
        for await event in await manager.launch(game: game, installRoot: f.installRoot, gameBuild: "7.1.0") {
            switch event {
            case .note(.hostsFileRedirects(let redirects)): note = redirects
            case .running:
                try await f.writeDriverError(Self.log(at: Date()))
                try await f.end(manager)
            case .failed(let value): failure = value
            default: break
            }
        }
        return try (#require(note), #require(failure))
    }

    @Test func staleDriverErrorLeavesCauseUnknownDespiteRedirects() async throws {
        let f = try await ManagerFixture.make(), events = ManagerEvents()
        let matches = try #require(HostsFileInspector.inspect(contents: Data(":: sdk.mihoyo.com".utf8)))
        let manager = f.manager(inspectHostsFile: { _ in matches })
        try await f.writeDriverError(Self.log(at: Date().addingTimeInterval(-3_600)))
        let consumer = await f.consume(manager, events: events)
        await events.waitForRunning(); try await f.end(manager); await consumer.value
        let failure = try #require(await events.values.compactMap { if case .failed(let value) = $0 { value } else { nil } }.first)
        #expect(failure.stage == .watch)
        #expect(failure.cause == nil)
        #expect(failure.hostsFileRedirects == matches)
    }

    @Test func oversizedLogIsIgnored() async throws {
        let f = try await ManagerFixture.make()
        let text = Self.log(at: Self.start) + String(repeating: "x", count: AntiCheatDriverError.maxBytes)
        try await f.writeDriverError(text)
        let root = f.installRoot
        let identity = try await BlockingIO.run { try ContainedFileSystem(root: root).pinRoot().rootIdentity() }
        let found = try await BlockingIO.run { AntiCheatDriverError.occurred(installRoot: root, identity: identity, since: Self.start) }
        #expect(!found)
    }
}

extension ManagerFixture {
    func writeDriverError(_ text: String) async throws {
        let root = installRoot
        try await BlockingIO.run {
            try ContainedFileSystem(root: root).writeAtomically(Data(text.utf8), to: AntiCheatDriverError.path)
        }
    }
}
