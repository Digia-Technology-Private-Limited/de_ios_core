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
}
