import Foundation
import Testing

@testable import DigiaEngage

/// What the player tells its observer (reels plan I9; port of Android `ReelsPlayerHooksTest`): the visit, the first frame, the
/// play state, the seek and the mute. The numbers themselves are ``ReelsShowingStatsTests``'. The model is driven through the
/// callbacks a page gets, with no screen.
@MainActor
@Suite("Reels player hooks", .tags(.unit))
struct ReelsPlayerHooksTests {
    @MainActor
    final class Recorder: ReelsPlayerObserver {
        var log: [String] = []
        func onVisit(_ page: Int) { log.append("visit:\(page)") }
        func onFirstFrame(_ page: Int) { log.append("frame:\(page)") }
        func onFrameLost(_ page: Int) { log.append("lost:\(page)") }
        func onPlayingChanged(_ page: Int, playing: Bool) { log.append("playing:\(page):\(playing)") }
        func onSeek(_ page: Int) { log.append("seek:\(page)") }
        func onProgress(_ page: Int, positionMs: Int64, durationMs: Int64?) { log.append("progress:\(page)") }
        func onMuted(_ muted: Bool) { log.append("muted:\(muted)") }
    }

    private func make(_ recorder: Recorder, start: Int = 0, embedded: Bool = false) -> ReelsPlayerModel {
        var host = ReelsPlayerHost()
        host.observer = recorder
        let reels = (0 ..< 3).map { Reel(id: "r\($0)", videoUrl: "https://media.test/r\($0).mp4", posterUrl: nil, overlay: nil) }
        return ReelsPlayerModel(
            reels: reels, startIndex: start, config: ReelsPlayerConfig(), lowClass: false, host: host, embedded: embedded,
            interruptionCenter: NotificationCenter())
    }

    // Fails if the player stops announcing the visit when it opens or at a settle, or the pager's settle on the same page
    // announces another one: a visit starts at the open and at every change of the settled reel, once.
    @Test("a visit is announced at the open and at each change of the settled reel")
    func visits() {
        let recorder = Recorder()
        let model = make(recorder, start: 1)
        model.playerAppeared()
        model.pagerSettled(1)
        model.pagerSettled(2)
        model.pagerSettled(2)

        #expect(recorder.log.filter { $0.hasPrefix("visit") } == ["visit:1", "visit:2"])
    }

    // Fails if a page's first frame, or the loss of it, does not reach the observer under its page: the first frame is the
    // reel's Step Viewed (D19), so a missing report is a missing view.
    @Test("a page's first frame and its loss reach the observer under their page")
    func frames() {
        let recorder = Recorder()
        let model = make(recorder)
        model.callbacks(for: 1).onFirstFrame(true)
        model.callbacks(for: 1).onFirstFrame(false)

        #expect(recorder.log.filter { $0.hasPrefix("frame") || $0.hasPrefix("lost") } == ["frame:1", "lost:1"])
    }

    // Fails if the model's wrap watch keeps the old player's last read across a lost frame (`onFirstFrame(false)`): a looping reel lost in
    // its last tenth and borrowed again would read the new player's first read (0, before its start seek lands) as a wrap, count a
    // loop, and fire the swipe hint (D24-r1-06). A real wrap after it still counts.
    @Test("a lost player is no wrap and no swipe hint; the next real wrap still counts")
    func lostPlayerIsNoWrap() {
        var config = ReelsPlayerConfig()
        config.endBehavior = .loop
        let reels = (0 ..< 3).map { Reel(id: "r\($0)", videoUrl: "https://media.test/r\($0).mp4", posterUrl: nil, overlay: nil) }
        let model = ReelsPlayerModel(
            reels: reels, startIndex: 0, config: config, lowClass: false, host: ReelsPlayerHost(), interruptionCenter: NotificationCenter())
        let page = model.callbacks(for: 0)
        page.onProgress(9_950, 10_000)
        page.onFirstFrame(false)
        page.onProgress(0, 10_000)
        #expect(model.session.loopEnds == 0, "no wrap, no hint")
        page.onProgress(9_950, 10_000)
        page.onProgress(0, 10_000)
        #expect(model.session.loopEnds == 1, "a real wrap still counts")
    }

    /// The resume is a task on the main actor that sleeps first: under a loaded run it starts late, so wait for it, never for a fixed time.
    private func waitUntil(_ condition: () -> Bool) async -> Bool {
        for _ in 0 ..< 500 {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    // Fails if an audio interruption stops holding the pages (`state.playbackAllowed`, which every page's `playing` and so its watch time
    // follows), lets the engine's mute for the call reach the session, or plays on before the settled page had its sound claim
    // (`soundResume`); or if the interruption's end overrides a cover the host still holds, or another app's audio with no interruption
    // stops muting the session (D24 decision c).
    @Test("an audio interruption holds the pages and leaves the session's sound; its end plays on a moment later")
    func interruption() async throws {
        let model = make(Recorder())
        model.session.chooseMuted(false)
        let page = model.callbacks(for: 0)

        model.audioInterruptionChanged(true)
        #expect(!model.state.playbackAllowed, "held for the call")
        page.onMutedByOther()
        #expect(!model.session.muted, "the engine's mute of the playing video for the call is not the person's")

        model.audioInterruptionChanged(false)
        #expect(!model.state.playbackAllowed, "still held at the end: the sound claim comes first")
        #expect(model.state.soundResume == 1)
        #expect(await waitUntil { model.state.playbackAllowed }, "and plays on")

        page.onMutedByOther()
        #expect(model.session.muted, "another app's audio with no interruption still mutes the session")
    }

    // Fails if the end of an interruption re-allows playback the host still holds back (a cover over the player, the app in the
    // background): the two gates are independent.
    @Test("the end of an interruption does not play a player the host holds")
    func interruptionDoesNotOverrideTheHost() async throws {
        let model = make(Recorder())
        model.audioInterruptionChanged(true)
        model.setPlaybackAllowed(false)
        model.audioInterruptionChanged(false)
        #expect(await waitUntil { !model.audioInterrupted }, "the interruption is over")
        #expect(!model.state.playbackAllowed, "the host's cover still holds the pages")
        model.setPlaybackAllowed(true)
        #expect(model.state.playbackAllowed)
    }

    // Fails if the mute is not handed to the observer, or its first report is missing: the accumulator needs the value the
    // showing starts from.
    @Test("the mute reaches the observer")
    func mute() {
        let recorder = Recorder()
        let model = make(recorder)
        model.session.chooseMuted(false)

        #expect(recorder.log.filter { $0.hasPrefix("muted") } == ["muted:true", "muted:false"])
    }

    // Fails if a player that appears again does not hand the observer the person's current mute (`playerAppeared`): the entry may
    // have reset its own mute as the player appeared (an in-slot showing starts muted), and the session still holds the choice, so
    // the next Step Dismissed would say muted while the player is audible.
    @Test("a player that appears again reports the mute the person chose")
    func appearanceReportsTheMute() {
        let recorder = Recorder()
        let model = make(recorder, embedded: true)
        model.session.chooseMuted(false)
        recorder.log.removeAll()
        model.playerAppeared()

        #expect(recorder.log == ["muted:false", "visit:0"])
    }

    // Fails if the pages' play state, seeks and progress are not handed to the observer with their page.
    @Test("the page's play state, seeks and progress reach the observer under their page")
    func pageReports() {
        let recorder = Recorder()
        let model = make(recorder)
        let page = model.callbacks(for: 2)
        page.onPlayingChanged(true); page.onSeek(); page.onProgress(100, 5_000)

        #expect(recorder.log == ["muted:true", "playing:2:true", "seek:2", "progress:2"])
    }

    // Fails if `close`'s embedded guard goes: a slot has no player to close, so an overlay's `Action.dismiss` must never reach
    // the host's `onDismiss` there (D16; nit N3 of the iOS D16 review), while the same tap closes the full-screen player once
    // with the reason of where it came from (an overlay's dismiss is a call to action taken, the chrome's is a close).
    @Test("Action.dismiss closes the full-screen player and does nothing in a slot")
    func dismissInASlot() {
        func run(embedded: Bool, fromChrome: Bool) -> [DismissReason] {
            var seen: [DismissReason] = []
            var host = ReelsPlayerHost()
            host.onDismiss = { seen.append($0) }
            host.runActions = { actions, executor, _, _ in actions.forEach { _ = executor.execute($0) } }
            let reels = [Reel(id: "r0", videoUrl: "https://media.test/r0.mp4", posterUrl: nil, overlay: nil)]
            let model = ReelsPlayerModel(
                reels: reels, startIndex: 0, config: ReelsPlayerConfig(), lowClass: false, host: host, embedded: embedded)
            let request = CampaignCanvasActionRequest(actions: [.dismiss, .dismiss], elementId: "close")
            model.runPageAction(0, request, fromChrome: fromChrome)
            return seen
        }

        #expect(run(embedded: true, fromChrome: false).isEmpty)
        #expect(run(embedded: false, fromChrome: false) == [.ctaAction], "closed once, as a call to action")
        #expect(run(embedded: false, fromChrome: true) == [.userClose])
    }
}
