import Combine
import SwiftUI
import UIKit

/// A Digia surface that covers inline content drawn in the same window (Scenario 3A, AV-17b).
enum MediaCoverKind: Hashable, CaseIterable {
    /// A nudge, survey or guide.
    case nudge
    /// A game, opening or open.
    case game
    /// A story viewer (a campaign's own, or the floater story's).
    case story
    /// The PiP floater, expanded.
    case expandedPip
}

/// Which Digia surfaces cover the host's inline content right now. `SDKInstance.syncFloatersObscured`
/// writes it; inline canvas and nudge videos (`MediaVideo.pausesWhenHidden`) and the story rail pause
/// while a cover they are not drawn inside is up, and play on when it leaves.
@MainActor
final class MediaCoverState: ObservableObject {
    static let shared = MediaCoverState()

    @Published private(set) var covers: Set<MediaCoverKind> = []

    func set(_ covers: Set<MediaCoverKind>) {
        guard covers != self.covers else { return }
        self.covers = covers
    }

    /// Whether a cover is up that the view, drawn inside the surfaces in `exempt`, is not part of.
    func covered(exempt: Set<MediaCoverKind>) -> Bool {
        !covers.subtracting(exempt).isEmpty
    }
}

private struct MediaCoverExemptKey: EnvironmentKey {
    static let defaultValue: Set<MediaCoverKind> = []
}

extension EnvironmentValues {
    /// The Digia surfaces this view is drawn inside: their own cover never pauses its video.
    var mediaCoverExempt: Set<MediaCoverKind> {
        get { self[MediaCoverExemptKey.self] }
        set { self[MediaCoverExemptKey.self] = newValue }
    }
}

extension View {
    /// Marks the content as drawn inside `kind`, so that surface's own cover never pauses its videos.
    func mediaCoverExempt(_ kind: MediaCoverKind) -> some View {
        transformEnvironment(\.mediaCoverExempt) { $0.insert(kind) }
    }
}

extension UIView {
    /// Whether a screen is presented over the view's controller: a host sheet, full-screen cover,
    /// alert or modal, or a Digia game or nudge cover. A view drawn inside the
    /// presented screen has that screen's controller, with nothing over it, so it is not covered.
    /// A screen on its way out still counts: an interactive dismissal (a `.pageSheet` the user is
    /// swiping down) can be cancelled and leave the screen up, so the video plays again only once
    /// it is really gone, as the story layer does (R-30). AVKit's own full screen does not count
    /// (`isAVKitFullScreen`): that is the video itself, not a screen over it (R-27). Nor does
    /// Digia's own story layer: it is a Digia cover (`MediaCoverState`'s `.story`), which knows
    /// whether a nudge, survey or guide opened over the story, and so is not under it (R-22).
    /// A screen presented over the story layer still counts.
    var isUnderPresentedScreen: Bool {
        var responder: UIResponder? = next
        var controller: UIViewController?
        while let current = responder {
            if let found = current as? UIViewController { controller = found; break }
            responder = current.next
        }
        if controller == nil { controller = window?.rootViewController }
        // The presenting controller may be an ancestor (the window's root presents for its children).
        while let current = controller {
            var presented = current.presentedViewController
            while let screen = presented {
                if !screen.isAVKitFullScreen, !(screen is DigiaStoryLayerPresentation) { return true }
                presented = screen.presentedViewController
            }
            controller = current.parent
        }
        return false
    }
}

extension UIViewController {
    /// AVKit's native full screen: the `AVFullScreenViewController` an `AVPlayerViewController`
    /// presents when its full-screen button is tapped (a private class, so known by name). The
    /// video plays on in it (R-27). A player controller the host presents as a screen of its own
    /// still covers.
    var isAVKitFullScreen: Bool {
        NSStringFromClass(type(of: self)).contains("AVFullScreenViewController")
    }
}

/// Reports whether a screen is presented over its view's controller (`UIView.isUnderPresentedScreen`).
/// UIKit sends no notice when a controller is presented or dismissed (a sheet swiped away never calls
/// back), so while in a window the chain is polled, as `StoryLayerHostingController` does.
struct MediaHostCoverProbe: UIViewRepresentable {
    let onChange: (Bool) -> Void

    func makeUIView(context: Context) -> MediaHostCoverProbeView {
        let view = MediaHostCoverProbeView()
        view.isUserInteractionEnabled = false
        view.onChange = onChange
        return view
    }

    func updateUIView(_ view: MediaHostCoverProbeView, context: Context) {
        view.onChange = onChange
    }

    static func dismantleUIView(_ view: MediaHostCoverProbeView, coordinator: ()) {
        view.stop()
    }
}

final class MediaHostCoverProbeView: UIView {
    var onChange: ((Bool) -> Void)?
    private var reported: Bool?
    private var poll: Timer?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        stop()
        if window != nil {
            poll = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] timer in
                // The probe is gone (freed without leaving its window): the timer ends itself.
                guard let self else {
                    timer.invalidate()
                    return
                }
                MainActor.assumeIsolated { self.update() }  // trap-safe: a timer scheduled from the main actor
            }
        }
        update()
    }

    func stop() {
        poll?.invalidate()
        poll = nil
    }

    func update() {
        let covered = window != nil && isUnderPresentedScreen
        guard covered != reported else { return }
        reported = covered
        onChange?(covered)
    }
}
