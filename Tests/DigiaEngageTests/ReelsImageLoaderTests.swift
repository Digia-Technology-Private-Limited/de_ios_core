import SwiftUI
import Testing

@testable import DigiaEngage

/// What the real image loader (SDWebImage through the SDK's downloader) reports for each way a picture can fail, and the
/// `failure_kind` the reels page makes of it (D17, P5). Only the HTTP layer under the loader is scripted (``MediaOrigin``), so the
/// errors are the ones `URLSession` gives and the loader's own mapping of them is the SDK's real one.
/// Nested in `RenderedUITests`: it installs `MediaOrigin`.
extension RenderedUITests {
@MainActor
@Suite("Reels image failure kinds", .serialized, .tags(.integration, .media))
struct ReelsImageLoaderTests {
    private final class Kinds: @unchecked Sendable {
        var values: [String] = []
        var errors: [String] = []
    }

    /// Draws the picture at `url` and returns the `failure_kind` it ended with (nil: it drew, or nothing came in time).
    private func kind(of url: String) async -> String? {
        let kinds = Kinds()
        let window = MediaStage.mount(MediaImage(url: url, onFailureKind: { kinds.values.append($0) }))
        defer { ComponentTestHost.unmount(window) }
        _ = await waitUntilMedia(timeout: 6) { !kinds.values.isEmpty }
        return kinds.values.first
    }

    // Fails if a status, a decode failure or a transport failure is mapped to another kind: an offline image would show the label
    // for good (Android's A11-r2-02) or a server error would spin forever.
    @Test("the loader's failures map to the P5 kinds, and every transport failure is `network`")
    func kinds() async throws {
        MediaOrigin.install()
        defer { MediaOrigin.end() }
        let table: [(String, MediaOrigin.Reply, String)] = [
            ("404", .status(404, Data()), "http_4xx"),
            ("410", .status(410, Data()), "http_4xx"),
            ("500", .status(500, Data()), "http_5xx"),
            ("503", .status(503, Data()), "http_5xx"),
            ("garbage", .status(200, Data("not a picture".utf8)), "decode"),
            ("offline", .fail(.notConnectedToInternet), "network"),
            ("refused", .fail(.cannotConnectToHost), "network"),
            ("reset", .fail(.networkConnectionLost), "network"),
            ("timeout", .fail(.timedOut), "network"),
            ("dns", .fail(.cannotFindHost), "network"),
            ("tls", .fail(.secureConnectionFailed), "network"),
        ]
        for (name, reply, expected) in table {
            let url = MediaOrigin.url("\(name).jpg")
            MediaOrigin.set(reply, for: url)
            let got = await kind(of: url.absoluteString)
            #expect(got == expected, Comment(rawValue: "\(name): \(got ?? "nil")"))
        }
    }

    // Fails if the page asks for a picture it can see is unusable instead of failing it as `invalid_url`.
    @Test("an unusable link is `invalid_url` with no request")
    func invalidURL() async {
        MediaOrigin.install()
        defer { MediaOrigin.end() }
        #expect(await kind(of: "reel.jpg") == "invalid_url")
        #expect(MediaOrigin.totalRequestCount() == 0)
    }

    // The evidence of the offline question (the real loader, a real failing transport, no scripted origin): a closed port on this
    // machine and a name that does not resolve. Both are the loader's pass-through of URLSession's own error; neither is a
    // status. The same mapping covers `NSURLErrorNotConnectedToInternet`, which `kinds` feeds through the loader.
    @Test("a real refused connection and an unresolvable name are `network`")
    func realTransportFailures() async {
        for link in ["https://127.0.0.1:1/reel.jpg", "https://reel-image.invalid/reel.jpg"] {
            let kinds = Kinds()
            let window = MediaStage.mount(MediaImage(url: link, onFailureKind: { kinds.values.append($0) }))
            defer { ComponentTestHost.unmount(window) }
            _ = await waitUntilMedia(timeout: 15) { !kinds.values.isEmpty }
            #expect(kinds.values == ["network"], Comment(rawValue: link))
        }
    }
}
}
