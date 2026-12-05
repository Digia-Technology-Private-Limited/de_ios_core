import Foundation
import Testing

#if canImport(DigiaEngage)
    @testable import DigiaEngage
#endif

/// Guards which strings the cache treats as media. A link in an action must never be downloaded.
@Suite("Splash media walker", .tags(.unit, .splash))
struct SplashMediaTests {
    @Test("media sources are found wherever they sit, and actions are left alone")
    func findsOnlyMedia() {
        let json: [String: Any] = [
            "background": ["type": "image", "source": ["url": "https://x.test/bg.png", "darkUrl": "https://x.test/bg-dark.png"]],
            "children": [
                ["type": "lottie", "props": ["source": ["value": ["url": "https://x.test/a.json"]]]],
                ["type": "button", "props": ["actions": [["type": "openUrl", "url": "https://x.test/pay"]]]],
                ["type": "image", "props": ["source": ["url": "data:image/png;base64,AAAA"]]],
                ["type": "image", "props": ["source": ["url": "https://x.test/bg.png"]]],
            ],
        ]
        #expect(Set(SplashMedia.urls(in: json)) == [
            "https://x.test/bg.png", "https://x.test/bg-dark.png", "https://x.test/a.json",
        ])
        #expect(SplashMedia.urls(in: json).count == 3, "a repeated URL is listed once")
        #expect(!SplashMedia.urls(in: json).contains("https://x.test/pay"))
    }

    @Test("rewriting replaces only mapped media URLs, including a wrapped source")
    func rewrites() throws {
        let json: [String: Any] = [
            "a": ["source": ["value": ["url": "https://x.test/a.json"]]],
            "b": ["source": ["url": "https://x.test/b.png"]],
            "link": ["url": "https://x.test/a.json"],
        ]
        let out = try #require(
            SplashMedia.rewrite(json) { $0 == "https://x.test/a.json" ? "file:///local/a.json" : nil } as? [String: Any])
        let text = String(data: try JSONSerialization.data(withJSONObject: out, options: [.sortedKeys, .withoutEscapingSlashes]), encoding: .utf8) ?? ""
        #expect(text.contains("file:///local/a.json"))
        #expect(text.contains("https://x.test/b.png"))
        #expect(text.contains("\"link\":{\"url\":\"https://x.test/a.json\"}"))
    }

    @Test("a video with no props.poster takes the backend's videoPosters entry, found by the video's cache key")
    func posterFromVideoPosters() throws {
        let poster: [String: Any] = ["url": "https://x.test/p.jpg", "placeholder": ["type": "blurhash", "blurHash": "LEHV6nWB2yk8"]]
        let video: [String: Any] = ["type": "digia/videoPlayer", "props": ["source": ["url": "https://x.test/v.mp4?id=1&X-Amz-Signature=abc"]]]
        let campaign: [String: Any] = ["templateConfig": ["children": [video]], "videoPosters": ["https://x.test/v.mp4?id=1": poster]]
        #expect(SplashMedia.urls(in: campaign).contains("https://x.test/p.jpg"))
        let out = try #require(
            SplashMedia.rewrite(campaign) { $0 == "https://x.test/p.jpg" ? "file:///local/p.jpg" : nil } as? [String: Any])
        let text = String(data: try JSONSerialization.data(withJSONObject: out, options: [.sortedKeys, .withoutEscapingSlashes]), encoding: .utf8) ?? ""
        #expect(text.contains("\"poster\":{\"placeholder\":{\"blurHash\":\"LEHV6nWB2yk8\",\"type\":\"blurhash\"},\"url\":\"file:///local/p.jpg\"}"))
    }
}
