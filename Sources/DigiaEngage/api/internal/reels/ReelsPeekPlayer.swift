import UIKit

/// The pager's swipe hint (D23): the page slides up ``reelsPeekFraction`` of its height (``reelsPeekOutDuration`` ease-out) and springs back
/// on a damped spring that overshoots a little and settles (``reelsPeekFraction(elapsed:)``), or under Reduce Motion a chevron fades in and
/// out. A display link sets the offset from the clock on every frame, so the hint does not depend on UIKit's animation machinery. It sets
/// the offset itself, never `setContentOffset(animated:)`, so no scroll-view delegate callback reads it as a swipe or a settle. A touch takes
/// over where the content is (``cancel(restingAt:)`` with nil); anything else (rotation, the slot leaving the screen) snaps back to the page.
/// At the first reel the overshoot is not drawn (the offset never goes below 0), as on Android, where the pager cannot scroll back past its
/// start; from the second reel on it is the page's own offset passing rest.
@MainActor
final class ReelsPeekPlayer {
    private weak var collection: UICollectionView?
    private let chevron = UIImageView()
    private(set) var link: CADisplayLink?
    private var startedAt: CFTimeInterval = 0
    private var rest: CGFloat = 0
    private var distance: CGFloat = 0
    private var showsChevron = false
    private let log = DigiaLogger()

    var isActive: Bool { link != nil }

    init(collection: UICollectionView, overlay: UIView) {
        self.collection = collection
        let config = UIImage.SymbolConfiguration(pointSize: 28, weight: .semibold)
        chevron.image = UIImage(systemName: "chevron.compact.up", withConfiguration: config)
        chevron.tintColor = .white
        chevron.alpha = 0
        chevron.isUserInteractionEnabled = false
        chevron.isAccessibilityElement = false
        chevron.layer.shadowColor = UIColor.black.cgColor
        chevron.layer.shadowOpacity = 0.5
        chevron.layer.shadowRadius = 3
        chevron.layer.shadowOffset = .zero
        chevron.accessibilityIdentifier = "ReelsPeekChevron"
        overlay.addSubview(chevron)
    }

    /// Lays the chevron near the bottom centre of the pager.
    func layout(in bounds: CGRect) {
        chevron.sizeToFit()
        chevron.center = CGPoint(x: bounds.midX, y: bounds.maxY - max(bounds.height * 0.12, 48))
    }

    /// Shows the hint of the page resting at `rest` (its offset) of height `pageHeight`.
    func show(_ peek: ReelsPeek, rest: CGFloat, pageHeight: CGFloat) {
        guard !isActive, let collection else { return }
        self.rest = rest
        distance = pageHeight * reelsPeekFraction
        showsChevron = peek == .chevron
        startedAt = CACurrentMediaTime()
        if showsChevron {
            chevron.isAccessibilityElement = true
            chevron.accessibilityLabel = reelsPeekChevronLabel
        }
        log.d("reels_peek_start (kind=\(peek), rest=\(rest), peak=\(rest + distance), offset=\(collection.contentOffset.y))")
        link = OwnedDisplayLink.start(owner: self) { $0.frame() }
    }

    private func frame() {
        guard let collection else { return end() }
        let elapsed = CACurrentMediaTime() - startedAt
        if showsChevron {
            // Fade in over the first half, out over the second.
            let half = reelsPeekChevronDuration / 2
            let t = elapsed < half ? elapsed / half : 1 - (elapsed - half) / half
            chevron.alpha = CGFloat(min(max(t, 0), 1))
            if elapsed >= reelsPeekChevronDuration { end() }
            return
        }
        let step = reelsPeekFraction(elapsed: elapsed)
        var offset = rest + distance * CGFloat(step.fraction)
        // The first reel cannot go back past its start.
        if rest <= 0.5 { offset = max(offset, rest) }
        collection.contentOffset = CGPoint(x: 0, y: step.done ? rest : offset)
        if step.done { end() }
    }

    private func end() {
        link?.invalidate()
        link = nil
        chevron.alpha = 0
        chevron.isAccessibilityElement = false
    }

    /// Ends the hint. `restingAt` nil: a touch took over, the offset stays where it is; else the offset goes to `restingAt`, the page.
    func cancel(restingAt rest: CGFloat?) {
        guard isActive else { return }
        log.d("reels_peek_cancel (restingAt=\(rest.map { "\($0)" } ?? "touch"), offset=\(collection?.contentOffset.y ?? -1))")
        end()
        if let rest, !showsChevron { collection?.contentOffset = CGPoint(x: 0, y: rest) }
    }
}

/// A display link on the main run loop that does not keep its owner alive and ends ITSELF once the owner is gone (D24-r1-01): the
/// link's target is this object, which holds the owner weakly, so a link whose owner was freed without invalidating it (a pager closed
/// mid-hint or mid-slide) invalidates itself at its next frame instead of firing for the rest of the process.
@MainActor
final class OwnedDisplayLink<Owner: AnyObject>: NSObject {
    private weak var owner: Owner?
    private let fire: (Owner) -> Void

    private init(owner: Owner, fire: @escaping (Owner) -> Void) {
        self.owner = owner
        self.fire = fire
    }

    @objc private func tick(_ link: CADisplayLink) {
        guard let owner else { return link.invalidate() }
        fire(owner)
    }

    /// Starts a link that calls `fire` with `owner` on every frame, in the common modes.
    static func start(owner: Owner, fire: @escaping (Owner) -> Void) -> CADisplayLink {
        let link = CADisplayLink(target: OwnedDisplayLink(owner: owner, fire: fire), selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        return link
    }
}
