import Foundation
import SwiftUI
import UIKit

/// The SDK's one logging style — see ``DigiaLogger``.
private let log = DigiaLogger()


/// Builds the composite SDK descriptor (schema v1):
///   `s=schema | b=binding | p=platform | [w=wrapper |] c=core`
/// The wrapper segment (`w`) is present only when a thin wrapper SDK
/// delegates to this engine (e.g. React Native).
func buildSdkVersion(
    binding: String,
    platform: String,
    wrapperVersion: String?,
    core: String
) -> String {
    var parts = ["s=1", "b=\(binding)", "p=\(platform)"]
    if let w = wrapperVersion, !w.isEmpty { parts.append("w=\(w)") }
    parts.append("c=\(core)")
    return parts.joined(separator: "|")
}

/// Carries a value the SDK only reads across a thread hop.
private struct UncheckedSendable<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

@MainActor
public enum Digia {
    /// Path suffix used to recognize the SDK's debug-settings deeplink. Digia
    /// doesn't own the host app's URL scheme, so this is a path convention the
    /// host routes on from its own deep-linking/`onOpenURL` handling — see
    /// `isDebugSettingsDeepLink`.
    public static let debugSettingsDeepLinkPath = "_digia/debug-settings"

    /// Whether `url` is the SDK's debug-settings deeplink.
    ///
    /// Matches the raw string, not `URL.path`: for `myapp://_digia/debug-settings`,
    /// URL parsing treats `_digia` as the host, not the path, so a path-only
    /// check would never match a custom scheme.
    public static func isDebugSettingsDeepLink(_ url: URL) -> Bool {
        let raw = url.absoluteString
        let afterScheme: Substring
        if let range = raw.range(of: "://") {
            afterScheme = raw[range.upperBound...]
        } else {
            afterScheme = raw[...]
        }
        let trimmed = afterScheme.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return trimmed == debugSettingsDeepLinkPath
            || trimmed.hasSuffix("/\(debugSettingsDeepLinkPath)")
    }

    /// Presents the SDK's debug-only settings screen. Trigger from the host's
    /// own debug menu, or via a deeplink (see `isDebugSettingsDeepLink`).
    ///
    /// No-op outside a debug build.
    public static func presentDebugSettings(from presenter: UIViewController) {
        guard SDKInstance.shared.isDebugBuild else {
            log.e("presentDebugSettings() ignored — not a debug build")
            return
        }
        // The same link can reach here twice — the SDK opens the screen from its
        // own deeplink handling, and a host that still routes the link itself
        // calls in as well. Presenting a second time would only earn a UIKit
        // "already presenting" warning, so treat the screen as already open.
        guard !(presenter.presentedViewController is UIHostingController<DigiaDebugSettingsView>) else {
            return
        }
        let host = UIHostingController(rootView: DigiaDebugSettingsView())
        presenter.present(host, animated: true)
    }

    /// If `url` is the SDK's debug-settings deeplink, presents it and returns
    /// `true`; otherwise returns `false` so the host can continue its own routing.
    @discardableResult
    public static func handleDeepLink(_ url: URL, from presenter: UIViewController) -> Bool {
        if isRewardsDeepLink(url) {
            openRewards()
            return true
        }
        guard isDebugSettingsDeepLink(url) else { return false }
        presentDebugSettings(from: presenter)
        return true
    }

    /// Path suffix for the SDK's rewards deep link. Like the debug-settings
    /// path, this is a convention the host routes from its own deep-linking:
    /// map the app's own reward URL (universal link or scheme) to
    /// `openRewards()`, or hand the SDK-owned `_digia/rewards` URL to
    /// `handleDeepLink(_:from:)`.
    public static let rewardsDeepLinkPath = "_digia/rewards"

    /// Whether `url` is the SDK's rewards deep link (same matching as
    /// `isDebugSettingsDeepLink`).
    public static func isRewardsDeepLink(_ url: URL) -> Bool {
        let raw = url.absoluteString
        let afterScheme: Substring
        if let range = raw.range(of: "://") {
            afterScheme = raw[range.upperBound...]
        } else {
            afterScheme = raw[...]
        }
        let trimmed = afterScheme.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return trimmed == rewardsDeepLinkPath
            || trimmed.hasSuffix("/\(rewardsDeepLinkPath)")
    }

    /// Opens the hosted rewards page full screen over the top-most view
    /// controller. Games open over the page and it refreshes when they close.
    ///
    /// Call this from the app's own button or menu, or map the app's own deep
    /// link to it in the host's deep-link handling. No-op below iOS 17.
    public static func openRewards() {
        guard #available(iOS 17, *) else { return }
        SDKInstance.shared.openRewards()
    }
    /// The launch splash. It shows by itself; use this only to hold your own launch screen until the app
    /// is ready, or to run something once the splash is gone. See ``DigiaSplash``.
    public static let splash = DigiaSplash()

    /// Initializes the Digia SDK. No-ops below iOS 17 — the SDUI rendering layer
    /// requires APIs (`Layout`, newer `SwiftUI` scroll/animation modifiers) that
    /// only exist from iOS 17 onward.
    ///
    /// Await it. It returns once the campaign fetch has completed, or 2 seconds
    /// after the call, whichever comes first; if the cap fires, the fetch keeps
    /// running in the background.
    ///
    /// `register(_:)` may be called before or after this. A CEP plugin holds the
    /// triggers it receives before the SDK is ready (up to 20, for 5 minutes)
    /// and delivers them once it is. Digia-managed campaign signals, such as app
    /// open and screen views, are held for up to 10 seconds and replayed once
    /// campaigns load.
    ///
    /// A fetch failure does not throw: the SDK stays unable to show campaigns,
    /// plugins drop the triggers they hold with `initialization_failed`, and
    /// calling `initialize()` again retries the fetch.
    ///
    /// A retry after a failed fetch reuses the configuration of the first call:
    /// the `config` passed to the retry is ignored, except its action handlers,
    /// which replace the first call's, and only the campaign fetch runs again.
    public static func initialize(_ config: DigiaConfig) async throws {
        guard #available(iOS 17, *) else {
            log.w("initialize() ignored — Digia Engage requires iOS 17 or later")
            return
        }
        try await SDKInstance.shared.initialize(config)
    }

    /// Draws Digia Engage campaigns over a UIKit app. Call it once, with your window, after setting its
    /// root view controller:
    ///
    /// ```swift
    /// window.rootViewController = HomeViewController()
    /// window.makeKeyAndVisible()
    /// Digia.attach(to: window)
    /// ```
    ///
    /// The SDK adds its layer as a child of the window's root view controller. After you replace the root
    /// (`window.rootViewController = …`), it moves to the new root before the next campaign shows; a
    /// campaign that was on screen when you replaced the root is ended. Call it again only for a new
    /// `UIWindow`.
    ///
    /// The root must be a plain view controller. A `UINavigationController`, `UITabBarController`,
    /// `UISplitViewController` or `UIPageViewController` root is not supported, because it would treat
    /// Digia's layer as one of its own screens; then nothing is drawn and a warning is logged. SwiftUI apps
    /// use `DigiaHost` instead.
    ///
    /// No-ops below iOS 17 (see `initialize`): no campaign can show there, so no layer is added.
    public static func attach(to window: UIWindow) {
        guard #available(iOS 17, *) else {
            log.w("attach(to:) ignored — Digia Engage requires iOS 17 or later")
            return
        }
        DigiaHostAttachment.attach(to: window)
    }

    public static var requestHeaders: [String: String] { SDKInstance.shared.requestHeaders }

    public static var sdkVersion: String? {
        SDKInstance.shared.sdkVersion
    }

    /// No-ops below iOS 17 (see `initialize`).
    public static func register(_ plugin: DigiaCEPPlugin) {
        guard #available(iOS 17, *) else {
            log.w("register() ignored — Digia Engage requires iOS 17 or later")
            return
        }
        SDKInstance.shared.register(plugin)
    }

    /// Replaces the Custom KV handler. Pass `nil` to restore the SDK no-op.
    public static func setCustomKVHandler(_ handler: CustomKVHandler?) {
        SDKInstance.shared.setCustomKVHandler(handler)
    }

    /// Replaces the deep-link handler. Pass `nil` to restore SDK handling.
    public static func setDeepLinkHandler(_ handler: DeepLinkHandler?) {
        SDKInstance.shared.setDeepLinkHandler(handler)
    }

    /// Replaces the external URL handler. Pass `nil` to restore SDK handling.
    public static func setOpenURLHandler(_ handler: OpenURLHandler?) {
        SDKInstance.shared.setOpenURLHandler(handler)
    }

    /// No longer does anything: native fetches the campaign bundle itself on every
    /// binding, React Native included. Kept so an older React Native bundle that still
    /// calls this keeps working against a newer core.
    @available(
        *, deprecated,
        message: "Native owns the campaign fetch on every binding; this is a no-op."
    )
    public static func populateCampaignBundle(_ bundleJson: String) {
        guard #available(iOS 17, *) else { return }
        SDKInstance.shared.populateCampaignBundle(bundleJson)
    }

    /// Delivers the campaign published under `campaignKey`, right now, with no CEP involved.
    ///
    /// For an app that owns its own triggering: no CleverTap / MoEngage / WebEngage decides
    /// what fires, the app does. The delivery is otherwise identical to a plugin's — same
    /// routing, same frequency capping, same screen targeting, same analytics — so a campaign
    /// that would be dropped for a CEP is dropped here too, for the same reason.
    ///
    /// `variables` override the dashboard-authored fallbacks for this one delivery, exactly
    /// as a CEP's trigger variables do.
    ///
    /// Returns the presentation, whose `outcome` names what actually happened. A campaign key
    /// that is not published, a screen that is not targeted or a frequency cap already spent
    /// all come back as a `dropped` outcome rather than a trap — this is a delivery path, and
    /// a delivery path never fails at its caller.
    ///
    /// Before the campaign bundle has loaded, the delivery is not held: it comes back
    /// already dropped (`notInitialized`, `notReady` or `initializationFailed`), the same
    /// way a plugin's does.
    @MainActor
    public static func triggerCampaign(
        _ campaignKey: String,
        variables: [String: String]? = nil
    ) -> CampaignPresentation {
        SDKInstance.shared.triggerCampaign(campaignKey, variables: variables)
    }

    public static func setThemeMode(_ mode: DigiaThemeMode) {
        SDKInstance.shared.setThemeMode(mode)
    }

    /// Silently dismisses any active nudge overlay without animation.
    /// Call this when the JS bundle reloads so that a nudge from the previous
    /// session doesn't remain stuck on screen.
    public static func dismissActiveNudge() {
        SDKInstance.shared.controller.forceNudgeDismiss()
    }

    /// Ends every overlay campaign on screen or waiting to show (nudge, survey, guide, floater, story) as
    /// `cancelled`. Inline content stays.
    ///
    /// For Digia's own React Native module, which calls it after a JS reload so nothing from the previous
    /// JS session stays on screen. Not part of the supported integration surface.
    public static func dismissActiveCampaigns() {
        SDKInstance.shared.endCampaignsForJsReload()
    }

    /// Records a failure a wrapper SDK caught in its own layer, under the same limits and upload path
    /// as a native one. The wrapper has already closed the campaign. `frames` carry positions only,
    /// never messages or paths. An unknown `entryPoint` is recorded as `callback`.
    ///
    /// For Digia's own React Native module. Not part of the supported integration surface.
    public static func recordExternalCrash(
        exceptionType: String, frames: [String], entryPoint: String,
        campaignKey: String?, surfaceType: String?
    ) {
        CrashShield.recordSink?(
            ShieldFailure(
                source: ShieldSource(rawValue: entryPoint) ?? .callback,
                errorName: exceptionType,
                sdkFrames: frames,
                campaignKey: campaignKey,
                surfaceType: surfaceType,
                attribution: campaignKey == nil ? nil : "hint"))
    }

    /// True when any overlay (toast, dialog, bottom sheet, anchored tooltip/spotlight)
    /// is currently active. Used by host views to decide whether to forward hit tests
    /// to the SwiftUI layer or pass them through to content below.
    /// A story floater is the one campaign that is *sometimes* full screen: its window is a small
    /// box (covered by `floaterActiveRect` instead), but the story viewer covers everything while
    /// it is open or collapsing. So this includes the mounted story viewer and excludes the
    /// collapsed window, which is why the two properties are not simply "is a floater showing".
    ///
    /// Leaving it out is not a degraded hit test but no hit test at all: a host that has not been
    /// told an overlay is active claims only the window's old rect and every tap on the story —
    /// advance, close, mute — falls through to the app behind it.
    /// A dialog game renders inline in the same overlay, so an active game counts too.
    public static var hasActiveOverlay: Bool {
        let ctrl = SDKInstance.shared.controller
        return ctrl.activeStoryOverlay != nil
            || ctrl.activeNudge != nil
            || ctrl.activeGame != nil
            || SDKInstance.shared.surveyOrchestrator.state != nil
            || SDKInstance.shared.floaterStoryOrchestrator.storyOverlayActive
            || SDKInstance.shared.guideOrchestrator.state != nil
    }

    /// The debug bubble's current on-screen frame (root overlay's coordinate
    /// space), or `nil` when hidden. Unlike `hasActiveOverlay`, a host needs the
    /// actual frame here to tell a touch on the bubble apart from empty SwiftUI
    /// space elsewhere.
    public static var debugBadgeFrame: CGRect? {
        SDKInstance.shared.debugOverlayControllerSnapshot().badgeFrame
    }

    /// The floating window's current on-screen frame (root overlay's coordinate
    /// space), or `nil` when none is showing. Same purpose as `debugBadgeFrame` — a
    /// floater is a small floating region rather than the full-screen overlay
    /// `hasActiveOverlay` already covers, so a host's hit-testing needs the actual
    /// frame to tell a touch on it apart from empty SwiftUI space elsewhere.
    ///
    /// Covers **both** floater subtypes: a PiP's media window and a story floater's
    /// canvas window are the same thing to a host — a small box that must take its
    /// own touches. They have separate orchestrators (a PiP owns an `AVPlayer` that
    /// a story window has no use for), and only one of them can ever be showing, so
    /// this reads whichever it is. A story window missing from here is not a
    /// degraded hit test but no hit test at all: RN's `hitTest` cannot tell a touch
    /// on a region this small apart from empty SwiftUI space, so every tap on the
    /// window fell straight through to the host's own content behind it.
    public static var floaterActiveRect: CGRect? {
        if let rect = SDKInstance.shared.floaterOrchestrator.activeRect { return rect }
        // The story window is hidden (and not hit-testable) while a game opens or loads;
        // the rect must agree, or hosts capture taps on an invisible region.
        guard !SDKInstance.shared.controller.gameOpen else { return nil }
        return SDKInstance.shared.floaterStoryOrchestrator.activeRect
    }

    /// Sets the authenticated user ID for analytics identity stitching.
    ///
    /// Safe to call from any thread: it hops to the main actor itself.
    nonisolated public static func setUserId(_ userId: String) {
        onMain {
            guard ShieldPoint.pass("api.setUserId", source: .publicAPI) else { return }
            SDKInstance.shared.setUserId(userId)
        }
    }

    /// Sets the authenticated user ID together with a proof of it.
    ///
    /// `userHash` is the lowercase-hex HMAC-SHA256 of `userId`, keyed with the
    /// project's verification secret and computed on the host's backend. The
    /// server returns imported attributes only when it is valid. A nil
    /// `userHash` for the current user keeps the one already stored.
    ///
    /// Safe to call from any thread: it hops to the main actor itself.
    nonisolated public static func setUserId(_ userId: String, userHash: String?) {
        onMain {
            guard ShieldPoint.pass("api.setUserId", source: .publicAPI) else { return }
            SDKInstance.shared.setUserId(userId, userHash: userHash)
        }
    }

    /// Supplies attributes about the current user, for campaigns to interpolate
    /// as `{{user.<key>}}`. Calls merge. Requires `setUserId`; attributes
    /// describe an identified user.
    ///
    /// Fire and forget, and safe to call from any thread: it hops to the main
    /// actor itself. Ignored before `initialize`.
    nonisolated public static func setUserAttributes(_ attributes: [String: Any]) {
        let box = UncheckedSendable(attributes)
        onMain { SDKInstance.shared.setUserAttributesNow(box.value) }
    }

    /// The awaitable form of the fire-and-forget `setUserAttributes(_:)`: returns once the
    /// attributes are applied.
    @MainActor
    public static func setUserAttributes(_ attributes: [String: Any]) async {
        await SDKInstance.shared.setUserAttributes(attributes)
    }

    /// Records an event the app performed, such as a purchase.
    ///
    /// Queued and sent in batches alongside campaign analytics; never blocks.
    /// The name and `properties` are also evaluated against Digia-owned rules.
    /// A name that is empty or longer than 120 characters is dropped, and so is
    /// any property value that is not a string, number, boolean or list of those.
    /// Ignored before `initialize`. Safe to call from any thread: it hops to the
    /// main actor itself.
    nonisolated public static func trackEvent(name: String, properties: [String: Any] = [:]) {
        let box = UncheckedSendable(properties)
        onMain { SDKInstance.shared.trackEvent(name, properties: box.value) }
    }

    /// Clears the authenticated user ID (e.g. on logout).
    ///
    /// Safe to call from any thread: it hops to the main actor itself.
    nonisolated public static func clearUserId() {
        onMain { SDKInstance.shared.clearUserId() }
    }

    /// Suppresses campaign overlays while the host app shows its own UI (e.g. a
    /// modal), and restores them when it closes.
    ///
    /// While suppressed, overlay deliveries (nudge/modal, bottom sheet, guide,
    /// PIP/floater, survey) are dropped permanently as `host_suppressed` — nothing
    /// is queued or replayed when suppression lifts. Inline placements keep
    /// rendering, and anything already on screen is left alone (including later
    /// steps of a showing guide, which belong to that presentation, not a new
    /// delivery).
    ///
    /// In memory only and `false` on every cold start. Safe to call before
    /// `initialize()` — the value is honoured once the SDK is ready — and
    /// `setUserId` / `clearUserId` don't reset it. Setting the current value is
    /// a silent no-op.
    public static func setCampaignsSuppressed(_ suppressed: Bool) {
        SDKInstance.shared.setCampaignsSuppressed(suppressed)
    }

    /// The device ID for this install, or an empty string before `initialize`. Never creates an ID.
    public static var anonymousId: String {
        SDKInstance.shared.anonymousId
    }

    /// Clears inline content (carousels/stories) for the given `placementKeys`. Once
    /// loaded, inline content is retained indefinitely — hosts should call this on
    /// logout so a stale user's content doesn't linger across the account switch.
    /// No-op if `placementKeys` is empty.
    public static func clearInlineContent(_ placementKeys: String...) {
        clearInlineContent(placementKeys)
    }

    /// Array-taking overload of `clearInlineContent(_:)`, for callers (e.g. the RN
    /// bridge) that already have a `[String]` rather than individual arguments.
    public static func clearInlineContent(_ placementKeys: [String]) {
        SDKInstance.shared.clearInlineContent(placementKeys)
    }

    /// Clears all inline content (carousels/stories) across every placement.
    public static func clearAllInlineContent() {
        SDKInstance.shared.clearAllInlineContent()
    }

    /// Registers the RN render hook. When set, guides are treated as JS-rendered:
    /// on a guide trigger the SDK applies frequency capping and, if allowed, invokes
    /// this callback with a ``GuideRenderRequest`` — the trigger payload, the
    /// presentation id the coordinator minted for this delivery, and the guide's
    /// authored JSON — to ask JS to render. It does not render the guide natively.
    /// Used only by the React Native bridge.
    ///
    /// The id is what a later ``reportExternalGuideLifecycle(presentationId:event:)``
    /// call must use — it is the only thing that resolves back to the real
    /// presentation the CEP's hold is on.
    public static func setOnGuideRenderRequest(
        _ callback: ((GuideRenderRequest) -> Void)?
    ) {
        SDKInstance.shared.onGuideRenderRequest = callback
    }

    /// Reports a lifecycle transition for an externally-rendered guide's
    /// presentation — the JS-rendered path ``setOnGuideRenderRequest(_:)``
    /// started, correlated by the `presentationId` that callback received.
    ///
    /// This is the one way a renderer outside this core can drive a
    /// presentation: it never gets a ``PresentationController`` of its own to
    /// hold, only an id and a verb, so there is no way to end up settling a
    /// second, disconnected presentation instead of the real one.
    ///
    /// An unknown or already-settled `presentationId` is a silent no-op (with
    /// a DEBUG-only log) — never a trap. A Metro reload makes JS report
    /// lifecycle for a presentation native already settled on its own (a
    /// screen change, the acceptance watchdog); that is a designed race, not a
    /// caller error.
    ///
    /// Safe to call from any thread: React method calls arrive off the main
    /// thread, and this hops to the main actor itself before touching any SDK
    /// state, so a caller never needs its own `Task { @MainActor in ... }`
    /// wrapper just to reach this one entry point.
    nonisolated public static func reportExternalGuideLifecycle(
        presentationId: String,
        event: ExternalGuideLifecycleEvent
    ) {
        Task { @MainActor in
            SDKInstance.shared.reportExternalGuideLifecycle(
                presentationId: presentationId, event: event)
        }
    }

    /// Records an analytics event for JS-rendered campaigns (guides / tooltips / spotlights).
    /// Native campaigns (nudge, inline, survey) are tracked automatically by the SDK.
    /// The JS layer fires each lifecycle event by its Engage matrix `eventName` with
    /// wire-keyed `props`; the SDK maps it to the matching rich Digia analytics event.
    public static func captureAnalyticsEvent(
        campaignKey: String, eventName: String, props: [String: Any]
    ) {
        SDKInstance.shared.captureAnalyticsEvent(
            campaignKey: campaignKey, eventName: eventName, props: props)
    }

    /// Reports the current screen name for screen-scoped analytics and CEP forwarding.
    /// Matches Android's `Digia.setCurrentScreen(name:)` and Flutter's `Digia.setCurrentScreen`.
    ///
    /// Call this manually from `viewDidAppear` (see the `UIViewController.digiaScreen(_:)`
    /// extension for a drop-in helper), or add `DigiaNavigatorObserver` to your
    /// `UINavigationController`'s delegate chain for automatic tracking.
    ///
    /// Safe to call from any thread: it hops to the main actor itself.
    nonisolated public static func setCurrentScreen(name: String) {
        onMain {
            guard ShieldPoint.pass("api.setCurrentScreen", source: .publicAPI) else { return }
            SDKInstance.shared.setCurrentScreen(name)
        }
    }

    /// Runs `work` on the main actor: at once when already on the main thread,
    /// otherwise queued behind earlier calls, in call order.
    nonisolated static func onMain(_ work: @escaping @MainActor @Sendable () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated { work() }  // trap-safe: checked main thread, or on DispatchQueue.main
        } else {
            // trap-safe: checked main thread, or on DispatchQueue.main
            DispatchQueue.main.async { MainActor.assumeIsolated { work() } }
        }
    }
}
