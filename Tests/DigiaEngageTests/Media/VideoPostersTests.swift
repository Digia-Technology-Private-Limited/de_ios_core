import Foundation
import Testing

@testable import DigiaEngage

@Suite("Video posters map", .tags(.media, .unit))
struct VideoPostersTests {
    private static let stored = "https://cdn.shop.in/v/my offer é.mp4?quality=hd"

    private func posters(_ key: String = stored) -> VideoPosters {
        VideoPosters.from([key: ["url": "https://cdn.digia.tech/p/1.jpg"]])
    }

    // Fails if the lookup keys the URL as it came (no signing parameters removed), or keys it through
    // `URL(string:)`, which percent-encodes the space and the `é`: either misses the stored key.
    @Test("a signed URL with a space and non-ASCII text finds the poster stored under its stripped key")
    func signedUrlFindsStrippedKey() {
        let signed = "https://cdn.shop.in/v/my offer é.mp4?X-Amz-Signature=ab12&quality=hd&X-Amz-Expires=3600"
        #expect(posters().poster(forVideoUrl: signed)?.url == "https://cdn.digia.tech/p/1.jpg")
        #expect(posters().poster(forVideoUrl: "https://cdn.shop.in/v/my offer é.mp4?quality=sd") == nil)
    }

    @Test("the video URL is trimmed before it is keyed; an unresolved {{ variable }} has no poster")
    func trimsAndSkipsTemplates() {
        let map = posters()
        #expect(map.poster(forVideoUrl: "  \n" + Self.stored + "\n ") != nil)
        #expect(posters("https://cdn.shop.in/{{id}}.mp4").poster(forVideoUrl: "https://cdn.shop.in/{{id}}.mp4") == nil)
        #expect(map.poster(forVideoUrl: "   ") == nil)
    }
}
