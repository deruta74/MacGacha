// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore

extension GameDataTransfer {
    package static let markerName = ".macgacha-game-data.json"
    private static let backupDirectory = ".macgacha-game-data-backup"
    private static let registryLimit = 64 << 20
    private static let sourceValueLimit = 1 << 20
    private static let sourceLimit = 16

    static func readCurrentRegistry(in prefix: ContainedFileSystem) throws -> (bytes: Data, values: [String: [WineRegistryValue]]) {
        let bytes = try prefix.readFile(at: SafeRelativePath("user.reg"), maxBytes: registryLimit)
        // Even values above the source limit must occupy their names in the current prefix.
        return (bytes, try parseRegistry(bytes, valueLimit: registryLimit))
    }

    static func readSources(in prefixes: ContainedFileSystem, currentPrefix: String, gameID: String) throws -> [GameDataSource] {
        struct Candidate {
            let name: String
            let registry: SafeRelativePath
            let modified: Date
        }
        let candidates = try prefixes.contentsOfRootDirectory().compactMap { path -> Candidate? in
            try Task.checkCancellation()
            let name = path.description
            guard name != currentPrefix, isSourcePrefixName(name, gameID: gameID),
                  try prefixes.itemType(at: path, allowingLeafSymlink: true) == .directory else { return nil }
            let registry = try SafeRelativePath("\(path)/user.reg")
            guard let modified = try prefixes.modificationDate(at: registry),
                  let size = try prefixes.size(at: registry), size <= registryLimit else { return nil }
            return Candidate(name: name, registry: registry, modified: modified)
        }.sorted {
            $0.modified == $1.modified ? $0.name < $1.name : $0.modified > $1.modified
        }
        return try candidates.prefix(sourceLimit).map { source in
            try Task.checkCancellation()
            let bytes = try prefixes.readFile(at: source.registry, maxBytes: registryLimit)
            let values = try parseRegistry(bytes, valueLimit: sourceValueLimit)
            return GameDataSource(name: source.name, modified: source.modified, values: values)
        }
    }

    private static func parseRegistry(_ bytes: Data, valueLimit: Int) throws -> [String: [WineRegistryValue]] {
        guard let text = String(data: bytes, encoding: .utf8) else { throw LauncherError.io("Cannot decode Wine registry") }
        let values = try WineRegistryText.parse(text, maxValueBytes: valueLimit)
        try Task.checkCancellation()
        return values
    }

    static func plan(current: [String: [WineRegistryValue]], sources: [GameDataSource], request: GameDataTransferRequest) throws -> GameDataPlan {
        guard let directory = request.albumDataDirectory else {
            return plan(current: current, sources: sources, product: request.product, albumPhotoExists: nil)
        }
        let album = try SafeRelativePath(directory)
        let install = try ContainedFileSystem(root: request.installRoot).pinRoot()
        return plan(current: current, sources: sources, product: request.product, albumPhotoExists: { account, id in
            guard !Task.isCancelled, isDecimal(account), isDecimal(id),
                  let photo = try? SafeRelativePath("\(album)/\(account)/\(id).tn") else { return false }
            return (try? install.itemType(at: photo)) == .regularFile
        })
    }

    private static func isDecimal(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.allSatisfy { (0x30...0x39).contains($0) }
    }

    enum MarkerOutcome: String, Encodable { case done, noSource }

    static func writeMarker(_ outcome: MarkerOutcome, sources: [String], date: Date, in prefix: ContainedFileSystem) async throws {
        struct Marker: Encodable {
            let revision = 1
            let outcome: MarkerOutcome
            let sources: [String]
            let date: Date
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let marker = try SafeRelativePath(markerName)
        let bytes = try encoder.encode(Marker(outcome: outcome, sources: sources, date: date))
        do {
            try prefix.writeAtomically(bytes, to: marker)
        } catch {
            // Publication can fail after rename, so remove the uncertain receipt before retry.
            try? await BlockingIO.finish { try prefix.removeFile(at: marker) }
            throw error
        }
    }

    static func backUp(_ bytes: Data, date: Date, in prefix: ContainedFileSystem) throws {
        let directory = try SafeRelativePath(backupDirectory)
        let format = Date.ISO8601FormatStyle(dateSeparator: .omitted, timeSeparator: .omitted, includingFractionalSeconds: true)
        // Consecutive attempts can share a clock tick. Never overwrite an earlier snapshot.
        for offset in 0..<16 {
            let timestamp = format.format(date.addingTimeInterval(Double(offset) / 1_000))
            let backup = try SafeRelativePath("\(directory)/user-\(timestamp).reg")
            guard try prefix.itemType(at: backup, allowingLeafSymlink: true) == nil else { continue }
            try prefix.writeAtomically(bytes, to: backup)
            let older = try prefix.contentsOfDirectory(at: directory).filter { path in
                guard path != backup,
                      path.components.last?.wholeMatch(of: /user-[0-9]{8}T[0-9]{6}(\.[0-9]+)?Z\.reg/) != nil else { return false }
                return try prefix.itemType(at: path, allowingLeafSymlink: true) == .regularFile
            }.sorted { $0.description > $1.description }
            for expired in older.dropFirst(2) {
                try prefix.removeFile(at: expired)
            }
            return
        }
        throw LauncherError.io("Cannot allocate game data backup")
    }
}
