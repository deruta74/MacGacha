// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import DownloadEngine
import LauncherCore

public enum DeliveryHostPolicy {
    private static let honkaiImpactHosts = Set(HonkaiImpactServer.allCases.map(\.deliveryHost))
    private static let exactEditionHosts: [String: Region] = [
        "autopatchcn.bh3.com": .mainlandChina,
        "autopatchos.hygxbgd.com": .global,
        "autopatchcn.hygxbgd.com": .mainlandChina
    ]

    public static func allows(_ url: URL) -> Bool {
        allows(url, region: .global)
    }
    public static func allows(_ url: URL, region: Region) -> Bool {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              let host = url.host?.lowercased() else { return false }
        if let exactRegion = exactEditionHosts[host] ?? (honkaiImpactHosts.contains(host) ? .global : nil) {
            return region == exactRegion && (url.port == nil || url.port == 443)
        }
        return region.deliveryDomains.contains {
            host == $0 || host.hasSuffix("." + $0)
        }
    }

    /// Create once and share with the delivery API and ChunkFetcher; invalidate when done.
    public static func makeHTTPClient(region: Region = .global, sessionCount: Int = 8,
        rateLimiter: DownloadRateLimiter? = nil) -> URLSessionHTTPClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        precondition(sessionCount > 0)
        configuration.httpMaximumConnectionsPerHost = SpaceBudget.defaultMaxConcurrentObjects
        let client = URLSessionHTTPClient(configuration: configuration, sessionCount: sessionCount,
            highWaterMark: 4 << 20, lowWaterMark: 1 << 20, redirectPolicy: { allows($0, region: region) })
        return rateLimiter.map { client.limitingReception(using: $0) } ?? client
    }
}

func deliveryURL(prefix: URL, id: String, suffix: String, region: Region = .global) throws -> URL {
    guard DeliveryHostPolicy.allows(prefix, region: region) else { throw LauncherError.io("untrusted delivery host") }
    // The wire suffix and existing percent encoding must survive byte for byte.
    guard !id.isEmpty, let url = URL(string: prefix.absoluteString + "/" + id + suffix, encodingInvalidCharacters: false),
          DeliveryHostPolicy.allows(url, region: region) else { throw LauncherError.io("invalid delivery URL") }
    return url
}
