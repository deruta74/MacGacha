// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore

/// Runs only the helper pinned into this app after the signed catalog's archive
/// and the helper's own digest have both been verified.
enum D3DMetalLocalPatch {
    static let trustedHelper = try! Digest(algorithm: .sha256,
        hex: "efe97f47e0fa110d27402a5d064beed024df872979fc2ddcce4a4237e91477e9")

    /// Copying and re-signing the framework takes seconds. A hung helper must not
    /// hold the runtime store lock indefinitely.
    static let helperTimeout: Duration = .seconds(600)

    static func apply(fs: ContainedFileSystem, root: URL, incoming: SafeRelativePath, patchFiles: SafeRelativePath,
        output: SafeRelativePath, patch: RuntimePatchArchive, trusted: Digest = trustedHelper,
        runner: any ProcessRunner = SystemProcessRunner(), timeout: Duration = helperTimeout,
        timeoutWait: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) async throws {
        let helper = try SafeRelativePath("\(patchFiles)/prepare-d3dmetal-runtime")
        guard try fs.itemType(at: helper) == .regularFile else { throw LauncherError.io("Patch helper is missing") }
        guard patch.helperSha256 == trusted else { throw LauncherError.io("Unsupported D3DMetal patch helper") }
        var hasher = StreamingHasher(.sha256)
        try fs.readFile(at: helper) { hasher.update($0) }
        guard hasher.finalize() == trusted else { throw LauncherError.io("D3DMetal patch helper hash mismatch") }
        let module = try SafeRelativePath("\(patchFiles)/libD3DMetalSidecar.dylib")
        guard try fs.itemType(at: module) == .regularFile else { throw LauncherError.io("D3DMetal sidecar is missing") }
        let framework = try SafeRelativePath("\(incoming)/lib/external/D3DMetal.framework")
        let license = try SafeRelativePath("\(incoming)/share/macgacha-gptk/License.rtf")
        let acknowledgements = try SafeRelativePath("\(incoming)/share/macgacha-gptk/Acknowledgements.rtf")
        guard try fs.itemType(at: framework) == .directory,
            try fs.itemType(at: license) == .regularFile,
            try fs.itemType(at: acknowledgements) == .regularFile else {
            throw LauncherError.io("Pristine D3DMetal input is incomplete")
        }
        try fs.removeQuarantineRecursively(at: patchFiles)
        let result = try await runner.run(helper.resolved(against: root), arguments: [
            "--output", output.resolved(against: root).path,
            "--framework", framework.resolved(against: root).path,
            "--license", license.resolved(against: root).path,
            "--acknowledgements", acknowledgements.resolved(against: root).path,
            "--accept-apple-license"
        ], environment: [:], currentDirectory: nil, timeout: timeout, timeoutWait: timeoutWait)
        guard result.exitCode == 0 else { throw LauncherError.io("Local D3DMetal patch failed") }
        let prepared = try SafeRelativePath("\(output)/D3DMetal.framework")
        guard try fs.itemType(at: prepared) == .directory else { throw LauncherError.io("Patched framework is missing") }
        try fs.removeItem(at: framework)
        try fs.moveItem(at: prepared, to: framework, allowingNonRegularSource: true)
        try await RuntimeBundleManager.verifyMetal(fs: fs, root: incoming, runner: runner)
        // The pinned bin/wine enables its library paths, libd3dshared and FSR
        // overrides only when this file exists. The split archive drops the old
        // manifest with stale framework hashes, so record the local patch instead.
        try fs.writeAtomically(runtimeMarker(patch: patch), to: SafeRelativePath("\(incoming)/\(runtimeMarkerName)"))
    }

    static let runtimeMarkerName = "macgacha-d3dmetal-runtime.json"

    static func runtimeMarker(patch: RuntimePatchArchive) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode([
            "generator": "MacGacha local D3DMetal patch",
            "patchArchiveSha256": patch.sha256.hex,
            "helperSha256": patch.helperSha256.hex,
        ])
    }
}
