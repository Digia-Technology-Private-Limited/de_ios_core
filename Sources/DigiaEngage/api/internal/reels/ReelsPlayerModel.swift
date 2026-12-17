import Combine
import Foundation
import SwiftUI
internal import DigiaVideoEngine

/// What the pages read besides the session: which pages may mount a player, the page the heavy-content window
/// follows, and whether anything covers the player.
@MainActor
final class ReelsPlayerState: ObservableObject {
    /// The pages the plan holds a player for (published after the driver's update).
    @Published fileprivate(set) var mounted: Set<Int> = []
    /// The page on screen for the heavy-content window: the settled page at rest, the page nearest the viewport
    /// centre while the pager moves, so a fling loads the posters it brings in and releases those left behind.
    @Published fileprivate(set) var anchor: Int
    @Published fileprivate(set) var playbackAllowed = true
    /// The device's safe area, measured by the player above the pager and handed to every page.
    @Published fileprivate(set) var safeInsets = EdgeInsets()
    /// Each page's first-frame state, reported by the page and read at every settle (not remembered from an event
    /// that fired while the page was a neighbour), or the plan keeps waiting on a frame that already drew.
    fileprivate(set) var firstFrames: Set<Int> = []
    /// The settled page, once it has drawn its first frame in this open and until the pager leaves it: a remount of it
    /// (a `.fullScreen` cover takes the story layer's view out of the window, a slot leaves it) re-borrows with no start,
    /// so the reel plays on from its playhead instead of restarting at 0 (the story viewer's rule, `StoryViewer.startMs(for:)`).
    fileprivate(set) var started: Set<Int> = []

    init(anchor: Int) { self.anchor = anchor }
}

/// The reels player's state and wiring (reels plan I5): the session, the pages' state and the download plan, so the
/// pager and the pages stay views. One model per player open.
@MainActor
final class ReelsPlayerModel: ObservableObject {
    let reels: [Reel]
    let session: ReelsSession
    let state: ReelsPlayerState
    /// The campaign's `player.showSeekBar`.
    let showSeekBar: Bool
    /// The `inSlot` player (D16): a slot, not a screen. Its tap toggles the sound and its plan runs only while it is active.
    let embedded: Bool
    private var embeddedStarted = true
    private var embeddedTap: () -> Bool = { false }
    private let lowClass: Bool
    private var plan: ReelsPlan?
    private var lastDriven: DriveKey?
    private let host: ReelsPlayerHost
    /// The reel whose player a rail tile handed over (P11): its page mounts in the first frame
    /// instead of waiting for the plan, and reports when it has joined the player. Nil for every other open.
    private let handedOver: Int?
    private var handoverReported = false
    /// The settled page's last reported position, for the `inSlot` player's remount (``ReelsPageInput/resumeAtMs``). Dropped
    /// when the settled page changes, so it is always the settled reel's own.
    private var playhead: Int64?
    private var closed = false
    private var variables: VariableContext?
    private var campaignKey: String?
    /// What the accumulators hear (I9), nil for a player with no entry (the pager's tests).
    private let observer: ReelsPlayerObserver?
    /// Milliseconds on a monotonic clock: `first_frame_ms` is measured with it from the open of the player.
    private let clock: () -> Int64
    private let openedAtMs: Int64
    /// When an `inSlot` player first became active: its `first_frame_ms` is measured from here, not from its composition (D16).
    private var activeSinceMs: Int64?
    private var muteWatch: AnyCancellable?
    /// The 1 s view rule of the settled reel's first frame (D8): runs while the frame is on screen and the player may play, and
    /// starts over when either stops. `viewPage` is the reel it was started for; a finished task stays so it is not started again.
    private var viewTask: Task<Void, Never>?
    private var viewPage: Int?

    /// How long a first frame must stay on screen for `Step Viewed` (D8). Tests shorten it.
    nonisolated(unsafe) static var viewAfterNanoseconds: UInt64 = reelsViewAfterMs * 1_000_000

    private struct DriveKey: Equatable {
        let settled: Int
        let firstFrameShown: Bool
        let gaveUp: Bool
    }

    init(
        reels: [Reel], startIndex: Int, config: ReelsPlayerConfig, lowClass: Bool = ReelsWindow.isLowClass,
        host: ReelsPlayerHost = ReelsPlayerHost(), handedOverIndex: Int? = nil, embedded: Bool = false,
        clock: @escaping () -> Int64 = reelsUptimeMs
    ) {
        self.embedded = embedded
        self.reels = reels
        self.lowClass = lowClass
        self.host = host
        self.clock = clock
        observer = host.observer
        openedAtMs = host.openedAtMs ?? clock()
        showSeekBar = config.showSeekBar
        session = ReelsSession(count: reels.count, startIndex: startIndex, config: config)
        state = ReelsPlayerState(anchor: session.index)
        // Only the page the open starts at can be a handover; it is mounted from the start, so it takes the held player
        // before the tile lets go (and the plan then names it like any settled page).
        let settled = session.index
        let handedOver = handedOverIndex.flatMap { $0 == settled && reels.indices.contains($0) ? $0 : nil }
        self.handedOver = handedOver
        if let handedOver { state.mounted = [handedOver] }
        // The sound the person chooses reaches the accumulators (the mute at the end of each visit).
        muteWatch = session.$muted.sink { [observer] muted in observer?.onMuted(muted) }
    }

    /// The player appeared (an `inSlot` player's composition included, even below the fold): the visit of the settled reel
    /// begins, and the entry hears the player is on screen. Idempotent for the accumulator, which ignores a visit it is in.
    func playerAppeared() {
        host.onPlayerAppeared()
        observer?.onVisit(session.index)
    }

    /// The player left the screen: the entry's numbers stop (an `inSlot` player's visit ends with its composition).
    func playerDisappeared() {
        cancelViewTimer()
        host.onPlayerDisappeared()
    }

    /// An `inSlot` player became active (it plays now): the first time starts its `first_frame_ms` clock.
    func markActive() {
        if activeSinceMs == nil { activeSinceMs = clock() }
    }

    /// Starts the plan for the settled reel. Called when the player appears.
    func start(services: MediaServices, namespace: String?, slow: any SlowNetworkSource) {
        guard plan == nil, !reels.isEmpty else { return }
        plan = ReelsPlan(
            reels: reels, namespace: namespace, services: services, slow: slow, lowClass: lowClass,
            published: state.mounted,
            publish: { [weak self] pages in self?.state.mounted = pages })
        lastDriven = nil
        drive()
    }

    /// The slot's side of its player (D16): whether it has started (false on a metered link until the first tap) and what the
    /// slot does besides the sound on a tap (it takes the slot turn and starts).
    func setEmbedded(started: Bool, tap: @escaping () -> Bool) {
        embeddedStarted = started
        embeddedTap = tap
    }

    /// A tap on the slot: the first one on a metered link starts the reel with sound; one on a slot that is playing toggles the
    /// sound; one on a visible slot that does not hold the turn only asks for it (the sound stays as it was). An image has no
    /// sound (D17): a tap on it starts it or takes the turn as above and otherwise does nothing; the mute stays for the next video.
    func slotTap() {
        let started = embeddedStarted
        let wasPlaying = embeddedTap()
        guard !(reels.indices.contains(session.index) && reels[session.index].isImage) else { return }
        if !started {
            session.chooseMuted(false)
        } else if wasPlaying {
            session.chooseMuted(!session.muted)
        }
    }

    /// The slot went idle (scrolled below half, covered, another slot has the turn): every player is given back and its
    /// pages show their posters. The settled reel resumes where it was when the slot plays again (``ReelsPlayerState/started``).
    func releasePlayers() {
        stop()
        if !state.mounted.isEmpty { state.mounted = [] }
    }

    /// What an action needs that the view reads from its environment.
    func setContext(variables: VariableContext?, campaignKey: String?) {
        self.variables = variables
        self.campaignKey = campaignKey
    }

    /// Ends the player, once: a back, a close, `Action.dismiss` and an overlay's dismiss may all arrive for one open.
    func close(_ reason: DismissReason) {
        // A slot has no player to close: its overlay's `Action.dismiss` does nothing (D16).
        guard !closed, !embedded else { return }
        closed = true
        cancelViewTimer()
        host.onDismiss(reason)
    }

    /// One path for every overlay and chrome tap: the hook sees the click, then the actions run with the player's own
    /// dismiss, next and previous (`openUrl`, share and the rest leave the player open, PRD §5).
    func runPageAction(_ page: Int, _ request: CampaignCanvasActionRequest, fromChrome: Bool) {
        host.onAction(page, request)
        let executor = LocalActionExecutor(
            // An overlay button that closes the player is a call to action taken; the chrome's own close is a close.
            dismiss: { [weak self] in self?.close(fromChrome ? .userClose : .ctaAction) },
            next: { [weak self] in
                guard let self else { return }
                session.requestMove(session.index + 1)
            },
            previous: { [weak self] in
                guard let self else { return }
                session.requestMove(session.index - 1)
            })
        host.runActions(request.actions, executor, variables, campaignKey)
    }

    /// The seam the player's pages are built from.
    var pageEnv: ReelsPageEnv {
        ReelsPageEnv(
            showSeekBar: showSeekBar,
            onAction: { [weak self] page, request in self?.runPageAction(page, request, fromChrome: false) },
            embedded: embedded, onTap: { [weak self] in self?.slotTap() })
    }

    /// Gives every hold back (the player closed).
    func stop() {
        plan?.cancel()
        plan = nil
    }

    func setPlaybackAllowed(_ allowed: Bool) {
        if state.playbackAllowed != allowed {
            state.playbackAllowed = allowed
            refreshViewTimer()
        }
    }

    func setSafeInsets(_ insets: EdgeInsets) {
        if state.safeInsets != insets { state.safeInsets = insets }
    }

    /// The page nearest the middle of the viewport changed (the pager is moving, or has landed).
    func setAnchor(_ page: Int) {
        if state.anchor != page { state.anchor = page }
    }

    /// The pager came to rest on `page`: the session follows, and the plan with it.
    func pagerSettled(_ page: Int) {
        let changed = session.settle(page)
        setAnchor(session.index)
        if changed {
            observer?.onVisit(session.index)
            // The reel that is left goes back to its start the next time it is moved to.
            state.started.removeAll()
            playhead = nil
            // A page swiped to that already drew its first frame while parked will not fire it again: it resumes on a remount.
            if state.firstFrames.contains(session.index) { state.started.insert(session.index) }
            drive()
            refreshViewTimer()
        }
    }

    // MARK: The 1 s view rule

    /// Runs the 1 s of `Step Viewed` for the settled reel while its first frame is on screen and the player may play (an idle
    /// slot, the background and a cover stop it, and it starts over when they end), and stops it otherwise. A reel that already
    /// ran it for this stretch is left alone.
    private func refreshViewTimer() {
        guard let observer else { return }
        let page = session.index
        guard !closed, state.playbackAllowed, state.firstFrames.contains(page) else {
            cancelViewTimer()
            return
        }
        guard viewPage != page || viewTask == nil else { return }
        viewTask?.cancel()
        viewPage = page
        let delay = Self.viewAfterNanoseconds
        viewTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            guard !Task.isCancelled, let self, self.viewPage == page else { return }
            observer.onViewed(page)
        }
    }

    private func cancelViewTimer() {
        viewTask?.cancel()
        viewTask = nil
        viewPage = nil
    }

    /// The network class changed since the plan was driven: drive it again.
    func replanIfNetworkChanged() {
        if plan?.networkChanged == true { drive(force: true) }
    }

    private func drive(force: Bool = false) {
        guard let plan else { return }
        let settled = session.index
        let firstFrameShown = state.firstFrames.contains(settled)
        let failed = session.failedAt(settled)
        // The key of "first frame or gave up": the plan runs again only when the settled page, its first-frame
        // state or its failure changes (or the network class did).
        let key = DriveKey(settled: settled, firstFrameShown: firstFrameShown, gaveUp: failed)
        guard force || key != lastDriven else { return }
        lastDriven = key
        plan.drive(settled: settled, firstFrameShown: firstFrameShown, showingFailed: failed)
    }

    /// What the page at `page` reports into the session and the plan.
    func callbacks(for page: Int) -> ReelsPageCallbacks {
        ReelsPageCallbacks(
            onFirstFrame: { [weak self] shown in
                guard let self else { return }
                if shown {
                    state.firstFrames.insert(page)
                    if page == session.index { state.started.insert(page) }
                    session.reelRecovered(page)
                    observer?.onFirstFrame(page, uptimeMs: clock() - (activeSinceMs ?? openedAtMs))
                } else {
                    state.firstFrames.remove(page)
                    observer?.onFrameLost(page)
                }
                if page == session.index {
                    drive()
                    refreshViewTimer()
                }
            },
            onEnded: { [weak self] in self?.session.reelEnded(page) },
            onFailed: { [weak self] kind in
                guard let self else { return }
                session.reelFailed(page)
                observer?.onFailed(page, kind: kind)
                if page == session.index { drive() }
            },
            onMutedByOther: { [weak self] in self?.session.mutedByOther(page) },
            onProgress: { [weak self] position, duration in
                guard let self else { return }
                if embedded, page == session.index { playhead = position }
                host.onProgress(page, position, duration)
                observer?.onProgress(page, positionMs: position, durationMs: duration)
            },
            onHandedOverJoined: { [weak self] in self?.handoverJoined() },
            onPlayingChanged: { [weak self] playing in self?.observer?.onPlayingChanged(page, playing: playing) },
            onStall: { [weak self] stalled in self?.observer?.onStall(page, stalled: stalled) },
            onSeek: { [weak self] in self?.observer?.onSeek(page) })
    }

    /// The handed-over page joined its player: told once to the host (the surface lets the tile's hold go).
    private func handoverJoined() {
        guard handedOver != nil, !handoverReported else { return }
        handoverReported = true
        host.onHandoverJoined()
    }

    /// The input of the page at `page` from the current state.
    func input(for page: Int, namespace: String?) -> ReelsPageInput? {
        guard reels.indices.contains(page) else { return nil }
        let settled = session.index
        let mounts = ReelsWindow.mountsPlayer(page, mounted: state.mounted)
        return ReelsPageInput(
            reel: reels[page], index: page, count: reels.count, mountsPlayer: mounts,
            rank: ReelsWindow.rank(for: page, settled: settled), isSettled: page == settled,
            // Plays only while it is both the settled page and the one on screen: a drag past half a page silences the reel it
            // started on at once (the anchor leaves it), the new page plays once the pager rests, and a drag that springs
            // back never stops it. Watch time (I9) must follow this same input.
            playing: page == settled && page == state.anchor && state.playbackAllowed, muted: session.muted, loop: session.loops(page),
            playerKey: reelsPoolKey(namespace: namespace, index: page),
            releasesHeavy: !mounts && ReelsWindow.releasesHeavyContent(page, anchor: state.anchor),
            safeInsets: state.safeInsets, resumeHandedOver: page == handedOver && !handoverReported && host.handoverHeld(),
            resumesRemount: page == settled && state.started.contains(page),
            resumeAtMs: page == settled && state.started.contains(page) ? playhead : nil,
            slotActive: !embedded || state.playbackAllowed)
    }
}

/// What the player's host (the entry that opened it) gives it (reels plan I6; Android passes the same as parameters of
/// `ReelsPlayer`). Every field has a default, so a player with no host still draws and plays.
struct ReelsPlayerHost {
    /// Why the person closed the player: a back, the SDK's close or a close the chrome places, or an overlay element's dismiss.
    var onDismiss: (DismissReason) -> Void = { _ in }
    /// The page of a handed-over player joined it: the entry's rail tile may let go of its hold (P11).
    var onHandoverJoined: () -> Void = {}
    /// Whether the entry still holds the handed-over player for the page to join. False once the page joined it or the
    /// entry's 2 s fallback gave it up: the page then starts at 0 like any other (N-r2-1).
    var handoverHeld: () -> Bool = { true }
    /// What the entry's accumulators hear (I9): the visits, the frames, the play state, the stalls, the seeks and the mute.
    var observer: ReelsPlayerObserver?
    /// When the open began (`first_frame_ms` is measured from here, also after a size change or a scene change): nil takes the
    /// moment the player is built.
    var openedAtMs: Int64?
    /// The player is on screen (an `inSlot` player's composition) or left it: the entry's showing starts or ends its visit.
    var onPlayerAppeared: () -> Void = {}
    var onPlayerDisappeared: () -> Void = {}
    /// Playhead and length of a page's video (the I9 accumulators).
    var onProgress: (_ page: Int, _ positionMs: Int64, _ durationMs: Int64?) -> Void = { _, _, _ in }
    /// Sees every overlay and chrome click before its actions run (the I9 click hook); `page` is the settled one for the chrome.
    var onAction: (_ page: Int, _ request: CampaignCanvasActionRequest) -> Void = { _, _ in }
    /// Runs the actions of a click. The default is the SDK's action flow; a test passes its own.
    var runActions: @MainActor (
        _ actions: [EngageAction], _ executor: LocalActionExecutor, _ variables: VariableContext?, _ campaignKey: String?
    ) -> Void = { actions, executor, variables, campaignKey in
        Task { @MainActor in
            await SDKInstance.shared.executeActionFlow(
                actions, variables: variables, campaignKey: campaignKey, localActionExecutor: executor)
        }
    }
}

/// Milliseconds on the monotonic clock `first_frame_ms` and the visit's watch time are measured with.
func reelsUptimeMs() -> Int64 { Int64(ProcessInfo.processInfo.systemUptime * 1000) }
