// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore

/// Durable compare-and-restore intent. The game determines the key; the receipt never supplies a path.
package struct StarRailBatteryOverride: Codable, Equatable, Sendable {
    package let cap: Int
    package let prefixIdentity: FileSystemIdentity
    package let previousFPS: [String: Double]

    package init(cap: Int, prefixIdentity: FileSystemIdentity, previousFPS: [String: Double]) {
        self.cap = cap; self.prefixIdentity = prefixIdentity; self.previousFPS = previousFPS
    }

    package func validate() throws {
        guard GlobalLaunchSettings.validBatteryFrameLimit(cap) != nil,
              (1...64).contains(previousFPS.count),
              previousFPS.allSatisfy({ StarRailBatteryRegistry.isModelName($0.key) && $0.value.isFinite && $0.value != Double(cap) }),
              Set(previousFPS.keys.map { $0.lowercased() }).count == previousFPS.count else {
            throw LauncherError.journalCorrupt("Invalid Star Rail battery override")
        }
    }
}

/// Edits only the already-flushed Wine user registry, under ordinary prefix
/// exclusion. Recovery does not run Wine or reapply any launch preparation.
package struct StarRailBatteryRegistry: Sendable {
    private static let registry = try! SafeRelativePath("user.reg")
    private static let registryLimit = 64 << 20
    private let paths: AppPaths
    private let inspector: any ProcessInspector
    private let serverProbe = WineServerProbe()

    package init(paths: AppPaths, inspector: any ProcessInspector) {
        self.paths = paths; self.inspector = inspector
    }

    package func apply(game: GameDefinition, bundleID: String, prefix: URL, wineBinary: URL, cap: Int,
        checkpoint: @escaping @Sendable (StarRailBatteryOverride) throws -> Void)
        async throws -> (outcome: StarRailFrameRateOutcome, override: StarRailBatteryOverride?) {
        try await withIdlePrefix(game: game, bundleID: bundleID, prefix: prefix, wineBinary: wineBinary) { fs in
            let original: Data
            let plan: (bytes: Data?, previous: [String: Double], outcome: StarRailFrameRateOutcome)
            do {
                guard try fs.itemType(at: Self.registry) != nil else { return (.missing, nil) }
                original = try fs.readFile(at: Self.registry, maxBytes: Self.registryLimit)
                plan = try Self.plan(original, region: game.region, cap: cap)
            } catch {
                try Task.checkCancellation()
                return (.unreadable, nil)
            }
            guard let bytes = plan.bytes else { return (plan.outcome, nil) }
            let receipt = StarRailBatteryOverride(cap: cap, prefixIdentity: try fs.rootIdentity(), previousFPS: plan.previous)
            try checkpoint(receipt)
            do {
                try PrefixShellFolders.requireIdle(prefix: prefix, prefixFS: fs, wineBinary: wineBinary,
                    runtimeRoot: paths.runtimes, inspector: inspector, serverProbe: serverProbe)
                guard try fs.readFile(at: Self.registry, maxBytes: Self.registryLimit) == original else { return (.unreadable, receipt) }
                try fs.writeLaunchAtomically(bytes, to: Self.registry)
                return (.applied, receipt)
            } catch {
                try Task.checkCancellation()
                // A rename can succeed before its directory sync fails. Keep
                // the intent so verified end can reconcile whatever persisted.
                return (.unreadable, receipt)
            }
        }
    }

    package func restore(_ receipt: StarRailBatteryOverride, game: GameDefinition, bundleID: String,
        prefix: URL, wineBinary: URL) async throws {
        try receipt.validate()
        try await withIdlePrefix(game: game, bundleID: bundleID, prefix: prefix, wineBinary: wineBinary) { fs in
            guard try fs.rootIdentity() == receipt.prefixIdentity else {
                throw LauncherError.io("Star Rail battery override prefix changed")
            }
            if try fs.itemType(at: Self.registry) != nil {
                let bytes = try fs.readFile(at: Self.registry, maxBytes: Self.registryLimit)
                if let restored = try Self.restoring(bytes, region: game.region, cap: receipt.cap, previous: receipt.previousFPS) {
                    try fs.writeLaunchAtomically(restored, to: Self.registry)
                    return
                }
            }
            // Finish an earlier replacement whose rename landed but sync failed.
            try fs.synchronizeParentDirectory(of: Self.registry)
        }
    }

    private func withIdlePrefix<T: Sendable>(game: GameDefinition, bundleID: String, prefix: URL, wineBinary: URL,
        _ body: @escaping @Sendable (ContainedFileSystem) throws -> T) async throws -> T {
        let gameID = try SafeIdentifier(game.id), bundle = try SafeIdentifier(bundleID)
        let path = try SafeRelativePath("Prefixes/\(gameID)-\(bundle)")
        guard game.family == .starrail, prefix.standardizedFileURL.path == path.resolved(against: paths.root).standardizedFileURL.path else {
            throw LauncherError.io("Invalid Star Rail battery override prefix")
        }
        return try await BlockingIO.run {
            let root = try ContainedFileSystem(root: paths.root)
            let lock = try await PrefixManager.acquireLock(fs: root, prefix: path)
            defer { withExtendedLifetime(lock) {} }
            guard let fs = try root.pinDirectoryIfPresent(at: path) else { throw LauncherError.io("Star Rail prefix is missing") }
            try PrefixShellFolders.requireIdle(prefix: prefix, prefixFS: fs, wineBinary: wineBinary,
                runtimeRoot: paths.runtimes, inspector: inspector, serverProbe: serverProbe)
            return try body(fs)
        }
    }

    static func isModelName(_ name: String) -> Bool {
        (try? SafeIdentifier(name)) != nil && name.lowercased().hasPrefix("graphicssettings_model_h")
    }

    static func plan(_ bytes: Data, region: Region, cap: Int)
        throws -> (bytes: Data?, previous: [String: Double], outcome: StarRailFrameRateOutcome) {
        guard GlobalLaunchSettings.validBatteryFrameLimit(cap) != nil else { throw LauncherError.io("Invalid battery frame limit") }
        var seen: Set<String> = [], previous: [String: Double] = [:]
        let output = try replacing(bytes, region: region) { name, payload in
            guard seen.count < 64, seen.insert(name.lowercased()).inserted,
                  let payload, let oldFPS = StarRailFrameRate.currentFPS(payload), oldFPS.isFinite else {
                throw LauncherError.io("Unreadable Star Rail frame-rate setting")
            }
            guard oldFPS != Double(cap) else { return nil }
            guard let rewritten = StarRailFrameRate.rewrite(payload, fps: cap) else {
                throw LauncherError.io("Unreadable Star Rail frame-rate setting")
            }
            previous[name] = oldFPS
            return rewritten
        }
        return (output, previous, output != nil ? .applied : seen.isEmpty ? .missing : .unchanged)
    }

    static func restoring(_ bytes: Data, region: Region, cap: Int, previous: [String: Double]) throws -> Data? {
        let previous = Dictionary(uniqueKeysWithValues: previous.map { ($0.key.lowercased(), $0.value) })
        var seen: Set<String> = []
        return try replacing(bytes, region: region) { name, payload in
            let key = name.lowercased()
            guard let oldFPS = previous[key] else { return nil }
            guard seen.insert(key).inserted else { throw LauncherError.io("Ambiguous Star Rail frame-rate setting") }
            // Missing, unreadable, or modified values are never recreated or replaced.
            guard let payload, StarRailFrameRate.currentFPS(payload) == Double(cap) else { return nil }
            guard let rewritten = StarRailFrameRate.rewrite(payload, fps: oldFPS) else {
                throw LauncherError.io("Cannot restore Star Rail frame-rate setting")
            }
            return rewritten
        }
    }

    private static func replacing(_ bytes: Data, region: Region, replace: (String, Data?) throws -> Data?) throws -> Data? {
        guard let text = String(data: bytes, encoding: .utf8) else { throw LauncherError.io("Cannot decode Wine registry") }
        let key = StarRailFrameRate.registryKey(for: region).dropFirst("HKCU\\".count).lowercased()
        let output = try WineRegistryText.replacingBinaryValues(in: text,
            keyFilter: { $0.lowercased().utf16.elementsEqual(key.utf16) }, nameFilter: isModelName,
            maxValueBytes: StarRailFrameRate.maximumPayloadBytes, replace: replace)
        guard (output?.count ?? 0) <= registryLimit else { throw LauncherError.io("Wine registry exceeds size limit") }
        return output
    }
}
