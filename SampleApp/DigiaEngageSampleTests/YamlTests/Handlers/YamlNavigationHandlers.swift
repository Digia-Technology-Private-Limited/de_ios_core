import Foundation
import SwiftUI
import UIKit
@testable import DigiaEngage

/// Host-driven navigation through DigiaNavigationScreenObserver, without a
/// real navigation controller: view controllers carry the names a real app's
/// screens would, so the observer's extraction (restorationId else title else
/// type name) and forwarding run exactly as in production.
let yamlNavigationHandlers: [String: YamlHandler] = [
    "pushScreen": pushScreen,
    "replaceScreen": replaceScreen,
    "popScreen": popScreen,
    "showDialog": showDialog,
    "pushCover": pushCover,
    "popCover": popCover,
    "showHostDialog": showHostDialog,
    "cancelHostSheetSwipe": cancelHostSheetSwipe,
    "dismissHostDialog": dismissHostDialog,
    "mountHostSiblingSlot": { world, _ in
        throw YamlTestFailure(
            "mountHostSiblingSlot is only supported on Flutter",
            expected: "a Flutter host sibling slot outside the root Navigator",
            actual: "iOS",
            line: world.step.line)
    },
    "mountNestedNavigator": { world, _ in
        throw YamlTestFailure(
            "mountNestedNavigator is only supported on Flutter",
            expected: "a Flutter nested Navigator host",
            actual: "iOS",
            line: world.step.line)
    },
    "unmountNestedNavigator": { world, _ in
        throw YamlTestFailure(
            "unmountNestedNavigator is only supported on Flutter",
            expected: "a Flutter nested Navigator host",
            actual: "iOS",
            line: world.step.line)
    },
]

@MainActor private func navName(_ args: [String: Any], world: YamlWorld) throws -> (String?, String?) {
    let name = args["name"] as? String
    let title = args["title"] as? String
    if let n = name, !n.isEmpty, n.trimmingCharacters(in: .whitespaces).isEmpty {
        throw YamlTestFailure(
            "pushScreen name must not be blank",
            expected: "a non-empty name or title",
            line: world.step.line)
    }
    let rid: String? = (name?.isEmpty == true) ? nil : name
    let t: String? = (title?.isEmpty == true) ? nil : title
    // Both nil means a typeless screen: it reports nothing.
    return (rid, t)
}

@MainActor private func makeScreenVC(restorationId: String?, title: String?) -> UIViewController {
    if restorationId == nil && title == nil {
        return YamlPlainScreen()
    }
    let vc = UIViewController()
    vc.restorationIdentifier = restorationId
    vc.title = title
    return vc
}

private final class YamlPlainScreen: UIViewController {}

/// A screen comes on top: reported as a navigation controller's observer does, or, in the View host
/// (`useViewHost`), as a classic view controller does from `viewDidAppear` with `digiaScreen`.
@MainActor private func showScreen(_ world: YamlWorld, _ vc: UIViewController) {
    if world.useViewHost {
        if let name = vc.restorationIdentifier ?? vc.title { vc.digiaScreen(name) }
        return
    }
    let observer = DigiaNavigationScreenObserver()
    let nav = UINavigationController()
    observer.navigationController(nav, didShow: vc, animated: false)
}

@MainActor private func pushScreen(_ world: YamlWorld, _ args: [String: Any]) async throws {
    _ = try world.sdk
    let (rid, t) = try navName(args, world: world)
    let vc = makeScreenVC(restorationId: rid, title: t)
    world.navStack.append(YamlNavEntry(viewController: vc, isDialog: false))
    showScreen(world, vc)
    await world.settle()
}

@MainActor private func replaceScreen(_ world: YamlWorld, _ args: [String: Any]) async throws {
    _ = try world.sdk
    let (rid, t) = try navName(args, world: world)
    let vc = makeScreenVC(restorationId: rid, title: t)
    if !world.navStack.isEmpty { world.navStack.removeLast() }
    world.navStack.append(YamlNavEntry(viewController: vc, isDialog: false))
    showScreen(world, vc)
    await world.settle()
}

@MainActor private func popScreen(_ world: YamlWorld, _ args: [String: Any]) async throws {
    _ = try world.sdk
    guard !world.navStack.isEmpty else {
        throw YamlTestFailure(
            "nothing to pop",
            expected: "a pushScreen or showDialog before this step",
            line: world.step.line)
    }
    let popped = world.navStack.removeLast()
    if popped.isDialog {
        await world.settle()
        return
    }
    if let revealed = world.navStack.last {
        if revealed.isDialog {
            await world.settle()
            return
        }
        showScreen(world, revealed.viewController)
    } else {
        Digia.setCurrentScreen(name: "")
    }
    await world.settle()
}

@MainActor private func showDialog(_ world: YamlWorld, _ args: [String: Any]) async throws {
    let vc = UIViewController()
    world.navStack.append(YamlNavEntry(viewController: vc, isDialog: true))
}

/// Covers the app with a real full-screen "Cover", as an app opening its cart
/// would: the slot's view leaves the window, so a playing canvas video pauses,
/// without changing the reported screen. Dismissed with popCover.
@MainActor private func pushCover(_ world: YamlWorld, _ args: [String: Any]) async throws {
    guard let window = world.window else {
        throw YamlTestFailure(
            "nothing to cover",
            expected: "launchApp before this command",
            line: world.step.line)
    }
    guard world.coverPresented == nil else {
        throw YamlTestFailure(
            "a cover is already up",
            expected: "popCover before pushing another",
            line: world.step.line)
    }
    let vc = UIHostingController(rootView: coverScreen())
    vc.modalPresentationStyle = .fullScreen
    window.rootViewController?.present(vc, animated: false)
    world.coverPresented = vc
    await world.settle()
}

@MainActor private func coverScreen() -> some View {
    Text("Cover")
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black)
        .foregroundColor(.white)
}

/// Takes the pushCover screen away again, uncovering the app.
@MainActor private func popCover(_ world: YamlWorld, _ args: [String: Any]) async throws {
    guard let presented = world.coverPresented else {
        throw YamlTestFailure(
            "nothing to uncover",
            expected: "a pushCover before this step",
            actual: "no cover is up",
            line: world.step.line)
    }
    world.coverPresented = nil
    presented.dismiss(animated: false)
    await world.settle()
}

/// Topmost presented UIViewController on the app window, so presenting a host
/// alert or `.pageSheet` over an open `StoryLayerHostingController` lands directly
/// on that controller as UIKit does in production.
@MainActor private func topPresenter(in window: UIWindow) -> UIViewController? {
    var top = window.rootViewController
    while let next = top?.presentedViewController, !next.isBeingDismissed {
        top = next
    }
    return top
}

/// Real UIKit interactive transition delegate used by `cancelHostSheetSwipe` so
/// UIKit itself drives `presented.isBeingDismissed = true` during the interactive
/// dismiss and resets it to `false` on `interaction.cancel()`, leaving the sheet
/// presented.
@MainActor
private final class YamlCancelledDismissDelegate: NSObject,
    UIViewControllerTransitioningDelegate,
    UIViewControllerAnimatedTransitioning
{
    let interaction = UIPercentDrivenInteractiveTransition()

    func animationController(forDismissed dismissed: UIViewController) -> UIViewControllerAnimatedTransitioning? {
        self
    }

    func interactionControllerForDismissal(
        using animator: UIViewControllerAnimatedTransitioning
    ) -> UIViewControllerInteractiveTransitioning? {
        interaction
    }

    func transitionDuration(using transitionContext: UIViewControllerContextTransitioning?) -> TimeInterval {
        0.35
    }

    func animateTransition(using transitionContext: UIViewControllerContextTransitioning) {
        guard let fromView = transitionContext.view(forKey: .from) else {
            transitionContext.completeTransition(false)
            return
        }
        let duration = transitionDuration(using: transitionContext)
        UIView.animate(
            withDuration: duration,
            animations: {
                fromView.transform = CGAffineTransform(translationX: 0, y: fromView.bounds.height)
            },
            completion: { _ in
                fromView.transform = .identity
                transitionContext.completeTransition(!transitionContext.transitionWasCancelled)
            })
    }
}

@MainActor private func showHostDialog(_ world: YamlWorld, _ args: [String: Any]) async throws {
    guard let window = world.window, let presenter = topPresenter(in: window) else {
        throw YamlTestFailure(
            "showHostDialog: no window to present on",
            expected: "launchApp before this command",
            line: world.step.line)
    }
    let style = (args["style"] as? String) ?? "alert"
    guard style == "alert" || style == "sheet" else {
        throw YamlTestFailure(
            "showHostDialog: unknown style \"\(style)\"",
            expected: "alert or sheet",
            actual: style,
            line: world.step.line)
    }
    let vc: UIViewController
    if style == "sheet" {
        let sheet = UIHostingController(
            rootView: Text("Host Sheet")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.white)
                .foregroundColor(.black))
        sheet.modalPresentationStyle = .pageSheet
        sheet.isModalInPresentation = false
        vc = sheet
    } else {
        let alert = UIAlertController(title: "Host Dialog", message: "Host overlay", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        vc = alert
    }
    presenter.present(vc, animated: false)
    world.hostDialogs.append(vc)
    // Let the SDK's real 0.2s hostCoverPoll timer / UIKit presentation observers tick naturally.
    try? await Task.sleep(nanoseconds: 300_000_000)
    await world.settle()
}

/// Begins and cancels a genuine UIKit interactive dismissal on the currently
/// presented `.pageSheet` host dialog so `isBeingDismissed` transitions
/// `false -> true` long enough for `StoryLayerHostingController`'s 0.1s
/// `coverPoll` timer to fire, then cancels back to `false` while the sheet stays up.
@MainActor private func cancelHostSheetSwipe(_ world: YamlWorld, _ args: [String: Any]) async throws {
    guard let sheet = world.hostDialogs.last, sheet.presentingViewController != nil else {
        throw YamlTestFailure(
            "no presented host sheet to swipe-cancel",
            expected: "showHostDialog: { style: sheet } before cancelHostSheetSwipe",
            line: world.step.line)
    }
    let delegate = YamlCancelledDismissDelegate()
    world.activeSheetTransitionDelegate = delegate
    sheet.transitioningDelegate = delegate
    let prevAnimations = UIView.areAnimationsEnabled
    UIView.setAnimationsEnabled(true)
    sheet.dismiss(animated: true)
    // Hold halfway through the interactive dismiss long enough for 0.1s timers
    // (`StoryLayerHostingController.pollHostCover`) to tick while `isBeingDismissed == true`.
    delegate.interaction.update(0.35)
    try? await Task.sleep(nanoseconds: 250_000_000)
    delegate.interaction.cancel()
    try? await Task.sleep(nanoseconds: 200_000_000)
    UIView.setAnimationsEnabled(prevAnimations)
    sheet.transitioningDelegate = nil
    world.activeSheetTransitionDelegate = nil
    // Sanity: the sheet must genuinely still be presented after cancelling!
    guard sheet.presentingViewController != nil, !sheet.isBeingDismissed else {
        throw YamlTestFailure(
            "cancelHostSheetSwipe failed to keep sheet presented",
            expected: "sheet still presented with isBeingDismissed == false",
            actual: "presenting=\(sheet.presentingViewController != nil), isBeingDismissed=\(sheet.isBeingDismissed)",
            line: world.step.line)
    }
    await world.settle()
}

@MainActor private func dismissHostDialog(_ world: YamlWorld, _ args: [String: Any]) async throws {
    guard !world.hostDialogs.isEmpty else {
        throw YamlTestFailure(
            "no host dialog to dismiss",
            expected: "showHostDialog before dismissHostDialog",
            line: world.step.line)
    }
    let vc = world.hostDialogs.removeLast()
    vc.transitioningDelegate = nil
    vc.dismiss(animated: false)
    // Let the SDK's real 0.2s hostCoverPoll timer / UIKit dismissal observers tick naturally.
    try? await Task.sleep(nanoseconds: 300_000_000)
    await world.settle()
}
