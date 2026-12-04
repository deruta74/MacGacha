// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Darwin
import Foundation
import Testing
@testable import LauncherCore

struct HostsFileInspectorTests {
    @Test func parsesAddressesAndMatchesOnlyPublisherDomains() throws {
        let contents = """
            # 0.0.0.0 comment.mihoyo.com
            0.0.0.0 GLOBALDP-PROD-CN01.JUEQULING.COM. mihoyo.com # ignored.hoyoverse.com
            ::\tlog-upload.mihoyo.com sdk.hoyoverse.com
            2001:db8::1 honkaiimpact3.com
            127.0.0.1 log-upload.mihoyo.com notmihoyo.com mihoyo.com.evil.net cloudfront.net
            192.0.2.1 service.starrails.com
            localhost invalid.mihoyo.com
            256.0.0.0 invalid.hoyoverse.com
            ::g invalid.juequling.com
            0.0.0.0 valid.hoyolab.com bad..mihoyo.com bad/name.mihoyo.com
            """
        let result = try #require(HostsFileInspector.inspect(contents: Data(contents.utf8)))
        #expect(result.entries == [
            .init(host: "globaldp-prod-cn01.juequling.com", address: "0.0.0.0"),
            .init(host: "honkaiimpact3.com", address: "2001:db8::1"),
            .init(host: "log-upload.mihoyo.com", address: "::"),
            .init(host: "mihoyo.com", address: "0.0.0.0"),
            .init(host: "sdk.hoyoverse.com", address: "::"),
            .init(host: "service.starrails.com", address: "192.0.2.1"),
            .init(host: "valid.hoyolab.com", address: "0.0.0.0")
        ])
        #expect(result.totalCount == 7)
    }

    @Test(arguments: ["globaldp-prod-os01.starrails.com", "globaldp-prod-cn01.bhsr.com"])
    func reportsStarRailDispatchEntry(host: String) throws {
        let contents = Data("0.0.0.0 \(host)\r\n".utf8)
        let result = try #require(HostsFileInspector.inspect(contents: contents))
        #expect(result.entries == [.init(host: host, address: "0.0.0.0")])
        #expect(result.totalCount == 1)
    }

    @Test func capsSortedNamesWithoutUndercountingDuplicates() throws {
        let lines = (100..<180).reversed().map { ":: h\($0).mihoyo.com H\($0).MIHOYO.COM." }
        let result = try #require(HostsFileInspector.inspect(contents: Data(lines.joined(separator: "\n").utf8)))
        #expect(result.totalCount == 80)
        #expect(result.entries.map(\.host) == (100..<164).map { "h\($0).mihoyo.com" })
    }

    @Test func exactLimitIsAcceptedAndMalformedInputIsUnknown() throws {
        let limit = 1 << 20
        let result = try #require(HostsFileInspector.inspect(contents: Data(repeating: 0x23, count: limit)))
        #expect(result.entries.isEmpty)
        #expect(result.totalCount == 0)
        #expect(HostsFileInspector.inspect(contents: Data(repeating: 0x23, count: limit + 1)) == nil)
        #expect(HostsFileInspector.inspect(contents: Data([0xff])) == nil)
    }

    @Test func containedReadRejectsSymlinksMissingOversizedAndNonRegularFiles() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let ordinary = root.appendingPathComponent("ordinary")
        let link = root.appendingPathComponent("symlink")
        let oversized = root.appendingPathComponent("oversized")
        let fifo = root.appendingPathComponent("fifo")
        try Data(":: clean.mihoyo.com".utf8).write(to: ordinary)
        try files.createSymbolicLink(at: link, withDestinationURL: ordinary)
        try Data(repeating: 0x23, count: (1 << 20) + 1).write(to: oversized)
        try #require(mkfifo(fifo.path, 0o600) == 0)

        let read = await HostsFileInspector(file: ordinary).inspect()
        #expect(read?.entries == [.init(host: "clean.mihoyo.com", address: "::")])
        for file in [link, oversized, fifo, root.appendingPathComponent("missing")] {
            #expect(await HostsFileInspector(file: file).inspect() == nil)
        }
    }
}
