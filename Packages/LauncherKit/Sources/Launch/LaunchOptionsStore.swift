// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore

/// Synchronous filesystem access. Call from BlockingIO in async code.
public struct LaunchOptionsStore: Sendable {
    private static let maximumBytes = 64 << 10
    private let paths: AppPaths
    private let beforeRead: @Sendable () -> Void

    public init(paths: AppPaths) { self.init(paths: paths, beforeRead: {}) }

    init(paths: AppPaths, beforeRead: @escaping @Sendable () -> Void) {
        self.paths = paths
        self.beforeRead = beforeRead
    }

    public func load(_ game: String) throws -> LaunchOptions {
        let path = try relativePath(for: game)
        let fs = try ContainedFileSystem(root: paths.root)
        guard try fs.itemType(at: path) != nil else { return LaunchOptions() }
        beforeRead()
        return try JSONDecoder().decode(LaunchOptions.self, from: fs.readFile(at: path, maxBytes: Self.maximumBytes))
    }

    public func save(_ options: LaunchOptions, for game: String) throws {
        let path = try relativePath(for: game)
        if let problem = LaunchOptions.validateArguments(options.arguments) ?? LaunchOptions.validateVariables(options.variables) {
            throw problem
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(options)
        guard data.count <= Self.maximumBytes else { throw LaunchOptionProblem.tooMany }
        let fs = try ContainedFileSystem(root: paths.root)
        try fs.createRootDurably()
        try fs.createDirectoryDurably(at: SafeRelativePath("LaunchOptions"))
        try fs.writeLaunchAtomically(data, to: path)
    }

    private func relativePath(for game: String) throws -> SafeRelativePath {
        guard GameDefinition.find(game) != nil else { throw LauncherError.io("Unknown launch game") }
        return try SafeRelativePath("LaunchOptions/\(game).json")
    }
}
