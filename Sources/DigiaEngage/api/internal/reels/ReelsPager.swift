import Combine
import SwiftUI
import UIKit

/// The reels pager (reels plan I5; S2 re-run, P0-06): a `UICollectionView` with paging, ONE CELL PER REEL AND ONE REUSE
/// IDENTIFIER PER REEL INDEX, so a cell is never reused across reels and a reel's page view lives as long as the
/// player (that is what kept the views alive in the measurements: 0 opens during a drag, 0 rebuilds of the settled
/// view). The views of the settled page, its neighbours and every page holding a player are built before a drag and
/// parked under the collection view until it asks for their cell (P3i-r1-01). A drag or a fling past half moves one
/// page, and the first and last page bounce.
///
/// What a page mounts follows the settled page, never the page the pager passes: only when the pager has come to rest
/// does it tell the model (``ReelsPlayerModel/pagerSettled(_:)``), and the mounts, ranks and `playing` input move
/// together. Pages more than two away from the page on screen release their heavy content (poster, overlay): the
/// page view stays, a placeholder is all it draws ``ReelsWindow/releasesHeavyContent(_:anchor:)``.
struct ReelsPager: UIViewControllerRepresentable {
    let model: ReelsPlayerModel
    let namespace: String?
    let environment: StoryLayerEnvironment
    let content: ReelsPageContent
    /// The pager of the `inSlot` player (D16): see ``ReelsPagerViewController/embedded``.
    var embedded = false

    func makeUIViewController(context: Context) -> ReelsPagerViewController {
        ReelsPagerViewController(
            model: model, namespace: namespace, environment: environment, content: content, embedded: embedded)
    }

    func updateUIViewController(_ controller: ReelsPagerViewController, context: Context) {}
}

/// One reel's page: its input follows the session and the player state.
private struct ReelsPageHost: View {
    let page: Int
    let namespace: String?
    let model: ReelsPlayerModel
    @ObservedObject var session: ReelsSession
    @ObservedObject var state: ReelsPlayerState
    let content: ReelsPageContent

    var body: some View {
        if let input = model.input(for: page, namespace: namespace) {
            content(input, model.callbacks(for: page))
        } else {
            Color.black
        }
    }
}

final class ReelsPagerCell: UICollectionViewCell {}

/// The pager's collection view. In the `inSlot` player (D16) its pan hands the drag to the host instead of trapping it
/// (UIKit has no "do not intercept" flag; a recognizer that does not begin leaves the touches to the enclosing scroll view,
/// the way a nested scroll view is made to pass its drag on):
/// - a vertical drag that would take the pager past its first reel (finger moving down) or its last (finger moving up) does
///   not begin, so the host's own scroll view scrolls past the slot, and a slot of one reel never traps the page;
/// - a mostly horizontal drag does not begin, so a horizontal parent (a pager, a tab view, a horizontal scroll view) gets it.
///   A drag that starts on the seek bar never reaches here: the bar holds every enclosing pan off for its touch
///   (``ReelsSeekTouchView``).
/// Decided at the start of each drag and kept for none after it, so a host that cannot take the drag mid-gesture still gets
/// the next one.
///
/// On iOS 26.5 UIKit already hands a drag off at the ends, so the gesture tests pass even with `handsOffAtEnds = false`: they
/// pin the outcome, not this override. The override matters on a runtime where UIKit does not hand off by itself; whether any
/// such runtime exists (iOS 15, 16, 17) is unverified, and is an I10 / owner-checkpoint item (D16i-r1-03).
final class ReelsPagerCollectionView: UICollectionView {
    var handsOffAtEnds = false
    /// The pager came back into a window: a move that was animating when it left never reports its end (D16i-r2-01).
    var onEnteredWindow: (() -> Void)?
    /// A drag is about to begin (D22b): a move the player asked for that is still sliding stops where it is, before UIKit
    /// takes the offset the drag starts from.
    var onDragWillBegin: (() -> Void)?
    /// The pager left its window (the player closed, a tab switch, the host removed the slot view): a swipe hint or a slide in flight
    /// ends with it (D24-r1-01), instead of running its display link against a view nobody sees.
    var onLeftWindow: (() -> Void)?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { onEnteredWindow?() } else { onLeftWindow?() }
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        let begins = super.gestureRecognizerShouldBegin(gestureRecognizer)
        guard gestureRecognizer === panGestureRecognizer else { return begins }
        let takes = begins && (!handsOffAtEnds || pagerTakesDrag(translation: panGestureRecognizer.translation(in: self)))
        if takes { onDragWillBegin?() }
        return handsOffAtEnds ? takes : begins
    }

    private func pagerTakesDrag(translation: CGPoint) -> Bool {
        Self.pagerTakesDrag(translation: translation, offsetY: contentOffset.y, maxOffsetY: max(contentSize.height - bounds.height, 0))
    }

    /// Whether the slot's pager takes a drag that moved by `translation` while resting at `offsetY` of `maxOffsetY`
    /// (first reel at 0, last at `maxOffsetY`): a vertical drag that has somewhere to go.
    static func pagerTakesDrag(translation: CGPoint, offsetY: CGFloat, maxOffsetY: CGFloat) -> Bool {
        if abs(translation.x) > abs(translation.y) { return false }
        if translation.y > 0, offsetY <= 0.5 { return false }
        if translation.y < 0, offsetY >= maxOffsetY - 0.5 { return false }
        return true
    }
}

@MainActor
final class ReelsPagerViewController: UIViewController, UICollectionViewDataSource, UICollectionViewDelegate {
    let model: ReelsPlayerModel
    private let namespace: String?
    private let environment: StoryLayerEnvironment
    private let content: ReelsPageContent
    /// The pager of the `inSlot` player (D16): it is not full screen, so it publishes no safe area, and a drag that cannot
    /// move it passes to the host (``ReelsPagerCollectionView``).
    let embedded: Bool
    var collectionView: UICollectionView { pagerCollection }
    /// Built with its final layout: replacing a collection view's layout later runs an extra layout pass, which moves
    /// when a page counts as landed on.
    private lazy var pagerCollection: ReelsPagerCollectionView = {
        let layout = UICollectionViewFlowLayout()
        layout.scrollDirection = .vertical
        layout.minimumLineSpacing = 0
        layout.minimumInteritemSpacing = 0
        return ReelsPagerCollectionView(frame: .zero, collectionViewLayout: layout)
    }()
    private var hosts: [Int: UIHostingController<AnyView>] = [:]
    private var pinnedSize: CGSize = .zero
    private var moves: AnyCancellable?
    private var mounts: AnyCancellable?
    private var playbackWatch: AnyCancellable?
    /// Waits for the offset to stop changing after a move nobody told the pager about (UIKit or the host writing the offset), then
    /// settles on the page it landed on (``restWatch``).
    private var restWatchTask: Task<Void, Never>?
    /// The swipe hint for loop reels (D23).
    private(set) var peeker: ReelsPeekPlayer?
    /// Where a page's view waits, in the window under the collection view, until the collection view asks for its cell.
    private let parking = UIView()
    /// Test seam: false moves the offset without animation and settles at once (an animation needs a running display link).
    var animatesMoves = true
    /// Reduce Motion (D22b): a move the player asks for (an advance at the end of a reel, a `next`) jumps instead of sliding. A test
    /// replaces it.
    static var reduceMotion: () -> Bool = { UIAccessibility.isReduceMotionEnabled }
    /// How long a move the player asks for slides (D22b), in seconds: an ease-in-out slide of the content offset. Shared by
    /// contract with Android (`REELS_ADVANCE_MS = 550` there): the two stacks advance identically. A swipe's own settle is the
    /// system's and does not use it.
    static let reelsAdvanceDuration: TimeInterval = 0.55
    /// The slide in flight, if any. Whatever else moves the pager stops it first (``stopAdvance(atCurrentOffset:)``).
    private var advance: UIViewPropertyAnimator?
    /// While a slide runs, the anchor follows the DRAWN offset, as it follows a swipe's (the offset property already holds the target).
    private(set) var advanceFrames: CADisplayLink?

    init(
        model: ReelsPlayerModel, namespace: String?, environment: StoryLayerEnvironment, content: @escaping ReelsPageContent,
        embedded: Bool = false
    ) {
        self.embedded = embedded
        self.model = model
        self.namespace = namespace
        self.environment = environment
        self.content = content
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { return nil }

    static func cellIdentifier(_ index: Int) -> String { "reels-cell-\(index)" }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        parking.frame = view.bounds
        parking.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        // A parked page has the frame of the page on screen: VoiceOver must not reach (or activate) its overlay.
        parking.accessibilityElementsHidden = true
        view.addSubview(parking)
        let collection = pagerCollection
        collection.frame = view.bounds
        collection.handsOffAtEnds = embedded
        collection.onEnteredWindow = { [weak self] in self?.restOnNearestPage() }
        collection.onLeftWindow = { [weak self] in
            self?.stopAdvance(atCurrentOffset: false)
            self?.cancelPeek()
        }
        collection.onDragWillBegin = { [weak self] in
            // A touch takes over a slide or a swipe hint where it is drawn, before UIKit reads the offset the drag starts from.
            self?.stopAdvance(atCurrentOffset: true)
            self?.peeker?.cancel(restingAt: nil)
        }
        collection.backgroundColor = .black
        collection.isPagingEnabled = true
        collection.alwaysBounceVertical = !embedded
        // A tap on the status bar must not scroll the pager to its first reel (D24-5). A scroll view that allows it also takes the tap
        // from the host's own scroll view when it is the only one, and disables it for everyone when there are several.
        collection.scrollsToTop = false
        collection.showsVerticalScrollIndicator = false
        // A page's own touches (the seek bar's, an overlay button's) reach it at once; the scroll view would hold them back
        // for 150 ms, and a drag that starts on the seek bar would reach the pager's pan first.
        collection.delaysContentTouches = false
        // Pages rest exactly on their position: no safe-area inset moves the content.
        collection.contentInsetAdjustmentBehavior = .never
        collection.dataSource = self
        collection.delegate = self
        collection.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        for index in 0 ..< model.reels.count {
            collection.register(ReelsPagerCell.self, forCellWithReuseIdentifier: Self.cellIdentifier(index))
        }
        view.addSubview(collection)
        peeker = ReelsPeekPlayer(collection: collection, overlay: view)
        model.peekSurface = { [weak self] in
            guard let self else { return (false, false) }
            return (atRestForPeek, Self.reduceMotion())
        }
        model.showPeek = { [weak self] peek in
            guard let self else { return }
            peeker?.show(peek, rest: CGFloat(model.session.index) * pinnedHeight, pageHeight: pinnedHeight)
        }
        // The slot went idle, or a cover or the background took the page: the hint ends where the page rests.
        playbackWatch = model.state.$playbackAllowed.removeDuplicates().sink { [weak self] allowed in
            if !allowed { self?.cancelPeek() }
        }
        mounts = model.state.$mounted.receive(on: RunLoop.main).sink { [weak self] _ in self?.prepareHosts() }
        moves = model.session.$moveRequest.compactMap { $0 }.receive(on: RunLoop.main).sink { [weak self] target in
            guard let self else { return }
            model.session.moveTaken()
            // D22b: the page change slides for `reelsAdvanceDuration` (the completion is the settle), and jumps under Reduce Motion.
            if animatesMoves && !Self.reduceMotion() {
                slide(to: target)
            } else {
                scroll(to: target, animated: false)
                settleIfAtRest()
            }
        }
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        publishSafeArea()
    }

    /// The safe area of this full-screen view is the device's: the overlay and the chrome keep to it (the pages draw
    /// edge to edge, ``ReelsPageHost``).
    private func publishSafeArea() {
        guard !embedded else { return }
        let insets = view.safeAreaInsets
        model.setSafeInsets(EdgeInsets(top: insets.top, leading: insets.left, bottom: insets.bottom, trailing: insets.right))
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        publishSafeArea()
        peeker?.layout(in: view.bounds)
        Self.disableScrollsToTop(in: view)
        let size = collectionView.bounds.size
        guard size.width > 0, size.height > 0, size != pinnedSize,
              let layout = collectionView.collectionViewLayout as? UICollectionViewFlowLayout else { return }
        // First layout and any size change (rotation, a scene resize): the pager stays on the settled page.
        cancelPeek()
        pinnedSize = size
        layout.itemSize = size
        layout.invalidateLayout()
        collectionView.layoutIfNeeded()
        scroll(to: model.session.index, animated: false)
        prepareHosts()
    }

    /// Whether the pager rests on the settled page, nothing moving it: where the swipe hint may start (D23).
    private var atRestForPeek: Bool {
        guard isViewLoaded, pinnedSize.height > 0, collectionView.bounds.size == pinnedSize, peeker?.isActive != true, advance == nil else { return false }
        let rest = CGFloat(model.session.index) * pinnedHeight
        return !collectionView.isTracking && !collectionView.isDragging && !collectionView.isDecelerating
            && abs(collectionView.contentOffset.y - rest) < 1
    }

    /// Ends the swipe hint with the page back at rest (a layout change, the slot going idle, the pager leaving its window).
    private func cancelPeek() {
        guard let peeker, peeker.isActive else { return }
        peeker.cancel(restingAt: CGFloat(model.session.index) * pinnedHeight)
    }

    /// Builds the page views for the settled page, its neighbours and every page that holds a player BEFORE a drag, so
    /// the swipe finds them standing: a page built at touch-down would open its video, attach its layer and draw its
    /// first frame while the pager moves (the S2 condition: 0 opens during a drag). A page view then lives as long as the
    /// player; the collection view only moves it into its cell (``collectionView(_:cellForItemAt:)``).
    private func prepareHosts() {
        guard pinnedSize.width > 0 else { return }
        let settled = model.session.index
        for page in Set([settled - 1, settled, settled + 1]).union(model.state.mounted) where model.reels.indices.contains(page) {
            _ = host(for: page)
        }
    }

    private func host(for index: Int) -> UIHostingController<AnyView> {
        if let existing = hosts[index] { return existing }
        let host = UIHostingController(rootView: pageView(index))
        host.view.backgroundColor = .clear
        addChild(host)
        host.view.frame = CGRect(origin: .zero, size: pinnedSize)
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        parking.addSubview(host.view)
        host.didMove(toParent: self)
        hosts[index] = host
        return host
    }

    /// Slides the offset to `page` in `reelsAdvanceDuration`, ease in and out, and settles when it arrives. A custom animation
    /// never reaches `scrollViewDidEndScrollingAnimation`, so the completion settles. It does only if this slide is still the one
    /// in flight: a drag, a later move or a layout that stopped it has settled (or will settle) the pager itself.
    private func slide(to page: Int) {
        guard model.reels.indices.contains(page) else { return }
        stopAdvance(atCurrentOffset: true)
        peeker?.cancel(restingAt: nil)
        let collection = collectionView
        let target = CGPoint(x: 0, y: CGFloat(page) * pinnedHeight)
        guard abs(collection.contentOffset.y - target.y) >= 1 else { return settleIfAtRest() }
        let animator = UIViewPropertyAnimator(duration: Self.reelsAdvanceDuration, curve: .easeInOut) {
            collection.contentOffset = target
        }
        animator.addCompletion { [weak self, weak animator] position in
            guard let self, position == .end, let animator, advance === animator else { return }
            advance = nil
            advanceFrames?.invalidate()
            settleIfAtRest()
        }
        advance = animator
        advanceFrames = OwnedDisplayLink.start(owner: self) { $0.followAdvance() }
        animator.startAnimation()
    }

    private func followAdvance() {
        guard advance != nil, let drawn = collectionView.layer.presentation()?.bounds.origin.y else { return }
        model.setAnchor(Self.anchor(offset: drawn, height: pinnedHeight, current: model.state.anchor, count: model.reels.count))
    }

    /// Ends the slide in flight without settling. A touch takes over where the content is on screen (`atCurrentOffset`: the
    /// offset is set to the one drawn now, so nothing jumps); a layout or a return to the window lets it arrive.
    private func stopAdvance(atCurrentOffset: Bool) {
        guard let animator = advance else { return }
        advance = nil
        advanceFrames?.invalidate()
        let drawn = collectionView.layer.presentation()?.bounds.origin.y
        animator.stopAnimation(false)
        animator.finishAnimation(at: atCurrentOffset ? .current : .end)
        if atCurrentOffset, let drawn { collectionView.contentOffset = CGPoint(x: 0, y: drawn) }
    }

    private func scroll(to page: Int, animated: Bool) {
        guard model.reels.indices.contains(page) else { return }
        if !animated { stopAdvance(atCurrentOffset: false) }
        collectionView.setContentOffset(CGPoint(x: 0, y: CGFloat(page) * pinnedHeight), animated: animated)
    }

    private var pinnedHeight: CGFloat { max(pinnedSize.height, 1) }

    private func page(atOffset offset: CGFloat) -> Int {
        // trap-safe: scroll offset over a height of at least 1: UIKit geometry
        min(max(Int((offset / pinnedHeight).rounded()), 0), max(model.reels.count - 1, 0))
    }

    /// How far past the middle of a page the offset must be before the anchor changes hands: a finger resting at the
    /// middle must not make the reel play and pause at the frame rate (D16i-r2-02). 0.05 of a page is 42 pt on a 844 pt
    /// screen: wider than a resting finger's jitter, narrow enough that the starting reel still goes quiet within a
    /// short move past half.
    static let anchorBand: CGFloat = 0.05

    /// The page nearest the middle of the viewport, held until the offset is `anchorBand` past half a page from it.
    static func anchor(offset: CGFloat, height: CGFloat, current: Int, count: Int) -> Int {
        guard height > 0, count > 0 else { return current }
        let position = offset / height
        if abs(position - CGFloat(current)) < 0.5 + anchorBand { return current }
        // trap-safe: scroll offset over a height of at least 1: UIKit geometry
        return min(max(Int(position.rounded()), 0), count - 1)
    }

    // MARK: Data source

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        model.reels.count
    }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let index = indexPath.item
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: Self.cellIdentifier(index), for: indexPath)
        let host = host(for: index)
        if host.view.superview !== cell.contentView {
            host.view.frame = cell.contentView.bounds
            cell.contentView.addSubview(host.view)
        }
        return cell
    }

    private func pageView(_ index: Int) -> AnyView {
        // Edge to edge: a hosted SwiftUI page keeps to the safe area otherwise, and a reel would draw inside the notch's bars.
        AnyView(environment.apply(to: ReelsPageHost(
            page: index, namespace: namespace, model: model, session: model.session, state: model.state,
            content: content).ignoresSafeArea()))
    }

    // MARK: Settling

    /// Tells the model the pager rested, unless the offset is not on a page of the current size: a layout change
    /// (rotation, a scene resize) passes through offsets that are nobody's page, and those are not a rest.
    private func settleIfAtRest() {
        // A page's own scroll view (a strip in an overlay) is built after the pager, and is not the status bar's either.
        Self.disableScrollsToTop(in: view)
        let offset = collectionView.contentOffset.y
        let page = page(atOffset: offset)
        guard collectionView.bounds.size == pinnedSize, abs(offset - CGFloat(page) * pinnedHeight) < 1 else { return }
        model.pagerSettled(page)
    }

    /// The pager is back in a window. A programmatic move settles only through `scrollViewDidEndScrollingAnimation`, which
    /// never comes if the pager left the window mid-animation (a `.fullScreen` cover, a tab switch): it would stay between
    /// two pages with no page playing. Rest on the nearest page, without animation, and settle there.
    private func restOnNearestPage() {
        guard pinnedSize.height > 0, collectionView.bounds.size == pinnedSize else { return }
        stopAdvance(atCurrentOffset: false)
        cancelPeek()
        let offset = collectionView.contentOffset.y
        let page = page(atOffset: offset)
        if abs(offset - CGFloat(page) * pinnedHeight) >= 1 { scroll(to: page, animated: false) }
        settleIfAtRest()
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        stopAdvance(atCurrentOffset: true)
        peeker?.cancel(restingAt: nil)
        model.pagerMoveStarted()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard pinnedSize.height > 0, advance == nil else { return }
        model.setAnchor(Self.anchor(
            offset: scrollView.contentOffset.y, height: pinnedHeight, current: model.state.anchor, count: model.reels.count))
        watchForRest(scrollView)
    }

    /// Whatever moves the offset on its own (a scroll to the top by UIKit or the host, a `setContentOffset` without animation, whose
    /// end nothing reports) must still end in the settle of the page it lands on, as a swipe does (D24-5): once the offset has stood
    /// still for ``restWatchDelay`` with no finger, no deceleration, no slide of ours and no swipe hint, the pager settles on the page
    /// the offset is at. A move that reports its own end settles first and this finds the session already there (a settle on the
    /// page the session is on changes nothing).
    private func watchForRest(_ scrollView: UIScrollView) {
        restWatchTask?.cancel()
        restWatchTask = nil
        guard !scrollView.isTracking, !scrollView.isDragging, !scrollView.isDecelerating, peeker?.isActive != true else { return }
        restWatchTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.restWatchDelay)
            guard let self, !Task.isCancelled, advance == nil, peeker?.isActive != true else { return }
            let scrollView = collectionView
            guard !scrollView.isTracking, !scrollView.isDragging, !scrollView.isDecelerating else { return }
            settleIfAtRest()
        }
    }

    /// How long the offset stands still before ``watchForRest(_:)`` settles on it: longer than a frame, so a move that is still going
    /// (every frame writes the offset) never settles half way, shorter than a person notices.
    static let restWatchDelay: UInt64 = 150_000_000

    /// A page's own scroll views (a strip in an overlay) answer the status bar like the pager would; none of the player's does.
    static func disableScrollsToTop(in view: UIView) {
        if let scrollView = view as? UIScrollView, scrollView.scrollsToTop { scrollView.scrollsToTop = false }
        for sub in view.subviews { disableScrollsToTop(in: sub) }
    }

    func scrollViewShouldScrollToTop(_ scrollView: UIScrollView) -> Bool { false }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        settleIfAtRest()
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { settleIfAtRest() }
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        settleIfAtRest()
    }
}
