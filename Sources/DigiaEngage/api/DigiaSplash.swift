import Foundation

/// A handle the app takes while it loads its first screen, so the splash stays up until the app is ready.
///
/// Take it only if the app holds its own launch screen. Call ``finish()`` once the first screen can
/// draw. The splash always stays for its own duration (counted from when its content shows). Past that,
/// it waits for `finish()`, but never longer than the `maxWait` given to
/// ``DigiaSplash/beginAppLoading(maxWait:)``, counted from its first frame.
///
/// A handle taken after the splash has left is not showing, and its `finish()` does nothing.
@MainActor
public final class AppLoading {
    /// Nil for a handle that is not showing.
    private weak var controller: SplashController?

    init(controller: SplashController?) {
        self.controller = controller
    }

    /// True while the splash is on screen, or about to be: the app's cached splash is valid and the
    /// launch has not shown it yet. While it is true the splash covers your own launch screen, so hide
    /// yours at once; otherwise hide it once the app has loaded.
    public var isSplashShowing: Bool {
        controller?.isSplashShowing ?? false
    }

    /// Tells the SDK the app has finished loading. Safe to call more than once.
    public func finish() {
        controller?.finishLoading()
    }
}

/// The launch splash. It shows by itself on a normal launch, from the cache, before the app's first
/// screen, so there is nothing to show or dismiss. These two calls are for apps that hold their own
/// launch screen or want to know when the splash is gone. Both work before `Digia.initialize`.
///
/// iOS 17 and later. On older versions every call is a no-op and ``beginAppLoading(maxWait:)``
/// returns a handle that is not showing.
@MainActor
public final class DigiaSplash {
    init() {}

    /// Tells the SDK the app is loading, so the splash stays at least until ``AppLoading/finish()``.
    ///
    /// The splash leaves at `max(reveal + duration, min(finish, maxWait))`: its duration counts from when
    /// its content shows and always wins over a shorter `maxWait`; `maxWait` counts from its first frame
    /// and only caps the extra wait for `finish()`.
    /// `maxWait` is in seconds, at most 10 (a larger value counts as 10, a negative one as 0). With
    /// several calls the lowest `maxWait` wins. Calling it again after `finish()` does not hold again.
    ///
    /// - Parameter maxWait: How long to keep waiting for `finish()`, in seconds. Defaults to 10.
    public func beginAppLoading(maxWait: TimeInterval = 10) -> AppLoading {
        guard #available(iOS 17, *) else {
            return AppLoading(controller: nil)
        }
        return SplashController.shared.beginAppLoading(maxWait: maxWait)
    }

    /// Runs once per launch, on the main thread, when the splash phase is over: after the splash has
    /// left, or as soon as the SDK knows no splash will show (nothing cached, a late `initialize`,
    /// iOS below 17). Put onboarding or permission prompts here and they run on every launch.
    /// One handler: a new call replaces the previous one, and `nil` clears it. If the phase was over
    /// before any handler was set, the first handler set afterwards runs once.
    public func onDismissed(_ handler: (@MainActor @Sendable () -> Void)?) {
        guard #available(iOS 17, *) else {
            // No splash on this OS, so the phase is over from the start.
            if let handler, !legacyNotified {
                legacyNotified = true
                SplashController.onNextMainTurn(handler)
            }
            return
        }
        SplashController.shared.setOnDismissed(handler)
    }

    private var legacyNotified = false
}
