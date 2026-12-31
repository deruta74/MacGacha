// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore
import DownloadEngine

public struct PrefixManager: Sendable {
    let paths: AppPaths
    private let runner: any ProcessRunner
    private let timeoutWait: @Sendable (Duration) async throws -> Void
    let inspector: any ProcessInspector
    let serverProbe: WineServerProbe
/// Storage cleanup owns the edition's session lock and this prefix's sibling
/// preparation lock. Confirm kernel process/server idleness before removing it.
package func removeStoragePrefix(at path: SafeRelativePath) throws {
    guard path.components.count == 2, path.components[0] == "Prefixes" else { throw LauncherError.io("Invalid prefix cleanup target") }
    let fs = try ContainedFileSystem(root: paths.root)
    guard let prefix = try fs.pinDirectoryIfPresent(at: path) else { throw LauncherError.busy("Prefix disappeared") }
    try PrefixShellFolders.requireIdle(prefix: path.resolved(against: paths.root), prefixFS: prefix,
        wineBinary: paths.runtimes.appendingPathComponent("wine"), runtimeRoot: paths.runtimes,
        inspector: inspector, serverProbe: serverProbe)
    try Task.checkCancellation()
    try fs.removeItem(at: path)
}
    static let markerLimit = 16_384

    public init(paths: AppPaths, runner: any ProcessRunner, inspector: any ProcessInspector = SystemProcessInspector(), wineServerRoot: URL? = nil) {
        self.init(paths: paths, runner: runner, inspector: inspector, wineServerRoot: wineServerRoot,
            timeoutWait: { try await Task.sleep(for: $0) })
    }

    package init(paths: AppPaths, runner: any ProcessRunner, inspector: any ProcessInspector,
        wineServerRoot: URL? = nil, timeoutWait: @escaping @Sendable (Duration) async throws -> Void) {
        self.paths = paths
        self.runner = runner
        self.timeoutWait = timeoutWait
        self.inspector = inspector
        self.serverProbe = WineServerProbe(root: wineServerRoot)
    }

    /// Maps validated identifiers to a prefix without creating any filesystem entries.
    public func prefixURL(game: String, backend: ComponentKind) throws -> URL {
        _ = try ContainedFileSystem(root: paths.root)
        _ = try prefixPath(game: game, backend: backend)
        return paths.prefixes.appendingPathComponent("\(game)-\(backend.rawValue)", isDirectory: true)
    }

    /// Concurrent calls wait cancellably for the same prefix's file lock and recheck its
    /// marker. system.reg alone never establishes readiness. Wine's SHA-256 identifies
    /// the requested binary version even when an executable is replaced at the same path.
    /// Ready prefixes upgrade in place when Wine changes; only incomplete prefixes reset.
    public func createPrefix(game: String, backend: ComponentKind, wineBinary: URL) async throws -> URL {
        try await BlockingIO.run {
            try await createOnIO(game: game, identifier: backend.rawValue, wineBinary: wineBinary, runtimeDigest: nil)
        }
    }

    public func prefixURL(game: String, bundle: SafeIdentifier) throws -> URL {
        _ = try SafeIdentifier(game)
        return paths.prefixes.appendingPathComponent("\(game)-\(bundle)", isDirectory: true)
    }

    public func createPrefix(game: String, bundle: InstalledRuntimeBundle) async throws -> URL {
        try await BlockingIO.run {
            try await createOnIO(game: game, identifier: bundle.id.rawValue, wineBinary: bundle.wineBinary, runtimeDigest: bundle.digest)
        }
    }

    private func createOnIO(game: String, identifier: String, wineBinary: URL, runtimeDigest: Digest?) async throws -> URL {
        do {
            guard !Task.isCancelled else { throw LauncherError.cancelled }
            _ = try SafeIdentifier(game); _ = try SafeIdentifier(identifier)
            let prefix = try SafeRelativePath("Prefixes/\(game)-\(identifier)")
            guard wineBinary.isFileURL, !wineBinary.path.isEmpty,
                  wineBinary.query == nil, wineBinary.fragment == nil else {
                throw LauncherError.unsafePath(wineBinary.path)
            }
            let fs = try ContainedFileSystem(root: paths.root)
            let lock = try await Self.acquireLock(fs: fs, prefix: prefix)
            defer { withExtendedLifetime(lock) {} }
            try sweepRetiredPrefix(for: prefix, fs: fs)
            try fs.createDirectory(at: prefix)
            // Validate every Prefixes ancestor immediately before crossing the process boundary.
            _ = try fs.directoryURL(at: prefix)
            let url = prefix.resolved(against: paths.root)
            let marker = try SafeRelativePath("\(prefix)/.macgacha-prefix.json")
            let pending = try SafeRelativePath("\(prefix)/.macgacha-prefix.pending")
            let existing = try readMarker(fs: fs, path: marker, game: game, identifier: identifier)
            let binary = wineBinary.standardizedFileURL
            let identity = try await binaryIdentity(binary, fs: fs)
            if let existing, existing.state == .ready,
               existing.wineBinaryPath == binary.path, existing.wineBinaryIdentity == identity, existing.runtimeDigest == runtimeDigest {
                return url
            }

            if existing != nil {
                guard let current = try fs.pinDirectoryIfPresent(at: prefix) else { throw LauncherError.io("Prefix is missing") }
                try PrefixShellFolders.validate(in: current)
            }
            guard let idlePrefix = try fs.pinDirectoryIfPresent(at: prefix) else { throw LauncherError.io("Prefix is missing") }
            try PrefixShellFolders.requireIdle(prefix: url, prefixFS: idlePrefix, wineBinary: binary, runtimeRoot: paths.runtimes, inspector: inspector, serverProbe: serverProbe)
            let arguments: [String]
            if let existing {
                // Persist uncertainty before Wine can modify the initialized tree.
                // Failed/cancelled upgrades remain upgrading for every runtime request.
                let upgrading = PrefixMarker(schemaVersion: PrefixMarker.schema, game: game, backend: identifier,
                    state: .upgrading, wineBinaryPath: binary.path, wineBinaryIdentity: identity, createdAt: existing.createdAt, bundleID: runtimeDigest == nil ? nil : identifier, runtimeDigest: runtimeDigest)
                try Self.writeMarker(upgrading, fs: fs, to: marker, pending: pending)
                arguments = ["wineboot", "-u"]
            } else {
                // Wine writes by path, so an incomplete prefix must not retain links
                // that could redirect initialization outside it. Contained removal
                // unlinks links themselves; the sibling lock survives the reset.
                try fs.removeItem(at: prefix)
                try fs.createDirectory(at: prefix)
                try fs.synchronizeTree(at: prefix)
                arguments = ["wineboot", "--init"]
            }
            var environment = Self.preparationEnvironment(prefix: url)
            // Plain Wine can otherwise block on control.exe appwiz.cpl install_mono
            // before it has initialized the prefix. Limit the overrides to setup.
            environment["WINEDLLOVERRIDES"] = "winemenubuilder.exe=d;mscoree=d;mshtml=d"
            // Keep the bare wineboot name for the wrapper's bootstrap policy.
            // Prefix creation and upgrades can take longer than registry edits.
            let result = try await runner.run(wineBinary, arguments: arguments, environment: environment,
                currentDirectory: nil, timeout: .seconds(180), timeoutWait: timeoutWait)
            guard !Task.isCancelled else { throw LauncherError.cancelled }
            guard result.exitCode == 0 else {
                throw LauncherError.processFailed(executable: wineBinary.path, exitCode: result.exitCode,
                    stderrTail: String(decoding: result.stderr.suffix(4096), as: UTF8.self))
            }
            guard let prefixFS = try fs.pinDirectoryIfPresent(at: prefix) else { throw LauncherError.io("Prefix is missing") }
            try prefixFS.createDirectory(at: SafeRelativePath("drive_c/users"))
            try await finishShellFolders(prefixFS, prefix: url, wineBinary: binary, environment: environment)
            if runtimeDigest != nil {
                let config = try await runner.run(wineBinary,
                    arguments: [#"C:\windows\system32\winecfg.exe"#, "-v", "win10"], environment: environment,
                    currentDirectory: nil, timeout: .seconds(60), timeoutWait: timeoutWait)
                guard !Task.isCancelled else { throw LauncherError.cancelled }
                guard config.exitCode == 0 else {
                    throw LauncherError.processFailed(executable: wineBinary.path, exitCode: config.exitCode,
                        stderrTail: String(decoding: config.stderr.suffix(4096), as: UTF8.self))
                }
                try await finishShellFolders(prefixFS, prefix: url, wineBinary: binary, environment: environment)
            }
            let readiness = PrefixMarker(schemaVersion: PrefixMarker.schema, game: game, backend: identifier,
                state: .ready, wineBinaryPath: binary.path, wineBinaryIdentity: identity, createdAt: existing?.createdAt ?? Date(), bundleID: runtimeDigest == nil ? nil : identifier, runtimeDigest: runtimeDigest)
            try Self.writeMarker(readiness, fs: fs, to: marker, pending: pending)
            return url
        } catch {
            if Task.isCancelled || error is CancellationError { throw LauncherError.cancelled }
            throw error
        }
    }

    static func preparationEnvironment(prefix: URL, base: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        let allowed: Set<String> = ["HOME", "USER", "LOGNAME", "TMPDIR", "LANG"]
        var result = base.filter { allowed.contains($0.key) || $0.key.hasPrefix("LC_") }
        result["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        result["LC_ALL"] = "C"
        result["WINEPREFIX"] = prefix.path
        result["WINEDEBUG"] = "-all"
        return result
    }

    private func finishShellFolders(_ fs: ContainedFileSystem, prefix: URL, wineBinary: URL,
        environment: [String: String]) async throws {
        try PrefixShellFolders.validate(in: fs)
        // wineboot/winecfg can leave Wine's services running briefly. Join our
        // server before any unlink; fake runners with no processes need no wait.
        if try !PrefixShellFolders.isIdle(prefix: prefix, prefixFS: fs, wineBinary: wineBinary, runtimeRoot: paths.runtimes, inspector: inspector, serverProbe: serverProbe) {
            let server = wineBinary.deletingLastPathComponent().appendingPathComponent("wineserver")
            let result = try await runner.run(server, arguments: ["-w"], environment: environment,
                currentDirectory: nil, timeout: .seconds(60), timeoutWait: timeoutWait)
            guard result.exitCode == 0 else {
                throw LauncherError.processFailed(executable: server.path, exitCode: result.exitCode,
                    stderrTail: String(decoding: result.stderr.suffix(4096), as: UTF8.self))
            }
        }
        try PrefixShellFolders.requireIdle(prefix: prefix, prefixFS: fs, wineBinary: wineBinary, runtimeRoot: paths.runtimes, inspector: inspector, serverProbe: serverProbe)
        try PrefixShellFolders.repair(in: fs)
    }

    private func prefixPath(game: String, backend: ComponentKind) throws -> SafeRelativePath {
        let game = try SafeIdentifier(game)
        let backend = try SafeIdentifier(backend.rawValue)
        return try SafeRelativePath("Prefixes/\(game)-\(backend)")
    }

    static func acquireLock(fs: ContainedFileSystem, prefix: SafeRelativePath) async throws -> InstallLock {
        let path = try SafeRelativePath("Prefixes/.macgacha-prefix-\(prefix.components.last!).lock")
        while true {
            guard !Task.isCancelled else { throw LauncherError.cancelled }
            do { return try InstallLock(fs: fs, path: path) }
            catch LauncherError.busy {
                try await Task.sleep(for: .milliseconds(25))
            }
        }
    }

    static func writeMarker(_ value: PrefixMarker, fs: ContainedFileSystem, to path: SafeRelativePath,
        pending: SafeRelativePath) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(value)
        guard data.count <= Self.markerLimit else { throw LauncherError.io("Prefix marker exceeds size limit") }
        // Both upgrading and ready must be fully durable before publication. Failure
        // before rename leaves the prior marker and only a private pending file.
        try fs.writeAtomically(data, to: pending)
        try fs.fullSync(at: pending)
        try fs.rename(from: pending, to: path)
    }

    private func readMarker(fs: ContainedFileSystem, path: SafeRelativePath, game: String, identifier: String) throws -> PrefixMarker? {
        guard try fs.itemType(at: path, allowingLeafSymlink: true) == .regularFile else { return nil }
        let data: Data
        do { data = try fs.readFile(at: path, maxBytes: Self.markerLimit) }
        catch LauncherError.cancelled { throw LauncherError.cancelled }
        catch { return nil }
        let decoder = JSONDecoder()
        // Honor a different backend even if the rest of its marker is incomplete.
        if let header = try? decoder.decode(BackendHeader.self, from: data), header.backend != identifier {
            throw LauncherError.io("Prefix backend mismatch")
        }
        decoder.dateDecodingStrategy = .iso8601
        guard let marker = try? decoder.decode(PrefixMarker.self, from: data),
              marker.schemaVersion == PrefixMarker.schema, marker.createdAt.timeIntervalSince1970.isFinite else { return nil }
        if let storedGame = marker.game, storedGame != game { throw LauncherError.io("Prefix game mismatch") }
        return marker
    }

    private func binaryIdentity(_ binary: URL, fs: ContainedFileSystem) async throws -> Digest {
        if let relative = try? RuntimeJSONFile.relativePath(binary, root: paths.root) {
            var hasher = StreamingHasher(.sha256)
            try fs.readFile(at: relative) { hasher.update($0) }
            return hasher.finalize()
        }
        return try await FileHasher.digest(of: binary, algorithm: .sha256)
    }
}

private struct BackendHeader: Decodable { let backend: String }
struct PrefixMarker: Codable {
    enum State: String, Codable { case ready, upgrading }
    static let schema = 1
    let schemaVersion: Int
    let game: String?
    let backend: String
    let state: State
    let wineBinaryPath: String
    let wineBinaryIdentity: Digest
    let createdAt: Date
    let bundleID: String?
    let runtimeDigest: Digest?
    var provisioningRevision: Int? = nil

    enum CodingKeys: String, CodingKey {
        case schemaVersion, game, backend, state, wineBinaryPath, wineBinaryIdentity, createdAt, bundleID, runtimeDigest, provisioningRevision
    }
}

extension PrefixMarker {
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        game = try container.decodeIfPresent(String.self, forKey: .game)
        backend = try container.decode(String.self, forKey: .backend)
        // Original schema-1 markers have no state or game field. Their game is
        // identified by the containing directory, and they certify a ready prefix.
        state = container.contains(.state) ? try container.decode(State.self, forKey: .state) : .ready
        wineBinaryPath = try container.decode(String.self, forKey: .wineBinaryPath)
        wineBinaryIdentity = try container.decode(Digest.self, forKey: .wineBinaryIdentity)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        bundleID = try container.decodeIfPresent(String.self, forKey: .bundleID)
        runtimeDigest = try container.decodeIfPresent(Digest.self, forKey: .runtimeDigest)
        provisioningRevision = try container.decodeIfPresent(Int.self, forKey: .provisioningRevision)
    }
}
