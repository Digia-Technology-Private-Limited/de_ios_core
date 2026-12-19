import AVFoundation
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
    private var frames = 0
    private var lastSet: CGFloat?
    private var writes: NSKeyValueObservation?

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
        frames = 0
        lastSet = nil
        // DEBUG evidence of who else moves the offset while the hint runs: any write that is not ours, with the caller.
        writes = collection.observe(\.contentOffset, options: [.new]) { [weak self] scroll, change in
            guard let self, let new = change.newValue?.y, let set = lastSet, abs(new - set) > 0.5 else { return }
            let caller = Thread.callStackSymbols.dropFirst(2).prefix(6).joined(separator: " | ")
            log.d("reels_peek_foreign_write (offset=\(new), ourLast=\(set), caller=\(caller))")
        }
        let chain = ReelsPeekPlayer.chain(of: collection)
        log.d("reels_peek_view (scroll=\(ObjectIdentifier(collection).hashValue), window=\(collection.window == nil ? "nil" : "yes"), chain=\(chain), \(ReelsPeekPlayer.pageFrames(collection)))")
        let link = CADisplayLink(target: FrameTarget { [weak self] in self?.frame() }, selector: #selector(FrameTarget.tick))
        link.add(to: .main, forMode: .common)
        self.link = link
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
        let before = collection.contentOffset.y
        lastSet = offset
        collection.contentOffset = CGPoint(x: 0, y: offset)
        frames += 1
        if frames % 4 == 1 {
            log.d("reels_peek_frame (n=\(frames), drawnOffset=\(collection.layer.presentation()?.bounds.origin.y ?? -1), set=\(offset), readBackAfterSet=\(collection.contentOffset.y), beforeSet=\(before), \(ReelsPeekPlayer.pageFrames(collection)))")
        }
    }

    /// The class names from `view` up to its window.
    private static func chain(of view: UIView) -> String {
        var names: [String] = []
        var current: UIView? = view
        while let node = current {
            names.append(String(describing: type(of: node)))
            current = node.superview
        }
        return names.joined(separator: " > ")
    }

    /// The first video layer under `layer`: where it is in the window (model and as drawn), whether it shows a frame, its opacity and whether
    /// something above it in the cell clips it. "none" when the cell has no video layer.
    private static func videoState(in layer: CALayer, window: UIWindow) -> String {
        func find(_ node: CALayer) -> AVPlayerLayer? {
            if let found = node as? AVPlayerLayer { return found }
            return node.sublayers?.lazy.compactMap(find).first
        }
        guard let video = find(layer) else { return "none" }
        let model = video.convert(video.bounds, to: window.layer).minY
        let drawn = video.presentation().map { $0.convert($0.bounds, to: window.layer).minY }
        return "y=\(Int(model)) drawnY=\(drawn.map { String(Int($0)) } ?? "nil") ready=\(video.isReadyForDisplay) opacity=\(video.opacity) hidden=\(video.isHidden) hasPlayer=\(video.player != nil)"
    }

    /// Where the visible page cells are drawn, in window coordinates (what the person sees, not the scroll view's own offset).
    private static func pageFrames(_ collection: UICollectionView) -> String {
        let frames = collection.visibleCells.compactMap { cell -> String? in
            guard let window = collection.window else { return nil }
            let box = cell.convert(cell.bounds, to: window)
            return "cell y=\(Int(box.minY)) h=\(Int(box.height)) hidden=\(cell.isHidden) alpha=\(cell.alpha) video=\(videoState(in: cell.layer, window: window))"
        }
        return "pages=[\(frames.joined(separator: "; "))]"
    }

    private func end() {
        writes?.invalidate()
        writes = nil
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
