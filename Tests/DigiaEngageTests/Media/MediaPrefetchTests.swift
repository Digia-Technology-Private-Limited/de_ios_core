import Foundation
import SwiftUI
import Testing
import ImageIO
import UIKit

@testable import DigiaEngage

extension RenderedUITests {
@MainActor
@Suite("MediaPrefetch", .serialized, .tags(.media, .component))
struct MediaPrefetchTests {
    private static let warmBytes = 64 * 1_024

    /// The first byte each request to `url` asked for, in log order. A request with no Range
    /// header asks from byte 0.
    private func rangeStarts(_ url: URL) -> [Int] {
        MediaOrigin.requests(for: url).map { request in
            request.range.flatMap { Int($0.dropFirst("bytes=".count).split(separator: "-").first ?? "") } ?? 0
        }
    }

    // Guards the `.video` branch of `MediaPrefetch.warm`, which fills the store the player reads.
    @Test("warm then play reuses the warmed bytes")
    func warmThenPlayReusesBytes() async throws {
        MediaOrigin.install()
        MediaServices.override(videoSession: MediaOrigin.session())
        defer { MediaOrigin.end() }
        let video = MediaOrigin.url("warm.mp4")
        MediaOrigin.set(.status(200, try testkitAsset("movie.mp4")), for: video)

        await MediaPrefetch.warm(video.absoluteString, kind: .video, bytes: Self.warmBytes)
        #expect(MediaOrigin.requests(for: video).count == 1)

        let frames = CallCount()
        let window = MediaStage.mount(MediaVideo(url: video.absoluteString, onFirstFrame: { frames.value += 1 }))
        defer { ComponentTestHost.unmount(window) }
        #expect(await waitUntilMedia { frames.value > 0 })

        // The warm is the log's first request; nothing after it asks for a warmed byte again.
        let starts = rangeStarts(video)
        #expect(starts.first == 0)
        #expect(starts.dropFirst().allSatisfy { $0 >= Self.warmBytes })
    }

    // Fails if the image warm goes to any cache but the one the wrapper draws from (the picture would download twice).
    @Test("warm then draw an image makes one request")
    func warmThenDrawImageIsOneRequest() async throws {
        MediaOrigin.install()
        defer { MediaOrigin.end() }
        let image = MediaOrigin.url("warm-image-\(UUID().uuidString).png")
        MediaOrigin.set(.status(200, solidPNG(.red)), for: image)

        await MediaPrefetch.warm(image.absoluteString, kind: .image)
        #expect(MediaOrigin.requests(for: image).count == 1)

        let drawn = CallCount()
        let window = MediaStage.mount(MediaImage(url: image.absoluteString, onSuccess: { drawn.value += 1 }))
        defer { ComponentTestHost.unmount(window) }
        #expect(await waitUntilMedia { drawn.value > 0 })
        try await Task.sleep(nanoseconds: 500_000_000)
        #expect(MediaOrigin.requests(for: image).count == 1, "the draw read the warmed picture")
    }

    /// A looping two-frame GIF (red, then blue, one second each).
    private static func twoFrameGIF() throws -> Data {
        let data = NSMutableData()
        let dest = try #require(CGImageDestinationCreateWithData(data, "com.compuserve.gif" as CFString, 2, nil))
        CGImageDestinationSetProperties(dest, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        for color in [UIColor.red, UIColor.blue] {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let frame = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 20), format: format).image { context in
                color.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 40, height: 20))
            }
            CGImageDestinationAddImage(
                dest, try #require(frame.cgImage),
                [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 1.0]] as CFDictionary)
        }
        CGImageDestinationFinalize(dest)
        return data as Data
    }

    // Fails if the image warm decodes into the memory cache: an animated picture stored there is a plain decoded image
    // the wrapper draws frozen on its first frame (a warmed neighbour story page would never animate).
    @Test("a warmed animated image still animates when drawn, with one request")
    func warmedGIFAnimates() async throws {
        MediaOrigin.install()
        defer { MediaOrigin.end() }
        let image = MediaOrigin.url("warm-gif-\(UUID().uuidString).gif")
        MediaOrigin.set(.status(200, try Self.twoFrameGIF()), for: image)

        await MediaPrefetch.warm(image.absoluteString, kind: .image)
        #expect(MediaOrigin.requests(for: image).count == 1)

        let drawn = CallCount()
        let window = MediaStage.image(url: image.absoluteString, fit: .contain, onSuccess: { drawn.value += 1 })
        defer { ComponentTestHost.unmount(window) }
        #expect(await waitUntilMedia { drawn.value > 0 })
        ComponentTestHost.drainRunLoop(for: 0.3)
        let first = ComponentTestHost.settledImage(of: window).pngData()
        ComponentTestHost.drainRunLoop(for: 1.1)
        let later = ComponentTestHost.settledImage(of: window).pngData()
        #expect(first != later, "the frames change: the picture plays")
        #expect(MediaOrigin.requests(for: image).count == 1, "the draw read the warmed bytes")
    }
}
}
