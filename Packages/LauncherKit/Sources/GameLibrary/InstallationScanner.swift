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
        fileprivate enum Step: Sendable {
            case named(String), bottle, yaagl

            func matches(_ name: String) -> Bool {
                switch self {
                case .named(let expected): name.lowercased() == expected.lowercased()
                case .bottle: true
                case .yaagl: name.lowercased().hasPrefix("yaagl")
                }
            }
        }

        public let url: URL
        public let source: InstallationSource
        fileprivate let base: URL
        fileprivate let steps: [Step]
        fileprivate let isRequired: Bool

        public init(url: URL, source: InstallationSource) {
            self.url = url; self.source = source; base = url; steps = []; isRequired = false
        }

        /// Report an inaccessible user selection instead of treating it like an absent default location.
        public init(selectedFolder: URL) {
            url = selectedFolder; source = .folder; base = selectedFolder; steps = []; isRequired = true
        }

        fileprivate init(base: URL, path: String, source: InstallationSource, children: [Step] = []) {
            self.url = base.appendingPathComponent(path, isDirectory: true)
            self.source = source; self.base = base; isRequired = false
            steps = path.split(separator: "/").map { .named(String($0)) } + children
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
        let bottles: [ScanRoot.Step] = [.bottle, .named("drive_c")]
        return [
            ScanRoot(base: home, path: "Library/Application Support/CrossOver/Bottles",
                source: .crossOver, children: bottles),
            ScanRoot(base: home, path: "Library/Containers/com.isaacmarovitz.Whisky/Bottles",
                source: .whisky, children: bottles),
            // Yaagl's build-app.js uses Application Support/<distribution name>.
            ScanRoot(base: home, path: "Library/Application Support", source: .yaagl, children: [.yaagl]),
            ScanRoot(base: home, path: "Games", source: .folder)
        ] + volumes.map { ScanRoot(base: $0, path: "Games", source: .folder) }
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
                recordedPaths.insert(url.standardizedFileURL.path)
                if let fs = try Self.ifAvailable({ try Self.openRoot(url) }) ?? nil,
                    let identity = try Self.ifAvailable({ try fs.rootIdentity() }) {
                    recordedIdentities.insert(identity)
                }
            }
        }

        mutating func scan(_ root: ScanRoot) throws {
            try checkTime()
            guard let fs = try Self.ifAvailable(required: root.isRequired, {
                guard root.base.isFileURL, let fs = try Self.openRoot(root.base) else {
                    throw LauncherError.io("Search folder unavailable")
                }
                return fs
            }) else { return }
            if root.isRequired {
                try scanDirectory(fs, folder: root.base, source: root.source, depth: 0, required: true)
            } else {
                try resolve(root.steps[...], in: fs, folder: root.base, source: root.source)
            }
        }

        /// Only the standard layout under the supplied base is case-insensitive.
        /// Custom roots and the ancestors of the base are always opened exactly as supplied.
        private mutating func resolve(_ steps: ArraySlice<ScanRoot.Step>, in fs: ContainedFileSystem,
            folder: URL, source: InstallationSource) throws {
            guard let step = steps.first else {
                try scanDirectory(fs, folder: folder, source: source, depth: 0)
                return
            }
            try Self.ifAvailable {
                if case .named(let component) = step, try !fs.needsCaseInsensitiveLookup() {
                    let name = try SafeRelativePath(component)
                    guard let child = try fs.pinDirectoryIfPresent(at: name) else { return }
                    try resolve(steps.dropFirst(), in: child, folder: folder.appendingPathComponent(component, isDirectory: true),
                        source: source)
                    return
                }
                try fs.visitRootEntries { name, isDirectory in
                    try consumeEntry()
                    guard isDirectory, let name, step.matches(name.description),
                        let child = try Self.ifAvailable({ try fs.pinDirectoryIfPresent(at: name) }) ?? nil else { return }
                    try resolve(steps.dropFirst(), in: child, folder: folder.appendingPathComponent(name.description, isDirectory: true),
                        source: source)
                }
            }
        }

        private mutating func scanDirectory(_ fs: ContainedFileSystem, folder: URL, source: InstallationSource,
            depth: Int, required: Bool = false) throws {
            try checkTime()
            if depth == 0 { scannedRoots += 1 }
            try Self.ifAvailable(required: required) {
                // Finish the directory's evidence before descending into potentially large game data.
                var files = AdoptEditionValidator.FileNames()
                var children: [SafeRelativePath] = []
                try fs.visitRootEntries { name, isDirectory in
                    try consumeEntry()
                    guard let name else { return }
                    files.observe(name)
                    if isDirectory {
                        guard depth < limits.maximumDepth else { truncated = true; return }
                        children.append(name)
                    }
                }
                if let matches = files.candidates {
                    try checkMatch(matches, files: files, in: fs, folder: folder, source: source)
                }
                for name in children {
                    try checkTime()
                    if let child = try Self.ifAvailable({ try fs.pinDirectoryIfPresent(at: name) }) ?? nil {
                        try scanDirectory(child, folder: folder.appendingPathComponent(name.description, isDirectory: true),
                            source: source, depth: depth + 1)
                    }
                }
            }
        }

        private mutating func checkMatch(_ editions: [GameDefinition], files: AdoptEditionValidator.FileNames,
            in fs: ContainedFileSystem, folder: URL, source: InstallationSource) throws {
            let key = folder.path
            guard !recordedPaths.contains(key), !matchedPaths.contains(key) else { return }
            let identity = try Self.ifAvailable { try fs.rootIdentity() }
            if let identity, recordedIdentities.contains(identity) || matchedIdentities.contains(identity) { return }
            guard let evidence = try Self.ifAvailable({ try AdoptEditionValidator.readEvidence(in: fs, files: files) }) else { return }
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
        private static func ifAvailable<T>(required: Bool = false, _ body: () throws -> T) throws -> T? {
            do { return try body() }
            catch LauncherError.cancelled { throw CancellationError() }
            catch is LauncherError where !required { return nil } // Missing, unreadable, or refused installation data.
        }
    }
}
