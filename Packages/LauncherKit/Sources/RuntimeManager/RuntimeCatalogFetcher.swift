// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore
import DownloadEngine

/// Metadata only. Archive downloads still use the existing verified installer.
public struct RuntimeCatalogFetcher: Sendable {
    /// Primary source, served from MacGacha/runtime-catalog. The signature makes the host untrusted.
    public static let primaryURL = URL(string: "https://macgacha.lo7ted.com/runtime-catalog/v2/runtime-catalog.json")!
    public static let primarySignatureURL = URL(string: primaryURL.absoluteString + ".sig")!
    /// GitHub release channel, mirrored by the catalog repository and used as the fallback.
    /// Apps up to 0.5.1 read the separate v1 catalog.
    public static let url = URL(string: "https://github.com/deruta74/MacGacha/releases/download/runtime-catalog-v2/runtime-catalog.json")!
    public static let byteLimit = 1 << 20
    public static let signatureURL = URL(string: url.absoluteString + ".sig")!
    /// If the repository moves to the MacGacha organization, GitHub redirects the
    /// published URL there. Accept exactly the same channel assets at that path.
    static let redirectPaths: Set<String> = Set(["deruta74/MacGacha", "MacGacha/MacGacha"].flatMap { repository in
        ["runtime-catalog.json", "runtime-catalog.json.sig"].map { "/\(repository)/releases/download/runtime-catalog-v2/\($0)" }
    })
    private let client: any HTTPClient
    private let timeout: Duration
    public init(client: any HTTPClient, timeout: Duration = .seconds(20)) {
        self.client = client; self.timeout = timeout
    }
    public static func allows(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
            url.port == nil || url.port == 443, url.fragment == nil else { return false }
        switch url.host?.lowercased() {
        case "github.com": return redirectPaths.contains(url.path)
        case "release-assets.githubusercontent.com": return true
        case "macgacha.lo7ted.com": return url.query == nil && [primaryURL.path, primarySignatureURL.path].contains(url.path)
        default: return false
        }
    }
    public func fetch() async throws -> Data {
        try await withThrowingTaskGroup(of: Data.self) { group in
            group.addTask { try await read(url: Self.url, limit: Self.byteLimit) }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw LauncherError.transport("Runtime catalog request timed out")
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw LauncherError.cancelled }
            return result
        }
    }
    /// Tries the domain first and the GitHub channel when the domain fails in any way, including a signature
    /// the verifier rejects or a revision below `minimumRevision` (the cached one), so a stale site cannot
    /// hide newer revisions. The GitHub result is returned unverified: the catalog service verifies it as before.
    public func fetchSigned(verifier: RuntimeCatalogSignatureVerifier?, minimumRevision: UInt64? = nil) async throws -> RuntimeSignedCatalog {
        do {
            let primary = try await readPair(body: Self.primaryURL, signature: Self.primarySignatureURL)
            try verifier?.verify(body: primary.body, signature: primary.signature)
            if let minimumRevision {
                struct Revision: Decodable { let revision: UInt64 }
                guard try JSONDecoder().decode(Revision.self, from: primary.body).revision >= minimumRevision else {
                    throw LauncherError.transport("Runtime catalog site is behind")
                }
            }
            return primary
        } catch {
            try Task.checkCancellation()
            if error is CancellationError || (error as? LauncherError) == .cancelled { throw error }
        }
        return try await readPair(body: Self.url, signature: Self.signatureURL)
    }
    private func readPair(body: URL, signature: URL) async throws -> RuntimeSignedCatalog {
        try await withThrowingTaskGroup(of: RuntimeSignedCatalog.self) { group in
            group.addTask {
                let data = try await read(url: body, limit: Self.byteLimit)
                let detached = try await read(url: signature, limit: 1024)
                return try RuntimeSignedCatalog(body: data, signature: RuntimeCatalogSignatureVerifier.decodeDetached(detached))
            }
            group.addTask { try await Task.sleep(for: timeout); throw LauncherError.transport("Runtime catalog request timed out") }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw LauncherError.cancelled }
            return result
        }
    }
    private func read(url: URL, limit: Int) async throws -> Data {
        let (head, body) = try await client.get(url, byteRangeFrom: nil)
        guard head.status == 200, head.contentLength.map({ $0 >= 0 && $0 <= limit }) ?? true else {
            throw LauncherError.transport("Runtime catalog response rejected")
        }
        var data = Data()
        for try await chunk in body {
            try Task.checkCancellation()
            guard chunk.count <= limit - data.count else { throw LauncherError.transport("Runtime catalog too large") }
            data.append(chunk)
        }
        if let length = head.contentLength, length != data.count { throw LauncherError.transport("Incomplete runtime catalog") }
        return data
    }
}

/// Initial archive requests and every redirect share this destination policy.
public enum RuntimeArchivePolicy {
    public static func allows(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
            url.port == nil || url.port == 443, url.fragment == nil else { return false }
        return ["github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com", "codeberg.org"].contains(url.host?.lowercased() ?? "")
    }
}
