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

    func makeUIViewController(context: Context) -> ReelsPagerViewController {
        ReelsPagerViewController(model: model, namespace: namespace, environment: environment, content: content)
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

@MainActor
final class ReelsPagerViewController: UIViewController, UICollectionViewDataSource, UICollectionViewDelegate {
    private let model: ReelsPlayerModel
    private let namespace: String?
    private let environment: StoryLayerEnvironment
    private let content: ReelsPageContent
    private(set) var collectionView: UICollectionView!
    private var hosts: [Int: UIHostingController<AnyView>] = [:]
    private var pinnedSize: CGSize = .zero
    private var moves: AnyCancellable?
    private var mounts: AnyCancellable?
    /// Where a page's view waits, in the window under the collection view, until the collection view asks for its cell.
    private let parking = UIView()
    /// Test seam: false moves the offset without animation and settles at once (an animation needs a running display link).
    var animatesMoves = true

    init(model: ReelsPlayerModel, namespace: String?, environment: StoryLayerEnvironment, content: @escaping ReelsPageContent) {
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
        let layout = UICollectionViewFlowLayout()
        layout.scrollDirection = .vertical
        layout.minimumLineSpacing = 0
        layout.minimumInteritemSpacing = 0
        let collection = UICollectionView(frame: view.bounds, collectionViewLayout: layout)
        collection.backgroundColor = .black
        collection.isPagingEnabled = true
        collection.alwaysBounceVertical = true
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
        collectionView = collection
        mounts = model.state.$mounted.receive(on: RunLoop.main).sink { [weak self] _ in self?.prepareHosts() }
        moves = model.session.$moveRequest.compactMap { $0 }.receive(on: RunLoop.main).sink { [weak self] target in
            guard let self else { return }
            model.session.moveTaken()
            scroll(to: target, animated: animatesMoves)
            if !animatesMoves { settleIfAtRest() }
        }
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        publishSafeArea()
    }

    /// The safe area of this full-screen view is the device's: the overlay and the chrome keep to it (the pages draw
    /// edge to edge, ``ReelsPageHost``).
    private func publishSafeArea() {
        let insets = view.safeAreaInsets
        model.setSafeInsets(EdgeInsets(top: insets.top, leading: insets.left, bottom: insets.bottom, trailing: insets.right))
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        publishSafeArea()
        let size = collectionView.bounds.size
        guard size.width > 0, size.height > 0, size != pinnedSize,
              let layout = collectionView.collectionViewLayout as? UICollectionViewFlowLayout else { return }
        // First layout and any size change (rotation, a scene resize): the pager stays on the settled page.
        pinnedSize = size
        layout.itemSize = size
        layout.invalidateLayout()
        collectionView.layoutIfNeeded()
        scroll(to: model.session.index, animated: false)
        prepareHosts()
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

    private func scroll(to page: Int, animated: Bool) {
        guard model.reels.indices.contains(page) else { return }
        collectionView.setContentOffset(CGPoint(x: 0, y: CGFloat(page) * pinnedHeight), animated: animated)
    }

    private var pinnedHeight: CGFloat { max(pinnedSize.height, 1) }

    private func page(atOffset offset: CGFloat) -> Int {
        min(max(Int((offset / pinnedHeight).rounded()), 0), max(model.reels.count - 1, 0))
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
        let offset = collectionView.contentOffset.y
        let page = page(atOffset: offset)
        guard collectionView.bounds.size == pinnedSize, abs(offset - CGFloat(page) * pinnedHeight) < 1 else { return }
        model.pagerSettled(page)
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard pinnedSize.height > 0 else { return }
        model.setAnchor(page(atOffset: scrollView.contentOffset.y))
    }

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
