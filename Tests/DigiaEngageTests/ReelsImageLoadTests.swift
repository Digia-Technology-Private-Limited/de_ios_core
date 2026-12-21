import Foundation
import Testing

@testable import DigiaEngage

/// How an image reel retries after a transport failure (D17, O42; the rules of Android's R52): the decisions of
/// ``ReelsImageRetry`` and of the page's ``ReelsImageLoad`` that keep a failing link from being asked for in a loop, and keep a
/// recovered one from staying on its spinner. iOS's own trap: `NWPathMonitor` reports the current path as soon as it starts.
@Suite("Reels image retry", .tags(.contract))
struct ReelsImageRetryTests {
    private let wifi = ReelsNetworkPath(satisfied: true, interfaces: ["wifi"])
    private let cellular = ReelsNetworkPath(satisfied: true, interfaces: ["cellular"])
    private let none = ReelsNetworkPath(satisfied: false, interfaces: [])

    /// A retry whose monitor has reported `path` and whose first attempt started at 0.
    private func started(under path: ReelsNetworkPath) -> ReelsImageRetry {
        var retry = ReelsImageRetry()
        _ = retry.pathUpdate(path, nowMs: 0, waiting: false)
        retry.attemptStarted(nowMs: 0)
        return retry
    }

    // Fails if the monitor's report at its start, or the same path again, asks for an attempt: the page would load as fast as
    // the failure comes back (Android's loop, A11-r2-01).
    @Test("the path the monitor reports at its start, and the same path again, are not a change")
    func startUpdateIsNotAChange() {
        var retry = ReelsImageRetry()
        #expect(retry.pathUpdate(wifi, nowMs: 0, waiting: true) == nil, "the first report is the path the attempt starts under")
        retry.attemptStarted(nowMs: 0)
        _ = retry.failed(nowMs: 100)
        #expect(retry.pathUpdate(wifi, nowMs: 200, waiting: true) == nil)
    }

    // Fails if a real change stops asking, asks before the floor from the attempt's start, or keeps the grown backoff.
    @Test("a real change asks for one attempt at the floor from the attempt's start and resets the backoff")
    func realChange() {
        var retry = started(under: wifi)
        for _ in 0 ..< 3 { _ = retry.failed(nowMs: 0) }
        #expect(retry.pathUpdate(cellular, nowMs: 500, waiting: true) == 1_500, "2000 from the attempt's start, now 500")
        retry.attemptStarted(nowMs: 2_000)
        #expect(retry.failed(nowMs: 2_000) == 2_000, "the next failure starts from the first floor again")
    }

    // Fails if the path is read when the failure arrives instead of when the attempt started: a switch while the request was in
    // flight would go unseen (Android A11-r3-02, the Wi-Fi with no internet to mobile data case).
    @Test("a path that changed while the attempt was in flight counts as a change")
    func switchDuringTheAttempt() {
        var retry = started(under: wifi)
        #expect(retry.pathUpdate(cellular, nowMs: 500, waiting: false) == nil, "nothing waits yet: noted, not acted on")
        #expect(retry.failed(nowMs: 1_500) == 500, "the floor from the start (2000) less the 1500 the request took")
    }

    // Fails if the doubling is lost (every wait 2 s), loses its cap, or ends: the second wait is 4 s, so an attempt at 3 s is too
    // early and one by 4.3 s is due (Android A11-r3-04); the timer has no last attempt (the video never stops retrying).
    @Test("with no change the timer waits 2 s, doubling to 30 s, and never ends")
    func timerDoublesAndNeverEnds() {
        var retry = started(under: wifi)
        let waits = (0 ..< 8).map { _ in retry.failed(nowMs: 0) }
        #expect(waits == [2_000, 4_000, 8_000, 16_000, 30_000, 30_000, 30_000, 30_000])
    }

    // Fails if a failure with no path at all grows the backoff: swiping about offline would put the load after the network's
    // return behind 30 s (Android A11-r3-03).
    @Test("failures with no path at all do not grow the backoff")
    func offlineDoesNotGrowTheBackoff() {
        var retry = started(under: none)
        #expect((0 ..< 6).map { _ in retry.failed(nowMs: 0) } == Array(repeating: 2_000, count: 6))
        _ = retry.pathUpdate(wifi, nowMs: 10, waiting: false)
        retry.attemptStarted(nowMs: 10)
        #expect(retry.failed(nowMs: 10) == 2_000)
        #expect(retry.failed(nowMs: 10) == 4_000, "a path that exists but fails does grow it")
    }

    // Fails if a path that changed while an attempt was in flight leaves the grown backoff in place (`failed()`'s in-flight branch
    // resets it, as a real change does while waiting): the next unchanged failure would wait 8 s, not the first floor
    // (I11-r1-05c).
    @Test("a change during an attempt resets the grown backoff")
    func changeDuringTheAttemptResetsTheBackoff() {
        var retry = started(under: wifi)
        #expect([retry.failed(nowMs: 0), retry.failed(nowMs: 0)] == [2_000, 4_000], "the backoff has grown to 8 s")
        retry.attemptStarted(nowMs: 10_000)
        _ = retry.pathUpdate(cellular, nowMs: 10_500, waiting: false)
        #expect(retry.failed(nowMs: 11_000) == 1_000, "the floor from the attempt's start")
        retry.attemptStarted(nowMs: 12_000)
        #expect(retry.failed(nowMs: 12_000) == 2_000, "unchanged now: the first floor again, not 8 s")
    }

    // Fails if a failure before the monitor's first report grows the backoff (no path is known to be usable yet).
    @Test("failures before any path is reported do not grow the backoff")
    func noPathYetDoesNotGrowTheBackoff() {
        var retry = ReelsImageRetry()
        retry.attemptStarted(nowMs: 0)
        #expect((0 ..< 3).map { _ in retry.failed(nowMs: 0) } == [2_000, 2_000, 2_000])
    }

    @Test("a drawn picture resets the backoff")
    func drewResets() {
        var retry = started(under: wifi)
        for _ in 0 ..< 4 { _ = retry.failed(nowMs: 0) }
        retry.drew()
        #expect(retry.failed(nowMs: 0) == 2_000)
    }
}

/// A clock the test moves: ``sleepMs`` returns once ``advance(by:)`` has passed its deadline.
@MainActor
final class ReelsManualClock {
    private(set) var nowMs: Int64 = 0
    private var waiters: [(deadline: Int64, resume: CheckedContinuation<Void, Never>)] = []

    func sleep(_ ms: Int64) async {
        let deadline = nowMs + ms
        await withCheckedContinuation { waiters.append((deadline, $0)) }
    }

    func advance(by ms: Int64) async {
        // The tasks started since the last call get to their sleep first, so their deadline is from the time they asked.
        for _ in 0 ..< 5 { await Task.yield() }
        nowMs += ms
        // The wake-ups may be cancelled sleeps, and a woken task may sleep again: settle until nothing is due.
        for _ in 0 ..< 5 {
            let due = waiters.filter { $0.deadline <= nowMs }
            waiters.removeAll { $0.deadline <= nowMs }
            for waiter in due { waiter.resume.resume() }
            for _ in 0 ..< 5 { await Task.yield() }
        }
    }
}

@MainActor
@Suite("Reels image load", .serialized, .tags(.contract))
struct ReelsImageLoadTests {
    /// A path watch the test drives: `fire` is the platform calling the handler. `starts` counts the watches opened.
    @MainActor
    final class FakeWatch {
        var handlers: [@MainActor (ReelsNetworkPath) -> Void] = []
        var starts = 0
        var stops = 0
        let clock = ReelsManualClock()
        var tuning: ReelsImageLoadTuning {
            ReelsImageLoadTuning(
                watch: ReelsPathWatch { [unowned self] handler in
                    starts += 1
                    handlers.append(handler)
                    // Strong: a freed load stops its watch from a task that may run after the test is over.
                    return { [self] in stops += 1 }
                },
                nowMs: { [unowned self] in clock.nowMs },
                sleepMs: { [unowned self] in await clock.sleep($0) })
        }
        func fire(_ path: ReelsNetworkPath) { handlers.last?(path) }
    }

    private let wifi = ReelsNetworkPath(satisfied: true, interfaces: ["wifi"])
    private let cellular = ReelsNetworkPath(satisfied: true, interfaces: ["cellular"])
    private let none = ReelsNetworkPath(satisfied: false, interfaces: [])
    private let link = "https://cdn.test/a.jpg"

    /// A load that began under `path`: the page appeared and the monitor reported the path, as it does at its start.
    private func begun(_ watch: FakeWatch, under path: ReelsNetworkPath? = nil) -> ReelsImageLoad {
        ReelsImageNegativeCache.reset()
        let load = ReelsImageLoad()
        load.configure(watch.tuning)
        load.begin()
        if let path { watch.fire(path) }
        return load
    }

    // Fails if a callback at the watch's start retries, if a network failure shows a failure, or if the timer stops being the
    // thing that retries a link whose path never changed (Android A11-r3-01: the spinner forever).
    @Test("a network failure keeps loading; the monitor's start report is no retry; the timer retries with no change")
    func timerRetriesWithNoChange() async {
        let watch = FakeWatch()
        let load = begun(watch, under: wifi)
        load.didFail(kind: "network", url: link)
        #expect(load.loading && load.failedKind == nil, "no label, no failure")
        watch.fire(wifi)
        await watch.clock.advance(by: 1_900)
        #expect(load.attempt == 0, "the same path reported again is not a change")
        await watch.clock.advance(by: 200)
        #expect(load.attempt == 1, "the timer asked again at 2 s")

        load.didFail(kind: "network", url: link)
        await watch.clock.advance(by: 3_900)
        #expect(load.attempt == 1, "the second wait is 4 s: nothing at 3.9 s")
        await watch.clock.advance(by: 200)
        #expect(load.attempt == 2)
        #expect(load.loading, "the spinner stayed up through every attempt")
    }

    // Fails if a real change waits for the (longer) timer instead of the floor from the attempt's start.
    @Test("a real change retries at the floor, before the timer")
    func realChangeBeatsTheTimer() async {
        let watch = FakeWatch()
        let load = begun(watch, under: wifi)
        load.didFail(kind: "network", url: link)
        await watch.clock.advance(by: 2_000)
        #expect(load.attempt == 1)
        load.didFail(kind: "network", url: link)
        await watch.clock.advance(by: 500)
        watch.fire(cellular)
        await watch.clock.advance(by: 1_400)
        #expect(load.attempt == 1, "2000 from the attempt's start, which was 500 ago")
        await watch.clock.advance(by: 200)
        #expect(load.attempt == 2, "at 4 s, where the timer would have waited until 6 s")
    }

    // Fails if the path is not taken when the attempt starts (A11-r3-02).
    @Test("a switch while the request is in flight retries at the floor")
    func switchDuringTheAttempt() async {
        let watch = FakeWatch()
        let load = begun(watch, under: wifi)
        await watch.clock.advance(by: 800)
        watch.fire(cellular)
        await watch.clock.advance(by: 700)
        load.didFail(kind: "network", url: link)
        await watch.clock.advance(by: 400)
        #expect(load.attempt == 0)
        await watch.clock.advance(by: 200)
        #expect(load.attempt == 1, "at 2.1 s: the floor from the start, where the timer would wait until 3.5 s")
    }

    // Fails if a burst of changes asks for an attempt each.
    @Test("a burst of changes is one attempt")
    func burstIsOneAttempt() async {
        let watch = FakeWatch()
        let load = begun(watch, under: wifi)
        load.didFail(kind: "network", url: link)
        await watch.clock.advance(by: 100)
        for path in [cellular, none, wifi, cellular, none] { watch.fire(path) }
        await watch.clock.advance(by: 1_950)
        #expect(load.attempt == 1)
    }

    // Fails if a settle waits for the timer, or each offline settle grows the wait for the return of the network.
    @Test("a settle retries at once and an offline one does not grow the wait")
    func settleIsImmediateAndFreeOffline() async {
        let watch = FakeWatch()
        let load = begun(watch, under: none)
        load.didFail(kind: "network", url: link)
        for round in 1 ... 4 {
            load.settledAgain()
            await watch.clock.advance(by: 0)
            #expect(load.attempt == round, "settle \(round)")
            load.didFail(kind: "network", url: link)
        }
        await watch.clock.advance(by: 2_100)
        #expect(load.attempt == 5, "the timer still waits 2 s after four offline failures")
    }

    // Fails if leaving the page leaves a watcher or a timer running.
    @Test("leaving the page stops the watch and the timer")
    func leavingStops() async {
        let watch = FakeWatch()
        let load = begun(watch, under: wifi)
        load.didFail(kind: "network", url: link)
        load.stop()
        await watch.clock.advance(by: 100_000)
        #expect(load.attempt == 0)
        #expect(watch.stops == 1)
    }

    // Fails if every 4xx is remembered: a CDN's 429 (or 408, 416) during a burst would show the label for the rest of the session
    // (I11-r1-03); the video engine keeps none of the three. The kind stays `http_4xx` either way.
    @Test("a 404 is remembered for the session, a 429, 408 and 416 are not; all are `http_4xx`")
    func transientFourXXIsNotRemembered() {
        for (status, remembered) in [(404, true), (410, true), (429, false), (408, false), (416, false)] {
            let watch = FakeWatch()
            let load = begun(watch, under: wifi)
            let url = "https://cdn.test/status-\(status).jpg"
            var reported: [String] = []
            load.onFailedForGood = { reported.append($0) }
            load.didFail(kind: "http_4xx", url: url, status: status)
            #expect(reported == ["http_4xx"], Comment(rawValue: "\(status)"))
            #expect(ReelsImageNegativeCache.contains(url) == remembered, Comment(rawValue: "\(status)"))
        }
    }

    // Fails if a failure that lands after the page left (WebImage does not cancel its load) starts a watch and a timer for a page
    // that is gone (I11-r1-09); the page asks again when it is back.
    @Test("a network failure after the page left starts no watch and no timer; the page asks again when it is back")
    func lateNetworkFailureAfterStop() async {
        let watch = FakeWatch()
        let load = begun(watch, under: wifi)
        load.stop()
        load.didFail(kind: "network", url: link)
        await watch.clock.advance(by: 2_100)
        #expect(watch.starts == 1, "no new watch")
        #expect(load.attempt == 0, "no timer attempt with the page gone")
        load.begin()
        #expect(load.attempt == 1, "back on screen it asks at once")
        #expect(load.loading)
    }

    // Fails if a load that is freed while it watches leaves its monitor running.
    @Test("a load that is freed stops its watch")
    func freedLoadStopsItsWatch() async {
        let watch = FakeWatch()
        var load: ReelsImageLoad? = begun(watch, under: wifi)
        #expect(watch.stops == 0)
        load = nil
        await watch.clock.advance(by: 0)
        #expect(watch.stops == 1)
        _ = load
    }

    @Test("a settle asks again; a drawn picture stops the watch")
    func settleAndDraw() async {
        let watch = FakeWatch()
        let load = begun(watch, under: wifi)
        load.didFail(kind: "network", url: link)
        load.settledAgain()
        await watch.clock.advance(by: 0)
        #expect(load.attempt == 1)
        load.didDraw()
        #expect(watch.stops == 1)
        #expect(!load.loading)
    }

    // Fails if a 4xx stops being final (the label) or is asked for again in the session (O43); a 5xx and decode are final but
    // not cached, and none of them watches the network again.
    @Test("a 4xx is final and remembered for the session; other kinds are final without being remembered")
    func finalKinds() async {
        for kind in ["http_4xx", "http_5xx", "decode", "invalid_url"] {
            let watch = FakeWatch()
            let load = begun(watch, under: wifi)
            var reported: [String] = []
            load.onFailedForGood = { reported.append($0) }
            load.didFail(kind: kind, url: "https://cdn.test/\(kind).jpg")
            #expect(load.failedKind == kind)
            #expect(reported == [kind])
            #expect(!load.loading)
            #expect(ReelsImageNegativeCache.contains("https://cdn.test/\(kind).jpg") == (kind == "http_4xx"), Comment(rawValue: kind))
            await watch.clock.advance(by: 60_000)
            #expect(load.attempt == 0, "not asked for again")
            #expect(watch.stops == 1)
        }
    }
}

/// Where a chrome canvas's `storyMute` draws (D17): a viewer whose page has no sound (a reels image page) draws none; every
/// other viewer, and no viewer at all, is as it was.
@Suite("Canvas story mute availability", .tags(.contract, .canvas))
struct CanvasStoryMuteAvailabilityTests {
    // Fails if the mute widget ignores `muteAvailable`, or the close widget starts to follow it.
    @Test("a mute button is not drawn where the page has no sound; a close button always is")
    func isDrawn() {
        let image = CanvasStoryViewerState(muteAvailable: false)
        let video = CanvasStoryViewerState()
        #expect(!CanvasStoryChromeButton.isDrawn(kind: .mute, visible: true, viewer: image))
        #expect(CanvasStoryChromeButton.isDrawn(kind: .mute, visible: true, viewer: video))
        #expect(CanvasStoryChromeButton.isDrawn(kind: .mute, visible: true, viewer: nil), "outside a viewer: the resting state")
        #expect(CanvasStoryChromeButton.isDrawn(kind: .close, visible: true, viewer: image))
        #expect(!CanvasStoryChromeButton.isDrawn(kind: .mute, visible: false, viewer: video))
    }
}
