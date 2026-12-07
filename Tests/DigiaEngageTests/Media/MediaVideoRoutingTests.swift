import AVFoundation
import Foundation
import SwiftUI
import Testing
import UIKit

@testable import DigiaEngage
@testable import DigiaVideoEngine

// T3: each legacy video surface plays through `MediaVideo`. The proof is the request log: only
// `MediaVideo`'s range-cache loader reads through `MediaServices`' video session, which the fake
// origin is routed to; a surface's own `AVPlayerItem(url:)` never reaches it.

// OD-15: every `MediaVideo` borrows its player from the pool, a node with no key of its own
// borrowing under a key it makes up.

@MainActor
private final class CanvasDarkModel: ObservableObject {
    @Published var isDark = false
}

@MainActor
private final class ShowAgainBox: ObservableObject {
    @Published var tick = 0
}

/// A video with sound that a surface shows again by bumping `showAgain` (the PiP's expand or play).
private struct ShowAgainHost: View {
    @ObservedObject var box: ShowAgainBox
    let url: String

    var body: some View {
        MediaVideo(
            url: url, muted: false, volume: 0.01, autoplay: true, tapToPlayWhenLost: true, playerKey: "lost-user",
            showAgain: box.tick)
    }
}

private struct CanvasVideoHost: View {
    @ObservedObject var model: CanvasDarkModel
    let light: URL
    let dark: URL

    var body: some View {
        let widget = CampaignCanvasWidget.video(
            box: .none,
            source: CampaignCanvasMediaSource(url: light.absoluteString, darkUrl: dark.absoluteString, placeholder: nil),
            autoplay: false, loop: false, muted: true, showControls: false, fit: "cover")
        var stage = CampaignCanvasStage(
            canvas: CampaignCanvas(
                version: 2, width: 240, height: 120, background: .solid(.literal("#FF000000")),
                children: [.widget(id: "video", rect: CampaignCanvasRect(x: 0, y: 0, width: 240, height: 120), widget: widget)]),
            authoredCornerRadius: 0, isDark: model.isDark, showBackground: true, onAction: { _ in })
        stage.animateWidgetsOnAppear = false
        return stage
    }
}

/// A canvas of 120 x 120 video widgets side by side, each with its own URL; `variables` resolve
/// `{{...}}` in them.
private func canvasVideoStage(
    urls: [String], loop: Bool = false, autoplay: Bool = false, variables: VariableContext? = nil
) -> some View {
    var stage = CampaignCanvasStage(
        canvas: CampaignCanvas(
            version: 2, width: 240, height: 120, background: .solid(.literal("#FF000000")),
            children: urls.enumerated().map { index, url in
                .widget(
                    id: "video-\(index)",
                    rect: CampaignCanvasRect(x: CGFloat(index) * 120, y: 0, width: 120, height: 120),
                    widget: .video(
                        box: .none,
                        source: CampaignCanvasMediaSource(url: url, darkUrl: nil, placeholder: nil),
                        autoplay: autoplay, loop: loop, muted: true, showControls: false, fit: "cover"))
            }),
        authoredCornerRadius: 0, isDark: false, showBackground: true, onAction: { _ in })
    stage.animateWidgetsOnAppear = false
    return stage.environment(\.digiaVariables, variables)
}

extension RenderedUITests {
@MainActor
@Suite("MediaVideo routing", .serialized, .tags(.media, .component))
struct MediaVideoRoutingTests {
    // Guards the `MediaVideo(...)` call in `CanvasVideoRenderer.body`.
    @Test("a canvas video plays the theme's source through MediaVideo")
    func canvasVideoRoutesThroughMediaVideo() async throws {
        MediaOrigin.install()
        MediaServices.override(videoSession: MediaOrigin.session())
        defer { MediaOrigin.end() }
        for isDark in [false, true] {
            let light = MediaOrigin.url("light.mp4")
            let dark = MediaOrigin.url("dark.mp4")
            MediaOrigin.set(.status(200, try testkitAsset("movie.mp4")), for: light)
            MediaOrigin.set(.status(200, try testkitAsset("movie.mp4")), for: dark)
            let widget = CampaignCanvasWidget.video(
                box: .none,
                source: CampaignCanvasMediaSource(url: light.absoluteString, darkUrl: dark.absoluteString, placeholder: nil),
                autoplay: false, loop: false, muted: true, showControls: true, fit: "cover")
            var stage = CampaignCanvasStage(
                canvas: CampaignCanvas(
                    version: 2, width: 240, height: 120, background: .solid(.literal("#FF000000")),
                    children: [.widget(id: "video", rect: CampaignCanvasRect(x: 0, y: 0, width: 240, height: 120), widget: widget)]),
                authoredCornerRadius: 0, isDark: isDark, showBackground: true, onAction: { _ in })
            stage.animateWidgetsOnAppear = false

            let window = MediaStage.mount(stage)
            let chosen = isDark ? dark : light
            let other = isDark ? light : dark
            #expect(await waitUntilMedia { !MediaOrigin.requests(for: chosen).isEmpty })
            #expect(MediaOrigin.requests(for: other).isEmpty)
            ComponentTestHost.unmount(window)
        }
    }

    // Guards `interpolate(...)` in `CanvasVideoRenderer.url`: a `{{variable}}` in the URL is
    // resolved before the player is built, so the resolved URL is fetched and nothing is reported.
    @Test("a canvas video's URL variables resolve before its player is built")
    func canvasVideoResolvesItsURLVariables() async throws {
        MediaOrigin.install()
        MediaServices.override(videoSession: MediaOrigin.session())
        defer { MediaOrigin.end() }
        let recorder = HealthRecorder()
        let resolved = MediaOrigin.url("resolved-clip.mp4")
        MediaOrigin.set(.status(200, try testkitAsset("movie.mp4")), for: resolved)
        let template = "https://\(MediaOrigin.host)/\(resolved.pathComponents[1])/{{clip}}.mp4"

        let window = MediaStage.mount(canvasVideoStage(
            urls: [template],
            variables: VariableContext(values: ["clip": "resolved-clip"], types: ["clip": "string"])))
        defer { ComponentTestHost.unmount(window) }

        #expect(await waitUntilMedia { !MediaOrigin.requests(for: resolved).isEmpty })
        #expect(recorder.all.isEmpty, "not reported as an unusable URL")
    }

    // Guards `CanvasVideoRenderer.body` handing a blank URL to `MediaVideo` instead of skipping it:
    // the canvas video reports `invalid_url` once, builds no player and fetches nothing.
    @Test("a canvas video with an empty URL reports invalid_url once and builds no player")
    func canvasVideoWithAnEmptyURLReportsInvalidURL() async {
        MediaOrigin.install()
        MediaServices.override(videoSession: MediaOrigin.session())
        defer { MediaOrigin.end() }
        let recorder = HealthRecorder()
        let pool = MediaServices.current.videoPool

        let window = MediaStage.mount(canvasVideoStage(urls: [""]))
        defer { ComponentTestHost.unmount(window) }
        _ = await waitUntilMedia(timeout: 0.5) { false }

        #expect(recorder.all == [.init(campaignKey: MediaStage.campaign, kind: .video, cause: "invalid_url")])
        #expect(pool.livePlayerCount == 0)
        #expect(MediaOrigin.totalRequestCount() == 0)
    }

    // Guards `NudgeVideoView.body` handing a blank URL to `MediaVideo` inside its frame (bugs 1, 8):
    // the nudge video reports `invalid_url` once and keeps its authored 60 pt height, where it
    // used to draw nothing and collapse the dialog.
    @Test("a nudge video with an empty URL reports invalid_url once and keeps its authored height")
    func nudgeVideoWithAnEmptyURLKeepsItsBox() async throws {
        MediaOrigin.install()
        MediaServices.override(videoSession: MediaOrigin.session())
        defer { MediaOrigin.end() }
        let recorder = HealthRecorder()
        let column = try #require(NudgeParser().parse([
            "layout": [
                "type": "digia/column",
                "children": [[
                    "type": "digia/videoPlayer",
                    "props": ["url": "", "height": 60],
                ]],
            ],
        ]))

        let window = MediaStage.mount(NudgeColumnContent(column: column, onDismiss: {}))
        defer { ComponentTestHost.unmount(window) }
        #expect(await waitUntilMedia { !recorder.all.isEmpty })
        _ = await waitUntilMedia(timeout: 0.3) { false }

        #expect(recorder.all == [.init(campaignKey: MediaStage.campaign, kind: .video, cause: "invalid_url")])
        let host = UIHostingController(rootView: NudgeColumnContent(column: column, onDismiss: {}))
        #expect(host.sizeThatFits(in: CGSize(width: 300, height: 1_000)).height == 60)
        #expect(MediaOrigin.totalRequestCount() == 0)
    }

    // Guards `loop` reaching the player from each surface (`CanvasVideoRenderer`, the nudge's video
    // props): a looping video that ends starts over. That only the item that ended restarts, and how the
    // end is observed, is the engine's (`DigiaVideoPlayerDeviceTests`).
    @Test("a looping video starts over at its end", arguments: ["canvas", "nudge"])
    func loopRestartsAtTheEnd(surface: String) async throws {
        MediaOrigin.install()
        MediaServices.override(videoSession: MediaOrigin.session())
        defer { MediaOrigin.end() }
        let video = MediaOrigin.url("loop-a.mp4")
        MediaOrigin.set(.status(200, try testkitAsset("movie.mp4")), for: video)
        let pool = MediaServices.current.videoPool
        let window: UIWindow
        if surface == "canvas" {
            window = MediaStage.mount(canvasVideoStage(urls: [video.absoluteString], loop: true, autoplay: true))
        } else {
            let column = try #require(NudgeParser().parse([
                "layout": [
                    "type": "digia/column",
                    "children": [[
                        "type": "digia/videoPlayer",
                        "props": ["url": video.absoluteString, "autoPlay": true, "looping": true, "height": 60],
                    ] as [String: Any]],
                ],
            ]))
            window = MediaStage.mount(NudgeColumnContent(column: column, onDismiss: {}))
        }
        defer { ComponentTestHost.unmount(window) }
        #expect(await waitUntilMedia { pool.heldKeys.count == 1 })
        let ending = try #require(pool.heldKeys.compactMap { pool.heldPlayer(for: $0) }.first)
        #expect(await waitUntilMedia { ending.avPlayer.currentTime().seconds > 0.3 }, "it is playing")
        let duration = try #require(ending.avPlayer.currentItem?.duration.seconds)
        #expect(await ending.avPlayer.seek(to: CMTime(seconds: duration - 0.4, preferredTimescale: 600)))

        #expect(await waitUntilMedia(timeout: 6) { ending.avPlayer.currentTime().seconds < 2 && ending.avPlayer.rate > 0 }, "it started over")
    }

    // Guards `tapToPlayWhenLost: true` in `CanvasVideoRenderer` and `NudgeVideoView`, and `MediaVideoTapToPlay`
    // in `MediaVideoContent`: a canvas or nudge video whose player another video took (a decoder-busy
    // replacement) draws a play button on its still, and activating it borrows again, so the button goes.
    // Fails if either surface drops the prop, the glyph is not drawn, or the tap stops calling
    // `showing.setPlaying(true)`.
    @Test("a canvas or nudge video that lost its player to another shows a play button, and a tap plays it again", arguments: ["canvas", "nudge"])
    func lostVideoShowsPlayButtonAndTapPlaysAgain(surface: String) async throws {
        defer { MediaOrigin.end() }
        let (window, busy, busyPlayer, key) = try await mountLostVideoSurface(surface, tapToPlay: true)
        defer { ComponentTestHost.unmount(window); ComponentTestHost.unmount(busy) }
        let pool = MediaServices.current.videoPool
        #expect(Self.playButton(in: window) == nil, "a video with its player has no play button")

        simulateDecoderBusy(busyPlayer)

        #expect(await waitUntilMedia { pool.heldPlayer(for: key) == nil }, "the busy video took its player")
        #expect(await waitUntilMedia { Self.playButton(in: window) != nil }, "the lost video offers to play")
        let button = try #require(Self.playButton(in: window))
        let image = ComponentTestHost.renderImage(of: window)
        #expect(
            pixelColor(of: image, atX: Int(button.accessibilityFrame.midX), y: Int(button.accessibilityFrame.midY))
                .map { colorsNearly($0, .white, tolerance: 0.1) } ?? false,
            "with the glyph at the middle of its box, over the dark still")

        #expect(button.accessibilityActivate())

        #expect(await waitUntilMedia { pool.heldPlayer(for: key) != nil }, "the tap borrowed a player again")
        #expect(await waitUntilMedia { Self.playButton(in: window) == nil }, "and the button is gone")
    }

    // Guards `showing.userPlay()` in `MediaVideoTapToPlay`'s tap and in `.onChange(of: video.showAgain)` of
    // `MediaVideoContent`: a person playing a video again is the user's choice, so its sound takes the
    // sound from another Digia video's user choice. With `setPlaying(true)` it would be authored and refused.
    @Test("playing a lost video again, by a tap on its play button or by showing it again, takes the sound", arguments: ["tap", "showAgain"])
    func playingAgainIsTheUsers(trigger: String) async throws {
        defer { MediaOrigin.end() }
        ComponentTestHost.enableAccessibilityAutomation()
        MediaOrigin.install()
        MediaServices.override(videoSession: MediaOrigin.session())
        let video = MediaOrigin.url("lost-user-\(trigger).mp4")
        let stuck = MediaOrigin.url("lost-user-busy.mp4")
        MediaOrigin.set(.status(200, try testkitAsset("movie.mp4")), for: video)
        MediaOrigin.set(.status(200, Data()), for: stuck, held: true)
        let pool = MediaServices.current.videoPool
        let box = ShowAgainBox()
        let window = MediaStage.mount(ShowAgainHost(box: box, url: video.absoluteString))
        defer { ComponentTestHost.unmount(window) }
        #expect(await waitUntilMedia { pool.heldKeys.count == 1 })
        let key = try #require(pool.heldKeys.first)
        #expect(await waitUntilMedia { pool.sound.hasOwner }, "the video with sound plays and owns it")
        let busy = MediaStage.mount(MediaVideo(url: stuck.absoluteString, autoplay: true, playerKey: "lost-busy"))
        defer { ComponentTestHost.unmount(busy) }
        #expect(await waitUntilMedia { pool.heldPlayer(for: "lost-busy") != nil })
        simulateDecoderBusy(try #require(pool.heldPlayer(for: "lost-busy")))
        #expect(await waitUntilMedia { pool.heldPlayer(for: key) == nil && !pool.sound.hasOwner }, "it lost its player and let go of the sound")
        let rival = RivalSoundClaimant()
        #expect(pool.sound.claim(rival, reason: .user))

        if trigger == "tap" {
            #expect(await waitUntilMedia { Self.playButton(in: window) != nil })
            #expect(try #require(Self.playButton(in: window)).accessibilityActivate())
        } else {
            box.tick += 1
        }

        #expect(await waitUntilMedia { rival.timesTaken == 1 }, "the user's play took the sound from the other user's owner")
        let player = try #require(pool.heldPlayer(for: key))
        #expect(!player.avPlayer.isMuted)
    }

    // Guards the `tapToPlayWhenLost` condition in `MediaVideoContent` (default off): a video that did not
    // ask for it (a story page, a rail card) shows no play button when it loses its player.
    @Test("a video that did not ask for tap to play shows no play button when it loses its player")
    func noPlayButtonWithoutTapToPlay() async throws {
        defer { MediaOrigin.end() }
        let (window, busy, busyPlayer, key) = try await mountLostVideoSurface("plain", tapToPlay: false)
        defer { ComponentTestHost.unmount(window); ComponentTestHost.unmount(busy) }
        let pool = MediaServices.current.videoPool

        simulateDecoderBusy(busyPlayer)

        #expect(await waitUntilMedia { pool.heldPlayer(for: key) == nil }, "the busy video took its player")
        _ = await waitUntilMedia(timeout: 0.5) { false }
        #expect(Self.playButton(in: window) == nil)
    }

    /// A playing video of `surface` ("canvas", "nudge", or a bare `MediaVideo` for "plain"), and a second
    /// video whose bytes never arrive, so its item is not ready when the OS says no decoder is free: the
    /// player of the first is the one a decoder-busy replacement takes. Answers the first's window, the
    /// second's window and player, and the first's pool key.
    private func mountLostVideoSurface(_ surface: String, tapToPlay: Bool) async throws
        -> (UIWindow, UIWindow, DigiaVideoPlayer, String)
    {
        ComponentTestHost.enableAccessibilityAutomation()
        MediaOrigin.install()
        MediaServices.override(videoSession: MediaOrigin.session())
        let video = MediaOrigin.url("lost-\(surface).mp4")
        let stuck = MediaOrigin.url("lost-busy.mp4")
        MediaOrigin.set(.status(200, try testkitAsset("movie.mp4")), for: video)
        MediaOrigin.set(.status(200, Data()), for: stuck, held: true)
        let pool = MediaServices.current.videoPool
        let window: UIWindow
        switch surface {
        case "canvas":
            window = MediaStage.mount(canvasVideoStage(urls: [video.absoluteString], autoplay: true))
        case "nudge":
            let column = try #require(NudgeParser().parse([
                "layout": [
                    "type": "digia/column",
                    "children": [[
                        "type": "digia/videoPlayer",
                        "props": ["url": video.absoluteString, "autoPlay": true, "height": 120],
                    ] as [String: Any]],
                ],
            ]))
            window = MediaStage.mount(NudgeColumnContent(column: column, onDismiss: {}))
        default:
            window = MediaStage.mount(MediaVideo(
                url: video.absoluteString, autoplay: true, tapToPlayWhenLost: tapToPlay, playerKey: "lost-plain"))
        }
        #expect(await waitUntilMedia { pool.heldKeys.count == 1 })
        let key = try #require(pool.heldKeys.first)
        #expect(await waitUntilMedia { (pool.heldPlayer(for: key)?.avPlayer.currentTime().seconds ?? 0) > 0.3 }, "it is playing")
        let busy = MediaStage.mount(MediaVideo(url: stuck.absoluteString, autoplay: true, playerKey: "lost-busy"))
        #expect(await waitUntilMedia { pool.heldPlayer(for: "lost-busy") != nil })
        return (window, busy, try #require(pool.heldPlayer(for: "lost-busy")), key)
    }

    /// The accessibility node of the play button in `window`, nil when none is offered.
    private static func playButton(in window: UIWindow) -> NSObject? {
        func find(_ root: Any) -> NSObject? {
            if let object = root as? NSObject, object.accessibilityLabel == "Play video",
               object.accessibilityTraits.contains(.button) {
                return object
            }
            if let view = root as? UIView {
                for element in view.accessibilityElements ?? [] {
                    if let found = find(element) { return found }
                }
                for subview in view.subviews {
                    if let found = find(subview) { return found }
                }
            }
            for child in Mirror(reflecting: root).children where child.label == "children" {
                for sub in child.value as? [NSObject] ?? [] {
                    if let found = find(sub) { return found }
                }
            }
            return nil
        }
        return window.rootViewController.flatMap { find($0.view as Any) }
    }

    // Guards `key ?? ownKey` in `MediaVideoPlayback.open` and the `own` discard in `close` (OD-15):
    // a nudge has no node key, so it borrows under one of its own and its player is destroyed, not
    // parked, when the nudge goes.
    @Test("a nudge video takes a pool player under its own key and destroys it on unmount")
    func nudgeVideoTakesAPoolPlayerAndDestroysItOnUnmount() async throws {
        MediaOrigin.install()
        MediaServices.override(videoSession: MediaOrigin.session())
        defer { MediaOrigin.end() }
        let video = MediaOrigin.url("nudge-pool.mp4")
        MediaOrigin.set(.status(200, try testkitAsset("movie.mp4")), for: video)
        let pool = MediaServices.current.videoPool
        let column = try #require(NudgeParser().parse([
            "layout": [
                "type": "digia/column",
                "children": [[
                    "type": "digia/videoPlayer",
                    "props": ["url": video.absoluteString, "autoPlay": false, "height": 120],
                ]],
            ],
        ]))

        let window = MediaStage.mount(NudgeColumnContent(column: column, onDismiss: {}))
        #expect(await waitUntilMedia { pool.heldKeys.count == 1 })
        #expect(pool.heldKeys.allSatisfy { $0.hasPrefix("media-video-") })

        ComponentTestHost.unmount(window)
        #expect(await waitUntilMedia { pool.heldKeys.isEmpty })
        #expect(pool.livePlayerCount == 0, "destroyed, not kept idle")
    }

    // Guards `playerKey` in `CanvasVideoRenderer` and the `.environment(\.digiaCanvasChildId, id)`
    // in `CanvasChildView` (OD-15): the key is the campaign plus the canvas child's id, so a
    // remount gets its player back.
    @Test("a canvas video takes a pool player under its canvas key and gives it back on unmount")
    func canvasVideoTakesAPoolPlayerUnderItsCanvasKey() async throws {
        MediaOrigin.install()
        MediaServices.override(videoSession: MediaOrigin.session())
        defer { MediaOrigin.end() }
        let light = MediaOrigin.url("canvas-pool-light.mp4")
        let dark = MediaOrigin.url("canvas-pool-dark.mp4")
        MediaOrigin.set(.status(200, try testkitAsset("movie.mp4")), for: light)
        let pool = MediaServices.current.videoPool

        let window = MediaStage.mount(CanvasVideoHost(model: CanvasDarkModel(), light: light, dark: dark))
        let key = "canvas-video-\(MediaStage.campaign)-video"
        #expect(await waitUntilMedia { pool.heldKeys == [key] })

        ComponentTestHost.unmount(window)
        #expect(await waitUntilMedia { pool.heldKeys.isEmpty })
        #expect(pool.livePlayerCount == 1, "kept for a remount under the same key")
    }
}
}
