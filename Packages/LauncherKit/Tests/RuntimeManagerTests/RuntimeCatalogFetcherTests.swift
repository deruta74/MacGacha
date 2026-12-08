// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import Synchronization
import CryptoKit
import Testing
import LauncherCore
import DownloadEngine
import TestSupport
@testable import RuntimeManager

@Suite struct RuntimeCatalogFetcherTests {
    @Test func readsBoundedMetadataAndRejectsStatusOrOversize() async throws {
        let ok = CatalogHTTP(status: 200, chunks: [Data("abc".utf8), Data("def".utf8)])
        #expect(try await RuntimeCatalogFetcher(client: ok).fetch() == Data("abcdef".utf8))
        for client in [CatalogHTTP(status: 404, chunks: []),
            CatalogHTTP(status: 200, length: (1 << 20) + 1, chunks: []),
            CatalogHTTP(status: 200, chunks: [Data(repeating: 1, count: (1 << 20) + 1)])] {
            await #expect(throws: (any Error).self) { try await RuntimeCatalogFetcher(client: client).fetch() }
            #expect(client.cancelled.withLock { $0 })
        }
    }
    @Test func redirectPolicyRestrictsMetadataOrigin() throws {
        #expect(RuntimeCatalogFetcher.allows(RuntimeCatalogFetcher.url))
        #expect(RuntimeCatalogFetcher.allows(URL(string: "https://release-assets.githubusercontent.com/asset")!))
        #expect(RuntimeCatalogFetcher.allows(RuntimeCatalogFetcher.signatureURL))
        #expect(RuntimeCatalogFetcher.allows(RuntimeCatalogFetcher.primaryURL))
        #expect(RuntimeCatalogFetcher.allows(RuntimeCatalogFetcher.primarySignatureURL))
        for name in ["runtime-catalog.json", "runtime-catalog.json.sig"] {
            #expect(RuntimeCatalogFetcher.allows(URL(string: "https://github.com/MacGacha/MacGacha/releases/download/runtime-catalog-v1/\(name)")!))
        }
        for value in ["http://github.com/deruta74/MacGacha/releases/download/runtime-catalog-v1/runtime-catalog.json",
            "https://github.com/other/repository/releases/download/catalog.json",
            "https://github.com/MacGacha/Wine/releases/download/runtime-catalog-v1/runtime-catalog.json",
            "https://github.com/MacGacha/MacGacha/releases/download/runtime-catalog-v2/runtime-catalog.json",
            "https://github.com.evil.example/asset", "https://user@release-assets.githubusercontent.com/asset",
            "https://release-assets.githubusercontent.com:8443/asset",
            "http://macgacha.lo7ted.com/runtime-catalog/v1/runtime-catalog.json",
            "https://macgacha.lo7ted.com/runtime-catalog/v1/r6/runtime-catalog.json",
            "https://macgacha.lo7ted.com:8443/runtime-catalog/v1/runtime-catalog.json",
            "https://macgacha.lo7ted.com.evil.example/runtime-catalog/v1/runtime-catalog.json",
            "https://macgacha.lo7ted.com/runtime-catalog/v1/runtime-catalog.json?x=1",
            "https://user@macgacha.lo7ted.com/runtime-catalog/v1/runtime-catalog.json"] {
            #expect(!RuntimeCatalogFetcher.allows(URL(string: value)!))
        }
    }
    @Test func stalledMetadataHitsDeadline() async throws {
        let client = CatalogHTTP(status: 200, chunks: [], stall: true)
        await #expect(throws: (any Error).self) {
            try await RuntimeCatalogFetcher(client: client, timeout: .milliseconds(20)).fetch()
        }
        #expect(client.cancelled.withLock { $0 })
    }
}
@Suite struct RuntimeCatalogPrimaryFetchTests {
    let key = Curve25519.Signing.PrivateKey()
    var verifier: RuntimeCatalogSignatureVerifier { RuntimeCatalogSignatureVerifier(publicKeys: [key.publicKey.rawRepresentation]) }
    func signed(_ body: String) throws -> (Data, Data) {
        let data = Data(body.utf8)
        return (data, Data(try key.signature(for: data).base64EncodedString().utf8))
    }
    func routes(primary: (RoutedCatalogHTTP.Route, RoutedCatalogHTTP.Route), github: (RoutedCatalogHTTP.Route, RoutedCatalogHTTP.Route)) -> RoutedCatalogHTTP {
        RoutedCatalogHTTP([RuntimeCatalogFetcher.primaryURL: primary.0, RuntimeCatalogFetcher.primarySignatureURL: primary.1,
            RuntimeCatalogFetcher.url: github.0, RuntimeCatalogFetcher.signatureURL: github.1])
    }
    func githubPair() throws -> (RoutedCatalogHTTP.Route, RoutedCatalogHTTP.Route) {
        let (body, sig) = try signed("github")
        return (.ok(body), .ok(sig))
    }

    @Test func primarySuccessSkipsGitHub() async throws {
        let (body, sig) = try signed("primary")
        let client = routes(primary: (.ok(body), .ok(sig)), github: try githubPair())
        let result = try await RuntimeCatalogFetcher(client: client).fetchSigned(verifier: verifier)
        #expect(result.body == body)
        #expect(client.requested == [RuntimeCatalogFetcher.primaryURL, RuntimeCatalogFetcher.primarySignatureURL])
    }
    @Test func primaryNetworkFailureFallsBack() async throws {
        let client = routes(primary: (.status(503), .status(503)), github: try githubPair())
        #expect(try await RuntimeCatalogFetcher(client: client).fetchSigned(verifier: verifier).body == Data("github".utf8))
    }
    @Test func primaryHTMLWithStatus200FallsBack() async throws {
        let html = Data("<!DOCTYPE html><title>404</title>".utf8)
        let client = routes(primary: (.ok(html), .ok(html)), github: try githubPair())
        #expect(try await RuntimeCatalogFetcher(client: client).fetchSigned(verifier: verifier).body == Data("github".utf8))
    }
    @Test func primaryBadSignatureFallsBack() async throws {
        let (body, _) = try signed("primary")
        let (_, otherSignature) = try signed("something else")
        let client = routes(primary: (.ok(body), .ok(otherSignature)), github: try githubPair())
        #expect(try await RuntimeCatalogFetcher(client: client).fetchSigned(verifier: verifier).body == Data("github".utf8))
    }
    @Test func primaryMissingSignatureFallsBack() async throws {
        let (body, _) = try signed("primary")
        let client = routes(primary: (.ok(body), .status(404)), github: try githubPair())
        #expect(try await RuntimeCatalogFetcher(client: client).fetchSigned(verifier: verifier).body == Data("github".utf8))
    }
    @Test func primaryOversizeFallsBack() async throws {
        let client = routes(primary: (.ok(Data(repeating: 1, count: (1 << 20) + 1)), .status(404)), github: try githubPair())
        #expect(try await RuntimeCatalogFetcher(client: client).fetchSigned(verifier: verifier).body == Data("github".utf8))
        #expect(client.cancelled.withLock { $0.contains(RuntimeCatalogFetcher.primaryURL) })
    }
    @Test func primaryStallUsesSeparateDeadline() async throws {
        let client = routes(primary: (.stall, .stall), github: try githubPair())
        let result = try await RuntimeCatalogFetcher(client: client, timeout: .milliseconds(50)).fetchSigned(verifier: verifier)
        #expect(result.body == Data("github".utf8))
    }
    @Test func withoutVerifierPrimaryIsReturnedForTheServiceToCheck() async throws {
        let (body, sig) = try signed("primary")
        let client = routes(primary: (.ok(body), .ok(sig)), github: try githubPair())
        #expect(try await RuntimeCatalogFetcher(client: client).fetchSigned(verifier: nil).body == body)
    }
    @Test func bothFailThrowsTransport() async throws {
        let client = routes(primary: (.status(404), .status(404)), github: (.status(404), .status(404)))
        await #expect(throws: LauncherError.self) { try await RuntimeCatalogFetcher(client: client).fetchSigned(verifier: verifier) }
    }
    @Test func cancellationDoesNotFallBack() async throws {
        let client = routes(primary: (.stall, .stall), github: try githubPair())
        let task = Task { try await RuntimeCatalogFetcher(client: client, timeout: .seconds(60)).fetchSigned(verifier: verifier) }
        try await client.started.wait()
        task.cancel()
        await #expect(throws: (any Error).self) { try await task.value }
        #expect(!client.requested.contains(RuntimeCatalogFetcher.url))
    }
    @Test func primaryOlderThanCachedRevisionFallsBack() async throws {
        // A stale but validly signed site must not hide newer revisions published on GitHub.
        let (body, sig) = try signed("{\"revision\":3}")
        let client = routes(primary: (.ok(body), .ok(sig)), github: try githubPair())
        let result = try await RuntimeCatalogFetcher(client: client).fetchSigned(verifier: verifier, minimumRevision: 6)
        #expect(result.body == Data("github".utf8))
    }
    @Test func primaryAtOrAboveCachedRevisionIsUsed() async throws {
        for revision in [6, 7] {
            let (body, sig) = try signed("{\"revision\":\(revision)}")
            let client = routes(primary: (.ok(body), .ok(sig)), github: try githubPair())
            #expect(try await RuntimeCatalogFetcher(client: client).fetchSigned(verifier: verifier, minimumRevision: 6).body == body)
            #expect(!client.requested.contains(RuntimeCatalogFetcher.url))
        }
    }
    @Test func primaryWithoutReadableRevisionFallsBackWhenCacheExists() async throws {
        let (body, sig) = try signed("{}")
        let client = routes(primary: (.ok(body), .ok(sig)), github: try githubPair())
        #expect(try await RuntimeCatalogFetcher(client: client).fetchSigned(verifier: verifier, minimumRevision: 1).body == Data("github".utf8))
    }
}

final class RoutedCatalogHTTP: HTTPClient, Sendable {
    enum Route: Sendable { case ok(Data), status(Int), stall }
    let routes: [URL: Route]
    let log = Mutex<[URL]>([])
    let cancelled = Mutex<Set<URL>>([])
    let started = TestEvent()
    var requested: [URL] { log.withLock { $0 } }
    init(_ routes: [URL: Route]) { self.routes = routes }
    func get(_ url: URL, byteRangeFrom offset: Int64?) async throws -> (HTTPResponseHead, HTTPBody) {
        log.withLock { $0.append(url) }
        let onCancel: @Sendable () -> Void = { self.cancelled.withLock { _ = $0.insert(url) } }
        switch routes[url] ?? .status(404) {
        case .status(let code):
            return (HTTPResponseHead(status: code, contentLength: 0), HTTPBody(next: { nil }, onCancel: onCancel))
        case .ok(let data):
            let remaining = Mutex<Data?>(data)
            return (HTTPResponseHead(status: 200, contentLength: nil), HTTPBody(next: { remaining.withLock { value in defer { value = nil }; return value } }, onCancel: onCancel))
        case .stall:
            started.signal()
            return (HTTPResponseHead(status: 200, contentLength: nil), HTTPBody(next: {
                try await Task.sleep(for: .seconds(600)); return nil
            }, onCancel: onCancel))
        }
    }
    func post(_ url: URL) async throws -> (HTTPResponseHead, HTTPBody) { throw LauncherError.io("Unexpected POST") }
}
private final class CatalogHTTP: HTTPClient, Sendable {
    let status: Int
    let length: Int64?
    let chunks: Mutex<[Data]>
    let cancelled = Mutex(false)
    let stall: Bool
    init(status: Int, length: Int64? = nil, chunks: [Data], stall: Bool = false) {
        self.status = status; self.length = length; self.chunks = Mutex(chunks); self.stall = stall
    }
    func get(_ url: URL, byteRangeFrom offset: Int64?) async throws -> (HTTPResponseHead, HTTPBody) {
        #expect(url == RuntimeCatalogFetcher.url && offset == nil)
        return (HTTPResponseHead(status: status, contentLength: length), HTTPBody(next: {
            if self.stall { try await Task.sleep(for: .seconds(60)) }
            return self.chunks.withLock { $0.isEmpty ? nil : $0.removeFirst() }
        }, onCancel: { self.cancelled.withLock { $0 = true } }))
    }
    func post(_ url: URL) async throws -> (HTTPResponseHead, HTTPBody) { throw LauncherError.io("Unexpected POST") }
}

@Test func runtimeArchiveDestinationsAreRestricted() throws {
    for host in ["github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com", "codeberg.org"] {
        #expect(RuntimeArchivePolicy.allows(try #require(URL(string: "https://\(host)/asset"))))
    }
    for value in ["http://github.com/asset", "https://github.com:444/asset", "https://user@github.com/asset", "https://github.com/asset#fragment", "https://127.0.0.1/asset", "https://[::1]/asset", "https://example.com/asset", "https://github.com.evil.invalid/asset"] {
        #expect(!RuntimeArchivePolicy.allows(try #require(URL(string: value))))
    }
}
