import Foundation

/// The launch decision for iOS, kept free of UIKit so it runs anywhere.
///
/// The first trigger of the process decides, once. The hook listens for two: a window becoming
/// visible and a scene connecting. iOS has no warm start, so a second trigger in the same process is
/// a hot start or a second window and never shows.
struct SplashLaunchGate: Equatable, Sendable {
    enum Outcome: Equatable, Sendable {
        /// Not a trigger: our own window, a keyboard or alert window, or a trigger after the decision.
        case ignore
        /// The process started in the background. Decide at the first foreground.
        case deferToForeground
        /// Read the cache and show if it is valid.
        case decide
    }

    private(set) var decided = false
    private(set) var deferred = false

    /// Installed after the app's first screen was already up (a late `initialize`): do not arm.
    static func shouldArm(uiAlreadyVisible: Bool) -> Bool { !uiAlreadyVisible }

    mutating func windowBecameVisible(isOwn: Bool, isPlainWindow: Bool, inBackground: Bool) -> Outcome {
        guard !isOwn, isPlainWindow else { return .ignore }
        return trigger(inBackground: inBackground)
    }

    mutating func sceneWillConnect(inBackground: Bool) -> Outcome {
        trigger(inBackground: inBackground)
    }

    /// The app became active after a background launch.
    mutating func becameForeground() -> Outcome {
        guard deferred, !decided else { return .ignore }
        decided = true
        deferred = false
        return .decide
    }

    private mutating func trigger(inBackground: Bool) -> Outcome {
        guard !decided else { return .ignore }
        if inBackground {
            deferred = true
            return .deferToForeground
        }
        decided = true
        return .decide
    }
}
