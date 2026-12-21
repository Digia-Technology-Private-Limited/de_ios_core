import Foundation
import Testing

@testable import DigiaEngage

/// What the rail tile and the full-screen viewer draw as a video's still, as `StoryThumbnail` and `StoryThumbnailStill`
/// compute it: the tile reads `storyRailItem(item)` (D20), the viewer reads `item` itself. Shared by the classic story,
/// canvas story page and reels precedence tests. These read the pure functions; the call sites that pick one or the
/// other are pinned end to end by the YAML tests: s70 (the frozen classic tile, and the inline `stories:` rail), s72 (the
/// playing tile), s71 (the viewer's stills) and f48 (the viewer, canvas and floater call sites).
enum RailPosterProbe {
    static func tile(_ item: StoryItemConfig, _ posters: VideoPosters = .empty) -> StoryThumbnailConfig? {
        storyRailItem(item).withGeneratedPoster(posters).thumbnail
    }

    static func viewer(_ item: StoryItemConfig, _ posters: VideoPosters = .empty) -> StoryThumbnailConfig? {
        item.withGeneratedPoster(posters).thumbnail
    }

    static func image(_ source: String, fit: StoryMediaFit = .cover) -> StoryThumbnailConfig {
        .image(source: source, fit: fit, placeholder: nil)
    }
}

@Suite("Rail card poster chain: classic story", .tags(.inline, .media, .unit))
struct RailPosterChainTests {
    private static let video = "https://cdn.test/a.mp4"
    private let posters = VideoPosters.from([video: ["url": "https://cdn.test/generated.jpg"]])

    private func item(
        type: String = "video", rail: Any? = nil, own: String? = nil, fit: String? = nil, ownBlurHash: String? = nil
    ) throws -> StoryItemConfig {
        var json: [String: Any] = ["type": type, "url": Self.video]
        if let rail { json["railPosterUrl"] = rail }
        if let own {
            var thumbnail: [String: Any] = ["type": "image", "src": ["imageSrc": own]]
            if let ownBlurHash { thumbnail["placeholder"] = ["type": "blurhash", "blurHash": ownBlurHash] }
            json["thumbnail"] = thumbnail
        }
        if let fit { json["thumbnailBoxFit"] = fit }
        return try #require(StoryItemConfig.fromJson(json))
    }

    // Fails if `StoryItemConfig.fromJson` stops reading `railPosterUrl` (nothing wins), reads it for any type (the image row),
    // or `railPosterUrlOf` stops lowercasing the scheme (the uppercase row) or lets an unusable value through (the bad rows).
    @Test("the tile draws railPosterUrl, else its own thumbnail, else the generated poster, else nothing; full screen never does")
    func precedence() throws {
        let rail = RailPosterProbe.image("https://cdn.test/rail.jpg", fit: .contain)
        let own = RailPosterProbe.image("https://cdn.test/own.jpg")
        let generated = RailPosterProbe.image("https://cdn.test/generated.jpg")

        // The override wins over its own thumbnail and the generated poster, in the card's own fit.
        // The item's own thumbnail has a BlurHash: the override never borrows it, the viewer keeps it.
        let blur = "LEHV6nWB2yk8pyo0adR*.7kCMdnj"
        let all = try item(rail: "https://cdn.test/rail.jpg", own: "https://cdn.test/own.jpg", fit: "contain", ownBlurHash: blur)
        #expect(RailPosterProbe.tile(all, posters) == rail)
        #expect(RailPosterProbe.viewer(all, posters)
            == .image(source: "https://cdn.test/own.jpg", fit: .cover, placeholder: ImagePlaceholder(type: .blurhash, blurHash: blur)))
        // With no override of its own, a video's own thumbnail, then the generated poster, then nothing.
        for bad: Any? in [nil, "http://cdn.test/r.jpg", "  ", "https://", 7, ["a": 1]] {
            #expect(RailPosterProbe.tile(try item(rail: bad, own: "https://cdn.test/own.jpg"), posters) == own, "\(String(describing: bad))")
            #expect(RailPosterProbe.tile(try item(rail: bad), posters) == generated, "\(String(describing: bad))")
            #expect(RailPosterProbe.tile(try item(rail: bad)) == nil, "\(String(describing: bad))")
        }
        // The override alone, ahead of the generated poster.
        #expect(RailPosterProbe.tile(try item(rail: "https://cdn.test/rail.jpg"), posters) == RailPosterProbe.image("https://cdn.test/rail.jpg"))
        #expect(RailPosterProbe.viewer(try item(rail: "https://cdn.test/rail.jpg"), posters) == generated)
        // An uppercase scheme resolves to the lowercase URL, which wins.
        let upper = try item(rail: "  HTTPS://cdn.test/rail.jpg ", own: "https://cdn.test/own.jpg")
        #expect(upper.railPosterUrl == "https://cdn.test/rail.jpg")
        #expect(RailPosterProbe.tile(upper, posters) == RailPosterProbe.image("https://cdn.test/rail.jpg"))
        // An image item parses with no override, so its tile is whatever it was.
        let picture = try item(type: "image", rail: "https://cdn.test/rail.jpg", own: "https://cdn.test/own.jpg")
        #expect(picture.railPosterUrl == nil)
        #expect(RailPosterProbe.tile(picture, posters) == own)
        // A bundle without the field is the same item as before the field existed.
        #expect(try item(own: "https://cdn.test/own.jpg").railPosterUrl == nil)
    }
}
