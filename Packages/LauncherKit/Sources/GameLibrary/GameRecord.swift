// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Darwin
import Foundation
import LauncherCore
import Sophon

public enum FolderOwnership: String, Codable, Sendable { case created, adopted }

public struct InstalledBuild: Codable, Sendable, Equatable {
    public let tag: String
    public let buildID: String
    public let categories: [BuildCategory]
    public let voices: Set<String>
    public init(tag: String, buildID: String, categories: [BuildCategory], voices: Set<String>) {
        self.tag = tag; self.buildID = buildID; self.categories = categories; self.voices = voices
    }
    private enum CodingKeys: String, CodingKey { case tag, buildID, categories, voices }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(tag: try c.decode(String.self, forKey: .tag), buildID: try c.decode(String.self, forKey: .buildID),
            categories: try c.decode([BuildCategory].self, forKey: .categories), voices: try c.decode(Set<String>.self, forKey: .voices))
        guard !tag.isEmpty, !buildID.isEmpty, voices.allSatisfy({ !$0.isEmpty }) else { throw LauncherError.io("invalid game record") }
    }
}

public struct PendingOperation: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable { case install, update, repair, adopt, voices }
    public let kind: Kind
    public let planID: SafeIdentifier
    public let planDigest: Digest
    public let target: InstalledBuild
    public init(kind: Kind, planID: SafeIdentifier, planDigest: Digest, target: InstalledBuild) {
        self.kind = kind; self.planID = planID; self.planDigest = planDigest; self.target = target
    }
    private enum CodingKeys: String, CodingKey { case kind, planID, planDigest, target }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(kind: try c.decode(Kind.self, forKey: .kind), planID: try c.decode(SafeIdentifier.self, forKey: .planID),
            planDigest: try c.decode(Digest.self, forKey: .planDigest), target: try c.decode(InstalledBuild.self, forKey: .target))
        guard planDigest.algorithm == .sha256 else { throw LauncherError.io("invalid game record") }
    }
}

public struct GameRecord: Codable, Sendable, Equatable {
    public var installPath: URL
    public var ownership: FolderOwnership
    public var executable: SafeRelativePath
    public var installed: InstalledBuild?
    public var pending: PendingOperation?
    /// Installed with the pending record and retained by its completion. A
    /// subsequent delivery replaces it, including a manual delivery's nil.
    public var deliveryQueueOwner: UUID?
    public var uninstalling: Bool
    /// Required identity of the directory claimed for this record.
    public var installIdentity: FileSystemIdentity
    public var uninstallFilesRemoved: Bool
    public var sandbox: SandboxInstallation?
    /// Configuration reserves this path even when the optional package is absent.
    public var sandboxListPath: SafeRelativePath?
    public init(installPath: URL, ownership: FolderOwnership, executable: SafeRelativePath,
        installed: InstalledBuild? = nil, pending: PendingOperation? = nil, deliveryQueueOwner: UUID? = nil, uninstalling: Bool = false, installIdentity: FileSystemIdentity, uninstallFilesRemoved: Bool = false, sandbox: SandboxInstallation? = nil, sandboxListPath: SafeRelativePath? = nil) {
        self.installPath = installPath; self.ownership = ownership; self.executable = executable
        self.installed = installed; self.pending = pending; self.deliveryQueueOwner = deliveryQueueOwner
        self.uninstalling = uninstalling
        self.installIdentity = installIdentity
        self.uninstallFilesRemoved = uninstallFilesRemoved
        self.sandbox = sandbox
        self.sandboxListPath = sandboxListPath
    }
    private enum CodingKeys: String, CodingKey { case installPath, ownership, executable, installed, pending, deliveryQueueOwner, uninstalling, installIdentity, uninstallFilesRemoved, sandbox, sandboxListPath }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let sandbox: SandboxInstallation?
        if c.contains(.sandbox), try !c.decodeNil(forKey: .sandbox) {
            let fields = try c.nestedContainer(keyedBy: SandboxInstallation.CodingKeys.self, forKey: .sandbox)
            let list = try fields.decode(SafeRelativePath.self, forKey: .listPath)
            sandbox = SandboxFiles.supportedList(list) == nil ? nil : try c.decode(SandboxInstallation.self, forKey: .sandbox)
        } else { sandbox = nil }
        self.init(installPath: try c.decode(URL.self, forKey: .installPath), ownership: try c.decode(FolderOwnership.self, forKey: .ownership),
            executable: try c.decode(SafeRelativePath.self, forKey: .executable), installed: try c.decodeIfPresent(InstalledBuild.self, forKey: .installed),
            pending: try c.decodeIfPresent(PendingOperation.self, forKey: .pending),
            deliveryQueueOwner: try c.decodeIfPresent(UUID.self, forKey: .deliveryQueueOwner), uninstalling: try c.decode(Bool.self, forKey: .uninstalling),
            installIdentity: try c.decode(FileSystemIdentity.self, forKey: .installIdentity),
            uninstallFilesRemoved: try c.decodeIfPresent(Bool.self, forKey: .uninstallFilesRemoved) ?? false,
            sandbox: sandbox,
            sandboxListPath: SandboxFiles.supportedList(try c.decodeIfPresent(SafeRelativePath.self, forKey: .sandboxListPath)))
        guard localFileURL(installPath) else { throw LauncherError.io("invalid game record") }
        guard !uninstallFilesRemoved || uninstalling else { throw LauncherError.io("invalid game record") }
    }
}

public enum GameAction: Sendable, Equatable { case install, adopt, update, repair, voices, resume, uninstall, preDownload, deletePreDownload }

public enum GameRecordRules {
    /// Cleanup shares installation admission's symlink, case and firmlink-aware
    /// overlap rules, without its restrictions on choosing a new game location.
    package static func requireStorageDisjoint(_ target: URL, records: [GameRecord]) throws {
        // Cleanup can unlink a regular file or a symlink leaf. Resolve only
        // its directory ancestors, then compare the leaf's filesystem identity.
        let parent = try resolvedURL(target.deletingLastPathComponent())
        let key = try locationKey(parent.appendingPathComponent(target.lastPathComponent))
        for record in records {
            guard try !overlaps(key, locationKey(resolvedURL(record.installPath))) else {
                throw LauncherError.busy("Storage target overlaps a game installation")
            }
        }
    }
    /// Pure transition policy. Paused records of other games do not establish a
    /// running operation; Task 18's library owns that independent concurrency lock.
    public static func check(_ action: GameAction, record: GameRecord?, others _: [GameRecord]) throws {
        if record?.uninstalling == true {
            guard action == .uninstall else { throw LauncherError.busy("finish uninstall first") }
            return
        }
        if record?.pending != nil, action != .deletePreDownload {
            guard action == .resume || action == .uninstall else {
                throw LauncherError.busy("finish or uninstall the paused operation first")
            }
            return
        }
        switch action {
        case .install, .adopt:
            guard record == nil else { throw LauncherError.io("game already has a record") }
        case .update, .repair, .voices, .preDownload, .deletePreDownload:
            guard record?.installed != nil else { throw LauncherError.io("game is not installed") }
        case .resume: throw LauncherError.io("no pending operation")
        case .uninstall:
            guard record != nil else { throw LauncherError.io("game is not installed") }
        }
    }

    /// File inspection is separate from the pure transition check, which has no
    /// target URL. Call this for fresh installs, never for adopt or uninstall.
    /// Reads just one non-dot directory entry; hidden files also make it nonempty.
    public static func checkInstallFolder(_ folder: URL) throws {
        try checkFolderURL(folder)
        guard !Task.isCancelled else { throw LauncherError.cancelled }
        var info = stat()
        guard lstat(folder.path, &info) == 0 else {
            switch errno {
            case ENOENT: return
            case ELOOP, ENOTDIR: throw LauncherError.unsafePath("install location")
            default: throw LauncherError.io("cannot inspect install folder")
            }
        }
        guard info.st_mode & S_IFMT == S_IFDIR else { throw LauncherError.unsafePath("install location") }
        guard let directory = opendir(folder.path) else {
            if errno == ELOOP || errno == ENOTDIR { throw LauncherError.unsafePath("install location") }
            throw LauncherError.io("cannot inspect install folder")
        }
        defer { closedir(directory) }
        while true {
            guard !Task.isCancelled else { throw LauncherError.cancelled }
            errno = 0
            guard let entry = readdir(directory) else {
                guard errno == 0 else { throw LauncherError.io("cannot inspect install folder") }
                return
            }
            let count = Int(entry.pointee.d_namlen)
            let dot = withUnsafeBytes(of: entry.pointee.d_name) { bytes in
                (count == 1 && bytes[0] == 46) || (count == 2 && bytes[0] == 46 && bytes[1] == 46)
            }
            if !dot { throw LauncherError.io("folder is not empty — use an existing installation instead") }
        }
    }

    // Keep synthetic homes scoped to one test and its operation tasks.
    @TaskLocal static var homeOverride: URL?

    /// Resolve links even when a games folder has not been created yet.
    /// Call on BlockingIO before probing the destination volume.
    public static func resolvedInstallLocation(_ folder: URL) throws -> URL {
        try checkFolderURL(folder)
        return try resolvedURL(folder)
    }

    /// Existing symlinks are resolved before component-wise, case-folded overlap
    /// checks. Home, filesystem and volume roots are anchors: their children may
    /// contain games. Reserved app data stays protected for both ownership modes.
    public static func checkLocation(_ folder: URL, others: [GameRecord], reserved: [URL], ownership: FolderOwnership = .created) throws {
        let resolved = try resolvedInstallLocation(folder)
        let key = try locationKey(resolved)
        let home = try resolvedURL(homeOverride ?? FileManager.default.homeDirectoryForCurrentUser)
        let homeKey = try locationKey(home)
        let volumesKey = try locationKey(resolvedURL(URL(fileURLWithPath: "/Volumes")))
        let anchors = [homeKey, try locationKey(resolvedURL(URL(fileURLWithPath: "/"))), volumesKey]
        let originalParent = try locationKey(resolvedURL(folder.deletingLastPathComponent()))
        guard try !reservedAnchor(resolved, key: key, anchors: anchors, volumes: volumesKey),
            !sameLocation(originalParent, volumesKey), !volumeRoot(folder) else {
            throw LauncherError.unsafePath("install location")
        }
        for record in others {
            guard !overlaps(key, try locationKey(resolvedURL(record.installPath))) else { throw LauncherError.unsafePath("install location") }
        }
        let applicationSupport = home.appendingPathComponent("Library/Application Support", isDirectory: true)
        // Other launchers keep existing games here. Adoption may select a child,
        // but never Application Support itself or a folder containing it.
        if ownership == .adopted {
            let supportKey = try locationKey(resolvedURL(applicationSupport))
            let libraryKey = try locationKey(resolvedURL(home.appendingPathComponent("Library")))
            guard !contains(key, supportKey), !sameLocation(key, libraryKey) else {
                throw LauncherError.unsafePath("install location")
            }
        }
        for protected in ownership == .created ? reserved + [applicationSupport] : reserved {
            let path = try resolvedURL(protected)
            let protectedKey = try locationKey(path)
            // A mounted app data directory still owns its entire subtree during adoption.
            if ownership == .created,
               try reservedAnchor(path, key: protectedKey, anchors: anchors, volumes: volumesKey) || volumeRoot(protected) {
                guard !sameLocation(key, protectedKey) else { throw LauncherError.unsafePath("install location") }
            } else {
                guard !overlaps(key, protectedKey) else { throw LauncherError.unsafePath("install location") }
            }
        }
    }

    private static func checkFolderURL(_ folder: URL) throws {
        guard localFileURL(folder) else { throw LauncherError.unsafePath("install location") }
        // Reject ambiguous caller paths rather than collapsing dot components
        // before the filesystem has resolved any symlinks.
        let hasDotComponent = folder.path.utf8.split(separator: 0x2f).contains {
            $0.elementsEqual([0x2e]) || $0.elementsEqual([0x2e, 0x2e])
        }
        guard !hasDotComponent else { throw LauncherError.unsafePath("install location") }
    }

    fileprivate static func resolvedURL(_ url: URL) throws -> URL {
        guard localFileURL(url) else { throw LauncherError.unsafePath("install location") }
        // Foundation can leave an entire path unresolved when its tail is
        // missing. Walk existing components so a missing install directory does
        // not hide a symlinked ancestor. Dot-dot is applied after link expansion.
        var pending = url.path.split(separator: "/").map(String.init).reversed().map { $0 }
        var resolved = URL(fileURLWithPath: "/", isDirectory: true)
        var steps = 0
        var links = 0
        while let part = pending.popLast() {
            guard !Task.isCancelled else { throw LauncherError.cancelled }
            steps += 1
            guard steps <= maximumResolutionSteps else { throw LauncherError.unsafePath("install location") }
            if part == "." { continue }
            if part == ".." { resolved.deleteLastPathComponent(); continue }
            let candidate = resolved.appendingPathComponent(part)
            var info = stat()
            if lstat(candidate.path, &info) != 0 {
                guard errno == ENOENT else { throw LauncherError.unsafePath("install location") }
                resolved = candidate
                continue
            }
            if info.st_mode & S_IFMT == S_IFLNK {
                links += 1
                guard links <= maximumSymlinks else { throw LauncherError.unsafePath("install location") }
                var buffer = [UInt8](repeating: 0, count: maximumLinkBytes)
                let count = buffer.withUnsafeMutableBytes { raw in
                    readlink(candidate.path, raw.baseAddress!.assumingMemoryBound(to: CChar.self), raw.count)
                }
                guard count > 0, count < buffer.count, let target = String(bytes: buffer.prefix(count), encoding: .utf8) else {
                    throw LauncherError.unsafePath("install location")
                }
                if target.hasPrefix("/") { resolved = URL(fileURLWithPath: "/", isDirectory: true) }
                pending.append(contentsOf: target.split(separator: "/").map(String.init).reversed())
            } else {
                guard info.st_mode & S_IFMT == S_IFDIR else { throw LauncherError.unsafePath("install location") }
                resolved = candidate
            }
        }
        return resolved
    }
    private static let maximumResolutionSteps = 4096
    private static let maximumSymlinks = 40
    private static let maximumLinkBytes = 4096
    fileprivate static func pathKey(_ url: URL) -> [String] {
        url.pathComponents.map { $0.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX")) }
    }
    private struct FileIdentity: Hashable {
        let device: dev_t
        let inode: ino_t
    }
    private struct LocationKey {
        let components: [String]
        let ancestors: [FileIdentity: ArraySlice<String>]
    }
    private static func locationKey(_ resolved: URL) throws -> LocationKey {
        let components = pathKey(resolved)
        var ancestors: [FileIdentity: ArraySlice<String>] = [:]
        var path = resolved
        // Firmlinks are not symlinks. Match existing ancestors by filesystem
        // identity, retaining folded suffixes even when the install tail is absent.
        for depth in stride(from: components.count, through: 1, by: -1) {
            guard !Task.isCancelled else { throw LauncherError.cancelled }
            var info = stat()
            if lstat(path.path, &info) == 0 {
                ancestors[FileIdentity(device: info.st_dev, inode: info.st_ino)] = components.dropFirst(depth)
            } else if errno != ENOENT {
                throw LauncherError.unsafePath("install location")
            }
            path.deleteLastPathComponent()
        }
        return LocationKey(components: components, ancestors: ancestors)
    }
    private static func sameLocation(_ a: LocationKey, _ b: LocationKey) -> Bool {
        a.components == b.components || a.ancestors.contains { identity, suffix in
            b.ancestors[identity].map { suffix.elementsEqual($0) } == true
        }
    }
    private static func overlaps(_ a: LocationKey, _ b: LocationKey) -> Bool {
        contains(a, b) || contains(b, a)
    }
    private static func contains(_ a: LocationKey, _ b: LocationKey) -> Bool {
        b.components.starts(with: a.components)
            || a.ancestors.contains { identity, suffix in
                b.ancestors[identity].map { $0.starts(with: suffix) } == true
            }
    }
    private static func reservedAnchor(_ url: URL, key: LocationKey, anchors: [LocationKey], volumes: LocationKey) throws -> Bool {
        if anchors.contains(where: { sameLocation(key, $0) }) || volumeRoot(url) { return true }
        // /Volumes children are anchors even when unmounted or reached through
        // an APFS firmlink whose URLResourceValues does not identify a volume.
        return sameLocation(try locationKey(url.deletingLastPathComponent()), volumes)
    }
    private static func volumeRoot(_ url: URL) -> Bool {
        let parts = pathKey(url)
        if parts.count == 3, parts[1] == "volumes" { return true }
        return (try? url.resourceValues(forKeys: [.isVolumeKey]).isVolume) == true
    }
}

private func localFileURL(_ url: URL) -> Bool {
    url.isFileURL && (url.host == nil || url.host == "" || url.host?.lowercased() == "localhost")
        && url.query == nil && url.fragment == nil && url.path.hasPrefix("/") && !url.path.utf8.contains(0)
}

public enum AdoptionHost: Sendable, Equatable {
    case crossOver, whisky, yaagl, otherApp

    /// Resolve existing ancestors on BlockingIO. Both Library data roots themselves
    /// are excluded. This display classification never grants filesystem access.
    public static func classify(_ folder: URL, home: URL) throws -> Self? {
        let path = try components(folder), base = try components(home)
        guard path.starts(with: base) else { return nil }
        return classify(relative: Array(path.dropFirst(base.count)))
    }

    private static func components(_ url: URL) throws -> [String] {
        // Strip the Data prefix before resolving links like /var, and again
        // afterwards in case a symlink points into the Data volume.
        func withoutDataPrefix(_ path: URL) -> URL {
            guard GameRecordRules.pathKey(path).starts(with: ["/", "system", "volumes", "data"]) else { return path }
            return path.pathComponents.dropFirst(4).reduce(URL(fileURLWithPath: "/", isDirectory: true)) {
                $0.appendingPathComponent($1, isDirectory: true)
            }
        }
        guard localFileURL(url) else { throw LauncherError.unsafePath("install location") }
        let resolved = try GameRecordRules.resolvedURL(withoutDataPrefix(url))
        return GameRecordRules.pathKey(withoutDataPrefix(resolved))
    }

    private static func classify(relative path: [String]) -> Self? {
        guard path.count >= 3, path[0] == "library" else { return nil }
        let app = path[2]
        // Only games below Bottles/<name>/ share the lifetime of a bottle.
        let insideBottle = path.count >= 6 && path[3] == "bottles"
        switch path[1] {
        case "application support":
            guard app != "macgacha" else { return nil }
            if insideBottle, app == "crossover" { return .crossOver }
            if path.count > 3, app.hasPrefix("yaagl") { return .yaagl }
            return .otherApp
        case "containers":
            return insideBottle && app == "com.isaacmarovitz.whisky" ? .whisky : .otherApp
        default: return nil
        }
    }
}
