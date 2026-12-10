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

    private func fixture(_ scanner: ScanGate) -> AppModel {
        AppModel(paths: AppPaths(root: URL(filePath: "/inert/InstallationScan")),
            services: PreviewRuntimeServices(), defaults: nil,
            gameServices: PreviewGameServices(installationScan: { try await scanner.scan() }))
    }
}

private actor ScanGate {
    nonisolated let started = AsyncStream<Int>.makeStream()
    private var next = 0
    private var waiters: [Int: CheckedContinuation<InstallationScanResult, any Error>] = [:]

    func scan() async throws -> InstallationScanResult {
        let id = next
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
