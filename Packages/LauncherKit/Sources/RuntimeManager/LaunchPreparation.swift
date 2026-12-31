// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore

/// Idempotent provisioning of an initialized prefix. Wine registry settings
/// and verified file copies stay in this prefix; no certificates are installed.
/// Shares PrefixManager's lock so initialization and preparation cannot overlap.
public struct LaunchPreparation: Sendable {
    public static let provisioningRevision = 4
    // A bare command, even "reg.exe", makes Wine launch start.exe /exec
    // and wait for a second process. Run the prefix tool directly so a
    // stalled wait cannot hold the preparation lock after reg.exe exits.
    static let registryEditor = #"C:\windows\system32\reg.exe"#
    private let paths: AppPaths
    private let runner: any ProcessRunner
    private let inspector: any ProcessInspector
    private let serverProbe: WineServerProbe
    private let fileOps: any FileOps
    private let registryWaitTimeout: Duration
    private let timeoutWait: @Sendable (Duration) async throws -> Void
    private let fontSourceDirectory: URL
    private let log: EventLog
    private let thumbnailLookup: GameDataTransfer.ThumbnailLookup?
    private static let internetSettings = "HKCU\\Software\\Microsoft\\Windows\\CurrentVersion\\Internet Settings"
    private static let maximumFontBytes = 16 << 20

    public init(paths: AppPaths, runner: any ProcessRunner, registryWaitTimeout: Duration = .seconds(60),
        inspector: any ProcessInspector = SystemProcessInspector(), wineServerRoot: URL? = nil) {
        self.init(paths: paths, runner: runner, fileOps: SystemFileOps(), registryWaitTimeout: registryWaitTimeout, inspector: inspector, wineServerRoot: wineServerRoot)
    }

    package init(paths: AppPaths, runner: any ProcessRunner, fileOps: any FileOps,
        registryWaitTimeout: Duration = .seconds(60),
        timeoutWait: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        inspector: any ProcessInspector = SystemProcessInspector(), wineServerRoot: URL? = nil,
        fontSourceDirectory: URL = URL(fileURLWithPath: "/System/Library/Fonts/Supplemental", isDirectory: true),
        log: EventLog? = nil, thumbnailLookup: GameDataTransfer.ThumbnailLookup? = nil) {
        self.paths = paths; self.runner = runner; self.fileOps = fileOps; self.inspector = inspector
        self.serverProbe = WineServerProbe(root: wineServerRoot)
        self.registryWaitTimeout = registryWaitTimeout; self.timeoutWait = timeoutWait
        self.fontSourceDirectory = fontSourceDirectory
        self.log = log ?? EventLog(directory: paths.logs)
        self.thumbnailLookup = thumbnailLookup
    }

    @discardableResult public func ensure(prefix: URL, wineBinary: URL, request: PreparationRequest) async throws -> PreparationOutcome {
        do {
            return try await BlockingIO.run { try await ensureOnIO(prefix: prefix, wineBinary: wineBinary, request: request) }
        } catch {
            if Task.isCancelled || error is CancellationError { throw LauncherError.cancelled }
            throw error
        }
    }

    private func ensureOnIO(prefix: URL, wineBinary: URL, request: PreparationRequest) async throws -> PreparationOutcome {
        let fs = try ContainedFileSystem(root: paths.root, fileOps: fileOps)
        let path = try RuntimeJSONFile.relativePath(prefix, root: paths.root)
        guard path.components.count == 2, path.components.first == "Prefixes" else { throw LauncherError.unsafePath(prefix.path) }
        _ = try SafeIdentifier(path.components[1])
        _ = try fs.directoryURL(at: path)
        let lock = try await PrefixManager.acquireLock(fs: fs, prefix: path)
        defer { withExtendedLifetime(lock) {} }
        let markerPath = try SafeRelativePath("\(path)/.macgacha-prefix.json")
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        var marker = try decoder.decode(PrefixMarker.self, from: fs.readFile(at: markerPath, maxBytes: PrefixManager.markerLimit))
        let binary = wineBinary.standardizedFileURL
        let sourceRoot = binary.deletingLastPathComponent()
        let sourceFS = try ContainedFileSystem(root: sourceRoot)
        let sourcePath = try RuntimeJSONFile.relativePath(binary, root: sourceRoot)
        let binaryIdentity = try fingerprint(sourceFS, at: sourcePath).digest
        guard marker.schemaVersion == PrefixMarker.schema, marker.state == .ready,
              marker.createdAt.timeIntervalSince1970.isFinite, marker.wineBinaryPath == binary.path,
              marker.wineBinaryIdentity == binaryIdentity else {
            throw LauncherError.io("Launch preparation requires a ready prefix for this Wine binary")
        }
        for name in request.dxmtExtras {
            guard try SafeRelativePath(name).components.count == 1 else { throw LauncherError.unsafePath(name) }
        }
        guard let prefixFS = try fs.pinDirectoryIfPresent(at: path) else { throw LauncherError.io("Prefix is missing") }
        try PrefixShellFolders.validate(in: prefixFS)
        try PrefixShellFolders.requireIdle(prefix: prefix, prefixFS: prefixFS, wineBinary: binary, runtimeRoot: paths.runtimes, inspector: inspector, serverProbe: serverProbe)
        try PrefixShellFolders.repair(in: prefixFS)
        let environment = PrefixManager.preparationEnvironment(prefix: prefix)
        // Checked on every launch, not only at a revision bump, so a font skipped
        // because its macOS source was unavailable is copied once it returns.
        try provisionFallbackFonts(in: prefixFS)
        let gameData = try await transferGameData(request, prefixFS: prefixFS, prefixName: path.components[1],
            binary: binary, environment: environment)
        let needsProvisioning = (marker.provisioningRevision ?? 0) < Self.provisioningRevision
        if needsProvisioning {
            try await run(binary, [Self.registryEditor, "add", Self.internetSettings, "/v", "ProxyEnable", "/t", "REG_DWORD", "/d", "0", "/f"], environment)
            for value in ["ProxyServer", "ProxyOverride"] {
                try await run(binary, [Self.registryEditor, "delete", Self.internetSettings, "/v", value, "/f"], environment, allowMissingValue: true)
            }
            try await run(binary, [Self.registryEditor, "add", "HKCU\\Software\\Wine\\DllOverrides", "/v", "winemenubuilder.exe", "/t", "REG_SZ", "/d", "", "/f"], environment)
            for (value, folder) in PrefixShellFolders.registryValues {
                try await run(binary, [Self.registryEditor, "add", "HKCU\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\User Shell Folders",
                    "/v", value, "/t", "REG_EXPAND_SZ", "/d", "%USERPROFILE%\\" + folder, "/f"], environment)
            }
        }
        try await run(binary, [Self.registryEditor, "add", "HKCU\\Software\\Wine\\Mac Driver", "/v", "RetinaMode", "/t", "REG_SZ", "/d", request.retina ? "y" : "n", "/f"], environment)
        // Apply per launch even to an already prepared prefix. The persistence
        // barrier below must succeed before launch or revision publication.
        if let version = request.windowsVersion {
            try await run(binary, [Self.registryEditor, "add", "HKCU\\Software\\Wine", "/v", "Version", "/t", "REG_SZ", "/d", version.rawValue, "/f"], environment)
        }
        if let shim = request.steamShim {
            let source = try ContainedFileSystem(root: shim)
            for (name, destination, optional) in [
                ("steam64.exe", "system32/steam.exe", false), ("steam32.exe", "syswow64/steam.exe", false),
                ("lsteamclient64.dll", "system32/lsteamclient.dll", true), ("lsteamclient32.dll", "syswow64/lsteamclient.dll", true)
            ] {
                let input = try SafeRelativePath(name)
                // Our pinned Proton component is steam.exe-only. Older shim
                // sets also contain these DLLs; copy them when supplied.
                if optional { if try source.itemType(at: input) == nil { continue } }
                try copyVerified(source, at: input, into: fs, at: SafeRelativePath("\(path)/drive_c/windows/\(destination)"))
            }
        }
        let bundle = try ContainedFileSystem(root: binary.deletingLastPathComponent().deletingLastPathComponent())
        for name in request.dxmtExtras {
            try copyVerified(bundle, at: SafeRelativePath("lib/wine/x86_64-windows/\(name)"), into: fs,
                at: SafeRelativePath("\(path)/drive_c/windows/system32/\(name)"))
        }
        if request.nvidiaKeys {
            // MIT: yaagl setNVExtension (Copyright (c) 2023 3Shain).
            for key in ["HKLM\\SOFTWARE\\NVIDIA Corporation\\Global", "HKLM\\SYSTEM\\ControlSet001\\Services\\nvlddmkm"] {
                try await run(binary, [Self.registryEditor, "add", key, "/v", "{41FCC608-8496-4DEF-B43E-7D9BD675A6FF}", "/t", "REG_BINARY", "/d", "1", "/f"], environment)
            }
            try await run(binary, [Self.registryEditor, "add", "HKLM\\SOFTWARE\\NVIDIA Corporation\\Global\\NGXCore", "/v", "FullPath", "/t", "REG_SZ", "/d", "C:\\Windows\\System32", "/f"], environment)
        }
        if request.crypt32Native {
            // The pinned yaagl wrapper removes WINEDLLOVERRIDES. Persist the
            // same policy in this game/bundle's prefix, not in the runtime.
            try await run(binary, [Self.registryEditor, "add", "HKCU\\Software\\Wine\\DllOverrides", "/v", "crypt32", "/t", "REG_SZ", "/d", "native,builtin", "/f"], environment)
        }
        let frameRate = try await applyStarRailFrameRate(request, binary: binary, environment: environment)
        try await resetWebViewRender(request, binary: binary, environment: environment)
        var browser = PetitPlanetBrowser.Configuration.unchanged
        if request.petitPlanetBrowser != .unchanged, let game = request.gameData {
            let enabled = request.petitPlanetBrowser == .preferNative &&
                (try? PetitPlanetBrowser.recognizes(in: game.installRoot)) == true
            browser = try await PetitPlanetBrowser.configure(prefix: prefixFS, enabled: enabled,
                runner: runner, binary: binary, environment: environment, timeoutWait: timeoutWait)
        }
        try Task.checkCancellation()
        let wpfReady = try await ensureWPFSoftwareRendering(request, binary: binary, environment: environment)
        // reg.exe success only acknowledges wineserver's in-memory state. Wait
        // for the server to save it, then flush the files and directory before
        // the marker's full-sync boundary can certify this provisioning revision.
        try await waitForRegistry(binary, environment: environment)
        try PrefixShellFolders.validate(in: prefixFS)
        try PrefixShellFolders.requireIdle(prefix: prefix, prefixFS: prefixFS, wineBinary: binary, runtimeRoot: paths.runtimes, inspector: inspector, serverProbe: serverProbe)
        try PrefixShellFolders.repair(in: prefixFS)
        for name in ["system.reg", "user.reg", "userdef.reg"] {
            let registry = try SafeRelativePath("\(path)/\(name)")
            if try fs.itemType(at: registry) != nil { try fs.synchronizeFile(at: registry, durable: false) }
        }
        try fs.synchronizeParentDirectory(of: markerPath)
        guard !Task.isCancelled else { throw LauncherError.cancelled }
        try browser.didPersist(in: prefixFS)
        if needsProvisioning {
            marker.provisioningRevision = Self.provisioningRevision
            try PrefixManager.writeMarker(marker, fs: fs, to: markerPath, pending: SafeRelativePath("\(path)/.macgacha-prefix.pending"))
        }
        return PreparationOutcome(starRailFrameRate: frameRate, wpfSoftwareRenderingFailed: !wpfReady, gameData: gameData,
            nativeBrowserVulkan: browser == .native)
    }

    private func transferGameData(_ request: PreparationRequest, prefixFS: ContainedFileSystem, prefixName: String,
        binary: URL, environment: [String: String]) async throws -> GameDataTransferOutcome? {
        guard let request = request.gameData else { return nil }
        var sources = 0
        func record(_ outcome: GameDataTransferOutcome) -> GameDataTransferOutcome {
            let name: String, values: Int, album: Int
            switch outcome {
            case .done(let count, let entries): (name, values, album) = ("done", count, entries)
            case .noSource: (name, values, album) = ("noSource", 0, 0)
            case .skipped: (name, values, album) = ("skipped", 0, 0)
            case .failed: (name, values, album) = ("failed", 0, 0)
            }
            log.post(outcome == .failed ? .warning : .info, "gameData", "Game data transfer",
                metadata: ["outcome": name, "sources": String(sources), "values": String(values), "albumEntries": String(album)])
            return outcome
        }
        do {
            try Task.checkCancellation()
            let marker = try SafeRelativePath(GameDataTransfer.markerName)
            if try prefixFS.itemType(at: marker, allowingLeafSymlink: true) != nil { return record(.skipped) }

            // A registry snapshot must include any writes the server was still saving.
            try await waitForRegistry(binary, environment: environment)

            let prefixes = try ContainedFileSystem(root: paths.root).pinDirectoryIfPresent(at: SafeRelativePath("Prefixes"))
            guard let prefixes else { return record(.failed) }
            let keyFilter = GameDataTransfer.gameKeyFilter(for: request.product)
            let current = try GameDataTransfer.readCurrentRegistry(in: prefixFS, keyFilter: keyFilter)
            let candidates = try GameDataTransfer.readSources(in: prefixes, currentPrefix: prefixName, gameID: request.gameID,
                keyFilter: keyFilter)
            sources = candidates.count
            let date = Date()
            if candidates.isEmpty {
                try await GameDataTransfer.writeMarker(.noSource, sources: [], date: date, in: prefixFS)
                return record(.noSource)
            }
            let plan = try GameDataTransfer.plan(current: current.values, occupied: current.occupied, sources: candidates,
                request: request, thumbnailLookup: thumbnailLookup)
            try Task.checkCancellation()
            guard plan.retainedBytes <= GameDataTransfer.maxImportRetainedBytes else { return record(.failed) }
            if !plan.isEmpty {
                let bytes = try WineRegistryText.importFile(plan.additions, maxBytes: GameDataTransfer.maxImportFileBytes)
                try GameDataTransfer.backUp(current.bytes, date: date, in: prefixFS)
                try await importGameData(bytes, prefixFS: prefixFS, binary: binary, environment: environment)
                // A receipt must not certify an import still held in wineserver's memory.
                try await waitForRegistry(binary, environment: environment)
                try GameDataTransfer.verifyImport(plan.additions, in: prefixFS, keyFilter: keyFilter)
            }
            try await GameDataTransfer.writeMarker(.done, sources: candidates.map(\.name), date: date, in: prefixFS)
            return record(.done(values: plan.valueCount, album: plan.albumEntryCount))
        } catch {
            if Task.isCancelled || error is CancellationError || (error as? LauncherError) == .cancelled {
                throw LauncherError.cancelled
            }
            return record(.failed)
        }
    }

    private func waitForRegistry(_ binary: URL, environment: [String: String]) async throws {
        let wineserver = binary.deletingLastPathComponent().appendingPathComponent("wineserver")
        let persisted = try await runner.run(wineserver, arguments: ["-w"], environment: environment,
            currentDirectory: nil, timeout: registryWaitTimeout, timeoutWait: timeoutWait)
        try Task.checkCancellation()
        guard persisted.exitCode == 0 else {
            throw LauncherError.processFailed(executable: wineserver.path, exitCode: persisted.exitCode,
                stderrTail: String(decoding: persisted.stderr.suffix(4096), as: UTF8.self))
        }
    }

    private func importGameData(_ bytes: Data, prefixFS: ContainedFileSystem, binary: URL, environment: [String: String]) async throws {
        let filename = "macgacha-game-data-\(UUID().uuidString).reg"
        let path = try SafeRelativePath("drive_c/windows/temp/\(filename)")
        do {
            try prefixFS.writeAtomically(bytes, to: path)
            let result = try await runner.run(binary, arguments: [Self.registryEditor, "import", "C:\\windows\\temp\\\(filename)"],
                environment: environment, currentDirectory: nil, timeout: .seconds(30), timeoutWait: timeoutWait)
            try Task.checkCancellation()
            guard result.exitCode == 0 else { throw LauncherError.io("Game data import failed") }
            try prefixFS.removeFile(at: path)
        } catch {
            try? await BlockingIO.finish { try prefixFS.removeFile(at: path) }
            throw error
        }
    }

    private func provisionFallbackFonts(in prefix: ContainedFileSystem) throws {
        for name in ["Arial.ttf", "Tahoma.ttf"] {
            try Task.checkCancellation()
            let shortName = name.lowercased()
            let output = try SafeRelativePath("drive_c/windows/Fonts/\(shortName)")
            if let existing = try prefix.itemType(at: output) {
                guard existing == .regularFile else { throw LauncherError.unsafePath(output.description) }
                // Keep both identical copies and fonts installed by the user.
                continue
            }

            // Snapshot the bounded source separately so only source failures
            // are optional. Unsafe destinations and failed publication still fail preparation.
            let bytes: Data
            do {
                let source = try ContainedFileSystem(root: fontSourceDirectory).pinRoot()
                let input = try SafeRelativePath(name)
                guard let size = try source.size(at: input), size > 0, size <= Self.maximumFontBytes else {
                    throw LauncherError.io("Fallback font is unavailable")
                }
                bytes = try source.readFile(at: input, maxBytes: Self.maximumFontBytes)
                guard bytes.count == size else { throw LauncherError.io("Fallback font source changed") }
            } catch {
                if Task.isCancelled || error is CancellationError || (error as? LauncherError) == .cancelled {
                    throw LauncherError.cancelled
                }
                log.post(.warning, "launch", "Skipped unavailable Unity fallback font", metadata: ["font": shortName])
                continue
            }
            var hash = StreamingHasher(.sha256)
            hash.update(bytes)
            try copyVerified(into: prefix, at: output, expected: (Int64(bytes.count), hash.finalize()), replacing: false) { temporary in
                try prefix.writeAtomically(bytes, to: temporary)
            }
        }
    }

    private func applyStarRailFrameRate(_ request: PreparationRequest, binary: URL,
        environment: [String: String]) async throws -> StarRailFrameRateOutcome? {
        guard let mode = request.starRailFrameRate else { return nil }
        let key = StarRailFrameRate.registryKey(for: request.starRailRegion)
        do {
            let query = try await runner.run(binary, arguments: [Self.registryEditor, "query", key], environment: environment,
                currentDirectory: nil, timeout: .seconds(10), timeoutWait: timeoutWait)
            try Task.checkCancellation()
            let diagnostic = String(decoding: query.stdout + query.stderr, as: UTF8.self).lowercased()
            guard query.exitCode == 0 else {
                return query.exitCode == 1 && (diagnostic.contains("unable to find the specified registry") ||
                    diagnostic.contains("the system was unable to find the specified registry key or value")) ? .missing : .unreadable
            }
            guard query.stdout.count <= StarRailFrameRate.maximumPayloadBytes * 2 else { return .unreadable }
            let values = StarRailFrameRate.parseQuery(String(decoding: query.stdout, as: UTF8.self))
            guard !values.isEmpty else { return .missing }
            var applied = false, unreadable = false
            for value in values {
                guard let payload = StarRailFrameRate.decodeHex(value.hex), let oldFPS = StarRailFrameRate.currentFPS(payload) else {
                    unreadable = true; continue
                }
                let fps = mode == .unlock120 ? 120 : 60
                if oldFPS == Double(fps) || (mode == .restore && oldFPS != 120) { continue }
                guard let rewritten = StarRailFrameRate.rewrite(payload, fps: fps) else { unreadable = true; continue }
                let result = try await runner.run(binary, arguments: [Self.registryEditor, "add", key, "/v", value.name,
                    "/t", "REG_BINARY", "/d", StarRailFrameRate.encodeHex(rewritten), "/f"], environment: environment,
                    currentDirectory: nil, timeout: .seconds(10), timeoutWait: timeoutWait)
                try Task.checkCancellation()
                if result.exitCode == 0 { applied = true } else { unreadable = true }
            }
            return unreadable ? .unreadable : applied ? .applied : .unchanged
        } catch {
            if Task.isCancelled || error is CancellationError || (error as? LauncherError) == .cancelled { throw LauncherError.cancelled }
            return .unreadable
        }
    }

    /// Best effort: a missing key or a failed delete never blocks the launch.
    private func resetWebViewRender(_ request: PreparationRequest, binary: URL, environment: [String: String]) async throws {
        guard let region = request.webViewRenderReset else { return }
        let key = WebViewRenderReset.registryKey(for: region)
        do {
            let query = try await runner.run(binary, arguments: [Self.registryEditor, "query", key], environment: environment,
                currentDirectory: nil, timeout: .seconds(10), timeoutWait: timeoutWait)
            try Task.checkCancellation()
            guard query.exitCode == 0, query.stdout.count <= WebViewRenderReset.maximumQueryBytes else { return }
            for name in WebViewRenderReset.valueNames(in: String(decoding: query.stdout, as: UTF8.self)) {
                _ = try await runner.run(binary, arguments: [Self.registryEditor, "delete", key, "/v", name, "/f"], environment: environment,
                    currentDirectory: nil, timeout: .seconds(10), timeoutWait: timeoutWait)
                try Task.checkCancellation()
            }
        } catch {
            if Task.isCancelled || error is CancellationError || (error as? LauncherError) == .cancelled { throw LauncherError.cancelled }
        }
    }

    // The Miliastra Sandbox editor's WPF renderer hangs on Wine's D3D9/OpenGL route.
    private func ensureWPFSoftwareRendering(_ request: PreparationRequest, binary: URL, environment: [String: String]) async throws -> Bool {
        guard request.wpfSoftwareRendering else { return true }
        let key = "HKCU\\Software\\Microsoft\\Avalon.Graphics", name = "DisableHWAcceleration"
        do {
            let query = try await runner.run(binary, arguments: [Self.registryEditor, "query", key, "/v", name], environment: environment,
                currentDirectory: nil, timeout: .seconds(10), timeoutWait: timeoutWait)
            try Task.checkCancellation()
            if query.exitCode == 0 {
                guard query.stdout.count <= 1 << 20 else { return false }
                let lines = String(decoding: query.stdout, as: UTF8.self).split(whereSeparator: \.isNewline)
                let entries = lines.lazy.map { $0.split(maxSplits: 2, whereSeparator: \.isWhitespace) }
                guard let fields = entries.first(where: {
                    $0.count >= 2 && $0[0].caseInsensitiveCompare(name) == .orderedSame
                }) else { return false }
                if fields[1] == "REG_DWORD" {
                    guard fields.count == 3 else { return false }
                    let text = fields[2].trimmingCharacters(in: .whitespaces)
                    let value = text.lowercased().hasPrefix("0x") ? UInt32(text.dropFirst(2), radix: 16) : UInt32(text)
                    guard let value else { return false }
                    if value == 1 { return true }
                }
            } else {
                let diagnostic = String(decoding: query.stdout + query.stderr, as: UTF8.self).lowercased()
                guard query.exitCode == 1, diagnostic.contains("unable to find the specified registry key") ||
                    diagnostic.contains("unable to find the specified registry value") else { return false }
            }
            let result = try await runner.run(binary, arguments: [Self.registryEditor, "add", key, "/v", name, "/t", "REG_DWORD", "/d", "1", "/f"],
                environment: environment, currentDirectory: nil, timeout: .seconds(10), timeoutWait: timeoutWait)
            try Task.checkCancellation()
            return result.exitCode == 0
        } catch {
            if Task.isCancelled || error is CancellationError || (error as? LauncherError) == .cancelled { throw LauncherError.cancelled }
            return false
        }
    }

    private func run(_ binary: URL, _ arguments: [String], _ environment: [String: String], allowMissingValue: Bool = false) async throws {
        let result = try await runner.run(binary, arguments: arguments, environment: environment,
            currentDirectory: nil, timeout: registryWaitTimeout, timeoutWait: timeoutWait)
        guard !Task.isCancelled else { throw LauncherError.cancelled }
        if result.exitCode == 0 { return }
        // Wine reg.exe reports an absent value as exit 1. Force the C locale so
        // missing-value diagnostics are stable; access and other failures throw.
        let diagnostic = String(decoding: result.stdout + result.stderr, as: UTF8.self).lowercased()
        if allowMissingValue && result.exitCode == 1 &&
            (diagnostic.contains("unable to find the specified registry value") || diagnostic.contains("the system was unable to find the specified registry key or value")) { return }
        throw LauncherError.processFailed(executable: binary.path, exitCode: result.exitCode,
            stderrTail: String(decoding: result.stderr.suffix(4096), as: UTF8.self))
    }

    private func fingerprint(_ fs: ContainedFileSystem, at path: SafeRelativePath) throws -> (size: Int64, digest: Digest) {
        guard let size = try fs.size(at: path) else { throw LauncherError.io("Launch preparation file is missing") }
        var hash = StreamingHasher(.sha256), count: Int64 = 0
        try fs.readFile(at: path) { bytes in count += Int64(bytes.count); hash.update(bytes) }
        guard count == size else { throw LauncherError.io("Launch preparation source changed") }
        return (size, hash.finalize())
    }

    private func copyVerified(_ source: ContainedFileSystem, at input: SafeRelativePath, into fs: ContainedFileSystem, at output: SafeRelativePath) throws {
        let expected = try fingerprint(source, at: input)
        try copyVerified(into: fs, at: output, expected: expected, replacing: true) { temporary in
            _ = try source.copyRegularFile(at: input, to: temporary, in: fs, maxBytes: expected.size)
        }
    }

    private func copyVerified(into fs: ContainedFileSystem, at output: SafeRelativePath, expected: (size: Int64, digest: Digest),
        replacing: Bool, stage: (SafeRelativePath) throws -> Void) throws {
        let parent = output.components.dropLast().joined(separator: "/")
        let temporary = try SafeRelativePath("\(parent)/.macgacha-prepare-\(UUID().uuidString)")
        defer { try? fs.removeFile(at: temporary) }
        try stage(temporary)
        let actual = try fingerprint(fs, at: temporary)
        guard actual.size == expected.size, actual.digest == expected.digest else { throw LauncherError.io("Launch preparation copy mismatch") }
        try fs.fullSync(at: temporary)
        if replacing {
            try fs.rename(from: temporary, to: output)
        } else {
            try fs.moveItem(at: temporary, to: output)
        }
        let published = try fingerprint(fs, at: output)
        guard published.size == expected.size, published.digest == expected.digest else { throw LauncherError.io("Launch preparation publication mismatch") }
    }
}
