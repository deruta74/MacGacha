// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore

public struct InstallationCandidate: Sendable, Equatable {
    public let gameID: String
    public let folder: URL
    public let source: InstallationSource
    public let version: String?

    public init(gameID: String, folder: URL, source: InstallationSource, version: String?) {
        self.gameID = gameID; self.folder = folder; self.source = source; self.version = version
    }
}

public enum InstallationSource: String, Sendable {
    case crossOver, whisky, yaagl, folder
}

public struct InstallationScanResult: Sendable, Equatable {
    public let candidates: [InstallationCandidate]
    public let truncated: Bool

    public init(candidates: [InstallationCandidate], truncated: Bool) {
        self.candidates = candidates; self.truncated = truncated
    }
}

/// An explicit read-only scan. No launcher settings, network, or install records are changed.
public struct InstallationScanner: Sendable {
    public struct ScanRoot: Sendable {
        fileprivate enum Layout: Sendable { case directory, bottles, applicationSupport }
        public let url: URL
        public let source: InstallationSource
        fileprivate let layout: Layout

        public init(url: URL, source: InstallationSource) {
            self.init(url: url, source: source, layout: .directory)
        }

        fileprivate init(url: URL, source: InstallationSource, layout: Layout) {
            self.url = url; self.source = source; self.layout = layout
        }
    }

    public struct Limits: Sendable {
        fileprivate let maximumEntries: Int
        fileprivate let maximumDepth: Int
        fileprivate let timeout: Duration

        public init(maximumEntries: Int = 200_000, maximumDepth: Int = 8, timeout: Duration = .seconds(10)) {
            self.maximumEntries = min(200_000, max(0, maximumEntries))
            self.maximumDepth = min(8, max(0, maximumDepth))
            self.timeout = min(.seconds(10), max(.zero, timeout))
        }
    }

    private let roots: [ScanRoot]
    private let recordedInstallURLs: [URL]
    private let limits: Limits
    private let now: @Sendable () -> ContinuousClock.Instant
    private let log: EventLog?

    public init(roots: [ScanRoot], recordedInstallURLs: [URL] = [], limits: Limits = Limits(),
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }, log: EventLog? = nil) {
        self.roots = roots; self.recordedInstallURLs = recordedInstallURLs; self.limits = limits
        self.now = now; self.log = log
    }

    /// Constructs search descriptors only. Wildcards are expanded on BlockingIO
    /// by the scan, under the same entry and deadline budgets as game discovery.
    public static func defaultRoots(home: URL, volumes: [URL]) -> [ScanRoot] {
        let support = home.appendingPathComponent("Library/Application Support", isDirectory: true)
        return [
            ScanRoot(url: support.appendingPathComponent("CrossOver/Bottles", isDirectory: true),
                source: .crossOver, layout: .bottles),
            ScanRoot(url: home.appendingPathComponent("Library/Containers/com.isaacmarovitz.Whisky/Bottles", isDirectory: true),
                source: .whisky, layout: .bottles),
            // Yaagl's build-app.js uses Application Support/<distribution name>.
            // Match that prefix, including regional/legacy variants, not custom paths saved in launcher settings.
            ScanRoot(url: support, source: .yaagl, layout: .applicationSupport),
            ScanRoot(url: home.appendingPathComponent("Games", isDirectory: true), source: .folder)
        ] + volumes.map { ScanRoot(url: $0.appendingPathComponent("Games", isDirectory: true), source: .folder) }
    }

    public func scan() async throws -> InstallationScanResult {
        try await BlockingIO.run {
            var walk = Walk(limits: limits, now: now, deadline: now().advanced(by: limits.timeout))
            do {
                try walk.exclude(recordedInstallURLs)
                for root in roots { try walk.scan(root) }
                try walk.checkTime()
            } catch is ScanLimitReached {
                walk.truncated = true
            } catch LauncherError.cancelled {
                throw CancellationError()
            }
            try Task.checkCancellation()
            let candidates = walk.candidates.sorted {
                if $0.gameID != $1.gameID { return $0.gameID < $1.gameID }
                return $0.folder.path < $1.folder.path
            }
            try Task.checkCancellation()
            log?.post(.info, "discovery", "Installation scan finished", metadata: [
                "roots": String(walk.scannedRoots), "candidates": String(candidates.count), "truncated": String(walk.truncated)
            ])
            return InstallationScanResult(candidates: candidates, truncated: walk.truncated)
        }
    }
}

private extension InstallationScanner {
    struct ScanLimitReached: Error {}

    struct Walk {
        private static let editions = Dictionary(grouping: GameDefinition.all) { $0.executableName.lowercased() }
        private static let driveC = try! SafeRelativePath("drive_c")

        let limits: Limits
        let now: @Sendable () -> ContinuousClock.Instant
        let deadline: ContinuousClock.Instant
        var remainingEntries: Int
        var candidates: [InstallationCandidate] = []
        var scannedRoots = 0
        var truncated = false
        private var recordedPaths: Set<String> = []
        private var recordedIdentities: Set<FileSystemIdentity> = []
        private var matchedPaths: Set<String> = []
        private var matchedIdentities: Set<FileSystemIdentity> = []

        init(limits: Limits, now: @escaping @Sendable () -> ContinuousClock.Instant, deadline: ContinuousClock.Instant) {
            self.limits = limits; self.now = now; self.deadline = deadline
            remainingEntries = limits.maximumEntries
        }

        mutating func exclude(_ urls: [URL]) throws {
            for url in urls where url.isFileURL {
                try checkTime()
                // Resolve saved aliases for comparison only, never as a search root.
                let canonical = url.standardizedFileURL.resolvingSymlinksInPath()
                recordedPaths.insert(canonical.path)
                if let identity = try Self.ifAvailable({ try ContainedFileSystem(root: canonical).rootIdentity() }) {
                    recordedIdentities.insert(identity)
                }
            }
        }

        mutating func scan(_ root: ScanRoot) throws {
            try checkTime()
            guard root.url.isFileURL, let fs = try Self.ifAvailable({ try Self.openRoot(root.url) }) ?? nil else { return }
            switch root.layout {
            case .directory:
                try scanDirectory(fs, folder: root.url, source: root.source, depth: 0)
            case .bottles, .applicationSupport:
                try Self.ifAvailable {
                    try fs.visitRootEntries { name, isDirectory in
                        try consumeEntry()
                        guard isDirectory, let name else { return }
                        let folder = root.url.appendingPathComponent(name.description, isDirectory: true)
                        if root.layout == .applicationSupport, !name.description.lowercased().hasPrefix("yaagl") { return }
                        guard let child = try Self.ifAvailable({ try fs.pinDirectoryIfPresent(at: name) }) ?? nil else { return }
                        switch root.layout {
                        case .bottles:
                            guard let drive = try Self.ifAvailable({ try child.pinDirectoryIfPresent(at: Self.driveC) }) ?? nil else { return }
                            try scanDirectory(drive, folder: folder.appendingPathComponent("drive_c", isDirectory: true),
                                source: root.source, depth: 0)
                        case .applicationSupport:
                            try scanDirectory(child, folder: folder, source: root.source, depth: 0)
                        case .directory: break
                        }
                    }
                }
            }
        }

        private mutating func scanDirectory(_ fs: ContainedFileSystem, folder: URL, source: InstallationSource, depth: Int) throws {
            try checkTime()
            if depth == 0 { scannedRoots += 1 }
            try Self.ifAvailable {
                try fs.visitRootEntries { name, isDirectory in
                    try consumeEntry()
                    guard let name else { return }
                    if isDirectory {
                        guard depth < limits.maximumDepth else { truncated = true; return }
                        if let child = try Self.ifAvailable({ try fs.pinDirectoryIfPresent(at: name) }) ?? nil {
                            try scanDirectory(child, folder: folder.appendingPathComponent(name.description, isDirectory: true),
                                source: source, depth: depth + 1)
                        }
                    } else if let editions = Self.editions[name.description.lowercased()] {
                        try checkMatch(editions, in: fs, folder: folder, source: source)
                    }
                }
            }
        }

        private mutating func checkMatch(_ editions: [GameDefinition], in fs: ContainedFileSystem,
            folder: URL, source: InstallationSource) throws {
            let key = folder.path
            guard !recordedPaths.contains(key), !matchedPaths.contains(key) else { return }
            let identity = try Self.ifAvailable { try fs.rootIdentity() }
            if let identity, recordedIdentities.contains(identity) || matchedIdentities.contains(identity) { return }
            guard let evidence = try Self.ifAvailable({ try AdoptEditionValidator.readEvidence(in: fs) }) else { return }
            for edition in editions {
                try checkTime()
                guard try Self.ifAvailable({ try AdoptEditionValidator.validate(edition, in: fs, evidence: evidence) }) != nil else { continue }
                candidates.append(.init(gameID: edition.id, folder: folder, source: source, version: evidence.version))
                matchedPaths.insert(key)
                if let identity { matchedIdentities.insert(identity) }
            }
        }

        func checkTime() throws {
            try Task.checkCancellation()
            guard now() < deadline else { throw ScanLimitReached() }
        }

        private mutating func consumeEntry() throws {
            try checkTime()
            guard remainingEntries > 0 else { throw ScanLimitReached() }
            remainingEntries -= 1
        }

        private static func openRoot(_ url: URL) throws -> ContainedFileSystem? {
            // A normal ContainedFileSystem root trusts ancestors. Discovery must
            // reject links in those components too, so pin it relative to "/".
            let fs = try ContainedFileSystem(root: URL(filePath: "/"))
            let components = url.pathComponents
            guard components.first == "/" else { return nil }
            if components.count == 1 { return try fs.pinRootIfPresent() }
            // URL.standardizedFileURL may rewrite /private/var to the /var
            // symlink on macOS. Use the original components for the no-link walk.
            return try fs.pinDirectoryIfPresent(at: SafeRelativePath(components.dropFirst().joined(separator: "/")))
        }

        @discardableResult
        private static func ifAvailable<T>(_ body: () throws -> T) throws -> T? {
            do { return try body() }
            catch LauncherError.cancelled { throw CancellationError() }
            catch is LauncherError { return nil } // Missing, unreadable, or refused installation data.
        }
    }
}
