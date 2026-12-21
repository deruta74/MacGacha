// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import AppKit
import Observation
import ImageIO
import LauncherCore

/// Decoded art for the visible game, kept in memory so a slide and its highlights button
/// switch together and never show a background whose image is still loading.
@MainActor @Observable final class ArtImageCache {
    private(set) var images: [URL: NSImage] = [:]
    /// Images that couldn't be decoded, so their slides can be skipped as HoYoPlay does.
    private(set) var failed: Set<URL> = []
    @ObservationIgnored private var pending: Task<Void, Never>?

    func image(_ url: URL?) -> NSImage? { url.flatMap { images[$0] } }

    @discardableResult func preload(_ urls: [URL]) -> Task<Void, Never> {
        pending?.cancel()
        // Up to four stills per slide. Keep publisher order and bound the
        // combined pixel budget even if every slide is a full-size image.
        var wanted = Set<URL>()
        let ordered = urls.prefix(64).filter { wanted.insert($0).inserted }
        let edge = min(2560, Int(sqrt(Double(32 << 20) / Double(max(1, ordered.count)))))
        images = images.filter { wanted.contains($0.key) && $0.value.size.width <= CGFloat(edge) && $0.value.size.height <= CGFloat(edge) }
        failed.formIntersection(wanted)
        let task = Task { [weak self] in
            for url in ordered {
                guard !Task.isCancelled, self != nil else { return }
                guard self?.images[url] == nil, self?.failed.contains(url) == false else { continue }
                let image = await CachedArtDecoder.load(url, edge: edge)
                guard !Task.isCancelled else { return }
                if let image { self?.images[url] = image } else { self?.failed.insert(url) }
            }
        }
        pending = task
        return task
    }

    deinit { pending?.cancel() }
}

/// A single serial decoder bounds transient allocation across rail and slide loads.
enum CachedArtDecoder {
    private static let queue = DispatchQueue(label: "MacGacha.cachedArt", qos: .userInitiated)

    @MainActor static func load(_ url: URL, edge: Int) async -> NSImage? {
        guard !Task.isCancelled else { return nil }
        let image: CGImage? = await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: autoreleasepool { decode(url, edge: edge) })
            }
        }
        guard !Task.isCancelled, let image else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }

    private static func decode(_ url: URL, edge: Int) -> CGImage? {
        guard url.isFileURL, (1...2560).contains(edge),
            let fs = try? ContainedFileSystem(root: url.deletingLastPathComponent()),
            let data = try? fs.readFile(at: SafeRelativePath(url.lastPathComponent), maxBytes: 16 << 20),
            let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
            CGImageSourceGetCount(source) == 1,
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = properties[kCGImagePropertyPixelWidth] as? Int,
            let height = properties[kCGImagePropertyPixelHeight] as? Int,
            (1...16384).contains(width), (1...16384).contains(height), width * height <= 32 << 20
        else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: min(edge, max(width, height))
        ] as CFDictionary)
    }
}
