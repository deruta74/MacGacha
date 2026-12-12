// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import Testing
import GameLibrary
import LauncherCore
@testable import MacGacha

@Suite @MainActor struct InstallationScanModelTests {
    @Test func publishesSuccessAndSanitizedFailure() async throws {
        let scanner = ScanGate(), model = fixture(scanner)
        var starts = scanner.started.stream.makeAsyncIterator()
        #expect(model.installationScan == .idle)
        model.scanForInstalledGames()
        let task = try #require(model.installationScanTask)
        let first = try #require(await starts.next())
        #expect(model.installationScan == .scanning)
        let result = InstallationScanResult(candidates: [
            .init(gameID: "genshin", folder: URL(filePath: "/fixture/Genshin"), source: .folder, version: nil)
        ], truncated: true)
        await scanner.finish(first, with: .success(result))
        await task.value
        #expect(model.installationScan == .finished(result))

        let failure = LauncherError.io("/private/example")
        model.scanForInstalledGames()
        let failingTask = try #require(model.installationScanTask)
        let second = try #require(await starts.next())
        await scanner.finish(second, with: .failure(failure))
        await failingTask.value
        #expect(model.installationScan == .failed(failure.userMessage))
        #expect(!failure.userMessage.contains("/private/example"))
    }

    @Test func replacementAndCancellationIgnoreLateResults() async throws {
        let scanner = ScanGate(), model = fixture(scanner)
        var starts = scanner.started.stream.makeAsyncIterator()
        let empty = InstallationScanResult(candidates: [], truncated: false)
        model.scanForInstalledGames()
        let previous = try #require(model.installationScanTask)
        let first = try #require(await starts.next())

        model.scanForInstalledGames()
        let replacement = try #require(model.installationScanTask)
        let second = try #require(await starts.next())
        #expect(previous.isCancelled)
        await scanner.finish(first, with: .success(empty))
        await previous.value
        #expect(model.installationScan == .scanning)

        model.cancelInstallationScan()
        #expect(replacement.isCancelled)
        #expect(model.installationScan == .idle)
        await scanner.finish(second, with: .failure(.io("/private/example")))
        await replacement.value
        #expect(model.installationScan == .idle)
        #expect(model.installationScanTask == nil)
    }

    @Test func customSearchStaysInsideTheSelectedTreeAndSkipsRecordedGames() async throws {
        let temporary = FileManager.default.temporaryDirectory
        let path = try #require(temporary.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath)
        let root = URL(filePath: path, directoryHint: .isDirectory).appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = AppPaths(root: root.appendingPathComponent("App"))
        let selected = root.appendingPathComponent("External/Custom Bottles", isDirectory: true)
        let nested = selected.appendingPathComponent("Group/One/drive_c/Program Files/Test Game", isDirectory: true)
        let sibling = selected.appendingPathComponent("Group/One/Games/Sibling", isDirectory: true)
        let recorded = selected.appendingPathComponent("Recorded", isDirectory: true)
        let outside = root.appendingPathComponent("External/Other", isDirectory: true)
        for folder in [nested, sibling, recorded, outside] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data().write(to: folder.appendingPathComponent("GenshinImpact.exe"))
        }
        try FileManager.default.createSymbolicLink(at: selected.appendingPathComponent("Link"), withDestinationURL: outside)
        let store = GameRecordStore(directory: paths.games)
        let record = GameRecord(installPath: recorded, ownership: .adopted, executable: try SafeRelativePath("GenshinImpact.exe"),
            installIdentity: FileSystemIdentity(volumeUUID: nil, device: 1, inode: 1))
        try await store.save(record, for: "genshin")
        let log = EventLog(directory: paths.logs)
        let services = LiveGameServices(paths: paths, log: log)
        let result = try await services.scanInstallations(in: selected)
        #expect(!result.truncated)
        #expect(Set(result.candidates.map(\.folder)) == [nested, sibling])
        #expect(result.candidates.allSatisfy { $0.gameID == "genshin" && $0.source == .folder })
        #expect(try await store.load("genshin") == record)
        await log.flush()
        let messages = try String(contentsOf: paths.logs.appendingPathComponent("macgacha.log"), encoding: .utf8)
        #expect(!messages.contains("Custom Bottles") && !messages.contains("Test Game"))
        for inaccessible in [selected.appendingPathComponent("Link"), selected.appendingPathComponent("Missing")] {
            await #expect(throws: LauncherError.self) { _ = try await services.scanInstallations(in: inaccessible) }
        }
    }

    @Test func folderSearchCanBeReplacedAndForgetsTheSelectionOnClose() async throws {
        let gate = ScanGate(), model = fixture(gate)
        var starts = gate.started.stream.makeAsyncIterator()
        let selected = URL(filePath: "/fixture/Nonstandard Bottles")
        model.scanForInstalledGames(in: selected)
        let first = try #require(model.installationScanTask)
        let id = try #require(await starts.next())
        #expect(model.installationScanFolder == selected)
        #expect(await gate.folder(for: id) == selected)
        model.scanForInstalledGames()
        let second = try #require(model.installationScanTask)
        let next = try #require(await starts.next())
        #expect(await gate.folder(for: next) == nil)
        await gate.finish(id, with: .failure(.io("obsolete")))
        await first.value
        #expect(model.installationScan == .scanning && model.installationScanFolder == nil)
        await gate.finish(next, with: .success(.init(candidates: [], truncated: false)))
        await second.value
        model.scanForInstalledGames(in: selected)
        let last = try #require(model.installationScanTask)
        let lastID = try #require(await starts.next())
        await gate.finish(lastID, with: .success(.init(candidates: [], truncated: false)))
        await last.value
        #expect(model.installationScanFolder == selected)
        model.cancelInstallationScan()
        #expect(model.installationScan == .idle && model.installationScanFolder == nil)
    }

    private func fixture(_ scanner: ScanGate) -> AppModel {
        AppModel(paths: AppPaths(root: URL(filePath: "/inert/InstallationScan")),
            services: PreviewRuntimeServices(), defaults: nil,
            gameServices: PreviewGameServices(installationScan: { try await scanner.scan(in: $0) }))
    }
}

private actor ScanGate {
    nonisolated let started = AsyncStream<Int>.makeStream()
    private var next = 0
    private var waiters: [Int: CheckedContinuation<InstallationScanResult, any Error>] = [:]

    private var folders: [Int: URL] = [:]
    func folder(for id: Int) -> URL? { folders[id] }

    func scan(in folder: URL?) async throws -> InstallationScanResult {
        let id = next
        folders[id] = folder
        next += 1
        // Deliberately allow late returns after cancellation to test the model guard.
        return try await withCheckedThrowingContinuation {
            waiters[id] = $0
            started.continuation.yield(id)
        }
    }

    func finish(_ id: Int, with result: Result<InstallationScanResult, LauncherError>) {
        waiters.removeValue(forKey: id)?.resume(with: result)
    }
}
