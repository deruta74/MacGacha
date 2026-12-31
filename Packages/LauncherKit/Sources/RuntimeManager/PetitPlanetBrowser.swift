// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore

/// Wine's builtin vulkan-1 cannot initialize Chromium's SwiftShader. Simply
/// exposing the game's DLL still selects the builtin on these Wine profiles.
/// Prefer the verified native loader for the browser subprocess alone.
package enum PetitPlanetBrowser {
    private static let profiles: Set<String> = ["d3dmetal-wine11.22mg1.0-gptk4.0b3", "dxmt-wine11.22mg1.0-dxmt0.80"]
    private static let directory = "PetitPlanet_Data/Plugins/x86_64"
    package static let loader = try! SafeRelativePath("\(directory)/vulkan-1.dll")
    // The two 1.0.0 releases have identical PE sections but different file hashes.
    // Match a whole set so a partially updated installation keeps the fallback.
    private static let icd = ("vk_swiftshader_icd.json", 106, "32d83ff113fef532a9f97e0d2831f8656628ab1c99e9060f0332b1532839afd9")
    private static let builds: [[(String, Int, String)]] = [
        [
            ("ZFGameBrowser.exe", 895_792, "b470e62e189ac80bc5a096f80f9053ea863ef18413bf502c57d2b276cf068a9f"),
            ("vulkan-1.dll", 823_088, "896f6112eb468cbfbedd009554f2a950ffcef02f415f19391481e692dcee690d"),
            ("vk_swiftshader.dll", 3_999_536, "1629ad3ffe55d78e7e19cf33663178e8328e68acc93ddb8b521796ad20bd6b1c"),
            icd
        ],
        [
            ("ZFGameBrowser.exe", 895_776, "fa1a66f4e92eba6c9280bda34b5765ff5b2fcc05d79899ccd1269ee073d75a56"),
            ("vulkan-1.dll", 823_072, "9cdfdd9d2a72b894f29d14550bd619b10a82d34590c0817bd9896151bc4f7b76"),
            ("vk_swiftshader.dll", 3_999_520, "0d6cc8b5bc2d5f9018d3874d093bc3a76715257b6ad6ebcdbe184b5beeef6c77"),
            icd
        ]
    ]

    package static func policy(patches: Bool, profile: String?) -> PetitPlanetBrowserPolicy {
        patches && profile.map(profiles.contains) == true ? .preferNative : .restore
    }

    static func recognizes(in installRoot: URL) throws -> Bool {
        let fs = try ContainedFileSystem(root: installRoot)
        guard let plugins = try fs.pinDirectoryIfPresent(at: SafeRelativePath(directory)) else { return false }
        return try matchesKnownBuild { name, count, digest in
            try Task.checkCancellation()
            let path = try SafeRelativePath(name)
            guard try plugins.size(at: path) == Int64(count) else { return false }
            var hash = StreamingHasher(.sha256)
            hash.update(try plugins.readFile(at: path, maxBytes: count))
            return hash.finalize().hex == digest
        }
    }

    static func matchesKnownBuild(_ matches: (String, Int, String) throws -> Bool) rethrows -> Bool {
        try builds.contains { files in
            try files.allSatisfy { try matches($0.0, $0.1, $0.2) }
        }
    }

    private enum Override { case missing, native, custom, unknown }
    private static let receipt = try! SafeRelativePath(".macgacha-zf-browser-vulkan")
    private static let receiptValue = Data("ZFGameBrowser.exe vulkan-1 native,builtin\n".utf8)

    enum Configuration {
        case unchanged, native, relinquishOwnership

        /// A successful query only describes wineserver's in-memory registry.
        /// Retain ownership across interrupted saves so the next Play can retry.
        func didPersist(in prefix: ContainedFileSystem) throws {
            guard self == .relinquishOwnership,
                try prefix.readFile(at: receipt, maxBytes: 128) == receiptValue else { return }
            try prefix.removeFile(at: receipt)
        }
    }

    /// The prefix lock protects both the ownership receipt and registry edits.
    /// Never claim an existing setting, even if it already has the desired value.
    static func configure(prefix: ContainedFileSystem, enabled: Bool,
        runner: any ProcessRunner, binary: URL, environment: [String: String],
        timeoutWait: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) async throws -> Configuration {
        let key = #"HKCU\Software\Wine\AppDefaults\ZFGameBrowser.exe\DllOverrides"#
        func run(_ arguments: [String]) async throws -> ProcessResult {
            try Task.checkCancellation()
            let result = try await runner.run(binary, arguments: arguments, environment: environment, currentDirectory: nil,
                timeout: .seconds(10), timeoutWait: timeoutWait)
            try Task.checkCancellation()
            return result
        }

        func current() async throws -> Override {
            let query = try await run([LaunchPreparation.registryEditor, "query", key, "/v", "vulkan-1"])
            guard query.stdout.count <= 16_384, query.stderr.count <= 16_384 else { return .unknown }
            if query.exitCode == 1 {
                let message = String(decoding: query.stdout + query.stderr, as: UTF8.self).lowercased()
                if message.contains("unable to find the specified registry key") ||
                    message.contains("unable to find the specified registry value") { return .missing }
            }
            guard query.exitCode == 0 else { return .unknown }
            let rows = String(decoding: query.stdout, as: UTF8.self).split(whereSeparator: \.isNewline)
            for row in rows {
                let columns = row.lowercased().split(whereSeparator: \.isWhitespace)
                guard columns.first == "vulkan-1", columns.count >= 2 else { continue }
                return columns == ["vulkan-1", "reg_sz", "native,builtin"] ? .native : .custom
            }
            return .unknown
        }

        do {
            try Task.checkCancellation()
            let owned = try prefix.size(at: receipt) != nil
            guard enabled || owned else { return .unchanged }
            if owned, try prefix.readFile(at: receipt, maxBytes: 128) != receiptValue { return .unchanged }
            switch try await current() {
            case .unknown: return .unchanged
            case .custom: return owned ? .relinquishOwnership : .unchanged
            case .native:
                if enabled { return .native }
                let result = try await run([LaunchPreparation.registryEditor, "delete", key, "/v", "vulkan-1", "/f"])
                guard result.exitCode == 0, try await current() == .missing else { return .unchanged }
                return .relinquishOwnership
            case .missing:
                guard enabled else { return .relinquishOwnership }
                // Record ownership first. Cancellation may arrive after Wine has
                // updated its in-memory registry but before reg.exe returns.
                if !owned { try prefix.writeLaunchAtomically(receiptValue, to: receipt) }
                let result = try await run([LaunchPreparation.registryEditor, "add", key, "/v", "vulkan-1", "/t", "REG_SZ", "/d", "native,builtin", "/f"])
                guard result.exitCode == 0 else { return .unchanged }
                return try await current() == .native ? .native : .unchanged
            }
        } catch {
            if Task.isCancelled || error is CancellationError || (error as? LauncherError) == .cancelled { throw LauncherError.cancelled }
            return .unchanged
        }
    }
}
