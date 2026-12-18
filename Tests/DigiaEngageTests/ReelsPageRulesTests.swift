import Foundation
import Testing

@testable import DigiaEngage
@testable import DigiaVideoEngine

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

    // Fails if the bar's frame clock runs while the playhead stands still (a paused, buffering or seeking reel would keep redrawing
    // the bar every frame), or while a drag holds the bar (the fill is the finger's).
    @Test("the bar's frame clock runs only while the playhead advances and no drag holds the bar")
    func barClock() {
        #expect(!reelsBarClockPaused(advancing: true, scrubbing: false))
        #expect(reelsBarClockPaused(advancing: false, scrubbing: false))
        #expect(reelsBarClockPaused(advancing: true, scrubbing: true))
    }

    // Fails if the poll calls a buffering player (or one waiting on a seek) advancing: the bar would carry on over a stall for up
    // to 200 ms at every poll, and jump back.
    @Test("a poll counts the player as advancing only when the page plays it and AVPlayer is playing")
    func pollAdvancing() {
        #expect(reelsPollAdvancing(playingNow: true, status: .playing))
        #expect(!reelsPollAdvancing(playingNow: true, status: .waitingToPlayAtSpecifiedRate))
        #expect(!reelsPollAdvancing(playingNow: true, status: .paused))
        #expect(!reelsPollAdvancing(playingNow: false, status: .playing))
    }

    // Fails if a seek leaves the bar carrying on from the target as if the player advanced (`sought(to:)` sampling `advancing`
    // true): the bar would run ahead of a seek that has not landed, and snap back.
    @Test("a seek puts the bar at the target, standing still until a poll sees the player advance")
    func seekHoldsTheBar() {
        let progress = ReelsProgress()
        progress.sample(positionMs: 4_000, advancing: true)
        progress.sought(to: 9_000)
        #expect(progress.positionMs == 9_000)
        #expect(!progress.advancing)
        #expect(progress.visitPositionMs == 9_000)
    }

    private func leave(
        held: Int64? = nil, drew: Bool = true, duration: Int64? = 10_000, loops: Bool = false, lostAt: Int64? = nil, visit: Int64? = nil
    ) -> ReelsLeave {
        reelsLeave(heldPositionMs: held, drewFrame: drew, durationMs: duration, loops: loops, lostAtMs: lostAt, visitPositionMs: visit)
    }

    // Fails if a held player that drew a frame stops reporting its own playhead, or one left at its end (no loop) is not sent back to
    // 0 while a loop reel keeps its place (D21b rules 1, 3).
    @Test("a held player that drew reports its playhead; a reel with no place to resume goes back to 0")
    func leaveHeldPlayer() {
        #expect(leave(held: 4_000) == ReelsLeave(reportMs: 4_000, restartsHeldPlayer: false))
        #expect(leave(held: 9_900) == ReelsLeave(reportMs: 9_900, restartsHeldPlayer: true), "ended, no loop: starts again")
        #expect(leave(held: 9_900, loops: true) == ReelsLeave(reportMs: 9_900, restartsHeldPlayer: false), "a loop keeps its place")
        #expect(leave(held: 0) == ReelsLeave(reportMs: 0, restartsHeldPlayer: false), "at its start there is nothing to send back")
    }

    // Fails if a still-loading player (it drew no frame in this visit: after the pool took the earlier one and the page borrowed
    // anew, on a slow link) wipes the place the reel was left at, by reporting its playhead 0 (r1-02), or loses the place the page lost
    // its earlier player at.
    @Test("a held player that drew no frame in this visit leaves the memory alone, or reports where the page lost the earlier one")
    func leaveBeforeTheFirstFrame() {
        #expect(leave(held: 0, drew: false) == ReelsLeave(reportMs: nil, restartsHeldPlayer: false))
        #expect(leave(held: 0, drew: false, lostAt: 7_000) == ReelsLeave(reportMs: 7_000, restartsHeldPlayer: false))
    }

    // Fails if a page whose player was taken while it was on screen reports nothing (its place would be lost: the next visit starts
    // at 0), or reports a position the visit never polled.
    @Test("a page whose player was taken reports the last position it polled in this visit")
    func leaveWithoutPlayer() {
        #expect(leave(visit: 6_500) == ReelsLeave(reportMs: 6_500, restartsHeldPlayer: false))
        #expect(leave(visit: nil) == ReelsLeave(reportMs: nil, restartsHeldPlayer: false))
        #expect(leave(visit: 0) == ReelsLeave(reportMs: nil, restartsHeldPlayer: false))
    }

    private func start(
        handedOver: Bool = false, settled: Bool = true, lostAt: Int64? = nil, duration: Int64? = 10_000, loops: Bool = false,
        resumeAt: Int64? = nil, remount: Bool = false, remembered: Int64? = nil
    ) -> Int64? {
        reelsPageStartMs(
            resumeHandedOver: handedOver, isSettled: settled, lostAtMs: lostAt, durationMs: duration, loops: loops, resumeAtMs: resumeAt,
            resumesRemount: remount, rememberedMs: remembered)
    }

    // Fails if a settled page that lost its player stops starting the next one where its last poll saw it (it would restart at the
    // start it mounted with, 0 for a reel never left: r1-03), or the order of the other starts changes (a handover keeps the player's
    // playhead, the slot's saved place beats the remembered one, a remount keeps the parked playhead).
    @Test("a settled page that lost its player starts where it was; the other starts keep their order")
    func pageStart() {
        #expect(start(lostAt: 7_000, remembered: 2_000) == 7_000)
        #expect(start(lostAt: 9_900) == 0, "it had ended: starts again")
        #expect(start(lostAt: 9_900, loops: true) == 9_900)
        #expect(start(settled: false, lostAt: 7_000, remembered: 2_000) == 2_000, "a page that is not the settled one ignores it")
        #expect(start(handedOver: true, lostAt: 7_000) == nil)
        #expect(start(resumeAt: 3_000, remembered: 2_000) == 3_000)
        #expect(start(remount: true, remembered: 2_000) == nil)
        #expect(start(remembered: 2_000) == 2_000)
        #expect(start() == 0)
    }

    // Fails if the reels page's video stops opting in to the engine's first-frame hold (`holdsFirstFrameForStartSeek`, r1-01): a reel
    // whose player the pool took would drop its poster at frame 0 and then jump to the place it was left at. Also pins that the
    // remembered place reaches the engine as the start.
    @Test("the reels page asks the engine to hold the first frame for the start seek, and starts where the reel was left")
    func pageHoldsTheFirstFrameForItsStart() {
        let reel = Reel(id: "r", videoUrl: "https://cdn.test/r.mp4", posterUrl: nil, overlay: nil)
        let input = ReelsPageInput(
            reel: reel, index: 1, count: 3, mountsPlayer: true, rank: .viewerPage, isSettled: true, playing: true, muted: true,
            loop: false, playerKey: "k/reel-1", releasesHeavy: false, rememberedMs: 3_000)
        let callbacks = ReelsPageCallbacks(onFirstFrame: { _ in }, onEnded: {}, onFailed: { _ in }, onMutedByOther: {})
        let page = ReelsVideoPage(input: input, callbacks: callbacks, env: ReelsPageEnv(showSeekBar: true, onAction: { _, _ in }))
        let spec = page.mediaVideo(url: "https://cdn.test/r.mp4", playingNow: true).spec(url: "https://cdn.test/r.mp4", key: "k/reel-1")
        #expect(spec.holdsFirstFrameForStartSeek)
        #expect(spec.startMs == 3_000)
    }

    // Fails if the button's condition gains a `playing`/`active` term (a system pause or a slot losing its turn would hide the
    // person's pause button, D21 3.2), or if it drops the drawn or failed terms.
    @Test("the play button shows while the person's pause holds on a drawn page that has not failed, whatever else pauses it")
    func playButtonCondition() {
        #expect(playButtonShown(userPaused: true, drawn: true, failed: false))
        #expect(!playButtonShown(userPaused: false, drawn: true, failed: false))
        #expect(!playButtonShown(userPaused: true, drawn: false, failed: false))
        #expect(!playButtonShown(userPaused: true, drawn: true, failed: true))
    }

    // Fails if a video page whose player was given back (an idle slot shows its poster) stops counting as drawn, so the button
    // would vanish while the person's pause still holds; or if a mounted page without a frame counts.
    @Test("a video page counts as drawn with its first frame, or as the settled poster once its player was given back")
    func videoDrawn() {
        #expect(reelsVideoDrawn(mounts: true, firstFrame: true, settled: true))
        #expect(!reelsVideoDrawn(mounts: true, firstFrame: false, settled: true), "mounted, no frame yet")
        #expect(reelsVideoDrawn(mounts: false, firstFrame: false, settled: true), "the slot lost its turn: the poster, the pause holds")
        #expect(!reelsVideoDrawn(mounts: false, firstFrame: false, settled: false), "a page that is not the settled one")
    }
}
