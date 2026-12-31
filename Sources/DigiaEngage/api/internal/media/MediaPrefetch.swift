import Foundation

internal import DigiaVideoEngine
internal import SDWebImage

/// Warms media into the caches the wrappers read, so a later render reuses the bytes: the first
/// `bytes` of a video into the range cache, the whole file of an image (SDWebImage's cache) or a
/// Lottie (Lottie's cache). Something already cached makes no request. Internal: there is no
/// app-start policy, callers (the story plan) decide what to warm.
///
/// A failed warm is silent: the render that follows reports its own health. `warm` answers the
/// bytes of a video it delivered: 0 for a warm that was cancelled or failed, and for anything that
/// is not a cacheable video. A caller measuring throughput counts only a positive answer.
enum MediaPrefetch {
    @discardableResult
    static func warm(
        _ url: String, kind: MediaPrefetchKind, bytes: Int? = nil, services: MediaServices = .current
    ) async -> Int {
        guard let parsed = mediaUsableURL(url) else { return 0 }
        switch kind {
        case .video:
            return await warmVideoBytes(url, bytes: bytes, store: services.videoStore)
        case .image:
            // A local file or inline picture is read from where it is: nothing to download, so nothing to warm.
            guard !MediaImage.readsInPlace(parsed) else { return 0 }
            DigiaImagePipeline.configureIfNeeded()
            // A picture already cached is left alone: loading it makes SDWebImage copy the picture it decodes from disk
            // back into the memory cache whatever the store option says, decoded with this warm's context. That is a
            // plain decoded image for an animated GIF/WebP/APNG, which the wrapper draws frozen on its first frame. The
            // plan warms the same picture on every update, so without this check the second warm would do it.
            guard !(await isCached(parsed)) else { return 0 }
            // The draw's own manager, options and context (the owned cache, the SDK's User-Agent), so the
            // warmed picture is the entry the wrapper reads: it is not downloaded twice. The bytes go to the
            // disk cache only: a picture decoded into memory here would be a plain `UIImage` for an animated
            // GIF/WebP/APNG, which the wrapper draws frozen on its first frame (it only plays what it decodes itself).
            // The draw may join this warm's request while it is still downloading and then gets what this context
            // decodes: so it decodes an animated picture as the wrapper does (`SDAnimatedImage`).
            let load = await MainActor.run {
                ImageLoad(
                    options: MediaImage.loadOptions,
                    context: MediaImage.loadContext(for: parsed)
                        .merging([
                            .storeCacheType: SDImageCacheType.disk.rawValue,
                            .animatedImageClass: SDAnimatedImage.self,
                        ]) { _, new in new })
            }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DigiaImagePipeline.imageManager.loadImage(
                    with: parsed, options: load.options, context: load.context, progress: nil
                ) { _, _, _, _, _, _ in
                    continuation.resume()
                }
            }
        case .lottie:
            _ = await services.loadLottie(parsed)
        // The fat build compiles the engine with library evolution: a kind added there warms nothing.
        @unknown default:
            break
        }
        return 0
    }

    /// Whether the picture is in the owned image cache, memory or disk.
    private static func isCached(_ url: URL) async -> Bool {
        let key = DigiaImagePipeline.imageManager.cacheKey(for: url)
        return await withCheckedContinuation { continuation in
            DigiaImagePipeline.imageCache.containsImage(forKey: key, cacheType: .all) { cacheType in
                continuation.resume(returning: cacheType != .none)
            }
        }
    }

    /// The options and context of one image load, handed across the hop to the main actor that owns them.
    private struct ImageLoad: @unchecked Sendable {
        let options: SDWebImageOptions
        let context: [SDWebImageContextOption: Any]
    }
}
