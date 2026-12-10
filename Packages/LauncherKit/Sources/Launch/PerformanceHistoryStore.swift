// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore
import DownloadEngine

/// Local-only history. The atomic snapshot makes reads coherent with a writer
/// in another launcher; writers take the lock before reading and merging.
public struct PerformanceHistoryStore: Sendable {
    private struct State: Codable {
        var schemaVersion = 1
        var games: [String: PerformanceSummary] = [:]
    }
    private static let maxBytes = 64 << 10
    private let paths: AppPaths
    private let file = try! SafeRelativePath("PerformanceHistory/last.json")

    public init(paths: AppPaths) { self.paths = paths }

    public func load() async throws -> [String: PerformanceSummary] {
        try await BlockingIO.run { try loadGames() }
    }

    public func record(_ summary: PerformanceSummary, game: String) async throws {
        try await BlockingIO.run { try recordOnBlockingIO(summary, game: game) }
    }

    private func loadGames() throws -> [String: PerformanceSummary] {
        do { return try read(in: ContainedFileSystem(root: paths.root)).games }
        catch LauncherError.io { return [:] }
        catch LauncherError.unsafePath { return [:] }
    }

    private func recordOnBlockingIO(_ summary: PerformanceSummary, game: String) throws {
        guard summary.isValid, GameDefinition.find(game) != nil else { return }
        let root = try ContainedFileSystem(root: paths.root)
        try root.createRootDurably()
        let fs = try root.pinRoot()
        try fs.createDirectoryDurably(at: SafeRelativePath("PerformanceHistory"))
        let lock = try InstallLock(fs: fs, path: SafeRelativePath("PerformanceHistory/.lock"),
            retries: InstallLock.shortWaitRetries)
        defer { lock.release() }
        var state = try read(in: fs)
        state.games[game] = summary
        let bytes = try JSONEncoder().encode(state)
        guard bytes.count <= Self.maxBytes else { throw LauncherError.journalCorrupt("Performance history exceeds limit") }
        try fs.writeLaunchAtomically(bytes, to: file)
    }

    private func read(in fs: ContainedFileSystem) throws -> State {
        guard try fs.itemType(at: file) == .regularFile else { return State() }
        let data: Data
        do { data = try fs.readFile(at: file, maxBytes: Self.maxBytes) }
        catch LauncherError.fileTooLarge { return State() }
        guard let state = try? JSONDecoder().decode(State.self, from: data),
            state.schemaVersion == 1, state.games.count <= GameDefinition.all.count,
            state.games.allSatisfy({ GameDefinition.find($0.key) != nil && $0.value.isValid }) else { return State() }
        return state
    }
}
