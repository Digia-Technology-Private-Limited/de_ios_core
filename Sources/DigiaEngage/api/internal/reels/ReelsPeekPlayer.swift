import UIKit

/// The pager's swipe hint (D23): the page slides up ``reelsPeekFraction`` of its height and back (``reelsPeekOutDuration`` ease-out,
/// ``reelsPeekBackDuration`` ease-in-out), or under Reduce Motion a chevron fades in and out. A display link sets the offset from the
/// clock on every frame, so the hint does not depend on UIKit's animation machinery (a host that turns animations off, or runs a layer
/// at another speed, would end an animator at once: no frame of the hint would ever be drawn). It sets the offset itself, never
/// `setContentOffset(animated:)`, so no scroll-view delegate callback reads it as a swipe or a settle. A touch takes over where the content
/// is (``cancel(restingAt:)`` with nil); anything else (rotation, the slot leaving the screen) snaps back to the page.
@MainActor
final class ReelsPeekPlayer {
    private weak var collection: UICollectionView?
    private let chevron = UIImageView()
    private var link: CADisplayLink?
    private var startedAt: CFTimeInterval = 0
    private var rest: CGFloat = 0
    private var peak: CGFloat = 0
    private var showsChevron = false
    private let log = DigiaLogger()

    private final class FrameTarget: NSObject {
        let fire: () -> Void
        init(_ fire: @escaping () -> Void) { self.fire = fire }
        @objc func tick() { fire() }
    }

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
        peak = rest + pageHeight * reelsPeekFraction
        showsChevron = peek == .chevron
        startedAt = CACurrentMediaTime()
        if showsChevron {
            chevron.isAccessibilityElement = true
            chevron.accessibilityLabel = reelsPeekChevronLabel
        }
        let state = "rest=\(rest), peak=\(peak), offset=\(collection.contentOffset.y), content=\(collection.contentSize), bounds=\(collection.bounds)"
        let flags = "scrollEnabled=\(collection.isScrollEnabled), animations=\(UIView.areAnimationsEnabled), layerSpeed=\(collection.layer.speed)"
        log.d("reels_peek_start (kind=\(peek), \(state), \(flags))")
        let frames = CADisplayLink(target: FrameTarget { [weak self] in self?.frame() }, selector: #selector(FrameTarget.tick))
        frames.add(to: .main, forMode: .common)
        link = frames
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
        let offset: CGFloat
        if elapsed < reelsPeekOutDuration {
            let t = CGFloat(elapsed / reelsPeekOutDuration)
            let eased = 1 - (1 - t) * (1 - t) * (1 - t) // ease-out
            offset = rest + (peak - rest) * eased
        } else if elapsed < reelsPeekOutDuration + reelsPeekBackDuration {
            let t = CGFloat((elapsed - reelsPeekOutDuration) / reelsPeekBackDuration)
            let eased = t * t * (3 - 2 * t) // ease-in-out
            offset = peak + (rest - peak) * eased
        } else {
            collection.contentOffset = CGPoint(x: 0, y: rest)
            return end()
        }
        collection.contentOffset = CGPoint(x: 0, y: offset)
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
