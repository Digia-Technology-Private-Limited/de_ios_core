import UIKit

/// The pager's swipe hint (D23): the page slides up ``reelsPeekFraction`` of its height and back (``reelsPeekOutDuration`` ease-out,
/// ``reelsPeekBackDuration`` ease-in-out), or under Reduce Motion a chevron fades in and out. The offset is moved by property
/// animators, never by `setContentOffset(animated:)`, so no scroll-view delegate callback reads it as a swipe or a settle. A
/// touch takes over where the content is drawn (``cancel(restingAt:)`` with nil); anything else (rotation, the slot leaving
/// the screen) snaps back to the page.
@MainActor
final class ReelsPeekPlayer {
    private weak var collection: UICollectionView?
    private let chevron = UIImageView()
    private var animator: UIViewPropertyAnimator?
    private var chevronAnimator: UIViewPropertyAnimator?

    var isActive: Bool { animator != nil || chevronAnimator != nil }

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
        guard !isActive else { return }
        switch peek {
        case .slide: slide(rest: rest, peak: rest + pageHeight * reelsPeekFraction)
        case .chevron: fadeChevron()
        }
    }

    private func slide(rest: CGFloat, peak: CGFloat) {
        guard let collection else { return }
        let out = UIViewPropertyAnimator(duration: reelsPeekOutDuration, curve: .easeOut) {
            collection.contentOffset = CGPoint(x: 0, y: peak)
        }
        out.addCompletion { [weak self, weak out] position in
            guard let self, position == .end, let out, animator === out else { return }
            let back = UIViewPropertyAnimator(duration: reelsPeekBackDuration, curve: .easeInOut) {
                collection.contentOffset = CGPoint(x: 0, y: rest)
            }
            back.addCompletion { [weak self, weak back] position in
                guard let self, position == .end, let back, animator === back else { return }
                animator = nil
            }
            animator = back
            back.startAnimation()
        }
        animator = out
        out.startAnimation()
    }

    private func fadeChevron() {
        let half = reelsPeekChevronDuration / 2
        chevron.isAccessibilityElement = true
        chevron.accessibilityLabel = reelsPeekChevronLabel
        let fadeIn = UIViewPropertyAnimator(duration: half, curve: .easeOut) { [chevron] in chevron.alpha = 1 }
        fadeIn.addCompletion { [weak self, weak fadeIn] position in
            guard let self, position == .end, let fadeIn, chevronAnimator === fadeIn else { return }
            let fadeOut = UIViewPropertyAnimator(duration: half, curve: .easeIn) { [chevron] in chevron.alpha = 0 }
            fadeOut.addCompletion { [weak self, weak fadeOut] position in
                guard let self, position == .end, let fadeOut, chevronAnimator === fadeOut else { return }
                chevronAnimator = nil
                chevron.isAccessibilityElement = false
            }
            chevronAnimator = fadeOut
            fadeOut.startAnimation()
        }
        chevronAnimator = fadeIn
        fadeIn.startAnimation()
    }

    /// Ends the hint. `restingAt` nil: a touch took over, the offset stays where it is drawn now; else the offset goes (without
    /// animation) to `restingAt`, the page.
    func cancel(restingAt rest: CGFloat?) {
        if let chevronAnimator {
            self.chevronAnimator = nil
            chevronAnimator.stopAnimation(false)
            chevronAnimator.finishAnimation(at: .current)
            chevron.alpha = 0
            chevron.isAccessibilityElement = false
        }
        guard let animator, let collection else { return }
        self.animator = nil
        let drawn = collection.layer.presentation()?.bounds.origin.y
        animator.stopAnimation(false)
        animator.finishAnimation(at: .current)
        if let rest {
            collection.contentOffset = CGPoint(x: 0, y: rest)
        } else if let drawn {
            collection.contentOffset = CGPoint(x: 0, y: drawn)
        }
    }
}
