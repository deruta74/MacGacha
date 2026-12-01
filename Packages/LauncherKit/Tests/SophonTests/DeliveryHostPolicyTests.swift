// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import Synchronization
import Testing
import DownloadEngine
import LauncherCore
@testable import Sophon

@Suite(.serialized) struct DeliveryHostPolicyTests {
    @Test(arguments: ["https://hoyoverse.com/a", "https://cdn.hoyoverse.com/a", "https://yuanshen.com", "https://autopatchhk.yuanshen.com",
        "https://starrails.com", "https://cdn.starrails.com", "https://zenlesszonezero.com", "https://cdn.zenlesszonezero.com", "https://CDN.HOYOVERSE.COM:8443/a"])
    func acceptsDeliveryHosts(raw: String) {
        #expect(DeliveryHostPolicy.allows(URL(string: raw)!))
    }

    @Test(arguments: ["https://evil-hoyoverse.com", "https://hoyoverse.com.evil.test", "http://hoyoverse.com", "https://user@hoyoverse.com",
        "https://user:pass@hoyoverse.com", "https://127.0.0.1", "https://[::1]", "file:///hoyoverse.com", "https://hoyoverse.com./", "https://notyuanshen.com"])
    func rejectsForeignHTTPUserinfoAndIP(raw: String) {
        #expect(!DeliveryHostPolicy.allows(URL(string: raw)!))
    }

    @Test(arguments: [Region.global, .mainlandChina])
    func petitPlanetDeliveryUsesOnlyItsRegionalHTTPSHost(region: Region) {
        let host = region == .global ? "autopatchos.hygxbgd.com" : "autopatchcn.hygxbgd.com"
        let other = region == .global ? "autopatchcn.hygxbgd.com" : "autopatchos.hygxbgd.com"
        for url in ["https://\(host)/chunk", "https://\(host):443/manifest"] {
            #expect(DeliveryHostPolicy.allows(URL(string: url)!, region: region))
        }
        for url in ["https://\(other)/chunk", "https://\(host):8443/manifest", "https://hygxbgd.com/manifest",
            "https://sub.\(host)/chunk", "https://\(host).evil.test/chunk", "https://nothygxbgd.com/chunk",
            "http://\(host)/chunk", "https://user@\(host)/chunk"] {
            #expect(!DeliveryHostPolicy.allows(URL(string: url)!, region: region))
        }
    }

    @Test func factoryBuildsPolicyClient() {
        let client = DeliveryHostPolicy.makeHTTPClient()
        client.invalidate()
    }

    @Test(arguments: [(Region.global, "cdn.hoyoverse.com"), (.mainlandChina, "cdn.mihoyo.com"),
        (.global, "autopatchos.hygxbgd.com"), (.mainlandChina, "autopatchcn.hygxbgd.com")], [false, true])
    func redirectsCannotCrossRegion(source: (Region, String), post: Bool) async throws {
        let (region, host) = source
        let client = redirectClient(region: region); defer { client.invalidate() }
        let (head, _) = try await (post ? client.post(URL(string: "https://\(host)/other-region")!) : client.get(URL(string: "https://\(host)/other-region")!, byteRangeFrom: nil))
        #expect(head.status == 302)
        #expect(DeliveryRedirectStub.requests.withLock { $0.map(\.host) } == [host])
    }

    @Test(arguments: [false, true]) func redirectToForeignHostRejected(post: Bool) async throws {
        let client = redirectClient(); defer { client.invalidate() }
        let (head, _) = try await (post ? client.post(URL(string: "https://cdn.hoyoverse.com/foreign")!) : client.get(URL(string: "https://cdn.hoyoverse.com/foreign")!, byteRangeFrom: nil))
        #expect(head.status == 302)
        #expect(DeliveryRedirectStub.requests.withLock { $0.map(\.host) } == ["cdn.hoyoverse.com"])
    }

    @Test(arguments: [false, true]) func redirectToHTTPRejected(post: Bool) async throws {
        let client = redirectClient(); defer { client.invalidate() }
        let (head, _) = try await (post ? client.post(URL(string: "https://cdn.hoyoverse.com/http")!) : client.get(URL(string: "https://cdn.hoyoverse.com/http")!, byteRangeFrom: nil))
        #expect(head.status == 302)
        #expect(DeliveryRedirectStub.requests.withLock { $0.count } == 1)
    }

    @Test(arguments: [false, true]) func relativeRedirectAllowed(post: Bool) async throws {
        let client = redirectClient(); defer { client.invalidate() }
        let (head, body) = try await (post ? client.post(URL(string: "https://cdn.hoyoverse.com/relative")!) : client.get(URL(string: "https://cdn.hoyoverse.com/relative")!, byteRangeFrom: nil))
        var bytes = Data(); for try await piece in body { bytes.append(piece) }
        #expect(head.status == 200)
        #expect(String(decoding: bytes, as: UTF8.self) == "ok")
        #expect(DeliveryRedirectStub.requests.withLock { $0.map(\.path) } == ["/relative", "/ok"])
    }

    @Test func redirectLoopFails() async {
        let client = redirectClient(); defer { client.invalidate() }
        let started = ContinuousClock.now
        do {
            _ = try await client.get(URL(string: "https://cdn.hoyoverse.com/loop")!, byteRangeFrom: nil)
            Issue.record("Redirect loop should fail")
        } catch {
            guard case LauncherError.transport = error else { Issue.record("Expected transport error"); return }
        }
        // The session timeout is 15 seconds; this must fail through the redirect limit.
        #expect(started.duration(to: .now) < .seconds(3))
        #expect(DeliveryRedirectStub.requests.withLock { $0.count } > 1)
        #expect(DeliveryRedirectStub.requests.withLock { $0.count } <= 22)
    }
}

private func redirectClient(region: Region = .global) -> URLSessionHTTPClient {
    DeliveryRedirectStub.requests.withLock { $0 = [] }
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = 15; config.timeoutIntervalForResource = 15
    config.protocolClasses = [DeliveryRedirectStub.self]
    return URLSessionHTTPClient(configuration: config, sessionCount: 2, redirectPolicy: { DeliveryHostPolicy.allows($0, region: region) })
}

/// URLProtocol intercepts all traffic locally; redirect targets never reach the network.
/// This follows ArtRedirectTests' standalone approach without a cross-test-target import.
private final class DeliveryRedirectStub: URLProtocol, @unchecked Sendable {
    static let requests = Mutex<[URL]>([])
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        Self.requests.withLock { $0.append(url) }
        let location: String?
        switch url.path {
        case "/other-region":
            location = switch url.host {
            case "autopatchcn.hygxbgd.com": "https://autopatchos.hygxbgd.com/ok"
            case "autopatchos.hygxbgd.com": "https://autopatchcn.hygxbgd.com/ok"
            case "cdn.mihoyo.com": "https://cdn.hoyoverse.com/ok"
            default: "https://cdn.mihoyo.com/ok"
            }
        case "/foreign": location = "https://evil.test/target"
        case "/http": location = "http://cdn.hoyoverse.com/target"
        case "/relative": location = "/ok"
        case "/loop": location = "/loop"
        default: location = nil
        }
        if let location, let target = URL(string: location, relativeTo: url)?.absoluteURL {
            let response = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": location])!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)
            // A followed redirect must not also finish this load: URLSession could take the 302 as the final
            // response before it starts the next hop. Only a refused redirect ends with the 302 itself.
            guard !Self.followsRedirect(from: url, to: target) else { return }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        } else {
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("ok".utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() {}

    /// Every test policy here allows only HTTPS on the same delivery host, so same-host HTTPS hops are followed.
    private static func followsRedirect(from url: URL, to target: URL) -> Bool {
        target.scheme == "https" && target.host == url.host
    }
}
