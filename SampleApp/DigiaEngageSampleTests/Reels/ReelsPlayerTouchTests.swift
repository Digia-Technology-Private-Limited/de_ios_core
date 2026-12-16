import AVFoundation
@testable import DigiaVideoEngine
import SwiftUI
import Testing
import UIKit

@testable import DigiaEngage

extension HostedUITests {
/// The reels page under real touches (reels plan I6): a synthesized touch through `UIApplication.sendEvent`, hit
/// tested and recognized by UIKit, over the real pager, plan, pool and a real local movie. Port of the touch cases of
/// Android `ReelsVideoPageTest`: tap pauses and resumes, a long press holds only while it lasts, a drag on the seek bar
/// holds the reel, follows the finger, lands on release and never moves the pager, a tap on the bar seeks nowhere, a
/// bottom call to action takes its own tap, the SDK's close closes once, and a swipe still moves the pager.
@Suite("Reels page touches", .serialized, .tags(.component, .media))
@MainActor
struct ReelsPlayerTouchTests {
    // Fails if a tap stops pausing the reel, or the second tap stops resuming it from where it stopped.
    @Test("a tap pauses the reel where it is and a second tap plays it on")
    func tapPausesAndResumes() async throws {
        let rig = try ReelsHostedRig()
        defer { rig.tearDown() }
        try #require(await rig.waitPlaying())

        try TouchSynthesizer.tap(at: CGPoint(x: rig.size.width / 2, y: rig.size.height / 2), in: rig.window)
        let player = try #require(rig.player())
        #expect(await rig.wait { !player.isPlaying }, "a tap pauses")
        let held = player.positionMs
        await rig.pause(0.6)
        #expect(abs(player.positionMs - held) < 60, "and it stays where it is")

        try TouchSynthesizer.tap(at: CGPoint(x: rig.size.width / 2, y: rig.size.height / 2), in: rig.window)
        #expect(await rig.wait { player.isPlaying }, "a second tap plays it again")
        #expect(player.positionMs >= held - 60, "from the same place")
    }

    // Fails if the hold outlives the finger, or the release of a long press counts as a tap (a pause).
    @Test("a long press holds the reel while the finger is down and releasing it plays on, with no tap")
    func longPressHolds() async throws {
        let rig = try ReelsHostedRig()
        defer { rig.tearDown() }
        try #require(await rig.waitPlaying())
        let player = try #require(rig.player())

        var heldPaused = false
        try TouchSynthesizer.press(at: CGPoint(x: rig.size.width / 2, y: rig.size.height / 2), in: rig.window, for: 0.8) {
            heldPaused = !player.isPlaying
        }
        #expect(heldPaused, "the reel is held while the finger is down")
        #expect(await rig.wait { player.isPlaying }, "it plays on when the finger lifts, and the release is not a tap")
        await rig.pause(0.4)
        #expect(player.isPlaying)
    }

    // Fails if the bar stops pausing the reel while dragging, stops following the finger, lets the release land
    // elsewhere, leaves the reel held, or lets a diagonal drag move the pager.
    @Test("dragging the seek bar holds the reel, follows the finger, lands on release and never moves the pager")
    func dragSeeks() async throws {
        let rig = try ReelsHostedRig()
        defer { rig.tearDown() }
        try #require(await rig.waitPlaying())
        let player = try #require(rig.player())
        let duration = try #require(player.durationMs)

        let finger = try TouchSynthesizer.Finger(window: rig.window, start: rig.barPoint(0.2))
        // Across the bar, and well up the screen: a drag that drifts vertically is still the bar's.
        for step in 1 ... 8 {
            try finger.move(to: CGPoint(x: rig.size.width * (0.2 + 0.05 * CGFloat(step)), y: rig.barPoint(0).y - CGFloat(step) * 25))
            await rig.pause(0.12)
        }
        #expect(!player.isPlaying, "the reel is held while the finger drags")
        let expected = Double(duration) * 0.6
        #expect(abs(Double(player.positionMs) - expected) < Double(duration) * 0.08, "the playhead follows the finger")
        try finger.release()

        #expect(await rig.wait { player.isPlaying }, "it plays again after the drag, as it was playing")
        #expect(Double(player.positionMs) >= expected - 300, "from where the finger lifted")
        #expect(rig.pagerOffset == 0, "and the pager never moved")
    }

    // Fails if a touch on the bar that does not move seeks (the playhead jumps) or pauses the reel.
    @Test("a tap on the seek bar seeks nowhere and leaves the reel playing")
    func tapOnBarDoesNothing() async throws {
        let rig = try ReelsHostedRig()
        defer { rig.tearDown() }
        try #require(await rig.waitPlaying())
        let player = try #require(rig.player())
        let before = player.positionMs

        try TouchSynthesizer.tap(at: rig.barPoint(0.9), in: rig.window)
        await rig.pause(0.3)
        #expect(player.isPlaying, "the reel plays on")
        #expect(player.positionMs >= before, "and the playhead did not go back")
        #expect(Double(player.positionMs) < Double(player.durationMs ?? 0) * 0.5, "nor jump to where the tap was")
    }

    // Fails if the playhead is read on a timer while the reel is paused (nothing should tick for nothing), is not read
    // while it plays (the bar and the analytics need it), or a stop is not read once.
    @Test("the playhead is polled while the reel plays and not while it is paused")
    func progressPolledWhilePlaying() async throws {
        let rig = try ReelsHostedRig()
        defer { rig.tearDown() }
        try #require(await rig.waitPlaying())

        let before = rig.progress.count
        await rig.pause(0.55)
        #expect(rig.progress.count - before >= 3, "about ten reads a second while it plays")

        try TouchSynthesizer.tap(at: CGPoint(x: rig.size.width / 2, y: rig.size.height / 2), in: rig.window)
        let player = try #require(rig.player())
        try #require(await rig.wait { !player.isPlaying })
        await rig.pause(0.3)
        let stopped = rig.progress.count
        await rig.pause(0.6)
        #expect(rig.progress.count == stopped, "nothing ticks while it is paused")
        #expect(rig.progress.last?.position ?? 0 > 0, "and the stop was read")
    }

    // Fails if a scrub on a paused reel leaves the bar and the report at the position it was paused at (P3r2-02), or the
    // release plays a reel the person had paused.
    @Test("scrubbing a paused reel moves the bar's report and leaves it paused")
    func scrubWhilePaused() async throws {
        let rig = try ReelsHostedRig()
        defer { rig.tearDown() }
        try #require(await rig.waitPlaying())
        let player = try #require(rig.player())
        let duration = try #require(player.durationMs)
        try TouchSynthesizer.tap(at: CGPoint(x: rig.size.width / 2, y: rig.size.height / 2), in: rig.window)
        try #require(await rig.wait { !player.isPlaying })

        let finger = try TouchSynthesizer.Finger(window: rig.window, start: rig.barPoint(0.1))
        for step in 1 ... 6 {
            try finger.move(to: CGPoint(x: rig.size.width * (0.1 + 0.1 * CGFloat(step)), y: rig.barPoint(0).y))
            await rig.pause(0.12)
        }
        try finger.release()
        await rig.pause(0.3)

        let expected = Double(duration) * 0.7
        #expect(abs(Double(rig.progress.last?.position ?? 0) - expected) < Double(duration) * 0.08, "the report follows the scrub")
        #expect(!player.isPlaying, "a reel the person paused stays paused")
    }

    // Fails if the app going to the background no longer pauses the reel where it is, or coming back no longer plays it
    // on from the same place (PRD §6).
    @Test("the background pauses the reel and it plays on from the same place")
    func backgroundPausesAndResumes() async throws {
        let rig = try ReelsHostedRig()
        defer { rig.tearDown() }
        try #require(await rig.waitPlaying())
        let player = try #require(rig.player())

        NotificationCenter.default.post(name: UIApplication.willResignActiveNotification, object: nil)
        try #require(await rig.wait { !player.isPlaying })
        let held = player.positionMs
        await rig.pause(0.5)
        #expect(abs(player.positionMs - held) < 60, "paused where it is")

        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        #expect(await rig.wait { player.isPlaying }, "plays on when the app is back")
        #expect(player.positionMs >= held - 60, "from the same place")
    }

    // Fails if a swipe on the page no longer moves the pager (the seek bar, the gesture layer or the chrome would be
    // taking its touches).
    @Test("a swipe up on the page moves to the next reel")
    func swipeMoves() async throws {
        let rig = try ReelsHostedRig()
        defer { rig.tearDown() }
        try #require(await rig.waitPlaying())

        try TouchSynthesizer.drag(
            from: CGPoint(x: rig.size.width / 2, y: rig.size.height * 0.7), by: CGVector(dx: 0, dy: -rig.size.height * 0.5),
            in: rig.window, duration: 0.3)
        #expect(await rig.wait { rig.pagerOffset.map { abs($0 - rig.size.height) < 1 } ?? false }, "the pager rests on reel 1")
        #expect(await rig.wait { rig.progress.last?.page == 1 }, "and reel 1 is the settled one")
    }

    // Fails if the SDK's own close stops closing the player, or closes it twice for two taps.
    @Test("the default close closes the player, once")
    func closeClosesOnce() async throws {
        let rig = try ReelsHostedRig()
        defer { rig.tearDown() }
        try #require(await rig.waitPlaying())
        let inset = rig.insets
        let close = CGPoint(x: rig.size.width - 8 - 24, y: inset.top + 8 + 24)

        try TouchSynthesizer.tap(at: close, in: rig.window)
        try TouchSynthesizer.tap(at: close, in: rig.window)
        #expect(rig.dismissals == [.userClose])
    }

    // Fails if the seek bar's strip lies over a bottom call to action (a tap on its lower edge seeks instead of
    // running it, P3r1-02), or an overlay button no longer takes its tap before the page's own pause.
    @Test("a tap near the bottom edge of a bottom call to action runs it and does not seek or pause")
    func bottomCtaTakesItsTap() async throws {
        let overlay = try Self.overlayWithDismissButton()
        let rig = try ReelsHostedRig(overlay: overlay)
        defer { rig.tearDown() }
        try #require(await rig.waitPlaying())
        let player = try #require(rig.player())
        let before = player.positionMs
        let inset = rig.insets
        // The overlay rests on the strip above the bottom safe-area edge: its button is the bottom 10% of the canvas.
        let bottom = rig.size.height - inset.bottom - reelsSeekBarTouchHeight
        // The button is the bottom 12% of a 360 x 640 canvas drawn at the screen's width. Its TOP edge is where the strip's
        // reserve shows: without the reserve the button would sit 28 pt lower and this point would be above it.
        let buttonHeight = 0.12 * 640 * (rig.size.width / 360)
        let point = CGPoint(x: rig.size.width / 2, y: bottom - buttonHeight + 6)

        try TouchSynthesizer.tap(at: point, in: rig.window)
        #expect(rig.dismissals == [.ctaAction], "the call to action ran its dismiss")
        #expect(rig.actions == [0], "and the hook saw the click")
        #expect(player.positionMs >= before, "without seeking")
    }

    private static func overlayWithDismissButton() throws -> CampaignCanvas {
        let json = """
            {"id":"c1","campaignKey":"k1","campaignType":"reels","templateConfig":{"templateType":"reels",
            "entry":{"kind":"direct"},"reels":[{"id":"a","videoUrl":"https://cdn.test/a.mp4","overlay":
            {"version":2,"canvasWidth":360,"canvasHeight":640,"children":[{"kind":"widget","id":"w",
            "rect":{"x":0.1,"y":0.88,"width":0.8,"height":0.12},"widget":{"type":"digia/button","props":
            {"label":{"spans":[{"text":"Go"}]},"onClick":{"steps":[{"type":"Action.dismiss"}]}}}}]}}]}}
            """
        let object = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        guard case let .reels(config) = try #require(try CampaignModel.fromJson(object)).config else {
            throw CancellationError()
        }
        return try #require(config.reels.first?.overlay)
    }
}
}
