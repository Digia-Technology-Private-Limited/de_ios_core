import AVFoundation
import Combine
import Testing

@testable import DigiaEngage
@testable import DigiaVideoEngine

/// The reels player model over the REAL plan and a pool whose players never read the network (reels plan I5): what a
/// page is told to mount, at which rank, and when. Port of the Android cases that pin the plan's rules through the player
/// (`ReelsPlayerPlanTest`, P3r1-01, P3r1-09, P3r2-04). Nested in `RenderedUITests`: it installs `MediaOrigin`.
extension RenderedUITests {
@MainActor
@Suite("Reels player model", .serialized, .tags(.integration, .media))
struct ReelsPlayerModelTests {
    private struct Network: SlowNetworkSource {
        var isSlow = false
        var isMetered = false
    }

    private static let namespace = "mdl"

    private func make(count: Int, start: Int) -> (model: ReelsPlayerModel, mounted: MountLog) {
        MediaOrigin.install()
        MediaServices.override(videoSession: MediaOrigin.session())
        var services = MediaServices.current
        services.videoPool = VideoPlayerPool(
            maxPlayers: 4, makeItem: { _ in AVPlayerItem(url: URL(fileURLWithPath: "/nonexistent/reel.mp4")) })
        let reels = (0 ..< count).map { Reel(id: "r\($0)", videoUrl: MediaOrigin.rawURL("r\($0).mp4"), posterUrl: nil, overlay: nil) }
        let model = ReelsPlayerModel(
            reels: reels, startIndex: start, config: ReelsPlayerConfig(), lowClass: false, host: ReelsPlayerHost())
        let log = MountLog()
        log.subscription = model.state.$mounted.sink { log.sets.append($0) }
        model.start(services: services, namespace: Self.namespace, slow: Network())
        return (model, log)
    }

    @MainActor
    final class MountLog {
        var sets: [Set<Int>] = []
        var subscription: AnyCancellable?
        /// Every page that was ever allowed to mount a player.
        var everMounted: Set<Int> { sets.reduce(into: []) { $0.formUnion($1) } }
    }

    private func mounts(_ model: ReelsPlayerModel, _ page: Int) -> Bool {
        model.input(for: page, namespace: Self.namespace)?.mountsPlayer ?? false
    }

    // Fails if the neighbours mount before the settled reel drew (they would compete with it for the connection, P3r1-01),
    // or once it drew they do not, or take the wrong rank (the previous page ranks behind the next).
    @Test("only the settled page mounts a player until it draws its first frame, then its neighbours do, ranked by side")
    func neighboursWaitForTheFirstFrame() async throws {
        let (model, _) = make(count: 8, start: 2)
        defer { model.stop(); MediaOrigin.end() }

        #expect(await waitUntilMedia { mounts(model, 2) })
        #expect(!mounts(model, 1) && !mounts(model, 3), "no neighbour before the first frame")
        model.callbacks(for: 2).onFirstFrame(true)
        #expect(await waitUntilMedia { mounts(model, 1) && mounts(model, 3) }, "the neighbours follow it")
        #expect(!mounts(model, 0) && !mounts(model, 4))
        #expect(model.input(for: 2, namespace: Self.namespace)?.rank == .viewerPage)
        #expect(model.input(for: 1, namespace: Self.namespace)?.rank == .viewerPrev)
        #expect(model.input(for: 3, namespace: Self.namespace)?.rank == .viewerNext)
    }

    // Fails if the settled page's first-frame state is not read at the settle (a neighbour that drew before it became the page
    // would leave the plan waiting for a frame that already drew: its own neighbours would never mount).
    @Test("a neighbour that already drew becomes the page with its own neighbours at once")
    func firstFrameReadAtTheSettle() async throws {
        let (model, _) = make(count: 8, start: 2)
        defer { model.stop(); MediaOrigin.end() }
        #expect(await waitUntilMedia { mounts(model, 2) })
        model.callbacks(for: 2).onFirstFrame(true)
        #expect(await waitUntilMedia { mounts(model, 3) })

        model.callbacks(for: 3).onFirstFrame(true) // it drew as a neighbour: nothing is driven yet
        model.pagerSettled(3)
        #expect(await waitUntilMedia { mounts(model, 4) && mounts(model, 2) && mounts(model, 3) }, "page 4 mounts with no wait")
    }

    private final class LineCapture: DiagnosticSink, @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [String] = []
        var lines: [String] { lock.withLock { seen } }
        func accepts(_ record: TimelineRecord) -> Bool { record.message.hasPrefix("neighbour_ready_at_swipe") }
        func emit(_ record: TimelineRecord) { lock.withLock { seen.append(record.message) } }
    }

    // Fails if a settle that follows a drag stops logging exactly one line (the landing page's readiness and the hold the plan stood
    // in), or a drag that springs back logs (D21 telemetry, INFO). The order of the three events is pinned by the tracker's tests.
    @Test("a settled swipe logs one neighbour_ready_at_swipe line with the first frame before the drag")
    func swipeLogsNeighbourReady() async throws {
        let capture = LineCapture()
        let level = DigiaLogger.level
        DigiaLogger.configure(.info)
        DigiaLogger.registerSink(capture)
        defer { DigiaLogger.unregisterSink(capture); DigiaLogger.configure(level) }
        let (model, _) = make(count: 8, start: 2)
        defer { model.stop(); MediaOrigin.end() }
        #expect(await waitUntilMedia { mounts(model, 2) })
        model.callbacks(for: 2).onFirstFrame(true)
        #expect(await waitUntilMedia { mounts(model, 3) })
        model.callbacks(for: 3).onFirstFrame(true)

        model.pagerMoveStarted()
        model.pagerSettled(3)
        #expect(capture.lines.count == 1)
        let line = capture.lines.first ?? ""
        #expect(line.hasPrefix("neighbour_ready_at_swipe (page=3, from=2, dir=next, ready=true, "), "\(line)")
        #expect(line.hasSuffix("hold=ok)"), "\(line)")

        model.pagerMoveStarted()
        model.pagerSettled(3)  // a drag that sprang back is no swipe
        #expect(capture.lines.count == 1)
    }

    private func capturing(_ body: (LineCapture) async throws -> Void) async rethrows {
        let capture = LineCapture()
        let level = DigiaLogger.level
        DigiaLogger.configure(.info)
        DigiaLogger.registerSink(capture)
        defer { DigiaLogger.unregisterSink(capture); DigiaLogger.configure(level) }
        try await body(capture)
    }

    private func mixedModel() -> ReelsPlayerModel {
        var reels = (0 ..< 6).map { Reel(id: "r\($0)", videoUrl: "https://cdn.test/\($0).mp4", posterUrl: nil, overlay: nil) }
        reels[3] = Reel(id: "r3", videoUrl: nil, posterUrl: nil, overlay: nil, imageUrl: "https://cdn.test/3.png")
        return ReelsPlayerModel(reels: reels, startIndex: 2, config: ReelsPlayerConfig(), lowClass: false, host: ReelsPlayerHost())
    }

    // Fails if an image landing is logged (`!reels[page].isImage`: an image has no player, so "was its neighbour ready" is no question
    // for it), or a video landing after it is not.
    @Test("a swipe onto an image reel logs nothing, onto a video it does")
    func imageLandingsAreNotLogged() async {
        await capturing { capture in
            let model = mixedModel()
            model.pagerMoveStarted()
            model.pagerSettled(3)
            #expect(capture.lines.isEmpty, "page 3 is an image")
            model.pagerMoveStarted()
            model.pagerSettled(4)
            #expect(capture.lines.count == 1)
        }
    }

    // Fails if a swipe in a player that may not play (the idle slot, a cover, the app in the background) is logged
    // (`state.playbackAllowed`): no plan holds players there, so a cold landing would be blamed on the plan.
    @Test("a swipe while playback is not allowed logs nothing")
    func idleSwipesAreNotLogged() async {
        await capturing { capture in
            let model = mixedModel()
            model.setPlaybackAllowed(false)
            model.pagerMoveStarted()
            model.pagerSettled(4)
            #expect(capture.lines.isEmpty)
            model.setPlaybackAllowed(true)
            model.pagerMoveStarted()
            model.pagerSettled(5)
            #expect(capture.lines.count == 1)
        }
    }

    // Fails if the plan driver is not given the session's memory as the start of the players it takes (`ReelsPlayerModel.start`'s
    // `startOf`, r1-22): a reel that lost its player and comes back as a neighbour would be prepared at 0 and sought later by the page,
    // one wasted preroll per evicted return.
    @Test("the plan prepares a reel it takes back where the session remembers it was left")
    func planStartsWhereTheReelWasLeft() async throws {
        let (model, _) = make(count: 4, start: 1)
        defer { model.stop(); MediaOrigin.end() }
        let driver = try #require(model.plan?.driver)
        #expect(driver.startOf?(2) == nil, "a reel never left has no start of its own")
        model.callbacks(for: 2).onLeaving(4_200, 10_000)
        #expect(driver.startOf?(2) == 4_200)
        model.callbacks(for: 2).onLeaving(0, 10_000)
        #expect(driver.startOf?(2) == nil, "one left at its start has nothing to resume")
    }

    // Fails if the pages a fling passes mount a player (each would open a connection and a decoder for a page the person
    // never stopped on, P3r1-09), or the page it lands on waits behind them.
    @Test("a fling from page 3 to page 6 mounts nothing on pages 4 and 5")
    func flingMountsNothingOnThePagesItPasses() async throws {
        let (model, log) = make(count: 9, start: 3)
        defer { model.stop(); MediaOrigin.end() }
        #expect(await waitUntilMedia { mounts(model, 3) })
        model.callbacks(for: 3).onFirstFrame(true)
        #expect(await waitUntilMedia { mounts(model, 2) && mounts(model, 4) })
        let before = log.sets.count

        // The pager passes 4 and 5 (the anchor moves, nothing is settled) and rests on 6.
        model.setAnchor(4)
        model.setAnchor(5)
        model.pagerSettled(6)
        #expect(await waitUntilMedia { mounts(model, 6) && !mounts(model, 4) })
        #expect(!mounts(model, 5), "the page it passed is not mounted")
        #expect(!log.sets[before...].contains { $0.contains(5) }, "and never was, on the way")
        #expect(!mounts(model, 7), "nor the next page, until page 6 drew")
    }

    // Fails if a reel that failed keeps its neighbours waiting for a frame it will never draw (the reel after it would stay
    // unmounted), or the failed reel is treated as drawn.
    @Test("a settled reel that failed lets its neighbours mount")
    func failedReelReleasesTheNeighbours() async throws {
        let (model, _) = make(count: 6, start: 2)
        defer { model.stop(); MediaOrigin.end() }
        #expect(await waitUntilMedia { mounts(model, 2) })
        #expect(!mounts(model, 3))

        model.callbacks(for: 2).onFailed(nil)
        #expect(await waitUntilMedia { mounts(model, 3) }, "the plan stops waiting for a frame that will not come")
        #expect(model.session.index == 2, "and the failed reel does not advance")
    }

    private func handoverModel(start: Int, handedOver: Int?) -> ReelsPlayerModel {
        let reels = (0 ..< 4).map { Reel(id: "r\($0)", videoUrl: "https://cdn.test/\($0).mp4", posterUrl: nil, overlay: nil) }
        return ReelsPlayerModel(
            reels: reels, startIndex: start, config: ReelsPlayerConfig(), lowClass: false, host: ReelsPlayerHost(),
            handedOverIndex: handedOver)
    }

    // Fails if the handed-over start page is not seeded into `mounted` (`ReelsPlayerModel.init`): it would wait for the plan's
    // first publish to take the player the preview or tile still holds, and the join comes later (P4i-r1-04).
    @Test("the handed-over start page mounts before the plan first publishes; another page's handover is dropped")
    func handedOverPageIsMountedFromTheStart() {
        #expect(handoverModel(start: 2, handedOver: 2).state.mounted == [2])
        #expect(handoverModel(start: 2, handedOver: 1).state.mounted.isEmpty, "only the page the open starts at can be handed over")
        #expect(handoverModel(start: 2, handedOver: nil).state.mounted.isEmpty)
    }

    // Fails if the handover outlives its join (`handoverReported` in `input(for:)`): a later re-borrow of the page would keep
    // the playhead the player had instead of starting at 0 (P4i-r1-01).
    @Test("the handover is consumed once, at the join, and only the start page carries it")
    func handoverEndsAtTheJoin() {
        let model = handoverModel(start: 2, handedOver: 2)
        #expect(model.input(for: 2, namespace: Self.namespace)?.resumeHandedOver == true)
        #expect(model.input(for: 1, namespace: Self.namespace)?.resumeHandedOver == false)

        model.callbacks(for: 2).onHandedOverJoined()

        #expect(model.input(for: 2, namespace: Self.namespace)?.resumeHandedOver == false, "joined: later borrows start at 0")
    }
    // Fails if the surface's fallback (`ReelsPlayerHost.handoverHeld`) is not read in `input(for:)` (N-r2-1): the page would keep
    // `resumeHandedOver` after the entry gave the player up.
    @Test("a handover the entry gave up is no longer resumed")
    func handoverGivenUpIsNotResumed() {
        var held = true
        let reels = (0 ..< 4).map { Reel(id: "r\($0)", videoUrl: "https://cdn.test/\($0).mp4", posterUrl: nil, overlay: nil) }
        let model = ReelsPlayerModel(
            reels: reels, startIndex: 2, config: ReelsPlayerConfig(), lowClass: false,
            host: ReelsPlayerHost(handoverHeld: { held }), handedOverIndex: 2)
        #expect(model.input(for: 2, namespace: Self.namespace)?.resumeHandedOver == true)
        held = false
        #expect(model.input(for: 2, namespace: Self.namespace)?.resumeHandedOver == false)
    }

    // Fails if `started` is filled for a page that is not the settled one, or not cleared when the pager leaves the page
    // (`ReelsPlayerModel.callbacks`, `pagerSettled`): a neighbour that drew while parked, or a reel moved back to, would
    // resume a stale remount playhead (P4i-r2-01, P4i-r1-01). A left page's own place is the session's memory (D21b), not `started`.
    @Test("only the settled page that drew its first frame resumes on a remount, until it is left")
    func remountResumesOnlyTheStartedSettledPage() {
        let model = handoverModel(start: 1, handedOver: nil)
        func resumes(_ page: Int) -> Bool? { model.input(for: page, namespace: Self.namespace)?.resumesRemount }
        #expect(resumes(1) == false, "a fresh open starts at 0")
        model.callbacks(for: 2).onFirstFrame(true)
        #expect(resumes(2) == false, "a neighbour that drew while parked is not a remount")
        model.callbacks(for: 1).onFirstFrame(true)
        #expect(resumes(1) == true, "the settled page that drew keeps its playhead on a remount")
        model.callbacks(for: 1).onFirstFrame(false)
        #expect(resumes(1) == true, "its view leaving the window (onDisappear) does not forget it")
        model.pagerSettled(2)
        model.pagerSettled(1)
        #expect(resumes(1) == false, "a page that was left owes no remount resume: its place is the session's memory (D21b)")
    }

    // Fails if a tap on a slot that was not playing pauses it (`ReelsPlayerModel.slotTap`, D21: the tap only asks for the turn),
    // if a tap on a playing one stops asking the page to pause, if any tap changes the sound again (Q2: the sound is the mute
    // button's), or if the first tap on a metered slot stops starting it with sound (D6, D16).
    @Test("a tap pauses or resumes only a slot that was playing and never touches the sound; the first tap on a metered slot unmutes")
    func slotTapPausesOnlyWhenPlaying() {
        let model = handoverModel(start: 0, handedOver: nil)
        var playing = false
        model.setEmbedded(started: true, tap: { playing })
        let muted = model.session.muted
        #expect(model.slotTap() == false, "not playing: the tap only asks for the turn")
        #expect(model.session.muted == muted)
        playing = true
        #expect(model.slotTap() == true, "playing: the page pauses or resumes")
        #expect(model.session.muted == muted, "the sound stays")
        model.session.chooseMuted(true)
        model.setEmbedded(started: false, tap: { false })
        #expect(model.slotTap() == false, "the first tap on a metered slot only starts it")
        #expect(model.session.muted == false, "and plays with sound")
    }

    // Fails if a tap on an image sets the sound (D17: an image has no sound; the mute stays for the next video), stops taking the
    // turn, or stops letting an image pause (D21).
    @Test("a tap on a slot showing an image takes the turn, leaves the sound alone and pauses the playing image")
    func slotTapOnAnImage() {
        MediaOrigin.install()
        defer { MediaOrigin.end() }
        let reels = [
            Reel(id: "i", videoUrl: nil, posterUrl: nil, overlay: nil, imageUrl: "https://cdn.test/i.jpg"),
            Reel(id: "v", videoUrl: "https://cdn.test/v.mp4", posterUrl: nil, overlay: nil),
        ]
        let model = ReelsPlayerModel(
            reels: reels, startIndex: 0, config: ReelsPlayerConfig(), lowClass: false, host: ReelsPlayerHost(), embedded: true)
        var tookTurn = 0
        model.setEmbedded(started: true, tap: { tookTurn += 1; return true })
        #expect(model.slotTap() == true, "a playing image pauses")
        #expect(tookTurn == 1, "the tap still takes the turn")
        #expect(model.session.muted, "an image: the sound stays")
        model.setEmbedded(started: false, tap: { tookTurn += 1; return false })
        #expect(model.slotTap() == false)
        #expect(tookTurn == 2)
        #expect(model.session.muted, "the first tap on a metered slot starts the image without unmuting")
    }

    // Fails if the slot's remount does not carry the playhead the page last reported (`ReelsPlayerModel.playhead`, D16a-r2-01),
    // or the full-screen player starts to (it keeps `resumesRemount`'s nil start), or the playhead outlives the page's turn.
    @Test("the slot's settled page carries its reported playhead for a remount; the full screen does not; a left page forgets it")
    func slotCarriesItsPlayhead() {
        func model(embedded: Bool) -> ReelsPlayerModel {
            let reels = (0 ..< 3).map { Reel(id: "r\($0)", videoUrl: "https://cdn.test/\($0).mp4", posterUrl: nil, overlay: nil) }
            return ReelsPlayerModel(
                reels: reels, startIndex: 0, config: ReelsPlayerConfig(), lowClass: false, host: ReelsPlayerHost(), embedded: embedded)
        }
        for embedded in [true, false] {
            let m = model(embedded: embedded)
            func at(_ page: Int) -> Int64? { m.input(for: page, namespace: Self.namespace)?.resumeAtMs }
            m.callbacks(for: 0).onProgress(4_000, 10_000)
            #expect(at(0) == nil, "not started yet: a fresh open starts at 0")
            m.callbacks(for: 0).onFirstFrame(true)
            #expect(at(0) == (embedded ? 4_000 : nil), "embedded: the reported playhead; full screen: none")
            m.callbacks(for: 1).onFirstFrame(true)
            m.pagerSettled(1)
            #expect(at(1) == nil, "a page just moved to has reported nothing")
            m.callbacks(for: 1).onProgress(900, 10_000)
            #expect(at(1) == (embedded ? 900 : nil))
            m.pagerSettled(0)
            #expect(at(0) == nil && at(1) == nil, "the page that was left drops the slot's remount playhead (its own place is the session's memory, D21b)")
        }
    }

    // Fails if the playhead of one reel is used for another (`ReelsPlayerModel.playhead` is dropped in `pagerSettled` when the
    // page is left; D16a-r3-01): reel 0 at 4 s, a swipe to reel 1 that had not opened (it fails, then recovers its first
    // frame with no progress reported) must start at 0, not at 4 s.
    @Test("a reel reached by a swipe that has reported no progress starts at 0, never at the previous reel's playhead")
    func playheadIsNotUsedForAnotherReel() {
        let reels = (0 ..< 3).map { Reel(id: "r\($0)", videoUrl: "https://cdn.test/\($0).mp4", posterUrl: nil, overlay: nil) }
        let model = ReelsPlayerModel(
            reels: reels, startIndex: 0, config: ReelsPlayerConfig(), lowClass: false, host: ReelsPlayerHost(), embedded: true)
        func input(_ page: Int) -> ReelsPageInput? { model.input(for: page, namespace: Self.namespace) }
        model.callbacks(for: 0).onFirstFrame(true)
        model.callbacks(for: 0).onProgress(4_000, 10_000)
        #expect(input(0)?.resumeAtMs == 4_000)
        model.pagerSettled(1)
        model.callbacks(for: 1).onFirstFrame(true)
        #expect(input(1)?.resumesRemount == true && input(1)?.resumeAtMs == nil, "reel 1 has no playhead of its own: it starts at 0")
    }

    // Fails if `pagerSettled` does not put the page it settles on into `started` when that page already drew its first
    // frame while parked (D16i-r1-01): the reel swiped to would restart at 0 on any remount.
    @Test("a neighbour that drew while parked resumes on a remount once it is settled; one that did not starts at 0")
    func swipedToPageResumesOnRemount() {
        let model = handoverModel(start: 1, handedOver: nil)
        func resumes(_ page: Int) -> Bool? { model.input(for: page, namespace: Self.namespace)?.resumesRemount }
        model.callbacks(for: 2).onFirstFrame(true)
        model.pagerSettled(2)
        #expect(resumes(2) == true, "the page swiped to, which drew while parked, keeps its playhead on a remount")
        model.pagerSettled(0)
        #expect(resumes(0) == false, "a page that never drew starts at 0")
    }

    // Fails if a page's leave report does not reach the session (`ReelsPlayerModel.callbacks` `onLeaving`), is stored under
    // another reel, or the page input does not carry it (`rememberedMs`): a swipe back to a reel the pool took would start its new
    // player at 0 (D21b rule 1). A reel never left, and every reel of a new showing, carry none.
    @Test("a page that is left hands its place to the session and its input carries it; a new showing carries none")
    func leftPageCarriesItsPlace() {
        func advanceModel() -> ReelsPlayerModel {
            let reels = (0 ..< 4).map { Reel(id: "r\($0)", videoUrl: "https://cdn.test/\($0).mp4", posterUrl: nil, overlay: nil) }
            return ReelsPlayerModel(
                reels: reels, startIndex: 1, config: ReelsPlayerConfig(endBehavior: .advance), lowClass: false, host: ReelsPlayerHost())
        }
        let model = advanceModel()
        func remembered(_ page: Int, in m: ReelsPlayerModel) -> Int64? { m.input(for: page, namespace: Self.namespace)?.rememberedMs }
        #expect(remembered(1, in: model) == nil, "a reel never left starts at 0")
        model.callbacks(for: 1).onLeaving(4_200, 10_000)
        model.pagerSettled(2)
        #expect(remembered(1, in: model) == 4_200)
        #expect(remembered(2, in: model) == nil && remembered(0, in: model) == nil, "the place is per reel")
        model.callbacks(for: 1).onLeaving(9_900, 10_000)
        #expect(remembered(1, in: model) == nil, "left at the end of an advance reel: it starts again")
        #expect(remembered(1, in: advanceModel()) == nil, "a new showing starts every reel at 0")
    }

    private func slotModel(memory: ReelsSlotMemory?) -> ReelsPlayerModel {
        let reels = (0 ..< 4).map { Reel(id: "r\($0)", videoUrl: "https://cdn.test/\($0).mp4", posterUrl: nil, overlay: nil) }
        return ReelsPlayerModel(
            reels: reels, startIndex: 0, config: ReelsPlayerConfig(endBehavior: .advance), lowClass: false, host: ReelsPlayerHost(),
            embedded: memory != nil, memory: memory)
    }

    // Fails if an `inSlot` player's place dies with its view (r1-04: a host that releases the slot when it scrolls out, a reused
    // cell, an unmounted row): the entry's memory must give the next player the reel that was on screen (`slotMemory?.index`), the
    // settled reel's playhead (`session.remember` on its progress, which is otherwise only written at a leave) and the playhead of
    // a reel that was left. A full-screen player keeps nothing across opens.
    @Test("a new inSlot player resumes the page and every reel's playhead its entry's memory holds; a full-screen one starts over")
    func slotMemoryOutlivesThePlayer() {
        let memory = ReelsSlotMemory()
        let first = slotModel(memory: memory)
        first.callbacks(for: 0).onLeaving(6_000, 10_000)
        first.pagerSettled(2)
        first.callbacks(for: 2).onProgress(4_000, 10_000)

        let second = slotModel(memory: memory)
        #expect(second.session.index == 2, "back on the reel that was on screen")
        #expect(second.input(for: 2, namespace: Self.namespace)?.rememberedMs == 4_000, "its playhead")
        #expect(second.input(for: 0, namespace: Self.namespace)?.rememberedMs == 6_000, "and the one of the reel that was left")

        let fullScreen = slotModel(memory: nil)
        #expect(fullScreen.session.index == 0)
        #expect(fullScreen.input(for: 0, namespace: Self.namespace)?.rememberedMs == nil)
    }
}
}
