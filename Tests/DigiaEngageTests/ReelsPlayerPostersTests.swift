import SwiftUI
import Testing

@testable import DigiaEngage

/// The `videoPosters` a reels player is handed reach the video in its chrome canvas (reels plan I6, P0r3-08, review
/// P3i-r1-06): the chrome is drawn beside the pager, not inside it. Nested in `RenderedUITests`: it installs `MediaOrigin`.
extension RenderedUITests {
@MainActor
@Suite("Reels player posters", .serialized, .tags(.integration, .media))
struct ReelsPlayerPostersTests {
    private func chromeWithVideo(_ video: String) throws -> CampaignCanvas {
        try CampaignCanvasParser().parse([
            "version": 2, "canvasWidth": 240, "canvasHeight": 120,
            "background": ["type": "solid", "color": ["value": "#00000000"]],
            "children": [[
                "kind": "widget", "id": "video", "rect": ["x": 0, "y": 0, "width": 1, "height": 1],
                "widget": [
                    "id": "v", "type": "digia/videoPlayer",
                    "props": ["source": ["url": video], "fit": "contain", "showControls": false],
                ],
            ]],
        ])
    }

    // Fails if the override stops reaching the chrome layer: a `direct` player (no presenting view) would show its chrome
    // video with no poster, because the posters come only through the environment.
    @Test("the posters a player is handed reach a video in its chrome", arguments: [true, false])
    func postersReachTheChrome(handed: Bool) async throws {
        MediaOrigin.install()
        MediaServices.override(videoSession: MediaOrigin.session())
        defer { MediaOrigin.end() }
        let chromeVideo = MediaOrigin.url("chrome-video.mp4")
        let poster = MediaOrigin.url("tint-star-icon.png")
        MediaOrigin.set(.status(200, Data()), for: chromeVideo, held: true)
        MediaOrigin.set(.status(200, try testkitAsset("tint-star-icon.png")), for: poster)
        let reelVideo = MediaOrigin.url("reel-video.mp4")
        MediaOrigin.set(.status(200, Data()), for: reelVideo, held: true)

        let posters = VideoPosters.from([chromeVideo.absoluteString: ["url": poster.absoluteString]])
        let reels = [Reel(id: "a", videoUrl: reelVideo.absoluteString, posterUrl: nil, overlay: nil)]
        let window = MediaStage.mount(ReelsPlayer(
            reels: reels, startIndex: 0, config: ReelsPlayerConfig(), chrome: try chromeWithVideo(chromeVideo.absoluteString),
            videoPosters: handed ? posters : nil))
        defer { ComponentTestHost.unmount(window) }

        #expect(await waitUntilMedia { !MediaOrigin.requests(for: chromeVideo).isEmpty }, "the chrome's video opens")
        if handed {
            #expect(await waitUntilMedia { !MediaOrigin.requests(for: poster).isEmpty }, "and asks for its poster")
        } else {
            try? await Task.sleep(nanoseconds: 800_000_000)
            #expect(MediaOrigin.requests(for: poster).isEmpty, "without a map there is no poster to ask for")
        }
        MediaOrigin.release(chromeVideo)
        MediaOrigin.release(reelVideo)
    }
}
}
