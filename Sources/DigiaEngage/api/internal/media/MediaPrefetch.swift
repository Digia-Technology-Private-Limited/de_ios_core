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
            DigiaImagePipeline.configureIfNeeded()
            // The draw's own manager, options and context (the owned cache, the SDK's User-Agent), so the
            // warmed picture is the entry the wrapper reads: it is not downloaded twice.
            let load = await MainActor.run { ImageLoad(options: MediaImage.loadOptions, context: MediaImage.loadContext(for: parsed)) }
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

    /// The options and context of one image load, handed across the hop to the main actor that owns them.
    private struct ImageLoad: @unchecked Sendable {
        let options: SDWebImageOptions
        let context: [SDWebImageContextOption: Any]
    }
}
