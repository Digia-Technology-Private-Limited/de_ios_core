import UIKit

/// The "opening" feedback for a game the user asked for (an entry or rewards tap). The skin loads
/// out of sight until `ready` (5 to 25 s on a slow device), so without this the tap looks dead.
/// A small spinner shows in the key window after a short delay (a warm open never flashes it)
/// and goes at `ready` or on any close. It takes no touches: the host stays usable and a second
/// tap is already answered by the one-game-at-a-time guard. A direct game is not asked for by
/// the user, so it shows none.
@MainActor
final class GameOpenLoader {
    /// How long an open may take before the spinner is worth showing.
    static let showDelay: TimeInterval = 0.4

    private var pending: DispatchWorkItem?
    private var view: UIView?

    /// Idempotent: a second `start` while one is pending or showing changes nothing.
    func start(in window: UIWindow?) {
        guard pending == nil, view == nil, let window else { return }
        let item = DispatchWorkItem { [weak self, weak window] in
            guard let self, let window else { return }
            self.pending = nil
            self.show(in: window)
        }
        pending = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.showDelay, execute: item)
    }

    func stop() {
        pending?.cancel()
        pending = nil
        view?.removeFromSuperview()
        view = nil
    }

    private func show(in window: UIWindow) {
        let box = UIView(frame: CGRect(x: 0, y: 0, width: 64, height: 64))
        box.backgroundColor = UIColor.black.withAlphaComponent(0.6)
        box.layer.cornerRadius = 14
        box.isUserInteractionEnabled = false
        box.isAccessibilityElement = true
        box.accessibilityLabel = "Loading"
        box.center = CGPoint(x: window.bounds.midX, y: window.bounds.midY)
        box.autoresizingMask = [
            .flexibleLeftMargin, .flexibleRightMargin, .flexibleTopMargin, .flexibleBottomMargin,
        ]
        let spinner = UIActivityIndicatorView(style: .large)
        spinner.color = .white
        spinner.center = CGPoint(x: box.bounds.midX, y: box.bounds.midY)
        spinner.startAnimating()
        box.addSubview(spinner)
        window.addSubview(box)
        view = box
    }
}
