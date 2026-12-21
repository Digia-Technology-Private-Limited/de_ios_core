import SwiftUI
import Testing
import UIKit

@testable import DigiaEngage

extension RenderedUITests {
/// The reels pager (reels plan I5, S2 re-run): one cell and one page view per reel for the whole player open, the
/// session following the pager only when it rests, pages resting exactly on their position, and the heavy-content
/// window. Port of Android `ReelsPagerTest` for the UIKit pager.
@MainActor
@Suite("Reels pager", .serialized, .tags(.component))
struct ReelsPagerTests {
    private static let size = CGSize(width: 390, height: 844)

    /// Counts how often each page's view state was made, and keeps the latest input each page was given.
    @MainActor
    private final class Recorder {
        var made: [Int: Int] = [:]
        var inputs: [Int: ReelsPageInput] = [:]
    }

    private final class Probe: ObservableObject {
        init(_ made: () -> Void) { made() }
    }

    private struct ProbeView: View {
        @StateObject private var probe: Probe
        init(made: @escaping () -> Void) { _probe = StateObject(wrappedValue: Probe(made)) }
        var body: some View { Color.red }
    }

    @MainActor
    private struct Rig {
        let window: UIWindow
        let controller: ReelsPagerViewController
        let model: ReelsPlayerModel
        let recorder: Recorder

        var collection: UICollectionView { controller.collectionView }
        var height: CGFloat { collection.bounds.height }

        /// Moves the pager to `page` the way a drag would, without settling it.
        func scroll(to page: Int) {
            collection.setContentOffset(CGPoint(x: 0, y: CGFloat(page) * height), animated: false)
            collection.layoutIfNeeded()
            ComponentTestHost.drainRunLoop(for: 0.05)
        }

        /// The pager coming to rest on its page, as UIKit reports it.
        func rest() {
            controller.scrollViewDidEndDecelerating(collection)
            ComponentTestHost.drainRunLoop(for: 0.05)
        }

        func visit(_ page: Int) {
            scroll(to: page)
            rest()
        }
    }

    private func reels(_ count: Int) -> [Reel] {
        (0 ..< count).map { Reel(id: "r\($0)", videoUrl: "https://cdn.test/\($0).mp4", posterUrl: nil, overlay: nil) }
    }

    private func mount(count: Int, start: Int = 0, safeAreaTop: CGFloat = 0, safeAreaBottom: CGFloat = 0) -> Rig {
        let recorder = Recorder()
        let model = ReelsPlayerModel(
            reels: reels(count), startIndex: start, config: ReelsPlayerConfig(), lowClass: false)
        let controller = ReelsPagerViewController(
            model: model, namespace: "camp", environment: StoryLayerEnvironment(EnvironmentValues()),
            content: { [recorder] input, _ in
                recorder.inputs[input.index] = input
                return AnyView(ProbeView(made: { recorder.made[input.index, default: 0] += 1 }))
            })
        controller.additionalSafeAreaInsets = UIEdgeInsets(top: safeAreaTop, left: 0, bottom: safeAreaBottom, right: 0)
        let window = ComponentTestHost.makeWindow(frame: CGRect(origin: .zero, size: Self.size))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.layoutIfNeeded()
        ComponentTestHost.drainRunLoop(for: 0.1)
        return Rig(window: window, controller: controller, model: model, recorder: recorder)
    }

    // Fails if cells share a reuse identifier (a reel's page view would then be rebuilt or share a cell with another
    // reel's: the remount the S2 re-run measured on every back-swipe), or a page view is rebuilt on its way back.
    @Test("every reel keeps its own cell and page view through a swipe through all of them and back")
    func oneCellAndOnePageViewPerReel() {
        let rig = mount(count: 6)
        defer { ComponentTestHost.unmount(rig.window) }
        for page in [1, 2, 3, 4, 5, 4, 3, 2, 1, 0] { rig.visit(page) }

        #expect(rig.recorder.made == [0: 1, 1: 1, 2: 1, 3: 1, 4: 1, 5: 1])
        for page in 0 ..< 6 {
            rig.scroll(to: page)
            let cell = rig.collection.cellForItem(at: IndexPath(item: page, section: 0))
            #expect(cell?.reuseIdentifier == ReelsPagerViewController.cellIdentifier(page))
            #expect(cell?.contentView.subviews.count == 1, "the cell holds its own reel's page view only")
        }
    }

    // Fails if the session follows the pager's offset instead of its rest: a fling passes pages nobody settles on, and
    // a player mounted per page passed would hold the pool for reels nobody looks at.
    @Test("the session moves only when the pager comes to rest, not for the pages it passes")
    func settlesOnlyAtRest() {
        let rig = mount(count: 8)
        defer { ComponentTestHost.unmount(rig.window) }
        for page in 1 ... 4 { rig.scroll(to: page) }
        #expect(rig.model.session.index == 0)
        #expect(rig.recorder.inputs[0]?.isSettled == true)
        #expect(rig.recorder.inputs[4]?.isSettled == false)

        rig.rest()
        #expect(rig.model.session.index == 4)
        #expect(rig.recorder.inputs[4]?.isSettled == true)
        #expect(rig.recorder.inputs[0]?.isSettled == false)
        #expect(rig.recorder.inputs[4]?.rank == .viewerPage)
        #expect(rig.recorder.inputs[3]?.rank == .viewerPrev)
    }

    private final class LineCapture: DiagnosticSink, @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [String] = []
        var lines: [String] { lock.withLock { seen } }
        func accepts(_ record: TimelineRecord) -> Bool { record.message.hasPrefix("neighbour_ready_at_swipe") }
        func emit(_ record: TimelineRecord) { lock.withLock { seen.append(record.message) } }
    }

    // Fails if the drag's start stops reaching the readiness clock (`scrollViewWillBeginDragging`: the swiped landing logs nothing),
    // or a settle the person did not drag starts it (a scroll with no drag, VoiceOver's page scroll; the pager's own move for an
    // advance, a chrome next or the keyboard): each of those lands on a page the plan held all along.
    @Test("a drag logs one neighbour_ready_at_swipe line; a scroll with no drag, and a move the player asked for, log none")
    func readinessIsLoggedForADragOnly() async {
        let capture = LineCapture()
        let level = DigiaLogger.level
        DigiaLogger.configure(.info)
        DigiaLogger.registerSink(capture)
        defer { DigiaLogger.unregisterSink(capture); DigiaLogger.configure(level) }
        let rig = mount(count: 5)
        defer { ComponentTestHost.unmount(rig.window) }
        rig.controller.animatesMoves = false

        rig.visit(1)
        #expect(capture.lines.isEmpty, "a settle with no drag")
        rig.controller.scrollViewWillBeginDragging(rig.collection)
        rig.visit(2)
        #expect(capture.lines.count == 1, "\(capture.lines)")
        #expect(capture.lines.first?.hasPrefix("neighbour_ready_at_swipe (page=2, from=1, dir=next") == true)

        rig.model.session.requestMove(3)
        #expect(await waitUntilMedia { rig.model.session.index == 3 })
        #expect(capture.lines.count == 1, "a requested move is no swipe")
    }

    // Fails if a move the session asks for (advance at the end of a reel, a chrome `next`) stops scrolling the pager.
    @Test("a move the session asks for scrolls the pager there and settles")
    func moveRequestScrolls() async {
        let rig = mount(count: 4)
        defer { ComponentTestHost.unmount(rig.window) }
        rig.controller.animatesMoves = false // the test host has no running display link for an animation
        rig.model.session.requestMove(1)
        #expect(await waitUntilMedia { rig.model.session.index == 1 })
        #expect(rig.collection.contentOffset.y == rig.height)
        #expect(rig.model.session.moveRequest == nil)
    }

    // Fails if the pager lets the safe area inset its content (pages would rest off their position, with part of the next
    // reel showing), or stops pinning the settled page when the size changes (rotation, a scene resize).
    @Test("pages rest exactly on their position, also under a safe area and after a size change")
    func restsOnItsPosition() {
        let rig = mount(count: 5, start: 2, safeAreaTop: 59, safeAreaBottom: 34)
        defer { ComponentTestHost.unmount(rig.window) }
        #expect(rig.collection.adjustedContentInset == .zero)
        #expect(rig.collection.contentOffset.y == 2 * rig.height, "the pager opens on the start reel")
        rig.visit(3)
        #expect(rig.collection.contentOffset.y == 3 * rig.height)

        rig.window.frame = CGRect(x: 0, y: 0, width: 844, height: 390)
        rig.controller.view.frame = rig.window.bounds
        rig.controller.view.layoutIfNeeded()
        ComponentTestHost.drainRunLoop(for: 0.05)
        #expect(rig.height == 390)
        #expect(abs(rig.collection.contentOffset.y - 3 * 390) < 0.5, "still on the settled reel")
        #expect(rig.model.session.index == 3)
    }

    // Fails if a reel keeps its poster and overlay when it is more than two away from the page on screen, or loses them
    // within two (never for the current reel and its neighbours).
    @Test("only reels more than two away from the page on screen release their heavy content")
    func heavyContentFollowsThePage() {
        let rig = mount(count: 8)
        defer { ComponentTestHost.unmount(rig.window) }
        for page in 0 ... 7 { rig.visit(page) }
        rig.visit(5)
        let released = (0 ..< 8).filter { rig.recorder.inputs[$0]?.releasesHeavy == true }
        #expect(released == [0, 1, 2])
        rig.visit(0)
        #expect((0 ..< 8).filter { rig.recorder.inputs[$0]?.releasesHeavy == true } == [3, 4, 5, 6, 7])
    }
}
}
