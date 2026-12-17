import Foundation
import Testing

@testable import DigiaEngage

/// What the player tells its observer (reels plan I9; port of Android `ReelsPlayerHooksTest`): the visit, the first frame with
/// its time from the open, the view rule's second, the failure with its kind, the mute. The numbers themselves are
/// ``ReelsShowingStatsTests``'. The model is driven through the callbacks a page gets, with no screen. Serialized: the view
/// rule's second is a static a test shortens.
@MainActor
@Suite("Reels player hooks", .serialized, .tags(.unit))
struct ReelsPlayerHooksTests {
    @MainActor
    final class Recorder: ReelsPlayerObserver {
        var log: [String] = []
        var uptimes: [Int: Int64] = [:]
        var kinds: [Int: String?] = [:]
        func onVisit(_ page: Int) { log.append("visit:\(page)") }
        func onFirstFrame(_ page: Int, uptimeMs: Int64) { log.append("frame:\(page)"); uptimes[page] = uptimeMs }
        func onFrameLost(_ page: Int) { log.append("lost:\(page)") }
        func onViewed(_ page: Int) { log.append("viewed:\(page)") }
        func onFailed(_ page: Int, kind: String?) { log.append("failed:\(page)"); kinds[page] = .some(kind) }
        func onPlayingChanged(_ page: Int, playing: Bool) { log.append("playing:\(page):\(playing)") }
        func onStall(_ page: Int, stalled: Bool) { log.append("stall:\(page):\(stalled)") }
        func onSeek(_ page: Int) { log.append("seek:\(page)") }
        func onProgress(_ page: Int, positionMs: Int64, durationMs: Int64?) { log.append("progress:\(page)") }
        func onMuted(_ muted: Bool) { log.append("muted:\(muted)") }
        func count(_ entry: String) -> Int { log.filter { $0 == entry }.count }
    }

    private let viewAfterMs = 200

    private func make(
        _ recorder: Recorder, start: Int = 0, embedded: Bool = false, openedAtMs: Int64? = nil,
        clock: @escaping () -> Int64 = reelsUptimeMs
    ) -> ReelsPlayerModel {
        ReelsPlayerModel.viewAfterNanoseconds = UInt64(viewAfterMs) * 1_000_000
        var host = ReelsPlayerHost()
        host.observer = recorder
        host.openedAtMs = openedAtMs
        let reels = (0 ..< 3).map { Reel(id: "r\($0)", videoUrl: "https://media.test/r\($0).mp4", posterUrl: nil, overlay: nil) }
        return ReelsPlayerModel(
            reels: reels, startIndex: start, config: ReelsPlayerConfig(), lowClass: false, host: host, embedded: embedded,
            clock: clock)
    }

    private func sleep(_ ms: Int) async { try? await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000) }

    private func restore() { ReelsPlayerModel.viewAfterNanoseconds = reelsViewAfterMs * 1_000_000 }

    // Fails if the view's second is counted from the visit (the settle) and not from the first frame (D8): the frame of this page
    // draws 300 ms after the visit, so a timer started at the visit would ask for the view before the frame had been on screen
    // for its second (P5r1-04).
    @Test("the view is asked for one second after a first frame that draws late, not after the visit")
    func theViewSecondCountsFromTheFirstFrame() async {
        defer { restore() }
        let recorder = Recorder()
        let model = make(recorder)
        model.playerAppeared()
        await sleep(300)
        #expect(recorder.count("viewed:0") == 0, "no frame yet: nothing to count")
        model.callbacks(for: 0).onFirstFrame(true)
        await sleep(viewAfterMs / 2)
        #expect(recorder.count("viewed:0") == 0, "the frame has not been on screen for its second yet")
        await sleep(viewAfterMs)
        #expect(recorder.count("viewed:0") == 1, "asked for once the frame has been on screen for its second")
    }

    // Fails if the idle slot, the background or a cover (all `setPlaybackAllowed(false)`) do not stop the second, or it does
    // not start over when they end: a frame that is on screen but not allowed to play is not watched.
    @Test("a cover, the background or an idle slot stop the view's second and it starts over when they end")
    func theViewSecondIsGatedOnPlayback() async {
        defer { restore() }
        let recorder = Recorder()
        let model = make(recorder)
        model.playerAppeared()
        model.setPlaybackAllowed(true)
        model.callbacks(for: 0).onFirstFrame(true)
        await sleep(viewAfterMs / 2)
        model.setPlaybackAllowed(false)
        await sleep(viewAfterMs * 2)
        #expect(recorder.count("viewed:0") == 0, "stopped while nothing may play")

        model.setPlaybackAllowed(true)
        await sleep(viewAfterMs / 2)
        #expect(recorder.count("viewed:0") == 0, "starting over: the half second before the cover does not count")
        await sleep(viewAfterMs)
        #expect(recorder.count("viewed:0") == 1)
    }

    // Fails if a reel left before its second is still asked for (a stale timer of the reel left), or the new page's own second does not
    // run from its own frame; or the close does not stop it.
    @Test("leaving a reel or closing the player cancels its second")
    func theViewSecondEndsWithTheVisit() async {
        defer { restore() }
        let recorder = Recorder()
        let model = make(recorder)
        model.playerAppeared()
        model.callbacks(for: 0).onFirstFrame(true)
        await sleep(viewAfterMs / 2)
        model.pagerSettled(1)
        await sleep(viewAfterMs * 2)
        #expect(recorder.count("viewed:0") == 0, "reel 0 was left before its second")
        #expect(recorder.log.contains("visit:1"))

        model.callbacks(for: 1).onFirstFrame(true)
        model.close(.backGesture)
        await sleep(viewAfterMs * 2)
        #expect(recorder.count("viewed:1") == 0, "the player closed")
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

    // Fails if the first frame's time is not measured from the given open of the player (a size change keeps the open it began
    // with), or an `inSlot` player's is measured from its composition and not from the first time it is active (D16a-r1-06).
    @Test("first frame ms runs from the open, and for a slot from the first moment it is active")
    func firstFrameClock() {
        var now: Int64 = 10_000
        let full = Recorder()
        let screen = make(full, openedAtMs: 4_000, clock: { now })
        screen.playerAppeared()
        screen.callbacks(for: 0).onFirstFrame(true)
        #expect(full.uptimes[0] == 6_000)

        let slot = Recorder()
        let embedded = make(slot, embedded: true, clock: { now })
        embedded.playerAppeared()  // composed below the fold at 10 000
        now = 16_000
        embedded.markActive()  // first active at 16 000
        now = 16_500
        embedded.markActive()  // a second activation does not move it
        now = 17_200
        embedded.callbacks(for: 0).onFirstFrame(true)
        #expect(slot.uptimes[0] == 1_200)
    }

    // Fails if the failure kind (null from the engine for a decoder-busy) or the mute are not handed to the observer, or the mute's
    // first report is missing: the accumulator needs the value the showing starts from.
    @Test("the failure kind and the mute reach the observer")
    func failureAndMute() {
        let recorder = Recorder()
        let model = make(recorder)
        model.callbacks(for: 1).onFailed("http_4xx")
        model.callbacks(for: 2).onFailed(nil)
        model.session.chooseMuted(false)

        #expect(recorder.kinds[1] == .some("http_4xx"))
        #expect(recorder.kinds[2] == .some(nil))
        #expect(recorder.log.filter { $0.hasPrefix("muted") } == ["muted:true", "muted:false"])
    }

    // Fails if the pages' play state, stalls and seeks are not handed to the observer with their page.
    @Test("the page's play state, stalls, seeks and progress reach the observer under their page")
    func pageReports() {
        let recorder = Recorder()
        let model = make(recorder)
        let page = model.callbacks(for: 2)
        page.onPlayingChanged(true); page.onStall(true); page.onSeek(); page.onProgress(100, 5_000)

        #expect(recorder.log == ["muted:true", "playing:2:true", "stall:2:true", "seek:2", "progress:2"])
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
