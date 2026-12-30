// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import AppKit
import Testing
@testable import MacGacha

@MainActor struct ArtImageCacheTests {
    @Test(arguments: [32, 4096, 32768])
    func preloadBoundsDecodedDimensions(width: Int) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: url) }
        let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: 16,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        try #require(rep.representation(using: .png, properties: [:])).write(to: url)
        let cache = ArtImageCache()
        await cache.preload([url]).value
        if width > 16384 { #expect(cache.failed.contains(url)) }
        else {
            let image = try #require(cache.image(url))
            // A representation reports pixels at the main display's scale, the bitmap its own.
            let bitmap = try #require(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
            #expect(bitmap.width == min(width, 2560))
        }
    }
}
