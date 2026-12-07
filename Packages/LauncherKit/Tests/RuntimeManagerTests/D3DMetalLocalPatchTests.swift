// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import Testing
import LauncherCore
import TestSupport
@testable import RuntimeManager

@Suite struct D3DMetalLocalPatchTests {
    @Test func failingHelperLeavesPristineFramework() async throws {
        let root = try TempDir()
        let f = try PatchFixture(root: root.url)
        let runner = PatchRunner(.exit(1))
        await #expect(throws: LauncherError.io("Local D3DMetal patch failed")) { try await f.apply(runner) }
        #expect(runner.calls == 1)
        #expect(try f.pristineMarkerSurvives())
    }

    @Test func helperWithoutOutputFrameworkFails() async throws {
        let root = try TempDir()
        let f = try PatchFixture(root: root.url)
        let runner = PatchRunner(.exit(0))
        await #expect(throws: LauncherError.io("Patched framework is missing")) { try await f.apply(runner) }
        #expect(try f.pristineMarkerSurvives())
    }

    @Test func modifiedHelperNeverRuns() async throws {
        let root = try TempDir()
        let f = try PatchFixture(root: root.url)
        try Data("tampered".utf8).write(to: f.helperURL)
        let runner = PatchRunner(.exit(0))
        await #expect(throws: LauncherError.io("D3DMetal patch helper hash mismatch")) { try await f.apply(runner) }
        #expect(runner.calls == 0)
    }

    @Test func untrustedCatalogDigestNeverRuns() async throws {
        let root = try TempDir()
        let f = try PatchFixture(root: root.url)
        let runner = PatchRunner(.exit(0))
        await #expect(throws: LauncherError.io("Unsupported D3DMetal patch helper")) {
            try await f.apply(runner, trusted: D3DMetalLocalPatch.trustedHelper)
        }
        #expect(runner.calls == 0)
    }

    @Test func successfulPatchWritesRuntimeMarker() async throws {
        let root = try TempDir()
        let f = try PatchFixture(root: root.url)
        let runner = PatchRunner(.produce(root.url.appendingPathComponent("prepared/D3DMetal.framework")))
        try await f.apply(runner)
        // Helper plus framework signature verification.
        #expect(runner.calls == 2)
        let marker = root.url.appendingPathComponent("incoming/macgacha-d3dmetal-runtime.json")
        let fields = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: marker))
        #expect(fields["helperSha256"] == f.digest.hex)
        #expect(fields["patchArchiveSha256"] == f.digest.hex)
        #expect(!(try f.pristineMarkerSurvives()))
    }

    @Test func hungHelperTimesOut() async throws {
        let root = try TempDir()
        let f = try PatchFixture(root: root.url)
        let runner = PatchRunner(.hang)
        await #expect(throws: LauncherError.io("Process timed out")) { try await f.apply(runner, immediateTimeout: true) }
        #expect(try f.pristineMarkerSurvives())
    }
}

private struct PatchFixture {
    let root: URL
    let fs: ContainedFileSystem
    let helperURL: URL
    let digest: Digest
    let patch: RuntimePatchArchive
    let incoming = try! SafeRelativePath("incoming")
    let patchFiles = try! SafeRelativePath("patch-files")

    init(root: URL) throws {
        self.root = root
        let fm = FileManager.default
        let framework = root.appendingPathComponent("incoming/lib/external/D3DMetal.framework")
        let share = root.appendingPathComponent("incoming/share/macgacha-gptk")
        let files = root.appendingPathComponent("patch-files")
        for directory in [framework, share, files] { try fm.createDirectory(at: directory, withIntermediateDirectories: true) }
        try Data("pristine".utf8).write(to: framework.appendingPathComponent("marker"))
        try Data("license".utf8).write(to: share.appendingPathComponent("License.rtf"))
        try Data("ack".utf8).write(to: share.appendingPathComponent("Acknowledgements.rtf"))
        try Data("sidecar".utf8).write(to: files.appendingPathComponent("libD3DMetalSidecar.dylib"))
        helperURL = files.appendingPathComponent("prepare-d3dmetal-runtime")
        let helper = Data("#!/bin/sh\nexit 0\n".utf8)
        try helper.write(to: helperURL)
        var hasher = StreamingHasher(.sha256); hasher.update(helper)
        digest = hasher.finalize()
        patch = try RuntimePatchArchive(url: URL(string: "https://fixtures.invalid/patch.tar.gz")!, size: 1,
            installedSize: 1, sha256: digest, archive: .tarGZ, helperSha256: digest)
        fs = try ContainedFileSystem(root: root)
    }

    func apply(_ runner: PatchRunner, trusted: Digest? = nil, immediateTimeout: Bool = false) async throws {
        try await D3DMetalLocalPatch.apply(fs: fs, root: root, incoming: incoming, patchFiles: patchFiles,
            output: SafeRelativePath("prepared"), patch: patch, trusted: trusted ?? digest, runner: runner,
            timeout: .seconds(600), timeoutWait: { _ in
                // The hung case returns at once. Other cases park until the group cancels this task.
                if !immediateTimeout { try await Task.sleep(for: .seconds(86_400)) }
            })
    }

    func pristineMarkerSurvives() throws -> Bool {
        try String(contentsOf: root.appendingPathComponent("incoming/lib/external/D3DMetal.framework/marker"), encoding: .utf8) == "pristine"
    }
}

private final class PatchRunner: ProcessRunner, @unchecked Sendable {
    enum Behavior { case exit(Int32), produce(URL), hang }
    private let behavior: Behavior
    private let lock = NSLock()
    private var count = 0
    var calls: Int { lock.withLock { count } }

    init(_ behavior: Behavior) { self.behavior = behavior }

    func run(_ executable: URL, arguments: [String], environment: [String: String],
        currentDirectory: URL?) async throws -> ProcessResult {
        lock.withLock { count += 1 }
        switch behavior {
        case .exit(let code): return ProcessResult(exitCode: code, stdout: Data(), stderr: Data())
        case .produce(let framework):
            try FileManager.default.createDirectory(at: framework, withIntermediateDirectories: true)
            try Data("patched".utf8).write(to: framework.appendingPathComponent("marker"))
            return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
        case .hang:
            // Returns only through cancellation by the timeout group.
            try await Task.sleep(for: .seconds(86_400))
            throw LauncherError.cancelled
        }
    }
}
