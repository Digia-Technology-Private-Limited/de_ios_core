import AVFoundation
import Foundation
import SwiftUI
import UIKit
internal import DigiaVideoEngine

// The one full-screen story viewer (T8): inline, canvas and floater all open this view. An entry
// point passes only the stories, the start index, its reporter, the rail's handover and its
// chrome; how a page is timed, navigated, held, borrowed and planned is the viewer's alone.
// Mirrors Android `StoryViewer` and `StoryViewerSession`.

/// What the viewer reports. The entry points translate these into their own analytics: the
/// classic story events for inline, canvas interactions for canvas and floater.
@MainActor
protocol StoryViewerReporter {
    func onCompleted(total: Int, timeToCompleteMs: Int64)
    func onDismissed(index: Int)
    /// `engagedMs`: the foreground time the story was open, from its first display to the completion.
    func onCompleted(total: Int, timeToCompleteMs: Int64, engagedMs: Int64)
    /// `watchMs`: the foreground time spent on the page the viewer left on.
    func onDismissed(index: Int, watchMs: Int64)
}

extension StoryViewerReporter {
    func onCompleted(total: Int, timeToCompleteMs: Int64) {}
    func onDismissed(index: Int) {}
    func onCompleted(total: Int, timeToCompleteMs: Int64, engagedMs: Int64) {
        onCompleted(total: total, timeToCompleteMs: timeToCompleteMs)
    }
    func onDismissed(index: Int, watchMs: Int64) { onDismissed(index: index) }
}

// MARK: - Session

/// One opening of the viewer: the current page, one mute state reset to the campaign default on
/// every open, completion (reported once), and where each page's video starts.
@MainActor
final class StoryViewerSession: ObservableObject {
    let stories: [StoryItemConfig]
    let startIndex: Int
    /// The rail's key when a playing card was tapped, else nil.
    let handoffKey: String?
    let restartOnCompleted: Bool
    /// Canvas and floater report `Completed` once per showing and then loop; inline loops without
    /// reporting it, as on `main` (its funnel never counted a loop as a completion).
    let reportsCompletionOnLoop: Bool
    let reporter: StoryViewerReporter
    /// Closes the host (dialog, window, hero); the session reports first.
    let onDismiss: @MainActor () -> Void

    @Published private(set) var currentIndex: Int
    @Published var muted: Bool { didSet { interruption?.cancelPendingMute() } }
    /// Remounts the current page (a replay restarts its video from 0).
    @Published private(set) var replayTick = 0

    private(set) var isCompleted = false
    private let openedAt: TimeInterval
    /// Foreground time (app active, nothing covering the viewer; a hold still counts), on the
    /// monotonic clock: since when it runs, the whole showing's total, and the current page's.
    private var foregroundSince: TimeInterval?
    private var engagedSeconds: TimeInterval = 0
    private var pageSeconds: TimeInterval = 0
    /// Pages left in this session: only those resume their playhead when shown again.
    private var leftIndices: Set<Int> = []
    /// Pages whose video ran to its end: shown again, they start from 0.
    private var endedIndices: Set<Int> = []
    /// The page a replay restarted, until the viewer moves on.
    private var replayedIndex: Int?
    /// The page the person just moved to (swipe, tap, auto-advance): it starts from 0 even when
    /// the pool still holds its player where it was left (OD-22). Cleared once that page is ready,
    /// so a later remount of it (a rotation) still resumes.
    private var arrivedIndex: Int?
    /// A call holds the viewer like the background does: the
    /// page's video pauses, its clock freezes and no foreground time counts, and the viewer's mute is not touched (D24 decision c).
    @Published private(set) var audioInterrupted = false
    /// Bumped when an interruption ended while the viewer is still held: the page's player gets the viewer's sound back before it plays.
    @Published private(set) var soundResume = 0
    private var interruption: AudioInterruptionWatch?
    private var resumeTask: Task<Void, Never>?

    init(
        stories: [StoryItemConfig],
        startIndex: Int,
        handoffKey: String? = nil,
        restartOnCompleted: Bool,
        reportsCompletionOnLoop: Bool,
        startMuted: Bool,
        reporter: StoryViewerReporter,
        now: TimeInterval = StoryPageTimer.clock,
        interruptionCenter: NotificationCenter = .default,
        callActivity: (any CallActivity)? = nil,
        onDismiss: @escaping @MainActor () -> Void
    ) {
        self.stories = stories
        let clamped = min(max(startIndex, 0), max(stories.count - 1, 0))
        self.startIndex = clamped
        self.handoffKey = handoffKey
        self.restartOnCompleted = restartOnCompleted
        self.reportsCompletionOnLoop = reportsCompletionOnLoop
        self.reporter = reporter
        self.onDismiss = onDismiss
        self.openedAt = now
        self.foregroundSince = now
        self.currentIndex = clamped
        self.muted = startMuted
        interruption = AudioInterruptionWatch(
            center: interruptionCenter, calls: callActivity, onChange: { [weak self] began in self?.audioInterruptionChanged(began) },
            onSuspensionEnd: { [weak self] in self?.soundResume += 1 })
        if interruption?.isInterrupted == true { audioInterruptionChanged(true) }
    }

    deinit { resumeTask?.cancel() }

    /// A call started or ended; the page plays on a moment after the end, once ``soundResume`` has put the
    /// viewer's sound back on the player the engine muted.
    func audioInterruptionChanged(_ began: Bool) {
        resumeTask?.cancel()
        resumeTask = nil
        if began {
            audioInterrupted = true
        } else {
            guard audioInterrupted else { return }
            soundResume += 1
            resumeTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: ReelsPlayerModel.interruptionResumeDelayNs)
                guard let self, !Task.isCancelled else { return }
                audioInterrupted = false
                resumeTask = nil
            }
        }
    }

    /// The viewer is in the foreground or not (the app went inactive, or something covers it).
    func setForeground(_ on: Bool, now: TimeInterval = StoryPageTimer.clock) {
        settleForeground(now: now)
        foregroundSince = on ? now : nil
    }

    private func settleForeground(now: TimeInterval) {
        guard let since = foregroundSince else { return }
        let gap = max(0, now - since)
        engagedSeconds += gap
        pageSeconds += gap
        foregroundSince = now
    }

    var currentItem: StoryItemConfig? {
        stories.indices.contains(currentIndex) ? stories[currentIndex] : nil
    }

    /// The key the page at `index` borrows under: the rail's key for the page it handed over,
    /// else the campaign-namespaced story key (the same one the rail uses).
    func pageKey(index: Int, namespace: String?) -> String {
        if index == startIndex, let handoffKey { return handoffKey }
        return storyPoolKey(namespace: namespace, index: index)
    }

    /// Where the page at `index` starts its video: nil resumes the playhead the pool kept (a
    /// remount of a page left mid-play, such as a rotation, N9); 0 for a first showing (also a
    /// rail handover: the story starts from its top), a replay, a page whose video ended, or the
    /// page the person just moved to (OD-22).
    func startMs(for index: Int) -> Int64? {
        let resumes = leftIndices.contains(index) && !endedIndices.contains(index)
            && replayedIndex != index && arrivedIndex != index
        return resumes ? nil : 0
    }

    /// A page's video lost the sound to another Digia video, or was refused it: the viewer shows
    /// itself muted, but only for the page on screen. The next page takes the sound while the one
    /// it replaces is still told, and that loss is not the viewer's.
    func pageMutedByOther(index: Int) {
        // The engine mutes the playing video when the audio session is interrupted: not the viewer's choice (D24 decision c).
        guard index == currentIndex, !audioInterrupted, interruption?.engineMuteIsTheSystems != true else { return }
        muted = true
    }

    func confirmPageMute(index: Int) {
        guard index == currentIndex, !audioInterrupted, !muted else { return }
        interruption?.whenExternalMuteConfirmed { [weak self] in self?.pageMutedByOther(index: index) }
    }

    /// The page at `index` has its media up: a later remount of it may resume again.
    func pageReady(index: Int) {
        if arrivedIndex == index { arrivedIndex = nil }
    }

    func showPage(index: Int) {
        guard !stories.isEmpty else { return }
        let next = min(max(index, 0), stories.count - 1)
        if next == currentIndex {
            // The same page again (a one-page story looping): start it over.
            replayedIndex = next
            replayTick &+= 1
            return
        }
        settleForeground(now: StoryPageTimer.clock)
        pageSeconds = 0
        leftIndices.insert(currentIndex)
        if replayedIndex != next { replayedIndex = nil }
        arrivedIndex = next
        currentIndex = next
    }

    /// The page's time is up, its video ended, or the person tapped on.
    func advance(now: TimeInterval = StoryPageTimer.clock) {
        guard !stories.isEmpty else {
            onDismiss()
            return
        }
        if currentIndex < stories.count - 1 {
            showPage(index: currentIndex + 1)
            return
        }
        if restartOnCompleted, !reportsCompletionOnLoop {
            loopToFirstPage()
            return
        }
        // Reaching the end is the completion: at most once per showing.
        if !isCompleted {
            isCompleted = true
            settleForeground(now: now)
            reporter.onCompleted(
                total: stories.count, timeToCompleteMs: Int64((now - openedAt) * 1_000),
                engagedMs: Int64(engagedSeconds * 1_000))
        }
        if restartOnCompleted { loopToFirstPage() } else { onDismiss() }
    }

    /// The loop's wrap from the last page to the first: page 0 starts from 0, as on `main`, also
    /// when a tap left it mid-play earlier in this session (V8-02).
    private func loopToFirstPage() {
        showPage(index: 0)
        replayedIndex = 0
    }

    /// The video on the current page ran to its end: like `advance`, and showing the page again
    /// starts it from 0, never from its end.
    func videoEnded(now: TimeInterval = StoryPageTimer.clock) {
        endedIndices.insert(currentIndex)
        advance(now: now)
    }

    func goBack() {
        if currentIndex > 0 {
            showPage(index: currentIndex - 1)
        } else {
            // Re-show the first page from its top.
            replayedIndex = currentIndex
            replayTick &+= 1
        }
    }

    /// Whether this showing already reported its dismissal; a close and the teardown that follows
    /// it are one dismissal.
    private var dismissalReported = false

    /// Closing before the end is a dismissal; closing after the completion is not. Reported once.
    func reportDismissalIfOpen(now: TimeInterval = StoryPageTimer.clock) {
        guard !isCompleted, !dismissalReported else { return }
        dismissalReported = true
        settleForeground(now: now)
        reporter.onDismissed(index: currentIndex, watchMs: Int64(pageSeconds * 1_000))
    }

    func dismiss() {
        reportDismissalIfOpen()
        onDismiss()
    }
}

// MARK: - Page time

/// A page's clock: time accrues from the measured gap between ticks on a monotonic clock, never
/// from a count of nominal ticks, so a late tick costs nothing. A stretch that does not run (held,
/// backgrounded) is not counted, and counting resumes from where it stopped.
struct StoryPageTimer: Equatable {
    private(set) var elapsed: TimeInterval = 0
    private var lastTick: TimeInterval?

    mutating func reset(now: TimeInterval? = nil) {
        elapsed = 0
        lastTick = now
    }

    mutating func tick(now: TimeInterval, running: Bool) {
        defer { lastTick = running ? now : nil }
        guard running, let lastTick else { return }
        elapsed += max(0, now - lastTick)
    }

    /// Test seam: how the viewer's 50 ms tick waits, in nanoseconds, on the
    /// YAML driver's fake clock. `nil` (always, in a shipped app) ticks on
    /// Timer.publish with the real clock.
    nonisolated(unsafe) static var tickSleepForTesting: ((UInt64) async throws -> Void)?

    /// Test seam: monotonic uptime in seconds matching `tickSleepForTesting`.
    nonisolated(unsafe) static var uptimeForTesting: (() -> TimeInterval)?

    /// The monotonic clock the viewer reads.
    static var clock: TimeInterval {
        uptimeForTesting?() ?? MonotonicClock.nowSeconds()
    }
}

/// The page time for an image or a failed video: the item's own duration when authored, else the
/// campaign default. Nil (a non-positive time) moves on at once rather than stalling.
func storyPageDurationSeconds(item: StoryItemConfig?, defaultMs: Int) -> TimeInterval? {
    let ms = item?.duration ?? defaultMs
    guard ms > 0 else { return nil }
    return TimeInterval(ms) / 1_000
}

extension AVPlayer {
    /// The player is not getting data: it is buffering, or its item failed (which reads as paused,
    /// and is what a video held through a network drop looks like). A pause on a healthy item,
    /// such as an audio interruption, is not waiting.
    var storyWaitingForData: Bool {
        timeControlStatus == .waitingToPlayAtSpecifiedRate || currentItem?.status == .failed
    }
}

/// One page's timing: an image runs its own time; a video runs on its playhead until it fails,
/// stalls, loses its player or never shows (see `tick`), and then shows its still for the page's
/// own time. Pure, so every rule is tested on a fake clock.
struct StoryPageClock: Equatable {
    /// A video that shows no playhead movement for this long after its first frame, while its
    /// player is playing, is given up on (`main`'s 10 s inline watchdog). A pause the player did
    /// not choose (an audio interruption) is not a stall; buffering is limited by the page's own
    /// time instead (see `tick`). A stall is a transport fault, so it reports no health.
    static let stallLimit: TimeInterval = 10

    /// How long a page whose video failed for good stays up before the story moves on.
    static let brokenVideoTime: TimeInterval = 0.5

    let isVideo: Bool
    /// The page's own time, nil to move on at once.
    let authoredDuration: TimeInterval?
    /// The video failed for good (it reported health), or showed nothing for the page's own time:
    /// the page is skipped at once.
    private(set) var broken = false
    /// The time the page runs once it runs its own: the authored time, or the short skip of a
    /// broken video.
    var duration: TimeInterval? { broken ? Self.brokenVideoTime : authoredDuration }
    private(set) var pageTimer = StoryPageTimer()
    private var stallTimer = StoryPageTimer()
    /// How long the video has shown nothing new: before its first frame, or while it buffers.
    private var waitTimer = StoryPageTimer()
    private(set) var videoProgress: Double = 0
    private var lastVideoProgress: Double = 0
    private(set) var firstFrameShown = false
    private(set) var gaveUp = false
    /// The player is playing (`timeControlStatus == .playing`): only then can it stall.
    var playerPlaying = false
    /// The player is waiting for data (`AVPlayer.storyWaitingForData`).
    var playerBuffering = false

    init(isVideo: Bool, duration: TimeInterval?, now: TimeInterval) {
        self.isVideo = isVideo
        self.authoredDuration = duration
        pageTimer.reset(now: now)
    }

    /// Whether the page runs its own time: an image, or a video that gave up.
    var runsOwnTime: Bool { !isVideo || gaveUp }

    var progress: Double {
        guard runsOwnTime else { return min(max(videoProgress, 0), 1) }
        guard let duration else { return 1 }
        return min(max(pageTimer.elapsed / duration, 0), 1)
    }

    mutating func videoFirstFrame() { firstFrameShown = true }

    mutating func videoMoved(to fraction: Double) {
        guard fraction.isFinite else { return }
        videoProgress = fraction
    }

    /// The video failed, stalled or lost its player: its still shows and the page's own time
    /// starts now.
    mutating func giveUp(now: TimeInterval, broken: Bool = false) {
        guard isVideo, !gaveUp else { return }
        gaveUp = true
        self.broken = broken
        pageTimer.reset(now: now)
    }

    /// One tick. True when the page is over. A video that shows no first frame, or buffers, for
    /// the page's own time is given up on like one that failed for good: the engine's own give-up
    /// on a stall is not relied on, and this is what keeps the story moving.
    mutating func tick(now: TimeInterval, running: Bool) -> Bool {
        if !runsOwnTime {
            if videoProgress > lastVideoProgress + 0.0001 {
                lastVideoProgress = videoProgress
                stallTimer.reset()
            }
            stallTimer.tick(now: now, running: running && firstFrameShown && playerPlaying)
            if stallTimer.elapsed >= Self.stallLimit { giveUp(now: now) }
            // A held or backgrounded stretch does not count; a frame or a resumed playhead starts over.
            if !firstFrameShown || playerBuffering {
                waitTimer.tick(now: now, running: running)
            } else {
                waitTimer.reset()
            }
            // A page with no time of its own (nil) has no limit to give up at.
            if let authoredDuration, waitTimer.elapsed >= authoredDuration {
                giveUp(now: now, broken: true)
            }
            return false
        }
        pageTimer.tick(now: now, running: running)
        guard running else { return false }
        guard let duration else { return true }
        return pageTimer.elapsed >= duration
    }
}

// MARK: - Entry

/// Where a tap lands. Each entry point keeps the geometry it had on `main`.
enum StoryTapLayout: Equatable {
    /// Inline: only a strip at each edge navigates.
    case edges(width: CGFloat)
    /// Canvas and floater: the left half goes back, the right half goes on.
    case halves
}

/// What the viewer tells the chrome an entry point draws over the pages.
struct StoryViewerContext {
    let size: CGSize
    let index: Int
    let count: Int
    let item: StoryItemConfig
    /// 0...1, the current page's progress.
    let progress: Double
    let muted: Bool
    let toggleMute: @MainActor () -> Void
    /// Closes the viewer as the person leaving: a dismissal unless the story completed.
    let dismiss: @MainActor () -> Void
}

/// Everything an entry point hands the viewer.
struct StoryViewerEntry {
    var stories: [StoryItemConfig]
    var startIndex: Int
    /// The rail's handover when a playing card was tapped, else nil.
    var handover: StoryHandover?
    var restartOnCompleted: Bool
    var startMuted: Bool
    /// The page time for an image or a failed video that sets none of its own.
    var defaultDurationMs: Int
    var reporter: StoryViewerReporter
    var onDismiss: @MainActor () -> Void
    /// A page became visible (on open and on every change of page).
    var onPageShown: @MainActor (Int) -> Void = { _ in }
    var tapLayout: StoryTapLayout = .halves
    /// False while the host animates the viewer (the floater's hero): no taps, no holds.
    var navigationEnabled = true
    var reportsCompletionOnLoop = true
    /// Whether the viewer going away before the end reports a dismissal (inline, torn down by its
    /// host from anywhere). Canvas and floater report only from their own close, as on `main`.
    var dismissesOnDisappear = false
    /// What a video page's letterbox shows after the first frame: black, but the inline story
    /// passes #1A1A1A as on `main` (OD-18).
    var videoGroundAfterFirstFrame: Color = .black
    /// False while something covers the viewer (a game, a nudge, survey or guide, a screen the
    /// host presented over it): the page holds exactly as under a finger — video paused, clock
    /// frozen, no page advances and no analytics — and resumes where it stopped (#438, AV-14).
    var playbackAllowed = true
}

// MARK: - Viewer

@MainActor
struct StoryViewer<Chrome: View>: View {
    let entry: StoryViewerEntry
    let chrome: (StoryViewerContext) -> Chrome

    @StateObject private var session: StoryViewerSession
    @State private var clock: StoryPageClock
    /// Pages whose video last failed for good (it reported health).
    @State private var brokenPages: Set<Int> = []
    @State private var player: (index: Int, player: DigiaVideoPlayer)?
    @State private var applicationActive = UIApplication.shared.applicationState != .background
    @State private var held = false
    /// When the reader gesture's touch went down, so its end can tell a hold
    /// from a tap (`main`'s canvas viewer's classification).
    @State private var pressStartedAt: TimeInterval?
    @State private var driver: StoryPlanDriver?
    @State private var plannedSlow = false
    @State private var lastShownPage: [Int]?
    @GestureState private var holding = false

    @Environment(\.mediaServices) private var mediaServices
    @Environment(\.digiaCampaignKey) private var campaignKey
    @Environment(\.storySlowNetwork) private var slowOverride
    /// The story layer's own cover signal (see `StoryLayerCover`); true outside a layer.
    @Environment(\.storyPlaybackAllowed) private var layerPlaybackAllowed

    /// Keeps the screen awake while the viewer is shown (D24 6).
    private let awake: ScreenAwake

    init(entry: StoryViewerEntry, awake: ScreenAwake = .shared, @ViewBuilder chrome: @escaping (StoryViewerContext) -> Chrome) {
        self.awake = awake
        self.entry = entry
        self.chrome = chrome
        let session = StoryViewerSession(
            stories: entry.stories,
            startIndex: entry.startIndex,
            handoffKey: entry.handover?.key,
            restartOnCompleted: entry.restartOnCompleted,
            reportsCompletionOnLoop: entry.reportsCompletionOnLoop,
            startMuted: entry.startMuted,
            reporter: entry.reporter,
            onDismiss: entry.onDismiss
        )
        _session = StateObject(wrappedValue: session)
        _clock = State(initialValue: Self.pageClock(for: session.currentItem, defaultMs: entry.defaultDurationMs))
    }

    private static func pageClock(for item: StoryItemConfig?, defaultMs: Int) -> StoryPageClock {
        StoryPageClock(
            isVideo: item?.type == .video,
            duration: storyPageDurationSeconds(item: item, defaultMs: defaultMs),
            now: StoryPageTimer.clock
        )
    }

    private var running: Bool { applicationActive && !held && playbackAllowed && !session.audioInterrupted }

    /// What the analytics' foreground time counts: a hold still does. Not while an audio interruption holds the viewer.
    private var foreground: Bool { applicationActive && playbackAllowed && !session.audioInterrupted }

    /// Whether nothing covers the viewer: the entry point's own signal and the layer's.
    private var playbackAllowed: Bool { entry.playbackAllowed && layerPlaybackAllowed }

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                Color.black.ignoresSafeArea()
                if let item = session.currentItem {
                    page(item: item, index: session.currentIndex)
                        .id("\(session.currentIndex)-\(session.replayTick)")
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .clipped()

                    chrome(StoryViewerContext(
                        size: proxy.size,
                        index: session.currentIndex,
                        count: session.stories.count,
                        item: item,
                        progress: clock.progress,
                        muted: session.muted,
                        toggleMute: { session.muted.toggle() },
                        dismiss: { session.dismiss() }
                    ))
                }
            }
            // The reader gesture, on the container so it also sees touches over
            // the authored canvas hosts the chrome draws (their own buttons and
            // links keep priority). A hold pauses the page; a still short touch
            // turns the page by the tap's half or edge strip; a mostly-downward
            // drag closes the viewer as a dismissal, so a sideways swipe inside a
            // page never does. Off while navigation is (the floater's hero
            // motion). The press time reads the same clock the page timer does,
            // which under the YAML driver is the fake clock the `hold` step
            // advances, so a test's hold reads as a hold, not a tap.
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($holding) { _, state, _ in state = true }
                    .onChanged { _ in
                        guard entry.navigationEnabled else { return }
                        if pressStartedAt == nil { pressStartedAt = StoryPageTimer.clock }
                    }
                    .onEnded { value in
                        guard entry.navigationEnabled else { return }
                        let started = pressStartedAt
                        pressStartedAt = nil
                        let heldFor = started.map { max(0, StoryPageTimer.clock - $0) } ?? 0
                        let travel = hypot(value.translation.width, value.translation.height)
                        let dy = value.translation.height
                        if dy > 48, dy > abs(value.translation.width) {
                            session.dismiss()
                        } else if heldFor < 0.2, travel < 20 {
                            tapSide(of: value, screenWidth: proxy.size.width)
                        }
                    }
            )
        }
        .ignoresSafeArea()
        .onReceive(Timer.publish(every: 0.05, on: .main, in: .common).autoconnect()) { _ in
            if StoryPageTimer.tickSleepForTesting == nil { tick() }
        }
        .task {
            // Under the YAML driver the tick waits on the fake clock, so
            // advanceTime fires ticks like any other timer.
            guard let sleep = StoryPageTimer.tickSleepForTesting else { return }
            while !Task.isCancelled {
                do { try await sleep(50_000_000) } catch { return }
                guard !Task.isCancelled else { return }
                tick()
            }
        }
        // Only the background pauses (D24-3): a shade or Control Center pull resigns active without leaving.
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            applicationActive = false
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            applicationActive = true
        }
        .onChange(of: holding) { held = $0 }
        // The engine muted the playing video's player when the interruption began; the viewer's sound goes back on it while the page is
        // still held, so it plays on with the viewer's choice (D24 decision c).
        .onChange(of: session.soundResume) { _ in
            if !session.muted { player?.player.setMuted(false) }
        }
        .onChange(of: foreground) { session.setForeground($0) }
        .keepsScreenAwake(awake: awake)
        .onAppear {
            session.setForeground(foreground)
            pageShown(session.currentIndex)
            drivePlan()
        }
        .onDisappear {
            driver?.cancelAll()
            entry.handover?.release()
            if entry.dismissesOnDisappear { session.reportDismissalIfOpen() }
        }
    }

    // MARK: Pages

    @ViewBuilder
    private func page(item: StoryItemConfig, index: Int) -> some View {
        if item.type == .video {
            VideoStoryPage(
                item: item,
                pageKey: session.pageKey(index: index, namespace: campaignKey),
                muted: session.muted,
                playing: running,
                callPaused: session.audioInterrupted,
                startMs: session.startMs(for: index),
                groundAfterFirstFrame: entry.videoGroundAfterFirstFrame,
                onReady: { ready in
                    guard index == session.currentIndex else { return }
                    session.pageReady(index: index)
                    player = (index, ready)
                    clock.videoFirstFrame()
                    pageHoldsItsPlayer()
                },
                onEnded: {
                    guard index == session.currentIndex, playbackAllowed else { return }
                    navigate { session.videoEnded() }
                },
                onFailure: { giveUp(index, broken: brokenPages.contains(index)) },
                onFailureUnrecoverable: { unrecoverable in
                    if unrecoverable { brokenPages.insert(index) } else { brokenPages.remove(index) }
                },
                onLost: { giveUp(index) },
                onMutedByOther: { session.confirmPageMute(index: index) }
            )
        } else {
            ImageStoryPage(item: item) {}
        }
    }

    // MARK: Navigation

    /// One full-screen reader gesture, `main`'s canvas viewer's shape: while
    /// the finger is down the page holds (paused), a still short touch goes to
    /// the page the tap's half — or edge strip — names, and a mostly-downward
    /// drag closes the viewer as a dismissal. On the container, so it also
    /// sees touches over the authored canvas hosts the chrome draws, while
    /// those hosts' own buttons and links keep priority.
    private func tapSide(of value: DragGesture.Value, screenWidth: CGFloat) {
        switch entry.tapLayout {
        case let .edges(width):
            if value.location.x < width {
                previous()
            } else if value.location.x > screenWidth - width {
                next()
            }
        case .halves:
            if value.location.x < screenWidth / 2 {
                previous()
            } else {
                next()
            }
        }
    }

    private func next() { navigate { session.advance() } }

    private func previous() { navigate { session.goBack() } }

    /// Runs a session move, and when it changed the page, starts the new one: the page left is
    /// paused where it is (its player may stay held for a swipe back), its clock is replaced and
    /// the plan recomputed.
    private func navigate(_ move: () -> Void) {
        let before = (session.currentIndex, session.replayTick)
        move()
        guard before != (session.currentIndex, session.replayTick) else { return }
        player?.player.pause()
        player = nil
        clock = Self.pageClock(for: session.currentItem, defaultMs: entry.defaultDurationMs)
        drivePlan()
        pageShown(session.currentIndex)
    }

    private func pageShown(_ index: Int) {
        // A replay of the page on screen (back on the first page, a one-page loop) is the page
        // shown again, as Android keys Step Viewed on (index, replayTick).
        let page = [index, session.replayTick]
        guard lastShownPage != page else { return }
        lastShownPage = page
        entry.onPageShown(index)
    }

    // MARK: Timing

    private func tick() {
        // The network got slower or faster (or a warm measured it): re-plan the window.
        if slowSource().isSlow != plannedSlow { drivePlan() }
        guard session.currentItem != nil else { return }
        if !clock.runsOwnTime, let current = player, current.index == session.currentIndex {
            let player = current.player.avPlayer
            let duration = player.currentItem?.duration.seconds ?? 0
            if duration.isFinite, duration > 0 {
                clock.videoMoved(to: player.currentTime().seconds / duration)
            }
            clock.playerPlaying = player.timeControlStatus == .playing
            clock.playerBuffering = player.storyWaitingForData
        }
        let gaveUp = clock.gaveUp
        let over = clock.tick(now: StoryPageTimer.clock, running: running)
        // The clock gave up on a video that never showed or stalled: like a failure, its page no
        // longer waits on the player.
        if clock.gaveUp, !gaveUp { pageHoldsItsPlayer() }
        if over { next() }
    }

    /// The current video cannot play (it failed, or lost its player): its still stays and the
    /// page's own time starts now, then the story moves on.
    private func giveUp(_ index: Int, broken: Bool = false) {
        guard index == session.currentIndex else { return }
        player = nil
        // A video that failed for good is skipped at once; one that may heal (network, 5xx,
        // decoder lost) runs the page's own time.
        clock.giveUp(now: StoryPageTimer.clock, broken: broken)
        pageHoldsItsPlayer()
    }

    /// The current page has its player (or gave up on it): the rail's handover hold is done, and
    /// neighbour work may start.
    private func pageHoldsItsPlayer() {
        entry.handover?.release()
        drivePlan()
    }

    // MARK: Download plan

    private func drivePlan() {
        let stories = session.stories
        guard !stories.isEmpty else { return }
        let index = session.currentIndex
        let slow = slowSource().isSlow
        let metered = slowSource().isMetered
        plannedSlow = slow
        let firstFrameShown = clock.runsOwnTime || clock.firstFrameShown
        let namespace = campaignKey
        let session = session
        let store = mediaServices.videoStore
        let driver = planDriver()
        let currentURL = mediaUsableURL(stories[index].url)
        Task { @MainActor in
            // Range support is per server; the playing page's fetch has already recorded its
            // server's answer. Unknown (nothing fetched yet) keeps the previous default.
            var rangeSupported = true
            if let currentURL, let info = await store.contentInfo(for: currentURL) {
                rangeSupported = info.byteRangeAccessSupported
            }
            driver.update(
                actions: StoryDownloadPlan.plan(
                    stories: stories.map { StoryDownloadPlan.Item(isVideo: $0.type == .video) },
                    currentIndex: index,
                    firstFrameShown: firstFrameShown,
                    slowNetwork: slow,
                    rangeSupported: rangeSupported,
                    meteredNetwork: metered
                ),
            urlOf: { stories[$0].url },
            isVideoOf: { stories[$0].type == .video },
            keyOf: { session.pageKey(index: $0, namespace: namespace) },
            // Until the new page's first frame the plan names only that page; the pages either
            // side keep the players they hold. After it, the plan alone decides (a slow network
            // drops the next page's player).
            keepPlayersFor: firstFrameShown ? [] : [index - 1, index + 1]
            )
        }
    }

    private func planDriver() -> StoryPlanDriver {
        if let driver { return driver }
        let source = slowSource()
        let created = StoryPlanDriver(
            pool: mediaServices.videoPool,
            warm: { [mediaServices] url, kind, bytes in
                await MediaPrefetch.warm(url, kind: kind, bytes: bytes, services: mediaServices)
            },
            onWarm: { bytes, elapsed in source.noteWarm(bytes: bytes, elapsed: elapsed) }
        )
        driver = created
        return created
    }

    private func slowSource() -> any SlowNetworkSource {
        slowOverride ?? PathSlowNetworkSource.shared
    }
}

private struct StoryPlaybackAllowedKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    /// False while the story layer the viewer is drawn in is covered (see `StoryLayerCover`).
    var storyPlaybackAllowed: Bool {
        get { self[StoryPlaybackAllowedKey.self] }
        set { self[StoryPlaybackAllowedKey.self] = newValue }
    }
}

private struct StorySlowNetworkKey: EnvironmentKey {
    static let defaultValue: (any SlowNetworkSource)? = nil
}

extension EnvironmentValues {
    /// Replaces the process's slow-network source for the viewers below (tests).
    var storySlowNetwork: (any SlowNetworkSource)? {
        get { self[StorySlowNetworkKey.self] }
        set { self[StorySlowNetworkKey.self] = newValue }
    }
}
