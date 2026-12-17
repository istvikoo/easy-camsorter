import AppKit
import QuickLookThumbnailing

/// Мініатюри файлів через Quick Look (працює з JPG, HEIC, RAW, PSD і відео).
/// Генеруються ліниво — лише для рядків, які з'явилися на екрані.
@MainActor
final class ThumbnailStore {
    private let cache = NSCache<NSURL, NSImage>()
    private var generation = 0

    init() {
        cache.countLimit = 512
    }

    static let size = CGSize(width: 44, height: 44)

    func image(for url: URL) async -> NSImage? {
        if let image = cache.object(forKey: url as NSURL) { return image }
        let current = generation
        let request = QLThumbnailGenerator.Request(
            fileAt: url, size: Self.size,
            scale: NSScreen.main?.backingScaleFactor ?? 2,
            representationTypes: .all)
        let result = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request)
        guard !Task.isCancelled, generation == current, let result else { return nil }
        let image = NSImage(cgImage: result.cgImage, size: .zero)
        cache.setObject(image, forKey: url as NSURL)
        return image
    }

    func clear() {
        generation += 1
        cache.removeAllObjects()
    }
}
