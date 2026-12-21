import AVFoundation
import Combine
import Foundation
import SwiftUI
internal import DigiaVideoEngine

/// The SDK's one logging style — see ``DigiaLogger``.
private let log = DigiaLogger()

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
    /// Bumped when an audio interruption (a call) ended, while the pages are still held: the settled page claims the person's sound
    /// choice as its own before it plays again (D24 decision c).
    @Published fileprivate(set) var soundResume = 0
    /// Bumped with it at the end of a call only: the settled page also plays as the person's own play. The return from a lock or the
    /// background bumps ``soundResume`` alone: it keeps the engine's own check for other audio.
    @Published fileprivate(set) var soundClaim = 0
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
    /// The campaign's `digia/playButton` (D21).
    let playButton: CampaignCanvasPlayButton
    /// The campaign's `digia/seekBar` (D21); nil: today's bar.
    let seekBar: CampaignCanvasSeekBar?
    /// The `inSlot` player (D16): a slot, not a screen. Its tap pauses and resumes and its plan runs only while it is active.
    let embedded: Bool
    private var embeddedStarted = true
    private var embeddedTap: () -> Bool = { false }
    private let lowClass: Bool
    /// What the host allows (``setPlaybackAllowed(_:)``) and whether an audio interruption holds the pages (``audioInterruptionChanged(_:)``).
    private var hostAllowed = true
    private(set) var audioInterrupted = false
    private var interruption: AudioInterruptionWatch?
    private var resumeTask: Task<Void, Never>?
    private(set) var plan: ReelsPlan?
    private var lastDriven: DriveKey?
    private let host: ReelsPlayerHost
    /// The reel whose player a rail tile handed over (P11): its page mounts in the first frame
    /// instead of waiting for the plan, and reports when it has joined the player. Nil for every other open.
    private let handedOver: Int?
    private var handoverReported = false
    /// The settled page's last reported position, for the `inSlot` player's remount (``ReelsPageInput/resumeAtMs``). Dropped
    /// when the settled page changes, so it is always the settled reel's own.
    private var playhead: Int64?
    /// What an `inSlot` entry keeps across the slot view's own life (D24-r1-03); nil for a full-screen player.
    private let memory: ReelsSlotMemory?
    private var closed = false
    private var variables: VariableContext?
    private var campaignKey: String?
    /// What the accumulators hear (I9), nil for a player with no entry (the pager's tests).
    private let observer: ReelsPlayerObserver?
    private var muteWatch: AnyCancellable?
    /// The hardware volume keys (D24 7): observed while a surface that can unmute is shown.
    private var volumeWatch: AnyObject?
    /// D21 telemetry: one `neighbour_ready_at_swipe` line per swipe the person dragged that changes page (video landings, playback allowed).
    private let readiness: ReelsNeighbourReadyTracker
    /// D23: the pages that play now (what each page reports), the settled page's playhead wrap and what the pager says and shows.
    private var playingPages: Set<Int> = []
    /// The pages whose poster has drawn: a configured poster that has not loaded is no frame for the swipe hint to slide to.
    private var postersDrawn: Set<Int> = []
    private var loopWatch = ReelsLoopWatch()
    private var loopWatchPage: Int?
    private var loopWatchLast: Int64?
    /// The pager's side of the swipe hint: whether it rests and moves for Reduce Motion (read when a loop ends), and how it shows.
    var peekSurface: () -> (atRest: Bool, reduceMotion: Bool) = { (true, false) }
    var showPeek: (ReelsPeek) -> Void = { _ in }
    private let deviceClassName = reelsDeviceClassName(deviceClassFor(physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory))

    private struct DriveKey: Equatable {
        let settled: Int
        let firstFrameShown: Bool
        let gaveUp: Bool
    }

    init(
        reels: [Reel], startIndex: Int, config: ReelsPlayerConfig, lowClass: Bool = ReelsWindow.isLowClass,
        host: ReelsPlayerHost = ReelsPlayerHost(), handedOverIndex: Int? = nil, embedded: Bool = false,
        memory: ReelsSlotMemory? = nil, interruptionCenter: NotificationCenter = .default
    ) {
        self.embedded = embedded
        self.memory = memory
        self.reels = reels
        self.lowClass = lowClass
        self.host = host
        observer = host.observer
        showSeekBar = config.showSeekBar
        playButton = config.playButton
        seekBar = config.seekBar
        session = ReelsSession(count: reels.count, startIndex: memory?.index ?? startIndex, config: config)
        state = ReelsPlayerState(anchor: session.index)
        if let memory {
            session.restore(moved: memory.moved, peeked: memory.peeked)
            // The settled reel remounts like one the slot left idle: it re-borrows and resumes at the playhead the entry kept.
            if let kept = memory.playheadMs, kept > 0, memory.index == session.index {
                playhead = kept
                state.started.insert(session.index)
            }
        }
        readiness = ReelsNeighbourReadyTracker(startPage: session.index)
        // Only the page the open starts at can be a handover; it is mounted from the start, so it takes the held player
        // before the tile lets go (and the plan then names it like any settled page).
        let settled = session.index
        let handedOver = handedOverIndex.flatMap { $0 == settled && reels.indices.contains($0) ? $0 : nil }
        self.handedOver = handedOver
        if let handedOver { state.mounted = [handedOver] }
        // The sound the person chooses reaches the accumulators (the mute at the end of each visit).
        muteWatch = session.$muted.sink { [observer] muted in observer?.onMuted(muted) }
        interruption = AudioInterruptionWatch(
            center: interruptionCenter, onChange: { [weak self] began in self?.audioInterruptionChanged(began) },
            onSuspensionEnd: { [weak self] in self?.suspensionEnded() })
    }

    deinit { resumeTask?.cancel() }

    /// The player appeared (an `inSlot` player's composition included, even below the fold): the visit of the settled reel
    /// begins, and the entry hears the player is on screen. Idempotent for the accumulator, which ignores a visit it is in.
    func playerAppeared() {
        host.onPlayerAppeared()
        // The kept session holds the person's mute, which the entry's own start (an in-slot starts muted) may have overwritten.
        observer?.onMuted(session.muted)
        observer?.onVisit(session.index)
        reportFailedLanding(session.index)
    }

    /// D29: the person landed on `page`; when it is in its final failed state the observer hears it (a reel that failed while it was
    /// a neighbour, or one the session's negative cache already knows).
    private func reportFailedLanding(_ page: Int) {
        if session.failedAt(page) { observer?.onFailedLanded(page) }
    }

    /// The `inSlot` player is active (at least half exposed, uncovered, started, holding the turn): the entry hears it. Idempotent
    /// for the accumulator, which keeps the first activation.
    func slotActivated() {
        host.onSlotActive()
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

    /// A tap on the slot: the first one on a metered link starts the reel with sound (an image has none, D17); one on a visible slot
    /// that does not hold the turn only asks for it; any other pauses or resumes the page (D21), which the answer says (true). The
    /// sound is the slot's mute button's.
    @discardableResult
    func slotTap() -> Bool {
        let started = embeddedStarted
        let wasPlaying = embeddedTap()
        guard started else {
            // An image has no sound (D17): it starts without unmuting.
            if !(reels.indices.contains(session.index) && reels[session.index].isImage) { session.chooseMuted(false) }
            return false
        }
        // A slot that was not playing only asked for the turn; otherwise the page pauses or resumes (D21).
        return wasPlaying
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
            embedded: embedded, onTap: { [weak self] in self?.slotTap() ?? false },
            playButton: playButton, seekBar: seekBar)
    }

    /// Starts hearing the volume keys: the full-screen player while it is shown, the `inSlot` player while it is active (it has the
    /// turn). Idempotent.
    func startVolumeWatch(_ volume: any VolumeObserving) {
        guard volumeWatch == nil else { return }
        volumeWatch = volume.observe { [weak self] old, new in self?.volumeChanged(old: old, new: new) }
        log.d("reels_volume_watch (start, embedded=\(embedded))")
    }

    /// Stops hearing them (the player disappeared, or the slot went idle).
    func stopVolumeWatch() {
        guard volumeWatch != nil else { return }
        volumeWatch = nil
        log.d("reels_volume_watch (stop, embedded=\(embedded))")
    }

    /// The system volume changed (D24 7). Volume UP unmutes a playing, muted reel exactly as the SDK's mute button does (the sticky
    /// session mute flips and the page claims the sound); DOWN, a reel that is not muted, one that is paused by the person, covered,
    /// not the one on screen or has no sound (an image) changes nothing. The volume itself is the system's: only observed here.
    func volumeChanged(old: Float, new: Float) {
        let page = session.index
        let up = new > old
        let isImage = reels.indices.contains(page) && reels[page].isImage
        let playing = playingPages.contains(page)
        let unmute = up && session.muted && playing && !isImage && !closed
        log.d(
            "reels_volume (old=\(old), new=\(new), direction=\(up ? "up" : "down"), page=\(page), muted=\(session.muted), "
                + "playing=\(playing), image=\(isImage), embedded=\(embedded), decision=\(unmute ? "unmute" : "ignore"))")
        if unmute { session.chooseMuted(false) }
    }

    /// Gives every hold back (the player closed).
    func stop() {
        plan?.cancel()
        plan = nil
    }

    func setPlaybackAllowed(_ allowed: Bool) {
        hostAllowed = allowed
        applyPlaybackGate()
    }

    /// The pages may play while the host allows it (nothing covers the layer, the app is in front, the slot has the turn) and no audio
    /// interruption holds them (D24 decision c).
    private func applyPlaybackGate() {
        let allowed = hostAllowed && !audioInterrupted
        if state.playbackAllowed != allowed {
            // D24-2/3: a shade, Control Center or PiP tap shows up here as an allowed -> not allowed -> allowed pair.
            log.d("reels_playback_allowed (before=\(state.playbackAllowed), after=\(allowed), interrupted=\(audioInterrupted), \(Self.audioFacts()))")
            state.playbackAllowed = allowed
        }
    }

    /// A phone call, Siri, an alarm or another app took the audio session (`began`), or gave it back (D24 decision c): every page pauses like
    /// in the background (watch time stops with it) and the session's sound choice is not touched, however the engine reacted to it.
    /// At the end the settled page first claims the person's sound as its own while it is still held (``ReelsPlayerState/soundResume``),
    /// then the pages play on a moment later: the claim is never an "another app's audio" refusal, which would mute the session.
    func audioInterruptionChanged(_ began: Bool) {
        resumeTask?.cancel()
        resumeTask = nil
        log.d("reels_audio_interruption (began=\(began), embedded=\(embedded), sessionMuted=\(session.muted), playbackAllowed=\(state.playbackAllowed))")
        if began {
            audioInterrupted = true
            applyPlaybackGate()
        } else {
            guard audioInterrupted else { return }
            state.soundClaim += 1
            state.soundResume += 1
            resumeTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: Self.interruptionResumeDelayNs)
                guard let self, !Task.isCancelled else { return }
                audioInterrupted = false
                resumeTask = nil
                applyPlaybackGate()
            }
        }
    }

    /// The app came back from a lock or the background: the engine may have muted the playing video's player when the system suspended
    /// the audio session. The session's sound goes back on it before the pages play; nothing else is claimed.
    func suspensionEnded() {
        state.soundResume += 1
    }

    /// How long the pages stay held after an interruption ended, so the settled page's claim lands before the player plays again.
    nonisolated(unsafe) static var interruptionResumeDelayNs: UInt64 = 120_000_000

    /// The facts that tell a shade pull from another app's audio, for the lines that report a mute (D24-2/3).
    private static func audioFacts() -> String {
        let audio = AVAudioSession.sharedInstance()
        return "appState=\(UIApplication.shared.applicationState.rawValue), otherAudio=\(audio.isOtherAudioPlaying), "
            + "silenceSecondary=\(audio.secondaryAudioShouldBeSilencedHint), category=\(audio.category.rawValue)"
    }

    func setSafeInsets(_ insets: EdgeInsets) {
        if state.safeInsets != insets { state.safeInsets = insets }
    }

    /// The page nearest the middle of the viewport changed (the pager is moving, or has landed).
    func setAnchor(_ page: Int) {
        if state.anchor != page { state.anchor = page }
    }

    /// The person's drag began: the clock of the swipe's drag start. A move the player asks for does not start it.
    func pagerMoveStarted() {
        session.noteDragged()
        memory?.moved = true
        readiness.onMoveStart()
    }

    /// The pager came to rest on `page`: the session follows, and the plan with it.
    func pagerSettled(_ page: Int) {
        // First, while the plan still stands as it held the neighbours during the drag (`state.mounted`).
        let record = readiness.onSettle(page: page, deviceClass: deviceClassName) { [self] from in
            reelsNeighbourHold(
                held: state.mounted.contains(page), leftPageHadFirstFrame: state.firstFrames.contains(from),
                slow: plan?.lastPlannedSlow ?? false, lowClass: lowClass, backwards: page < from)
        }
        if let record, state.playbackAllowed, reels.indices.contains(page), !reels[page].isImage, log.isEnabled(.info) {
            log.i(reelsNeighbourReadyLog(record))
        }
        let changed = session.settle(page)
        setAnchor(session.index)
        if changed {
            observer?.onVisit(session.index)
            reportFailedLanding(session.index)
            // The remount rule belongs to the settled page alone. The reel that is left goes back to its start the next time it
            // is moved to (D24-1).
            state.started.removeAll()
            playhead = nil
            memory?.index = session.index
            memory?.playheadMs = nil
            memory?.moved = true
            // A page swiped to that already drew its first frame while parked will not fire it again: it resumes on a remount.
            if state.firstFrames.contains(session.index) { state.started.insert(session.index) }
            drive()
        }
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
                    readiness.onFirstFrame(page)
                    state.firstFrames.insert(page)
                    if page == session.index { state.started.insert(page) }
                    session.reelRecovered(page)
                    observer?.onFirstFrame(page)
                } else {
                    readiness.onFrameLost(page)
                    state.firstFrames.remove(page)
                    observer?.onFrameLost(page)
                    // The player is gone: the playhead of the next one is not the continuation of the last read, so a settled reel
                    // lost in its last tenth and borrowed again is no wrap (and no swipe-hint peek) (D24-r1-06).
                    if loopWatchPage == page {
                        loopWatch.reset()
                        loopWatchLast = nil
                    }
                }
                if page == session.index { drive() }
            },
            onEnded: { [weak self] in
                guard let self else { return }
                session.reelEnded(page)
                // An image under `loop` reaches its duration and stays: its first loop (D23).
                if reels.indices.contains(page), reels[page].isImage { loopEnded(page) }
            },
            onFailed: { [weak self] _ in
                guard let self else { return }
                session.reelFailed(page)
                if page == session.index {
                    observer?.onFailedLanded(page)
                    drive()
                }
            },
            onMutedByOther: { [weak self] in
                guard let self else { return }
                // D24-2: the engine silenced this page (another video took the sound, the claim was refused, another app's audio
                // plays, or an audio interruption began). The session follows only the page on screen.
                let before = session.muted
                // An audio interruption (a call) is not another app's audio: the engine's mute of the playing video is not the person's
                // choice and not the session's (D24 decision c). The pages are held for it and play on with the session's choice.
                if audioInterrupted || interruption?.engineMuteIsTheSystems == true {
                    log.d("reels_muted_by_other (page=\(page), ignored: audio interruption, sessionMuted=\(before))")
                    return
                }
                session.mutedByOther(page)
                log.d(
                    "reels_muted_by_other (page=\(page), onScreen=\(page == session.index), sessionMutedBefore=\(before), "
                        + "sessionMutedAfter=\(session.muted), playbackAllowed=\(state.playbackAllowed), \(Self.audioFacts()))")
            },
            onProgress: { [weak self] position, duration in
                guard let self else { return }
                if embedded, page == session.index {
                    playhead = position
                    memory?.playheadMs = position
                }
                if reels.indices.contains(page), !reels[page].isImage { watchLoop(page, position, duration) }
                host.onProgress(page, position, duration)
                observer?.onProgress(page, positionMs: position, durationMs: duration)
            },
            onHandedOverJoined: { [weak self] in self?.handoverJoined() },
            onPlayingChanged: { [weak self] playing in
                guard let self else { return }
                if playing { playingPages.insert(page) } else { playingPages.remove(page) }
                observer?.onPlayingChanged(page, playing: playing)
            },
            onSeek: { [weak self] in
                guard let self else { return }
                if loopWatchPage == page { loopWatch.seeked() }
                observer?.onSeek(page)
            },
            onPosterDrawn: { [weak self] drawn in
                if drawn { self?.postersDrawn.insert(page) } else { self?.postersDrawn.remove(page) }
            })
    }

    /// A video's playhead was read: a wrap from its end is its loop (D23).
    private func watchLoop(_ page: Int, _ position: Int64, _ duration: Int64?) {
        if loopWatchPage != page {
            loopWatch.reset()
            loopWatchLast = nil
            loopWatchPage = page
        }
        let last = loopWatchLast
        loopWatchLast = position
        if loopWatch.wrapped(positionMs: position, durationMs: duration) {
            // DEBUG: a host sees it with `logLevel: .debug` (``DigiaConfig``): the unified log, subsystem and category of ``DigiaLogger``.
            log.d("reels_loop_wrap (page=\(page), last=\(last.map(String.init) ?? "nil"), position=\(position), length=\(duration.map(String.init) ?? "nil"), embedded=\(embedded))")
            loopEnded(page)
        }
    }

    /// The reel at `page` finished a loop. The swipe hint (D23) is decided here and now: the first loop of the showing, never
    /// queued for a later one. It is not a page change: nothing of the session, the plan or the analytics is touched.
    private func loopEnded(_ page: Int) {
        guard page == session.index, session.loopsAtEnd else {
            log.d("reels_peek (page=\(page), due=false, why=\(page == session.index ? "advance" : "not the settled page"), embedded=\(embedded))")
            return
        }
        let first = session.loopEnded()
        memory?.peeked = true
        let next = page + 1
        let surface = peekSurface()
        let nextFirstFrame = state.firstFrames.contains(next)
        let nextPoster = postersDrawn.contains(next)
        let peek = reelsPeekDue(
            loopsAtEnd: true, hasNext: session.hasNext, nextReady: nextFirstFrame || nextPoster, firstLoop: first,
            moved: session.moved, playing: playingPages.contains(page), atRest: surface.atRest, reduceMotion: surface.reduceMotion)
        log.d(
            "reels_peek (page=\(page), due=\(peek.map { "\($0)" } ?? "false"), embedded=\(embedded), endBehavior=loop, count=\(reels.count), "
                + "firstLoop=\(first), moved=\(session.moved), playing=\(playingPages.contains(page)), appActive=\(state.playbackAllowed), "
                + "atRest=\(surface.atRest), nextReady=\(nextFirstFrame || nextPoster), nextFirstFrame=\(nextFirstFrame), nextPoster=\(nextPoster), "
                + "reduceMotion=\(surface.reduceMotion))")
        guard let peek else { return }
        showPeek(peek)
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
            resumeAtMs: page == settled && state.started.contains(page) ? playhead : nil, soundResume: state.soundResume, soundClaim: state.soundClaim,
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
    /// What the entry's accumulators hear (I9): the visits, the frames, the play state, the seeks and the mute.
    var observer: ReelsPlayerObserver?
    /// The player is on screen (an `inSlot` player's composition). An `inSlot` entry opens its showing's numbers on it. A
    /// disappearance is idle, not the end of the visit: the slot's teardown ends it (``ReelsSlotState``).
    var onPlayerAppeared: () -> Void = {}
    /// The `inSlot` player is active (the `time_to_complete_ms` clock starts with the first one).
    var onSlotActive: () -> Void = {}
    /// Playhead and length of a page's video (also what the observer hears).
    var onProgress: (_ page: Int, _ positionMs: Int64, _ durationMs: Int64?) -> Void = { _, _, _ in }
    /// Sees every overlay and chrome click before its actions run (the entry's click report); `page` is the settled one for the chrome.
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

/// Milliseconds on the monotonic clock the visit's watch time and `time_to_complete_ms` are measured with.
func reelsUptimeMs() -> Int64 { Int64(MonotonicClock.nowMs()) }
