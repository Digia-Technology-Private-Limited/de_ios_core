import Foundation

/// The Swift end of the Objective-C `+load` in `DigiaEngageSplashLoader`.
///
/// Looked up by name from Objective-C, so the name is part of the loader's contract. It runs at
/// process start, on the main thread, before `UIApplicationMain`.
@objc(DigiaEngageSplashBootstrap)
final class SplashBootstrap: NSObject {
    @objc static func installFromLoad() {
        // `+load` runs off the main thread when a host loads the framework from one.
        Digia.onMain { SplashHook.shared.installFromLoad() }
    }
}
