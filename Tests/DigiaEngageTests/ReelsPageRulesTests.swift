import Foundation
import Testing

@testable import DigiaEngage

/// The rules of one reels page that carry real logic (reels plan I6): poster order and hold, the close rule of the
/// chrome, the seek bar's visibility, the play gate, and the scrub. Port of Android `ReelsPageRulesTest`.
@MainActor
@Suite("Reels page rules", .tags(.unit, .canvas))
struct ReelsPageRulesTests {
    private func reel(_ posterUrl: String?, _ generated: VideoPoster?) -> Reel {
        Reel(id: "r", videoUrl: "https://cdn.test/r.mp4", posterUrl: posterUrl, poster: generated, overlay: nil)
    }

    // Fails if the reel's own poster stops winning over the generated one, or the dark background is skipped when
    // neither exists (P10 order).
    @Test("poster order is the reel's own, then the generated one, then the dark ground")
    func posterOrder() {
        let generated = VideoPoster(url: "https://cdn.test/generated.jpg", blurHash: "LKO2")
        #expect(reelPoster(reel("https://cdn.test/own.jpg", generated)).url == "https://cdn.test/own.jpg")
        #expect(reelPoster(reel(nil, generated)).url == "https://cdn.test/generated.jpg")
        #expect(reelPoster(reel(nil, nil)) == ReelPoster(url: nil, blurHash: nil))
        #expect(reelPoster(reel(" ", generated)).url == "https://cdn.test/generated.jpg", "a blank override falls through")
    }

    // Fails if the poster leaves before the first frame draws (a dark or empty frame while a held neighbour becomes
    // the page, O5), or does not come back for a failed reel.
    @Test("the poster is held until the first frame and returns on failure")
    func posterHold() {
        #expect(reelPosterVisible(firstFrame: false, failed: false))
        #expect(!reelPosterVisible(firstFrame: true, failed: false))
        #expect(reelPosterVisible(firstFrame: true, failed: true))
    }

    private func chrome(_ children: String...) throws -> CampaignCanvas {
        let json = try #require(JSONSerialization.jsonObject(with: Data((
            "{\"id\":\"c1\",\"campaignKey\":\"k1\",\"campaignType\":\"reels\",\"templateConfig\":{\"templateType\":\"reels\","
                + "\"entry\":{\"kind\":\"direct\"},\"reels\":[{\"id\":\"a\",\"videoUrl\":\"https://cdn.test/a.mp4\"}],"
                + "\"chrome\":{\"version\":2,\"canvasWidth\":360,\"canvasHeight\":640,\"children\":["
                + children.joined(separator: ",") + "]}}}").utf8)) as? [String: Any])
        guard case let .reels(config) = try #require(try CampaignModel.fromJson(json)).config else {
            throw CancellationError()
        }
        return try #require(config.chrome)
    }

    private func widget(_ type: String, _ props: String) -> String {
        "{\"kind\":\"widget\",\"id\":\"w\",\"rect\":{\"x\":0,\"y\":0,\"width\":0.2,\"height\":0.1},"
            + "\"widget\":{\"type\":\"\(type)\",\"props\":\(props)}}"
    }

    private func button(_ steps: String) -> String {
        widget("digia/button", "{\"label\":{\"spans\":[{\"text\":\"x\"}]},\"onClick\":{\"steps\":[\(steps)]}}")
    }

    private func tapRegion(_ steps: String) -> String {
        "{\"kind\":\"tapRegion\",\"id\":\"t\",\"rect\":{\"x\":0,\"y\":0,\"width\":1,\"height\":1},"
            + "\"onClick\":{\"steps\":[\(steps)]}}"
    }

    // Fails if a hidden `storyClose`, a link button or an invisible tap region counts as the close (the person would
    // have no way out), or if a visible `storyClose` / a dismiss button no longer counts (two closes would be drawn).
    @Test("the chrome provides a close only with a visible close widget or a visible dismiss element")
    func chromeClose() throws {
        #expect(chromeProvidesClose(try chrome(widget("digia/storyClose", "{\"visible\":true}"))))
        #expect(!chromeProvidesClose(try chrome(widget("digia/storyClose", "{\"visible\":false}"))), "a hidden close is not one")
        #expect(chromeProvidesClose(try chrome(button("{\"type\":\"Action.dismiss\"}"))))
        #expect(chromeProvidesClose(try chrome(button("{\"type\":\"Action.hideBottomSheet\"}"))), "an alias is a dismiss")
        #expect(
            chromeProvidesClose(try chrome(button(
                "{\"type\":\"Action.openUrl\",\"data\":{\"url\":\"https://a.test\"}},{\"type\":\"Action.dismiss\"}"))),
            "dismiss after a link still closes")
        #expect(
            !chromeProvidesClose(try chrome(button("{\"type\":\"Action.openUrl\",\"data\":{\"url\":\"https://a.test\"}}"))),
            "a link alone does not close")
        #expect(!chromeProvidesClose(try chrome(widget("digia/storyMute", "{\"visible\":true}"))))
        #expect(!chromeProvidesClose(try chrome(tapRegion("{\"type\":\"Action.dismiss\"}"))), "an invisible tap region is not a close")
        #expect(!chromeProvidesClose(nil), "no chrome: the SDK draws the close")
    }

    @Test("the chrome provides a mute only with a visible mute widget")
    func chromeMute() throws {
        #expect(chromeProvidesMute(try chrome(widget("digia/storyMute", "{\"visible\":true}"))))
        #expect(!chromeProvidesMute(try chrome(widget("digia/storyMute", "{\"visible\":false}"))))
        #expect(!chromeProvidesMute(nil))
    }

    // Fails if any one of the four conditions stops hiding the bar: before the first frame, an unknown duration (a
    // live stream), the failure state, the campaign switch (already combined with the host's: the previews pass it off).
    @Test("the seek bar hides before the first frame, without a duration, on failure and when switched off")
    func seekBarVisibility() {
        func visible(
            campaignOn: Bool = true, firstFrame: Bool = true, durationMs: Int64? = 30_000,
            failed: Bool = false
        ) -> Bool {
            seekBarVisible(
                campaignOn: campaignOn, firstFrame: firstFrame, durationMs: durationMs,
                failed: failed)
        }
        #expect(visible())
        #expect(!visible(firstFrame: false))
        #expect(!visible(durationMs: nil))
        #expect(!visible(durationMs: 0))
        #expect(!visible(failed: true))
        #expect(!visible(campaignOn: false))
    }

    // Fails if a drag releases a reel the person had paused, or leaves a playing one paused (D11), or if a tap no
    // longer toggles.
    @Test("a drag on the seek bar holds playback and gives back only what it took")
    func scrubHold() {
        let gate = ReelsPlayGate()
        #expect(gate.playing(allowed: true))
        gate.scrub(true)
        #expect(!gate.playing(allowed: true), "paused while dragging")
        gate.scrub(false)
        #expect(gate.playing(allowed: true), "a playing reel plays again on release")

        gate.tap()
        #expect(!gate.playing(allowed: true))
        gate.scrub(true)
        gate.scrub(false)
        #expect(!gate.playing(allowed: true), "a reel the person paused stays paused after the drag")
        gate.tap()
        #expect(gate.playing(allowed: true))
    }

    // Fails if the hold outlives the finger, or the page plays while the app, a cover or the pager says it may not.
    @Test("a long press holds only while it lasts and playback needs the page to be allowed")
    func holdAndAllowed() {
        let gate = ReelsPlayGate()
        gate.hold(true)
        #expect(!gate.playing(allowed: true))
        gate.hold(false)
        #expect(gate.playing(allowed: true))
        #expect(!gate.playing(allowed: false), "the app in the background")
    }

    // Fails if a pause survives leaving the reel: coming back to it would then show a reel that does not play.
    @Test("a reel that is left plays again when it is moved to")
    func resetOnLeave() {
        let gate = ReelsPlayGate()
        gate.tap()
        gate.hold(true)
        gate.reset()
        #expect(gate.playing(allowed: true))
    }

    // Fails if a hold or a scrub counts as the person's pause (the play button would then show over a held reel, D21), or a
    // leave keeps it.
    @Test("only a tap is the person's pause; a hold, a scrub and the system are not; leaving clears it")
    func userPausedIsOnlyTheTap() {
        let gate = ReelsPlayGate()
        gate.hold(true)
        gate.scrub(true)
        #expect(!gate.userPaused)
        #expect(!gate.playing(allowed: false) && !gate.userPaused, "the system's pause is not it either")
        gate.hold(false)
        gate.scrub(false)
        gate.tap()
        #expect(gate.userPaused)
        gate.reset()
        #expect(!gate.userPaused)
    }

    // Fails if a drag may seek again inside the interval (a seek per raw touch event), or never again after the first.
    @Test("a drag seeks at most once per interval")
    func seekThrottle() {
        #expect(seekDue(lastSeekAtMs: nil, nowMs: 5), "the first seek of a drag")
        #expect(!seekDue(lastSeekAtMs: 1_000, nowMs: 1_000 + reelsSeekIntervalMs - 1))
        #expect(seekDue(lastSeekAtMs: 1_000, nowMs: 1_000 + reelsSeekIntervalMs))
    }

    // Fails if the bar maps a touch outside it to a seek past the ends, or reads a bar with no width as anything but 0.
    @Test("the bar maps touches and the playhead to fractions inside 0...1")
    func fractions() {
        #expect(seekFraction(x: -10, width: 200) == 0)
        #expect(seekFraction(x: 500, width: 200) == 1)
        #expect(seekFraction(x: 50, width: 200) == 0.25)
        #expect(seekFraction(x: 50, width: 0) == 0)
        #expect(seekTargetMs(fraction: 0.75, durationMs: 10_000) == 7_500)
        #expect(seekTargetMs(fraction: 2, durationMs: 10_000) == 10_000)
        #expect(seekTargetMs(fraction: .nan, durationMs: 10_000) == 0)
        #expect(playedFraction(positionMs: 2_500, durationMs: 10_000) == 0.25)
        #expect(playedFraction(positionMs: 2_500, durationMs: nil) == 0)
        #expect(playedFraction(positionMs: 20_000, durationMs: 10_000) == 1)
    }

    // Fails if a touch that does not move seeks (the playhead would jump on a stray tap), a drag starts inside the
    // slop, the release does not land exactly where the finger ended, or a cancelled touch seeks or leaves the hold.
    @Test("a tap on the seek bar seeks nowhere; a drag seeks past the slop, throttled, and the release lands exactly")
    func scrub() {
        var tap = ReelsScrubTracker()
        #expect(tap.down(x: 100) == [.touch(true)])
        #expect(tap.move(x: 100 + reelsSeekTouchSlop - 1, width: 200, nowMs: 10).isEmpty, "inside the slop")
        #expect(tap.up(x: 100, width: 200) == [.end], "a tap seeks nowhere")

        var drag = ReelsScrubTracker()
        _ = drag.down(x: 100)
        #expect(drag.move(x: 150, width: 200, nowMs: 1_000) == [.seek(fraction: 0.75, first: true, last: false)])
        #expect(
            drag.move(x: 160, width: 200, nowMs: 1_050) == [.move(fraction: 0.8)],
            "inside the interval the handle still follows the finger, no seek")
        #expect(
            drag.move(x: 170, width: 200, nowMs: 1_100) == [.seek(fraction: 0.85, first: false, last: false)])
        #expect(
            drag.up(x: 180, width: 200) == [.seek(fraction: 0.9, first: false, last: true), .end],
            "the release seeks exactly where the finger ended")
        #expect(!drag.isTouching)

        var cancelled = ReelsScrubTracker()
        _ = cancelled.down(x: 10)
        _ = cancelled.move(x: 90, width: 200, nowMs: 5)
        #expect(cancelled.cancel() == [.end], "a cancelled touch seeks nowhere and lets go")
        #expect(cancelled.up(x: 90, width: 200).isEmpty, "nothing after the end")
    }

    // Fails if a drag seeks on every raw move (the player is flooded), drops the moves between two seeks (the handle trails the
    // finger by up to an interval), seeks again inside the interval, or reports a move before the slop. Replays a 5 ms move stream.
    @Test("the handle follows every move while the seeks stay one per 100 ms")
    func scrubFollowsEveryMove() {
        var tracker = ReelsScrubTracker()
        _ = tracker.down(x: 50)
        var seeks: [Int64] = []
        var moves = 0
        var before = 0
        for t in stride(from: Int64(0), through: 300, by: 5) {
            let events = tracker.move(x: 50 + CGFloat(t) * 0.4, width: 400, nowMs: t)
            if t < 20 { before += events.count }
            for event in events {
                switch event {
                case .seek: seeks.append(t)
                case .move: moves += 1
                default: break
                }
            }
        }
        #expect(before == 0, "nothing before the slop (the first 20 ms)")
        #expect(seeks == [20, 120, 220], "the first move past the slop, then one per interval")
        #expect(moves == 54, "every other move only follows the finger")
    }

    // Fails if the shown playhead runs on past the duration, runs ahead while the player does not advance, runs ahead of the poll by
    // more than twice the poll interval (a stalled poll), goes below 0, follows a clock that went back, or traps on odd input.
    @Test("the displayed playhead moves on between polls but never past the duration or the cap")
    func displayPosition() {
        let poll = Int64(reelsProgressPollMs)
        #expect(displayPositionMs(lastPollMs: 5_000, lastPollAtMs: 1_000, nowMs: 1_040, durationMs: 20_000, playing: true, pollIntervalMs: poll) == 5_040)
        #expect(
            displayPositionMs(lastPollMs: 5_000, lastPollAtMs: 1_000, nowMs: 9_000, durationMs: 20_000, playing: true, pollIntervalMs: poll) == 5_000 + 2 * poll,
            "a stalled poll runs ahead by two intervals at most")
        #expect(displayPositionMs(lastPollMs: 19_950, lastPollAtMs: 1_000, nowMs: 1_190, durationMs: 20_000, playing: true, pollIntervalMs: poll) == 20_000)
        #expect(displayPositionMs(lastPollMs: 20_300, lastPollAtMs: 1_000, nowMs: 1_010, durationMs: 20_000, playing: true, pollIntervalMs: poll) == 20_000)
        #expect(displayPositionMs(lastPollMs: 5_000, lastPollAtMs: 1_000, nowMs: 1_090, durationMs: 20_000, playing: false, pollIntervalMs: poll) == 5_000)
        #expect(displayPositionMs(lastPollMs: 5_000, lastPollAtMs: 1_000, nowMs: 900, durationMs: 20_000, playing: true, pollIntervalMs: poll) == 5_000, "a clock that went back adds nothing")
        #expect(displayPositionMs(lastPollMs: -40, lastPollAtMs: 1_000, nowMs: 1_000, durationMs: 20_000, playing: false, pollIntervalMs: poll) == 0)
        #expect(displayPositionMs(lastPollMs: 5_000, lastPollAtMs: 1_000, nowMs: 1_090, durationMs: nil, playing: true, pollIntervalMs: poll) == 5_000)
        #expect(displayPositionMs(lastPollMs: 5_000, lastPollAtMs: 1_000, nowMs: 1_090, durationMs: 0, playing: true, pollIntervalMs: poll) == 5_000)
        #expect(displayPositionMs(lastPollMs: 5_000, lastPollAtMs: 1_000, nowMs: 1_090, durationMs: -5, playing: true, pollIntervalMs: poll) == 5_000)
        #expect(displayPositionMs(lastPollMs: 5_000, lastPollAtMs: Int64.max, nowMs: Int64.min, durationMs: 20_000, playing: true, pollIntervalMs: poll) == 5_000, "an overflowing clock difference adds nothing")
        #expect(displayPositionMs(lastPollMs: Int64.max, lastPollAtMs: 0, nowMs: Int64.max, durationMs: Int64.max, playing: true, pollIntervalMs: Int64.max) == Int64.max)
    }
}
