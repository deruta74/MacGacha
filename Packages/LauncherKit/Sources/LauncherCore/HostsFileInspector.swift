// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Darwin
import Foundation

public struct HostsFileRedirects: Equatable, Sendable {
    public struct Entry: Equatable, Sendable {
        public let host: String
        public let address: String

        public init(host: String, address: String) {
            self.host = host
            self.address = address
        }
    }

    /// Launches list relevant names first. Each group is sorted by host and retains the first listed address.
    public let entries: [Entry]
    /// Number of distinct matching names, including any omitted from entries.
    public let totalCount: Int

    // Keep the scope of every match, including names beyond the presentation limit.
    private let scopes: Set<PublisherScope>

    package func hasMatch(for family: GameFamily) -> Bool {
        scopes.contains { $0.applies(to: family) }
    }

    public init(entries: [Entry], totalCount: Int) {
        self.init(entries: entries, totalCount: totalCount, scopes: Set(entries.compactMap { PublisherScope(host: $0.host) }))
    }

    fileprivate init(entries: [Entry], totalCount: Int, scopes: Set<PublisherScope>) {
        self.scopes = scopes
        self.entries = entries
        self.totalCount = totalCount
    }
}

public struct HostsFileInspector: Sendable {
    private static let maxBytes = 1 << 20
    private static let maxEntries = 64
    private static let maxAddressBytes = 64

    private let file: URL

    public init(file: URL = URL(filePath: "/private/etc/hosts")) {
        self.file = file
    }

    /// Returns nil if the file could not be inspected. A successful read can have no matches.
    public func inspect(prioritizing family: GameFamily? = nil) async -> HostsFileRedirects? {
        try? await BlockingIO.run {
            let directory = try ContainedFileSystem(root: file.deletingLastPathComponent())
            let data = try directory.readFile(at: SafeRelativePath(file.lastPathComponent), maxBytes: Self.maxBytes)
            return Self.inspect(contents: data, prioritizing: family)
        }
    }

    package static func inspect(contents: Data, prioritizing family: GameFamily? = nil) -> HostsFileRedirects? {
        guard contents.count <= maxBytes else { return nil }
        var matches: [String: (address: String, relevant: Bool)] = [:]
        var scopes: Set<PublisherScope> = []
        for line in contents.lazy.split(whereSeparator: { $0 == 0x0a || $0 == 0x0d }) {
            guard !Task.isCancelled else { return nil }
            // A comment can use a different encoding from the address and names.
            let bytes = line.prefix { $0 != 0x23 }
            guard let text = String(bytes: bytes, encoding: .utf8) else { continue }
            let fields = text.unicodeScalars.split { $0 == " " || $0 == "\t" }.lazy.map { Substring($0) }
            guard fields.count > 1, let address = fields.first, isIPAddress(address) else { continue }
            let listedAddress = String(address)
            for field in fields.dropFirst() {
                guard let host = normalizedHost(field), matches[host] == nil,
                      let scope = PublisherScope(host: host) else { continue }
                matches[host] = (listedAddress, family.map { scope.applies(to: $0) } ?? false)
                scopes.insert(scope)
            }
        }
        let entries = matches.sorted { lhs, rhs in
            if lhs.value.relevant != rhs.value.relevant { return lhs.value.relevant }
            return lhs.key < rhs.key
        }.prefix(maxEntries).map { HostsFileRedirects.Entry(host: $0.key, address: $0.value.address) }
        return HostsFileRedirects(entries: entries, totalCount: matches.count, scopes: scopes)
    }

    private static func isIPAddress(_ field: Substring) -> Bool {
        // inet_aton can accept trailing control whitespace. Such bytes are part of the token here.
        guard field.utf8.count <= maxAddressBytes, !field.utf8.contains(where: { $0 <= 0x20 || $0 == 0x7f }) else { return false }
        let address = field.prefix { $0 != "%" }
        guard !address.isEmpty, address.utf8.count < Int(INET6_ADDRSTRLEN) else { return false }

        if address.contains(":") {
            // Validate the IPv6 literal independently of its optional interface name or index.
            if address.endIndex < field.endIndex {
                let zone = field[field.index(after: address.endIndex)...]
                guard !zone.isEmpty, !zone.contains("%") else { return false }
            }
            var v6 = in6_addr()
            return String(address).withCString { inet_pton(AF_INET6, $0, &v6) == 1 }
        }

        guard address.endIndex == field.endIndex else { return false }
        var v4 = in_addr()
        return String(address).withCString { inet_aton($0, &v4) == 1 }
    }

    private static func normalizedHost(_ field: Substring) -> String? {
        let name = field.last == "." ? field.dropLast() : field
        let bytes = name.utf8
        guard !bytes.isEmpty, bytes.count <= 253, bytes.split(separator: 46, omittingEmptySubsequences: false).allSatisfy({ label in
            (1...63).contains(label.count) && label.first != 45 && label.last != 45 && label.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45
            }
        }) else { return nil }
        return name.lowercased()
    }
}

// Regional delivery, dispatch and SDK traffic, and publisher websites.
private enum PublisherScope: Hashable, Sendable {
    case shared
    case game(GameFamily)

    func applies(to family: GameFamily) -> Bool {
        self == .shared || self == .game(family)
    }

    init?(host: String) {
        // All listed publisher domains have two labels.
        guard let dot = host.lastIndex(of: ".") else { return nil }
        let start = host[..<dot].lastIndex(of: ".").map { host.index(after: $0) } ?? host.startIndex
        switch host[start...] {
        case "hoyoverse.com", "mihoyo.com", "hoyolab.com", "miyoushe.com": self = .shared
        case "yuanshen.com", "genshinimpact.com": self = .game(.genshin)
        case "starrails.com", "bhsr.com": self = .game(.starrail)
        case "juequling.com", "zenlesszonezero.com": self = .game(.zzz)
        case "bh3.com", "honkaiimpact3.com": self = .game(.honkaiImpact)
        case "hygxbgd.com": self = .game(.petitPlanet)
        default: return nil
        }
    }
}
