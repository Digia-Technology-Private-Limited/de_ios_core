import Testing

@testable import DigiaEngage

/// What an `inSlot` entry keeps while the host rebuilds the slot view (D24-r1-03), and what the swipe hint needs of the next reel
/// (D24-r1-10), over the player model without a plan or a screen.
@MainActor
@Suite("Reels slot memory and the hint's next reel", .tags(.unit))
struct ReelsSlotMemoryTests {
    private func image(_ id: String, poster: String? = nil) -> Reel {
        Reel(id: id, videoUrl: nil, posterUrl: poster, overlay: nil, imageUrl: "https://cdn.test/\(id).jpg")
    }

    private func video(_ id: String, poster: String? = nil) -> Reel {
        Reel(id: id, videoUrl: "https://cdn.test/\(id).mp4", posterUrl: poster, overlay: nil)
    }

    private func slotModel(_ reels: [Reel], memory: ReelsSlotMemory?) -> ReelsPlayerModel {
        ReelsPlayerModel(
            reels: reels, startIndex: 0, config: ReelsPlayerConfig(), lowClass: false, host: ReelsPlayerHost(), embedded: true, memory: memory)
    }

    // Fails if the model starts at `startIndex` instead of the memory's reel, or the settle stops writing the memory's index: the rebuilt slot
    // view would come back at reel 0 (the D16a scroll-out resume is lost).
    // Fails if the playhead is not written (`onProgress` of the settled page) or not handed back as the remount's start: reel 2 would restart.
    // Fails if another reel is resumed too (`playheadMs` kept past a settle): a swipe return restarts at 0 (D24-1).
    @Test("a rebuilt slot view resumes the reel it was on at its playhead; the other reels start at 0")
    func rebuiltViewResumes() {
        let reels = [video("a"), video("b"), video("c")]
        let memory = ReelsSlotMemory()
        let first = slotModel(reels, memory: memory)
        first.pagerSettled(1)
        first.callbacks(for: 1).onProgress(900, 8_000)
        first.pagerSettled(2)
        first.callbacks(for: 2).onProgress(4_200, 8_000)

        let second = slotModel(reels, memory: memory)
        #expect(second.session.index == 2)
        let settled = second.input(for: 2, namespace: nil)
        #expect(settled?.resumesRemount == true)
        #expect(settled?.resumeAtMs == 4_200)
        #expect(second.input(for: 1, namespace: nil)?.resumesRemount == false)
        #expect(second.input(for: 1, namespace: nil)?.resumeAtMs == nil, "reel 1 was left: it starts at 0")
        #expect(second.input(for: 0, namespace: nil)?.resumeAtMs == nil)
    }

    // Fails if a settle on another reel keeps the playhead of the reel left (`memory.playheadMs = nil` missing): the view rebuilt right after a
    // swipe, before the new reel reported, would start reel 2 at reel 1's place.
    @Test("a swipe to another reel drops the old reel's playhead from the memory")
    func swipeDropsThePlayhead() {
        let reels = [video("a"), video("b"), video("c")]
        let memory = ReelsSlotMemory()
        let first = slotModel(reels, memory: memory)
        first.pagerSettled(1)
        first.callbacks(for: 1).onProgress(900, 8_000)
        first.pagerSettled(2)
        let second = slotModel(reels, memory: memory)
        #expect(second.session.index == 2)
        #expect(second.input(for: 2, namespace: nil)?.resumeAtMs == nil, "reel 2 starts at 0, not at reel 1's 900")
        #expect(second.input(for: 2, namespace: nil)?.resumesRemount == false)
    }

    // Fails if a new showing's memory is not empty, or a player with no memory (full screen) remembers: a new showing starts at 0.
    @Test("a new showing, and a full-screen player, start at reel 0 with no playhead")
    func newShowingStartsAtZero() {
        let reels = [video("a"), video("b")]
        let old = ReelsSlotMemory()
        let first = slotModel(reels, memory: old)
        first.pagerSettled(1)
        first.callbacks(for: 1).onProgress(500, 8_000)
        let fresh = slotModel(reels, memory: ReelsSlotMemory())
        #expect(fresh.session.index == 0)
        #expect(fresh.input(for: 0, namespace: nil)?.resumeAtMs == nil)
        let none = slotModel(reels, memory: nil)
        #expect(none.session.index == 0 && !none.session.moved)
    }

    // Fails if `peeked` is not written when the showing's first loop passes or not restored into the session: the hint would fire a second
    // time in the same showing after the host rebuilt the view.
    @Test("the hint does not fire a second time in the same showing after the slot view is rebuilt")
    func hintOncePerShowing() {
        func run(_ memory: ReelsSlotMemory) -> Int {
            var shown = 0
            let model = slotModel([image("a"), image("b")], memory: memory)
            model.showPeek = { _ in shown += 1 }
            model.callbacks(for: 1).onFirstFrame(true)
            model.callbacks(for: 0).onPlayingChanged(true)
            model.callbacks(for: 0).onEnded()
            return shown
        }
        let memory = ReelsSlotMemory()
        #expect(run(memory) == 1, "the first view hints once")
        #expect(run(memory) == 0, "the rebuilt view of the same showing does not")
        #expect(run(ReelsSlotMemory()) == 1, "a new showing hints again")
    }

    // D24-r1-10. Fails if a configured poster counts as a frame to slide to (`reelPoster(...).url != nil`): the slide would show a blank.
    @Test("a configured poster that has not loaded is no next reel for the slide; a drawn one is")
    func unloadedPosterIsNotReady() {
        func hint(drawn: Bool, reduceMotion: Bool = false) -> [ReelsPeek] {
            var shown: [ReelsPeek] = []
            let model = slotModel([image("a"), video("b", poster: "https://cdn.test/b.jpg")], memory: nil)
            model.peekSurface = { (true, reduceMotion) }
            model.showPeek = { shown.append($0) }
            if drawn { model.callbacks(for: 1).onPosterDrawn(true) }
            model.callbacks(for: 0).onPlayingChanged(true)
            model.callbacks(for: 0).onEnded()
            return shown
        }
        #expect(hint(drawn: false).isEmpty, "configured, not loaded: no slide")
        #expect(hint(drawn: true) == [.slide])
        #expect(hint(drawn: false, reduceMotion: true) == [.chevron], "the chevron does not depend on the next reel")
    }

    // Fails if the poster that left the page (`onPosterDrawn(false)`: released, or the page unmounted) still counts.
    @Test("a poster that left its page no longer counts")
    func goneNoLongerCounts() {
        var shown: [ReelsPeek] = []
        let model = slotModel([image("a"), video("b", poster: "https://cdn.test/b.jpg")], memory: nil)
        model.showPeek = { shown.append($0) }
        model.callbacks(for: 1).onPosterDrawn(true)
        model.callbacks(for: 1).onPosterDrawn(false)
        model.callbacks(for: 0).onPlayingChanged(true)
        model.callbacks(for: 0).onEnded()
        #expect(shown.isEmpty)
    }
}
