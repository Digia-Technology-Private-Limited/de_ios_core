import Foundation
import SwiftUI
import UIKit

/// The SDK's one logging style — see ``DigiaLogger``.
private let log = DigiaLogger()

/// The splash state machine for the process: arms at launch, shows from the cache, times itself,
/// answers the host's `beginAppLoading` handle and buffers its analytics until the SDK can send.
///
/// It is separate from `SDKInstance` on purpose. It shows before the SDK is initialised, so it reads
/// only the cache folder and the `LocalStorage` suite, and it is never routed like a campaign.
@MainActor
final class SplashController {
    static let shared = SplashController()

    enum Phase: Equatable {
        /// Not armed: the hook was never installed, or the OS is too old.
        case idle
        /// The hook is waiting for the first window. `cachePresent` answers `isSplashShowing` meanwhile.
        case armed
        case showing
        case leaving
        /// Left, or decided not to show.
        case done
    }

    // MARK: Seams, replaced in tests of the controller's neighbours

    var clock: () -> Int = MonotonicClock.nowMs
    var currentUserId: () -> String? = {
        UserDefaultsLocalStorage().scoped("identity").string(forKey: "user_id")
    }
    lazy var store = SplashStore(
        storage: UserDefaultsLocalStorage().scoped("splash"),
        root: SplashStore.defaultRoot
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("digia-engage-splash"))

    // MARK: State

    private(set) var phase: Phase = .idle
    private var cachePresentAtArm: Bool?
    private var timeline: SplashTimeline?
    private var current: ShowContext?
    private var splashWindow: AnyObject?  // SplashWindow, held untyped so this class needs no availability mark
    private let audio = SplashAudioSession()
    private var timerToken = 0
    private var sceneObserver: NSObjectProtocol?

    // The handle's state exists before any splash does: the app may call `beginAppLoading` first.
    private var loadingBegun = false
    private var loadingFinished = false
    private var lowestMaxWait: TimeInterval = 10

    private var dismissedHandler: (@MainActor @Sendable () -> Void)?
    private var dismissedUnclaimed = false

    /// Where selection reads the live bundle, user and settings from. Set by `SDKInstance`; nil until it has a bundle.
    var selectionInputs: (@MainActor () -> SplashSelectionInputs?)?
    /// The live-test `shown` ack, sent once at the first draw of an immediate test show.
    var liveTestShown: (@MainActor () -> Void)?
    var isSelecting = false
    var selectionRerun = false

    /// Called once the splash is out of the way, however that happens: it left, it was abandoned, or the
    /// launch decision said no. The SDK then releases the campaigns it held.
    var onReleased: (() -> Void)?

    private struct ShowContext {
        let id: String
        let key: String
        let impressionId: String
        let isTest: Bool
        let hasVideo: Bool
        var firstDrawAt: Date?
    }

    // MARK: Hook side

    /// The hook is in place and waiting for the first window.
    func arm() {
        guard phase == .idle else { return }
        phase = .armed
    }

    /// True from the moment the launch decision says show, or while the hook waits and a cache is
    /// there, until the window is gone. False when the decision turns out to be no.
    var isSplashShowing: Bool {
        switch phase {
        case .idle, .done: return false
        case .showing, .leaving: return true
        case .armed:
            if cachePresentAtArm == nil {
                cachePresentAtArm = store.entry(.test) != nil || store.entry(.chosen) != nil
            }
            return cachePresentAtArm ?? false
        }
    }

    /// The first trigger of the process: read the cache and show, or log why not. Never throws.
    func launch(scene: UIWindowScene?) {
        guard phase == .armed else { return }
        guard #available(iOS 17, *) else {
            skip("os_unsupported")
            return
        }
        let started = clock()
        let source = store.loadValid(.test).map { ($0, SplashStore.Slot.test) }
            ?? store.loadValid(.chosen).map { ($0, SplashStore.Slot.chosen) }
        guard let (loaded, slot) = source else {
            skip("no_cache")
            return
        }
        if slot == .test {
            // Consumed when the show starts, so a crash cannot loop it.
            store.dropPointer(.test)
        } else if loaded.entry.audienceGated && loaded.entry.ownerUserId != currentUserId() {
            skip("owner_mismatch")
            return
        }
        guard let config = parse(loaded) else {
            log.w("Splash cache entry could not be read — clearing it", stage: .parse)
            store.clear(slot)
            skip("no_cache")
            return
        }
        present(loaded: loaded, config: config, scene: scene, isTest: slot == .test, startedAt: started)
    }

    @available(iOS 17, *)
    private func present(loaded: SplashLoaded, config: SplashConfig, scene: UIWindowScene?, isTest: Bool, startedAt: Int) {
        applyRenderSettings(loaded.entry)
        var timeline = SplashTimeline(durationMs: config.durationMs)
        if loadingBegun { timeline.beginLoading(maxWaitSeconds: lowestMaxWait) }
        if loadingFinished { timeline.finish(at: clock()) }
        self.timeline = timeline
        let hasVideo = SplashMedia.containsVideo(in: loaded.campaign)
        current = ShowContext(
            id: loaded.entry.id, key: loaded.entry.campaignKey, impressionId: UUID().uuidString,
            isTest: isTest, hasVideo: hasVideo, firstDrawAt: nil)
        if hasVideo { audio.activateAmbient() }
        let window = SplashWindow()
        splashWindow = window
        phase = .showing
        window.present(config: config, campaignKey: loaded.entry.campaignKey, scene: scene) { [weak self] in
            guard let self else { return }
            self.firstDraw(sinceWindowMs: self.clock() - startedAt)
        }
        if let scene { watch(scene) }
    }

    func parseForLiveTest(_ loaded: SplashLoaded) -> SplashConfig? { parse(loaded) }

    /// Shows a live test now. The test slot stays, so the next cold start shows it once more.
    func showTest(loaded: SplashLoaded, config: SplashConfig, scene: UIWindowScene?) {
        guard #available(iOS 17, *) else { return }
        present(loaded: loaded, config: config, scene: scene, isTest: true, startedAt: clock())
    }

    private func firstDraw(sinceWindowMs: Int) {
        guard phase == .showing, current != nil else { return }
        if let ack = liveTestShown {
            liveTestShown = nil
            ack()
        }
        let now = clock()
        timeline?.firstDraw(at: now)
        current?.firstDrawAt = Date()
        log.i(
            "Splash shown (id=\(current?.id ?? ""), windowToFirstFrameMs=\(sinceWindowMs))",
            campaign: current?.key, stage: .render, reason: TimelineReason.splashShown,
            extras: ["window_to_first_frame_ms": String(sinceWindowMs)])
        if let ctx = current, !ctx.isTest { emit(SplashEvent.Viewed(), ctx, at: Date()) }
        schedule()
        scheduleFailsafe()
    }

    private func parse(_ loaded: SplashLoaded) -> SplashConfig? {
        let catalog: DesignTokenCatalog
        do { catalog = try loaded.designTokens.map(DesignTokenCatalog.fromJson) ?? .empty } catch { catalog = .empty }
        return (try? CampaignModel.fromJson(loaded.campaign, designTokens: catalog))?.splashConfig
    }

    /// The host's `DigiaConfig` does not exist yet at launch, so the theme mode and font travel with the entry.
    private func applyRenderSettings(_ entry: SplashEntry) {
        guard SDKInstance.shared.config == nil else { return }
        CampaignCanvasTheme.shared.update(entry.themeMode.flatMap(DigiaThemeMode.init(rawValue:)) ?? .auto)
        SDKInstance.shared.font = DigiaFont(fontFamily: entry.fontFamily)
    }

    private func skip(_ why: String) {
        log.i("Splash skipped (why=\(why))", stage: .render, reason: TimelineReason.splashSkipped, extras: ["why": why])
        phase = .done
        onReleased?()
        // The splash phase is over for this launch: onDismissed runs now, or for the handler set later.
        notifyDismissed()
    }

    /// The fallback install saw the app's UI already up.
    func skipLateInit() {
        skip("late_init")
    }

    // MARK: Handle side

    func beginAppLoading(maxWait: TimeInterval) -> AppLoading {
        if phase == .done {
            return AppLoading(controller: self, detached: true)
        }
        let clamped = maxWait.isFinite ? min(max(maxWait, 0), 10) : 10
        lowestMaxWait = min(lowestMaxWait, clamped)
        if !loadingFinished { loadingBegun = true }
        timeline?.beginLoading(maxWaitSeconds: clamped)
        schedule()
        return AppLoading(controller: self, detached: false)
    }

    func finishLoading() {
        guard !loadingFinished else { return }
        loadingFinished = true
        timeline?.finish(at: clock())
        evaluate()
    }

    /// One handler. Replaces the previous one; nil clears it. A splash that left while none was set
    /// calls the first handler set afterwards, once.
    func setOnDismissed(_ handler: (@MainActor @Sendable () -> Void)?) {
        dismissedHandler = handler
        if let handler, dismissedUnclaimed {
            dismissedUnclaimed = false
            handler()
        }
    }

    // MARK: Timing

    private func schedule() {
        guard phase == .showing, let deadline = timeline?.nextDeadline else { return }
        timerToken &+= 1
        let token = timerToken
        let delay = max(0, deadline - clock())
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delay)) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.timerToken == token else { return }
                self.evaluate()
                self.schedule()
            }
        }
    }

    private func evaluate() {
        guard phase == .showing, let reason = timeline?.leaveReason(at: clock()) else { return }
        leave(reason)
    }

    /// Whatever else goes wrong, the splash never outlives the wait ceiling by more than 2 s.
    private func scheduleFailsafe() {
        guard let duration = timeline?.durationMs else { return }
        let ms = max(duration, SplashTimeline.maxWaitCeilingMs) + 2000
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(ms)) { [weak self] in
            MainActor.assumeIsolated { if self?.phase == .showing { self?.leave(.cap) } }
        }
    }

    private func leave(_ reason: SplashDismissReason) {
        guard phase == .showing, let ctx = current else { return }
        phase = .leaving
        timerToken &+= 1
        let dwell = Int64(max(0, Date().timeIntervalSince(ctx.firstDrawAt ?? Date()) * 1000))
        log.i(
            "Splash dismissed (reason=\(reason.rawValue), dwellMs=\(dwell))",
            campaign: ctx.key, stage: .render, reason: TimelineReason.splashDismissed,
            extras: ["reason": reason.rawValue, "dwell_ms": String(dwell)])
        if !ctx.isTest { emit(SplashEvent.Dismissed(dismissReason: reason.rawValue, dwellMs: dwell), ctx, at: Date()) }
        guard #available(iOS 17, *), let window = splashWindow as? SplashWindow else {
            finishLeaving()
            return
        }
        window.fadeOut { [weak self] in self?.finishLeaving() }
    }

    private func finishLeaving() {
        guard phase == .leaving else { return }
        phase = .done
        cleanUp()
        notifyDismissed()
    }

    /// Every window it could draw in went away. It ends with no Dismissed event.
    private func abandon() {
        guard phase == .showing || phase == .leaving else { return }
        log.w("Splash abandoned — its window went away", campaign: current?.key, stage: .render,
              reason: TimelineReason.splashAbandoned)
        phase = .done
        if #available(iOS 17, *) { (splashWindow as? SplashWindow)?.detach() }
        cleanUp()
        notifyDismissed()
    }

    private func cleanUp() {
        timerToken &+= 1
        audio.restore()
        splashWindow = nil
        if let sceneObserver { NotificationCenter.default.removeObserver(sceneObserver) }
        sceneObserver = nil
        current = nil
        onReleased?()
    }

    private func notifyDismissed() {
        if let handler = dismissedHandler { handler() } else { dismissedUnclaimed = true }
    }

    private func watch(_ scene: UIWindowScene) {
        sceneObserver = NotificationCenter.default.addObserver(
            forName: UIScene.didDisconnectNotification, object: scene, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.abandon() }
        }
    }

    // MARK: Analytics

    private struct Buffered {
        let event: EngageAnalyticsEvent
        let context: ShowContext
        let at: Date
    }
    private var buffer: [Buffered] = []
    private static let bufferCap = 4

    private func emit(_ event: EngageAnalyticsEvent, _ ctx: ShowContext, at: Date) {
        buffer.append(Buffered(event: event, context: ctx, at: at))
        if buffer.count > Self.bufferCap { buffer.removeFirst(buffer.count - Self.bufferCap) }
        flushAnalytics()
    }

    /// Sends what is buffered once the SDK has an analytics service. Called when events are
    /// emitted and when `initialize` has built its services.
    func flushAnalytics() {
        guard !buffer.isEmpty, let analytics = SDKInstance.shared.services?.analyticsService else { return }
        let pending = buffer
        buffer = []
        for item in pending {
            analytics.captureSplash(
                item.event, campaignId: item.context.id, campaignKey: item.context.key,
                impressionId: item.context.impressionId, occurredAt: item.at)
        }
    }
}
