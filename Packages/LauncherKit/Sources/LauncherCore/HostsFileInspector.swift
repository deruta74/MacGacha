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

    /// Sorted by normalized host, with the first listed address for each name.
    public let entries: [Entry]
    /// Number of distinct matching names, including any omitted from entries.
    public let totalCount: Int

    public init(entries: [Entry], totalCount: Int) {
        self.entries = entries
        self.totalCount = totalCount
    }
}

public struct HostsFileInspector: Sendable {
    private static let maxBytes = 1 << 20
    private static let maxEntries = 64
    // Regional HoYoPlay/Sophon delivery, game dispatch and SDK traffic, and
    // publisher websites. Do not include shared infrastructure domains.
    private static let publisherDomains: Set<String> = [
        "bh3.com", "bhsr.com", "genshinimpact.com", "honkaiimpact3.com", "hoyolab.com",
        "hoyoverse.com", "hygxbgd.com", "juequling.com", "mihoyo.com", "miyoushe.com",
        "starrails.com", "yuanshen.com", "zenlesszonezero.com"
    ]

    private let file: URL

    public init(file: URL = URL(filePath: "/private/etc/hosts")) {
        self.file = file
    }

    /// Returns nil if the file could not be inspected. A successful read can have no matches.
    public func inspect(excluding hosts: [String]) async -> HostsFileRedirects? {
        try? await BlockingIO.run {
            let directory = try ContainedFileSystem(root: file.deletingLastPathComponent())
            let data = try directory.readFile(at: SafeRelativePath(file.lastPathComponent), maxBytes: Self.maxBytes)
            return Self.inspect(contents: data, excluding: hosts)
        }
    }

    package static func inspect(contents: Data, excluding hosts: [String] = []) -> HostsFileRedirects? {
        guard contents.count <= maxBytes, let text = String(data: contents, encoding: .utf8) else { return nil }
        let excluded = Set(hosts.compactMap { normalizedHost($0[...]) })
        var matches: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            guard !Task.isCancelled else { return nil }
            let fields = line.prefix { $0 != "#" }.split(whereSeparator: \.isWhitespace)
            guard fields.count > 1, let address = fields.first, isIPAddress(address) else { continue }
            for field in fields.dropFirst() {
                guard let host = normalizedHost(field), !excluded.contains(host), matches[host] == nil,
                      isPublisherHost(host) else { continue }
                matches[host] = String(address)
            }
        }
        let entries = matches.keys.sorted().prefix(maxEntries).compactMap { host in
            matches[host].map { HostsFileRedirects.Entry(host: host, address: $0) }
        }
        return HostsFileRedirects(entries: entries, totalCount: matches.count)
    }

    private static func isIPAddress(_ field: Substring) -> Bool {
        guard field.utf8.count < Int(INET6_ADDRSTRLEN), !field.utf8.contains(0) else { return false }
        var v4 = in_addr(), v6 = in6_addr()
        return String(field).withCString { inet_pton(AF_INET, $0, &v4) == 1 || inet_pton(AF_INET6, $0, &v6) == 1 }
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

    private static func isPublisherHost(_ host: String) -> Bool {
        if publisherDomains.contains(host) { return true }
        // Every current publisher domain has two labels. Only examine the
        // final two labels, so a lookalike like mihoyo.com.example can't match.
        guard let last = host.lastIndex(of: "."), let secondLast = host[..<last].lastIndex(of: ".") else { return false }
        return publisherDomains.contains(String(host[host.index(after: secondLast)...]))
    }
}
