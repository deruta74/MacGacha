// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore
import DownloadEngine
import Sophon

struct PreDownloadCategory: Codable, Sendable, Hashable {
    let id: String
    let matchingField: String
    let containers: [String]
    // Older chunk plans recorded the union of all owners, or no provenance.
    var localSourceVoices: [String]? = nil
    // Each reused source path needs at least one of its voice owners.
    var localSourceOwnerGroups: [[String]]? = nil

    static func canonicalGroups(_ groups: [[String]]) -> [[String]] {
        Set(groups.map { Set($0).sorted() }).sorted { $0.lexicographicallyPrecedes($1) }
    }

    /// Called only after voice removal. Return whether every required source survives.
    mutating func retainSourceOwners(in voices: Set<String>) -> Bool {
        if let groups = localSourceOwnerGroups {
            let surviving = groups.map { $0.filter(voices.contains) }
            localSourceOwnerGroups = Self.canonicalGroups(surviving.filter { !$0.isEmpty })
            return !surviving.contains(where: \.isEmpty)
        }
        guard let legacy = localSourceVoices else { return false }
        localSourceVoices = legacy.filter(voices.contains)
        return localSourceVoices == legacy
    }
}
struct PreDownloadContainer: Codable, Sendable, Hashable {
    let rawID: String
    let object: ChunkObject
}

/// Immutable transfer descriptors. No game-file recipes or installed-build state.
struct PreDownloadPlan: Codable, Sendable, Equatable {
    static let maximumChunks = 200_000
    let edition: String
    let region: Region
    let installation: FileSystemIdentity
    let sourceTag: String
    let targetTag: String
    let buildID: String
    enum Kind: String, Codable { case patch, chunks }
    // Omitting the discriminator on patch plans preserves their canonical digest and restart ID.
    private let deliveryKind: Kind?
    var kind: Kind { deliveryKind ?? .patch }
    let patchID: String?
    let categories: [PreDownloadCategory]
    let voices: [String]
    let containers: [String: PreDownloadContainer]

    init(edition: String, region: Region, installation: FileSystemIdentity, sourceTag: String, targetTag: String,
        buildID: String, patchID: String?, kind: Kind = .patch, categories: [PreDownloadCategory], voices: Set<String>, containers: [String: PreDownloadContainer]) throws {
        self.deliveryKind = kind == .patch ? nil : kind
        self.edition = edition; self.region = region; self.installation = installation
        self.sourceTag = sourceTag; self.targetTag = targetTag; self.buildID = buildID; self.patchID = patchID
        self.categories = categories.map {
            PreDownloadCategory(id: $0.id, matchingField: $0.matchingField, containers: $0.containers.sorted(),
                localSourceVoices: $0.localSourceVoices?.sorted(),
                localSourceOwnerGroups: $0.localSourceOwnerGroups.map(PreDownloadCategory.canonicalGroups))
        }.sorted { $0.id < $1.id }
        self.voices = voices.sorted(); self.containers = containers
        try validate()
    }
    var digest: Digest { get throws {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        var hash = StreamingHasher(.sha256); hash.update(try encoder.encode(self)); return hash.finalize()
    } }
    var id: SafeIdentifier { get throws { try SafeIdentifier("predownload-" + digest.hex) } }
    var bytes: Int64 { get throws { try containers.values.reduce(0) { try SpaceBudget.adding($0, $1.object.transferSize) } } }

    func sharesPayloadScope(with other: Self) -> Bool {
        edition == other.edition && sourceTag == other.sourceTag && kind == other.kind
    }

    func sameCampaign(as other: Self) -> Bool {
        sharesPayloadScope(with: other) && targetTag == other.targetTag
    }

    func validate() throws {
        guard GameDefinition.find(edition)?.region == region,
            (kind == .patch) == (patchID != nil),
            [sourceTag, targetTag, buildID, patchID].compactMap({ $0 }).allSatisfy({ !$0.isEmpty && $0.utf8.count <= 256 && !$0.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) }),
            sourceTag != targetTag, categories.count <= 256, voices.count <= 32,
            voices == voices.sorted(), Set(voices).count == voices.count,
            categories.map(\.id) == categories.map(\.id).sorted(), Set(categories.map(\.id)).count == categories.count,
            containers.count <= (kind == .chunks ? Self.maximumChunks : InstallPlan.maximumObjects) else { throw LauncherError.io("invalid pre-download plan") }
        var referenced = Set<String>()
        for category in categories {
            guard !category.id.isEmpty, category.id.utf8.count <= 256, !category.matchingField.isEmpty,
                category.matchingField.utf8.count <= 256, category.containers == category.containers.sorted(),
                Set(category.containers).count == category.containers.count else { throw LauncherError.io("invalid pre-download category") }
            if let sources = category.localSourceVoices {
                guard kind == .chunks, sources.count <= 32, sources == sources.sorted(),
                    Set(sources).isSubset(of: voices) else { throw LauncherError.io("invalid pre-download voice sources") }
            }
            if let groups = category.localSourceOwnerGroups {
                guard kind == .chunks, category.localSourceVoices == nil,
                    groups.allSatisfy({ !$0.isEmpty && $0.count <= voices.count && Set($0).isSubset(of: voices) }),
                    groups == PreDownloadCategory.canonicalGroups(groups) else { throw LauncherError.io("invalid pre-download source owners") }
            }
            referenced.formUnion(category.containers)
        }
        guard referenced == Set(containers.keys) else { throw LauncherError.io("orphan pre-download container") }
        for (id, container) in containers {
            let object = container.object
            guard id == object.id, !id.isEmpty, id.utf8.count <= ChunkObject.maximumIDBytes,
                object.transferSize > 0, object.decodedSize > 0, object.decodedDigest.algorithm == .md5,
                !object.urls.isEmpty, object.urls.count <= InstallPlan.maximumURLsPerObject,
                object.urls.allSatisfy({ DeliveryHostPolicy.allows($0, region: region) }) else {
                throw LauncherError.io("invalid pre-download object")
            }
            switch kind {
            case .patch:
                let name = try SafeRelativePath(container.rawID)
                guard name.components.count == 1, container.rawID.utf8.count <= ChunkObject.maximumIDBytes,
                    id == SophonPlanner.patchContainerIdentity(id: container.rawID, digest: object.decodedDigest),
                    object.codec == .identity, object.transferSize == object.decodedSize,
                    object.transferDigest == object.decodedDigest else { throw LauncherError.io("invalid pre-download container") }
            case .chunks:
                guard id == container.rawID, object.codec == .zstd,
                    object.transferDigest.map({ $0.algorithm == .md5 }) ?? true else { throw LauncherError.io("invalid pre-download chunk") }
            }
        }
        _ = try bytes
    }
}

struct PreDownloadState: Codable, Sendable, Equatable {
    let plan: PreDownloadPlan
    let planDigest: Digest
    var verified: Set<String> = []
    var completed = false
    var withdrawn = false
    init(plan: PreDownloadPlan) throws { self.plan = plan; planDigest = try plan.digest }
    private enum CodingKeys: String, CodingKey { case plan, planDigest, verified, completed, withdrawn }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        plan = try fields.decode(PreDownloadPlan.self, forKey: .plan)
        planDigest = try fields.decode(Digest.self, forKey: .planDigest)
        completed = try fields.decode(Bool.self, forKey: .completed)
        withdrawn = try fields.decode(Bool.self, forKey: .withdrawn)
        // For chunks, the synced payload names are authoritative, including
        // when reading an older state that also listed object IDs.
        if plan.kind == .patch { verified = try fields.decode(Set<String>.self, forKey: .verified) }
    }

    func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(plan, forKey: .plan)
        try fields.encode(planDigest, forKey: .planDigest)
        try fields.encode(completed, forKey: .completed)
        try fields.encode(withdrawn, forKey: .withdrawn)
        if plan.kind == .patch { try fields.encode(verified, forKey: .verified) }
    }

    func validate(checkReceipts: Bool = true) throws {
        try plan.validate()
        guard planDigest == (try plan.digest) else { throw LauncherError.journalCorrupt("invalid pre-download digest") }
        if checkReceipts {
            guard verified.allSatisfy({ plan.containers[$0] != nil }),
                !completed || verified.count == plan.containers.count else { throw LauncherError.journalCorrupt("invalid pre-download receipts") }
        }
    }
}
