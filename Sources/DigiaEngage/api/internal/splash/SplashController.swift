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
    /// The process's splash. Only `SDKInstance.newSplashProcessForTesting` replaces it.
    static var shared = SplashController()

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

    private let clock: () -> Int
    /// The wall clock a cached splash's `endsAt` is read against.
    private let wallClock: () -> Date
    /// Runs a callback on the main actor after a delay in milliseconds. Every timer of the splash goes through it.
    private let startTimer: (Int, @escaping @MainActor () -> Void) -> Void
    /// Fetches one media file, for the selection and for a live test.
    let downloader: @Sendable (String) async throws -> Data
    private let currentUserId: () -> String? = {
        UserDefaultsLocalStorage().scoped("identity").string(forKey: IdentityManager.keyUserId)
    }
    private(set) lazy var store = SplashStore(
        storage: UserDefaultsLocalStorage().scoped("splash"),
        root: SplashStore.defaultRoot
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("digia-engage-splash"))
    /// False stands in for an iOS below 17, which a newer simulator cannot be. Only a test passes false.
    private let osSupported: Bool
    /// Test only: holds back the splash's first draw. It is handed the call that delivers the draw, and makes it
    /// when it likes, or never (a window that never gets a frame).
    private let firstDrawGate: ((@escaping @MainActor () -> Void) -> Void)?
    /// Test only: the call that delivers the first draw of the show, kept so a test can deliver one a second time.
    private var deliverFirstDraw: (@MainActor () -> Void)?
    /// Test only: one more media widget joins the launch splash's ready gate. It is handed the call that registers
    /// the widget with the gate and the call that reports it ready, and makes each when it likes, or never. Used
    /// once, by the first show.
    private var heldMedia: ((_ register: @escaping @MainActor () -> Void, _ ready: @escaping @MainActor () -> Void) -> Void)?

    /// Each argument is one dependency; the defaults are the production ones. A test passes its own through
    /// `SDKInstance.newSplashProcessForTesting`.
    init(
        nowMs: @escaping () -> Int = MonotonicClock.nowMs,
        now: @escaping () -> Date = Date.init,
        timer: @escaping (Int, @escaping @MainActor () -> Void) -> Void = SplashController.afterDelayOnMainQueue,
        download: @escaping @Sendable (String) async throws -> Data = SplashDownloader.download,
        store: SplashStore? = nil,
        osSupported: Bool = true,
        firstDrawGate: ((@escaping @MainActor () -> Void) -> Void)? = nil,
        heldMedia: ((_ register: @escaping @MainActor () -> Void, _ ready: @escaping @MainActor () -> Void) -> Void)? = nil
    ) {
        self.clock = nowMs
        self.wallClock = now
        self.startTimer = timer
        self.downloader = download
        self.osSupported = osSupported
        self.firstDrawGate = firstDrawGate
        self.heldMedia = heldMedia
        if let store { self.store = store }
    }

    nonisolated static func afterDelayOnMainQueue(_ ms: Int, _ run: @escaping @MainActor () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(ms)) { MainActor.assumeIsolated(run) }
    }

    // MARK: State

    private(set) var phase: Phase = .idle
    private var cachePresentAtArm: Bool?
    /// The process started in the background. Nothing is held until the first foreground decides.
    private var launchDeferred = false
    private var timeline: SplashTimeline?
    private var current: ShowContext?
    private var splashWindow: AnyObject?  // SplashWindow, held untyped so this class needs no availability mark
    private let audio = SplashAudioSession()
    private var timerToken = 0
    private var gate = SplashReadyGate()
    private var reporter: SplashGateReporter?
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

    /// The launch decided to show: the SDK holds its campaigns again, after a deferred launch let them through.
    var onHeld: (() -> Void)?

    private struct ShowContext {
        let impressionId: String
        let isTest: Bool
        let hasVideo: Bool
        let entry: SplashEntry
        /// A live test shown on the foreground screen. It is not the launch's splash: it fires no
        /// `onDismissed`, releases nothing and does not count as the splash showing.
        let immediateTest: Bool

        var id: String { entry.id }
        var key: String { entry.campaignKey }
    }

    /// The first draw on the show's clock, nil before it.
    private var firstDrawClockMs: Int? { timeline?.drawnAt }

    // MARK: Hook side

    func arm() {
        guard phase == .idle else { return }
        phase = .armed
    }

    /// A background launch: nothing is held until the app comes to the foreground and the decision is made.
    /// Whatever was held so far is let through.
    func deferLaunch() {
        guard phase == .armed, !launchDeferred else { return }
        launchDeferred = true
        onReleased?()
    }

    /// True from the moment the launch decision says show, or while the hook waits and a cache is
    /// there, until the window is gone. False when the decision turns out to be no, and while a
    /// background launch waits for the foreground.
    var isSplashShowing: Bool {
        switch phase {
        case .idle, .done: return false
        case .showing, .leaving: return !(current?.immediateTest ?? false)
        case .armed:
            if launchDeferred { return false }
            if cachePresentAtArm == nil {
                cachePresentAtArm = store.entry(.test) != nil
                    || store.entry(.chosen).map { !store.isExpired($0, now: wallClock()) } ?? false
            }
            return cachePresentAtArm ?? false
        }
    }

    /// The campaign key of the splash on screen, nil when there is none.
    var shownCampaignKey: String? { current?.key }

    /// The splash's content has faded in: its ready gate opened.
    var contentRevealed: Bool { timeline?.revealedAt != nil }

    /// The splash's window has had its first frame.
    var hasDrawn: Bool { firstDrawClockMs != nil }

    /// Test only: the splash's first-draw signal arrives again, as when its view moves to another window.
    func redrawForTesting() { deliverFirstDraw?() }

    /// The first trigger of the process: read the cache and show, or log why not. Never throws.
    func launch(scene: UIWindowScene?) {
        guard phase == .armed else { return }
        launchDeferred = false
        guard osSupported, #available(iOS 17, *) else {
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
        // The splash is portrait only. An app that cannot be portrait is not forced there: no splash, and the
        // cache stays, as for every skip the launch's environment causes.
        if SplashOrientation.landscapeOnly(scene: scene) {
            skip("landscape_only")
            return
        }
        if slot == .test {
            // Consumed when the show starts, so a crash cannot loop it.
            store.dropPointer(.test)
        } else if store.isExpired(loaded.entry, now: wallClock()) {
            store.dropPointer(.chosen)
            skip("expired")
            return
        } else if loaded.entry.audienceGated && loaded.entry.ownerUserId != currentUserId() {
            skip("owner_mismatch")
            return
        }
        guard let config = parse(loaded) else {
            store.dropPointer(slot)
            logCleared("invalid")
            // A test slot that cannot be read falls back to the chosen splash. Its pointer is gone, so this
            // runs once.
            if slot == .test {
                launch(scene: scene)
                return
            }
            skip("no_cache")
            return
        }
        onHeld?()
        present(loaded: loaded, config: config, scene: scene, isTest: slot == .test, startedAt: started)
    }

    func logCleared(_ why: String, stage: TimelineStage = .parse) {
        log.i("Splash cleared (why=\(why))", stage: stage, reason: TimelineReason.splashCleared, extras: ["why": why])
    }

    @available(iOS 17, *)
    private func present(
        loaded: SplashLoaded, config: SplashConfig, scene: UIWindowScene?, isTest: Bool, immediate: Bool = false,
        startedAt: Int
    ) {
        applyRenderSettings(loaded.entry)
        var timeline = SplashTimeline(durationMs: config.durationMs)
        // The loading handle belongs to the launch: a live test shows for its duration only.
        if !immediate {
            if loadingBegun { timeline.beginLoading(maxWaitSeconds: lowestMaxWait) }
            if loadingFinished { timeline.finish(at: clock()) }
        }
        self.timeline = timeline
        let hasVideo = SplashMedia.containsVideo(in: loaded.campaign)
        current = ShowContext(
            impressionId: UUID().uuidString, isTest: isTest, hasVideo: hasVideo, entry: loaded.entry,
            immediateTest: immediate)
        if hasVideo { audio.activateAmbient() }
        let window = SplashWindow()
        splashWindow = window
        gate = SplashReadyGate()
        let reporter = SplashGateReporter()
        reporter.onRegister = { [weak self] id in self?.gate.register(id) }
        reporter.onReady = { [weak self] id in
            self?.gate.markReady(id)
            self?.evaluateReveal()
        }
        self.reporter = reporter
        if let heldMedia {
            self.heldMedia = nil
            let widgetId = "held-media"
            let impressionId = current?.impressionId
            heldMedia({ [weak self] in
                guard let self, self.current?.impressionId == impressionId else { return }
                self.gate.register(widgetId)
            }, { [weak self] in
                guard let self, self.current?.impressionId == impressionId else { return }
                self.gate.markReady(widgetId)
                self.evaluateReveal()
            })
        }
        let drawn: @MainActor () -> Void = { [weak self] in
            guard let self else { return }
            self.firstDraw(sinceWindowMs: self.clock() - startedAt)
        }
        deliverFirstDraw = drawn
        phase = .showing
        window.present(config: config, campaignKey: loaded.entry.campaignKey, gate: reporter, scene: scene) { [weak self] in
            guard let self else { return }
            if let firstDrawGate = self.firstDrawGate { firstDrawGate(drawn) } else { drawn() }
        }
        if let scene { watch(scene) }
        scheduleFailsafe()
    }

    /// Only when nothing is armed, showing or leaving: a test must never take over the launch's splash.
    var canShowTest: Bool { phase == .done || phase == .idle }

    /// Shows a live test now. The test slot stays, so the next cold start shows it once more.
    func showTest(loaded: SplashLoaded, config: SplashConfig, scene: UIWindowScene?) {
        guard #available(iOS 17, *), canShowTest else { return }
        present(loaded: loaded, config: config, scene: scene, isTest: true, immediate: true, startedAt: clock())
    }

    private func firstDraw(sinceWindowMs: Int) {
        guard phase == .showing, current != nil else { return }
        if let ack = liveTestShown {
            liveTestShown = nil
            ack()
        }
        timeline?.firstDraw(at: clock())
        log.i(
            "Splash shown (id=\(current?.id ?? ""), windowToFirstFrameMs=\(sinceWindowMs))",
            campaign: current?.key, stage: .render, reason: TimelineReason.splashShown, presentationId: current?.impressionId,
            extras: [
                "window_to_first_frame_ms": String(sinceWindowMs),
                "duration_ms": String(timeline?.durationMs ?? 0),
            ])
        if let ctx = current, !ctx.isTest { emit(SplashEvent.Viewed(), ctx, at: wallClock()) }
        gate.markDrawn()
        evaluateReveal()
        scheduleGateCap()
        schedule()
    }

    /// Fades the content in once the gate says so. `duration` counts from here; `maxWait` still counts from the first draw.
    private func evaluateReveal() {
        guard phase == .showing, let ctx = current, let drawn = firstDrawClockMs,
            timeline?.revealedAt == nil else { return }
        let now = clock()
        guard let reason = gate.revealReason(drawnAt: drawn, now: now) else { return }
        timeline?.reveal(at: now)
        let waitMs = now - drawn
        log.i(
            "Splash content shown (reason=\(reason.rawValue), waitMs=\(waitMs))",
            campaign: ctx.key, stage: .render, reason: TimelineReason.splashContentShown, presentationId: ctx.impressionId,
            extras: ["reason": reason.rawValue, "waitMs": String(waitMs)])
        reporter?.reveal()
        schedule()
    }

    /// Looks again at the gate cap. The timer can fire a hair early, so it re-arms until the reveal happens.
    private func scheduleGateCap() {
        guard phase == .showing, timeline?.revealedAt == nil, let drawn = firstDrawClockMs else { return }
        let impression = current?.impressionId
        let delay = max(1, drawn + SplashReadyGate.capMs - clock())
        startTimer(delay) { [weak self] in
            guard let self, self.current?.impressionId == impression else { return }
            self.evaluateReveal()
            self.scheduleGateCap()
        }
    }

    func parse(_ loaded: SplashLoaded) -> SplashConfig? {
        let catalog: DesignTokenCatalog
        do { catalog = try loaded.designTokens.map(DesignTokenCatalog.fromJson) ?? .empty } catch { catalog = .empty }
        return (try? CampaignModel.fromJson(loaded.campaign, designTokens: catalog, devicePlatform: "ios"))?.splashConfig
    }

    /// Set by `SDKInstance.initialize` once it holds a config. Until then nothing here touches
    /// `SDKInstance.shared`: building it on the cold-start main thread would delay frame 1.
    var sdkConfigured = false

    /// The host's `DigiaConfig` does not exist yet at launch, so the theme mode and font travel with the entry.
    private func applyRenderSettings(_ entry: SplashEntry) {
        guard !sdkConfigured else { return }
        CampaignCanvasTheme.shared.update(entry.themeMode.flatMap(DigiaThemeMode.init(rawValue:)) ?? .auto)
        DigiaFont.current = DigiaFont(fontFamily: entry.fontFamily)
    }

    /// `consumingTestSlot`: a skip that never reads the cache (`late_init`) still uses up the live-test slot,
    /// as a shown test does, so the next launch shows the chosen splash.
    func skip(_ why: String, consumingTestSlot: Bool = false) {
        log.i("Splash skipped (why=\(why))", stage: .render, reason: TimelineReason.splashSkipped, extras: ["why": why])
        if consumingTestSlot { store.dropPointer(.test) }
        phase = .done
        sweepStore(shown: nil)
        onReleased?()
        // The splash phase is over for this launch: onDismissed runs now, or for the handler set later.
        notifyDismissed()
    }

    // MARK: Handle side

    func beginAppLoading(maxWait: TimeInterval) -> AppLoading {
        if phase == .done {
            return AppLoading(controller: nil)
        }
        let clamped = maxWait.isFinite ? min(max(maxWait, 0), 10) : 10
        lowestMaxWait = min(lowestMaxWait, clamped)
        if !loadingFinished { loadingBegun = true }
        timeline?.beginLoading(maxWaitSeconds: clamped)
        schedule()
        return AppLoading(controller: self)
    }

    func finishLoading() {
        guard !loadingFinished else { return }
        loadingFinished = true
        timeline?.finish(at: clock())
        evaluate()
        schedule()
    }

    /// One handler. Replaces the previous one; nil clears it. A splash that left while none was set
    /// calls the first handler set afterwards, once, on the next main-queue turn: never inside the
    /// host's own call, as on Android and Flutter. That handler runs even if replaced before then.
    func setOnDismissed(_ handler: (@MainActor @Sendable () -> Void)?) {
        dismissedHandler = handler
        if let handler, dismissedUnclaimed {
            dismissedUnclaimed = false
            SplashController.onNextMainTurn(handler)
        }
    }

    /// Runs host code after the current main-queue work, never inside the caller.
    nonisolated static func onNextMainTurn(_ run: @escaping @MainActor @Sendable () -> Void) {
        DispatchQueue.main.async { MainActor.assumeIsolated(run) }
    }

    // MARK: Timing

    private func schedule() {
        guard phase == .showing, let deadline = timeline?.nextDeadline else { return }
        timerToken &+= 1
        let token = timerToken
        let delay = max(0, deadline - clock())
        startTimer(delay) { [weak self] in
            guard let self, self.timerToken == token else { return }
            self.evaluate()
            self.schedule()
        }
    }

    private func evaluate() {
        guard phase == .showing, let reason = timeline?.leaveReason(at: clock()) else { return }
        leave(reason)
    }

    /// Counted from the moment the window is made: a splash that has not drawn by the wait ceiling plus
    /// 2 s ends with `splash_abandoned why=no_draw`. One that drew, even late, leaves by its own timers.
    private func scheduleFailsafe() {
        guard let duration = timeline?.durationMs else { return }
        let ms = max(duration, SplashTimeline.maxWaitCeilingMs) + 2000
        let impression = current?.impressionId
        startTimer(ms) { [weak self] in
            guard let self, self.phase == .showing, self.current?.impressionId == impression,
                  self.firstDrawClockMs == nil else { return }
            self.abandon(why: "no_draw")
        }
    }

    private func leave(_ reason: SplashDismissReason) {
        guard phase == .showing, let ctx = current else { return }
        phase = .leaving
        timerToken &+= 1
        let dwell = Int64(max(0, clock() - (firstDrawClockMs ?? clock())))
        log.i(
            "Splash dismissed (reason=\(reason.rawValue), dwellMs=\(dwell))",
            campaign: ctx.key, stage: .render, reason: TimelineReason.splashDismissed, presentationId: ctx.impressionId,
            extras: ["reason": reason.rawValue, "dwell_ms": String(dwell)])
        if !ctx.isTest { emit(SplashEvent.Dismissed(dismissReason: reason.rawValue, dwellMs: dwell), ctx, at: wallClock()) }
        guard #available(iOS 17, *), let window = splashWindow as? SplashWindow else {
            finishLeaving()
            return
        }
        window.fadeOut { [weak self] in self?.finishLeaving() }
    }

    private func finishLeaving() {
        guard phase == .leaving else { return }
        end(immediate: current?.immediateTest ?? false)
    }

    /// Every window it could draw in went away. It ends with no Dismissed event.
    private func abandon(why: String) {
        guard phase == .showing || phase == .leaving else { return }
        log.w("Splash abandoned (why=\(why))", campaign: current?.key, stage: .render,
              reason: TimelineReason.splashAbandoned, presentationId: current?.impressionId, extras: ["why": why])
        let immediate = current?.immediateTest ?? false
        phase = .done
        if #available(iOS 17, *) { (splashWindow as? SplashWindow)?.detach() }
        end(immediate: immediate)
    }

    private func end(immediate: Bool) {
        phase = .done
        cleanUp(immediate: immediate)
        if !immediate { notifyDismissed() }
    }

    private var swept = false
    /// Tracks the sweep that runs off the main thread, so a test can wait for it.
    private let sweeps = DispatchGroup()

    /// A retention sweep is still running. For tests: they wait for it before reading the cache folder.
    var isSweeping: Bool { sweeps.wait(timeout: .now()) == .timedOut }

    /// The retention sweep, once per launch, off the main thread, after the splash phase.
    private func sweepStore(shown: SplashEntry?) {
        guard !swept else { return }
        swept = true
        let store = store
        DispatchQueue.global(qos: .utility).async(group: sweeps) { store.sweep(shown: shown) }
    }

    private func cleanUp(immediate: Bool) {
        timerToken &+= 1
        audio.restore()
        if !immediate { sweepStore(shown: current?.entry) }
        splashWindow = nil
        reporter = nil
        if let sceneObserver { NotificationCenter.default.removeObserver(sceneObserver) }
        sceneObserver = nil
        current = nil
        if !immediate { onReleased?() }
    }

    /// A test ends the process: the window comes down and every timer stops, with no event, no release and no handler call.
    func endForTesting() {
        if #available(iOS 17, *) { (splashWindow as? SplashWindow)?.detach() }
        cleanUp(immediate: true)
        phase = .done
    }

    private func notifyDismissed() {
        if let handler = dismissedHandler { handler() } else { dismissedUnclaimed = true }
    }

    private func watch(_ scene: UIWindowScene) {
        sceneObserver = NotificationCenter.default.addObserver(
            forName: UIScene.didDisconnectNotification, object: scene, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.abandon(why: "hosts_gone") }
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
        guard !buffer.isEmpty, sdkConfigured, let analytics = SDKInstance.shared.services?.analyticsService else { return }
        let pending = buffer
        buffer = []
        for item in pending {
            analytics.captureSplash(
                item.event, campaignId: item.context.id, campaignKey: item.context.key,
                impressionId: item.context.impressionId, occurredAt: item.at)
        }
    }
}
