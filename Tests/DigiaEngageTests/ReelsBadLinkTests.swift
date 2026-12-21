import SwiftUI
import Testing

@testable import DigiaEngage

extension RenderedUITests {
    @MainActor
    @Suite("Reels with unusable links", .serialized, .tags(.integration, .media))
    struct ReelsBadLinkTests {
        private final class Recorder: ReelsPlayerObserver {
            var frames: [Int] = []
            var failedLandings: [Int] = []

            func onFirstFrame(_ page: Int) { frames.append(page) }
            func onFailedLanded(_ page: Int) { failedLandings.append(page) }
        }

        // A case-sensitive scheme check in reelsMediaLink rejects this otherwise playable media.
        @Test("uppercase HTTPS reaches the real media loader", arguments: ["video", "image"])
        func uppercaseHTTPSLoads(type: String) async throws {
            MediaOrigin.install()
            MediaServices.override(videoSession: MediaOrigin.session())
            defer { MediaOrigin.end() }
            let isImage = type == "image"
            let lower = MediaOrigin.url(isImage ? "good.png" : "good.mp4")
            let upper = try #require(URL(string: "HTTPS" + lower.absoluteString.dropFirst("https".count)))
            let data = try testkitAsset(isImage ? "tint-star-icon.png" : "movie.mp4")
            MediaOrigin.set(.status(200, data), for: lower)
            MediaOrigin.set(.status(200, data), for: upper)
            let reel = Reel(
                id: "good", videoUrl: isImage ? nil : upper.absoluteString,
                posterUrl: nil, overlay: nil, imageUrl: isImage ? upper.absoluteString : nil)
            let recorder = Recorder()
            let window = MediaStage.mount(ReelsPlayer(
                reels: [reel], startIndex: 0, config: ReelsPlayerConfig(), host: ReelsPlayerHost(observer: recorder)))
            defer { ComponentTestHost.unmount(window) }

            #expect(await waitUntilMedia(timeout: 4) { recorder.frames.contains(0) })
            #expect(recorder.failedLandings.isEmpty)
        }

        // Restoring the parser's link filter drops the middle page. Bypassing either page's
        // invalid URL path, or retrying an ATS rejection, prevents the real player from reporting it.
        @Test("an unusable middle reel retains index 1 and promptly reports a final failure",
              arguments: ["video", "image"], ["", "https://", "ftp://cdn.test/reel", "http://cdn.test/reel", "ats"])
        func middleReelFails(type: String, badLink: String) async throws {
            MediaOrigin.install()
            let health = ReelsImagePageLoadTests.HealthLog()
            MediaServices.override(reportHealth: health.record, videoSession: MediaOrigin.session())
            defer { MediaOrigin.end() }
            let isImage = type == "image"
            let path = isImage ? "reel.png" : "reel.mp4"
            let blocked = MediaOrigin.url(path)
            MediaOrigin.set(.fail(.appTransportSecurityRequiresSecureConnection), for: blocked)
            let link = badLink == "ats" ? blocked.absoluteString : badLink
            let good = MediaOrigin.url("good.png")
            MediaOrigin.set(.status(200, try testkitAsset("tint-star-icon.png")), for: good)
            let first = ["id": "first", "type": "image", "imageUrl": good.absoluteString]
            let middle = ["id": "bad", "type": type, isImage ? "imageUrl" : "videoUrl": link]
            let last = ["id": "last", "type": "image", "imageUrl": good.absoluteString]
            let result = try ReelsConfig.fromJson([
                "entry": ["kind": "direct"],
                "reels": [first, middle, last],
            ], campaignKey: "d33")
            guard case let .ok(config) = result else {
                Issue.record("The authored list did not produce a playable config")
                return
            }
            try #require(config.reels.map(\.id) == ["first", "bad", "last"])

            let recorder = Recorder()
            let window = MediaStage.mount(ReelsPlayer(
                reels: config.reels, startIndex: 1, config: config.player,
                host: ReelsPlayerHost(observer: recorder)
            ).environment(\.digiaCampaignKey, "d33"))
            defer { ComponentTestHost.unmount(window) }

            #expect(await waitUntilMedia(timeout: 2) { recorder.failedLandings == [1] })
            #expect(!recorder.frames.contains(1))
            #expect(health.all.contains("d33 \(type) invalid_url"))
            if badLink == "ats" {
                #expect(!MediaOrigin.requests(for: blocked).isEmpty)
            }
        }
    }
}
