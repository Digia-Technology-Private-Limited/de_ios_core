import AVFoundation
import SwiftUI
import UIKit

/// The height of the seek bar's touch strip, above the bottom safe area; the overlay leaves it free (P3r1-02).
let reelsSeekBarTouchHeight: CGFloat = 28

/// The least touch height of an authored seek bar (D21): the rect grown upward to it, the line staying put.
let seekBarMinTouch: CGFloat = 44

/// What the seek bar draws and a page reports into the player, kept apart from the page so a 10 Hz playhead redraws
/// the bar alone (P3r1-11): the page holds it in `@State` and never observes it.
@MainActor
final class ReelsProgress: ObservableObject {
    /// The playhead, as last read (or as just sought to).
    @Published var positionMs: Int64 = 0
    /// Where the finger is on the bar (0...1) while a drag holds the reel; nil otherwise.
    @Published var scrubFraction: CGFloat?
    /// A finger is on the bar: the handle shows.
    @Published var touching = false
    /// When ``positionMs`` was read, on ``reelsUptimeMs()``'s clock, and whether the player was advancing then: what the bar's
    /// per-frame display position carries on from (D21). Display only: the poll's own value is what the accumulators hear.
    private(set) var sampledAtMs: Int64 = 0
    @Published private(set) var advancing = false
    /// The playhead the poll (or a seek) last read in the visit of the page that holds this, nil before the first one of the visit.
    /// What the page falls back to when its player is taken: ``positionMs`` alone cannot tell it from the visit before.
    var visitPositionMs: Int64?

    /// The poll read the playhead at `position`; `advancing` is whether the player was playing (not paused, buffering or seeking).
    func sample(positionMs position: Int64, advancing: Bool, atMs: Int64 = reelsUptimeMs()) {
        sampledAtMs = atMs
        self.advancing = advancing
        positionMs = position
        visitPositionMs = position
    }

    /// The player's own seek moved the playhead to `target`: the bar shows it as standing still until a poll sees the player advance
    /// (no run-ahead while the seek lands).
    func sought(to target: Int64) {
        sample(positionMs: target, advancing: false)
        visitPositionMs = target
    }

    /// The reel does not play here (paused, covered, not the settled page, no player): the bar's frame clock stops.
    func holdStill() {
        if advancing { advancing = false }
    }
}

/// Whether the bar's frame clock stands still: the playhead is not advancing (paused, buffering, seeking), or a drag holds the bar
/// (the fill follows the finger then).
func reelsBarClockPaused(advancing: Bool, scrubbing: Bool) -> Bool { !advancing || scrubbing }

/// Whether the poll saw the player advance: the page plays it and AVPlayer is playing (not buffering, not waiting on a seek).
func reelsPollAdvancing(playingNow: Bool, status: AVPlayer.TimeControlStatus) -> Bool { playingNow && status == .playing }

/// The thin bar at the bottom of the page (D11): the played part, and a handle while it is touched. Touching it shows the
/// handle and dragging seeks; **a tap that does not move does nothing** (``ReelsScrubTracker``). The gesture is consumed
/// whole and the pager's pan is held off for its length, so the pager never sees it, even when it drifts vertically.
/// The strip is ``reelsSeekBarTouchHeight`` tall, sits on the bottom safe-area edge, and the overlay is laid out above it,
/// so it never covers a call to action. It runs left to right whatever the layout direction (a video's timeline does, and
/// the touch maps the same way as the fill), and says its progress to VoiceOver, which can adjust it.
struct ReelsSeekBar: View {
    @ObservedObject var progress: ReelsProgress
    let durationMs: Int64?
    /// What the touch view reports; the page applies it.
    let onEvents: ([ReelsScrubTracker.Event]) -> Void
    /// VoiceOver's increment/decrement: seek to this part of the reel, as a first-and-last seek.
    let onAdjust: (CGFloat) -> Void
    /// The authored bar (`digia/seekBar`, D21) and the canvas-to-points scale it is drawn at; nil is today's strip, untouched.
    var authored: CampaignCanvasSeekBar?
    var authoredScale: CGFloat = 1
    /// How far above the bottom of the touch box the authored line sits: the touch box is the rect grown upward, and shifted down
    /// at the top edge, but the line stays at the bottom of the RECT (D21 rule 4).
    var authoredLift: CGFloat = 0

    /// The polled position, for VoiceOver and the adjust steps.
    private var fraction: CGFloat {
        progress.scrubFraction ?? playedFraction(positionMs: progress.positionMs, durationMs: durationMs)
    }

    /// What the bar draws at `nowMs`: the finger while it drags, else the playhead carried on between two polls.
    private func shownFraction(at nowMs: Int64) -> CGFloat {
        if let scrub = progress.scrubFraction { return scrub }
        let shown = displayPositionMs(
            lastPollMs: progress.positionMs, lastPollAtMs: progress.sampledAtMs, nowMs: nowMs, durationMs: durationMs,
            playing: progress.advancing, pollIntervalMs: Int64(reelsProgressPollMs))
        return playedFraction(positionMs: shown, durationMs: durationMs)
    }

    @ViewBuilder private var legacyBar: some View {
        let track: CGFloat = progress.touching ? 4 : 2
        let handle: CGFloat = 12
        ZStack(alignment: .bottomLeading) {
            // A frame clock only while the playhead advances and no drag is in progress: the redraw is this bar's alone, so
            // the page never re-renders per frame (D21).
            TimelineView(.animation(paused: reelsBarClockPaused(advancing: progress.advancing, scrubbing: progress.scrubFraction != nil))) { _ in
                let shown = shownFraction(at: reelsUptimeMs())
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Rectangle().fill(Color.white.opacity(0.3)).frame(height: track)
                        Rectangle().fill(Color.white).frame(width: proxy.size.width * shown, height: track)
                        if progress.touching {
                            Circle().fill(Color.white).frame(width: handle, height: handle)
                                .offset(x: proxy.size.width * shown - handle / 2)
                                .accessibilityIdentifier("ReelSeekHandle")
                        }
                    }
                    .frame(width: proxy.size.width, height: proxy.size.height, alignment: .bottomLeading)
                    // The handle is centred on the track.
                    .offset(y: progress.touching ? (handle - track) / 2 : 0)
                }
            }
            .allowsHitTesting(false)
            ReelsSeekTouchLayer(onEvents: onEvents)
        }
        .frame(height: reelsSeekBarTouchHeight)
    }

    /// The authored bar fills the frame its page gives it (the touch box); the line sits at the bottom of it and the thumb is centred
    /// on the line (D21). A page that cannot place it never reaches here with a non-positive size.
    private func authoredBar(_ spec: CampaignCanvasSeekBar) -> some View {
        AuthoredSeekBarLook { dark in authoredBarContent(spec, dark: dark) }
    }

    private func authoredBarContent(_ spec: CampaignCanvasSeekBar, dark: Bool) -> some View {
        let line = CGFloat(progress.touching ? spec.activeBarHeight : spec.barHeight) * authoredScale
        let thumb = CGFloat(spec.thumbSize) * authoredScale
        let corner = CGFloat(spec.cornerRadius) * authoredScale
        let active = canvasColor(spec.activeColor, dark, .white)
        let trackColor = canvasColor(spec.trackColor, dark, Color.white.opacity(0.3))
        let thumbColor = canvasColor(spec.thumbColor, dark, .white)
        return ZStack(alignment: .bottomLeading) {
            TimelineView(.animation(paused: !progress.advancing || progress.scrubFraction != nil)) { _ in
                let shown = shownFraction(at: reelsUptimeMs())
                GeometryReader { proxy in
                    ZStack(alignment: .bottomLeading) {
                        // The full track is clipped by the corner radius; the progress inside it ends square (as Android).
                        ZStack(alignment: .leading) {
                            Rectangle().fill(trackColor)
                            Rectangle().fill(active).frame(width: proxy.size.width * shown)
                        }
                        .frame(height: line)
                        .clipShape(RoundedRectangle(cornerRadius: corner))
                        if progress.touching, thumb > 0 {
                            Circle().fill(thumbColor).frame(width: thumb, height: thumb)
                                .offset(x: proxy.size.width * shown - thumb / 2, y: (thumb - line) / 2)
                                .accessibilityIdentifier("ReelSeekHandle")
                        }
                    }
                    .frame(width: proxy.size.width, height: proxy.size.height, alignment: .bottomLeading)
                    .offset(y: -max(authoredLift, 0))
                }
            }
            .allowsHitTesting(false)
            ReelsSeekTouchLayer(onEvents: onEvents)
        }
    }

    var body: some View {
        Group {
            if let authored { authoredBar(authored) } else { legacyBar }
        }
        .environment(\.layoutDirection, .leftToRight)
        .accessibilityElement(children: .ignore)
        .accessibilityIdentifier("ReelSeekBar")
        .accessibilityLabel("Video progress")
        .accessibilityValue("\(Int((fraction * 100).rounded())) percent")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: onAdjust(min(fraction + 0.1, 1))
            case .decrement: onAdjust(max(fraction - 0.1, 0))
            @unknown default: break
            }
        }
    }
}

/// Reads the theme and the colour scheme for the authored bar alone: the legacy bar never observes either.
private struct AuthoredSeekBarLook<Content: View>: View {
    @ViewBuilder let content: (_ dark: Bool) -> Content

    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var theme = CampaignCanvasTheme.shared

    var body: some View { content(theme.isDark(colorScheme)) }
}

/// The bar's touches, read in UIKit so the gesture is the bar's alone: while a finger is on it the pager's pan is held
/// off (a scroll view's pan would otherwise take a touch that drifts vertically and cancel the bar's).
private struct ReelsSeekTouchLayer: UIViewRepresentable {
    let onEvents: ([ReelsScrubTracker.Event]) -> Void

    func makeUIView(context: Context) -> ReelsSeekTouchView {
        let view = ReelsSeekTouchView()
        view.onEvents = onEvents
        return view
    }

    func updateUIView(_ view: ReelsSeekTouchView, context: Context) {
        view.onEvents = onEvents
    }
}

final class ReelsSeekTouchView: UIView {
    var onEvents: (([ReelsScrubTracker.Event]) -> Void)?
    private var tracker = ReelsScrubTracker()
    private var tracked: UITouch?
    private var pausedPans: [UIPanGestureRecognizer] = []

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isMultipleTouchEnabled = false
        // The bar's touch is a gesture of its own, recognized at touch-down: a scroll view that holds its content's touches
        // back (``UIScrollView/delaysContentTouches``, 150 ms) would otherwise let a quick drag on the bar become the host's
        // scroll before the bar saw the touch (the `inSlot` player sits in the host's own scroll view, D16).
        addGestureRecognizer(ReelsSeekTouchRecognizer())
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { return nil }

    fileprivate func began(_ touch: UITouch) {
        guard tracked == nil else { return }
        tracked = touch
        holdPagerStill()
        deliver(tracker.down(x: touch.location(in: self).x))
    }

    fileprivate func moved(_ touches: Set<UITouch>) {
        guard let touch = tracked, touches.contains(touch) else { return }
        deliver(tracker.move(x: touch.location(in: self).x, width: bounds.width, nowMs: Self.millis(touch.timestamp)))
    }

    fileprivate func ended(_ touches: Set<UITouch>) {
        guard let touch = tracked, touches.contains(touch) else { return }
        let events = tracker.up(x: touch.location(in: self).x, width: bounds.width)
        finish()
        deliver(events)
    }

    fileprivate func cancelled(_ touches: Set<UITouch>) {
        guard let touch = tracked, touches.contains(touch) else { return }
        let events = tracker.cancel()
        finish()
        deliver(events)
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        // The bar left the screen with a finger on it: the pager gets its pan back, and the page its hold.
        if newWindow == nil, tracked != nil {
            let events = tracker.cancel()
            finish()
            deliver(events)
        }
    }

    private func finish() {
        tracked = nil
        for pan in pausedPans { pan.isEnabled = true }
        pausedPans = []
    }

    private func holdPagerStill() {
        var ancestor = superview
        while let view = ancestor {
            if let scroll = view as? UIScrollView, scroll.panGestureRecognizer.isEnabled {
                scroll.panGestureRecognizer.isEnabled = false
                pausedPans.append(scroll.panGestureRecognizer)
            }
            ancestor = view.superview
        }
    }

    private func deliver(_ events: [ReelsScrubTracker.Event]) {
        guard !events.isEmpty else { return }
        onEvents?(events)
    }

    private static func millis(_ timestamp: TimeInterval) -> Int64 {
        timestamp.isFinite ? Int64(timestamp * 1000) : 0
    }
}

/// Recognized at the first touch and kept to its end, reporting to its ``ReelsSeekTouchView``. It does not cancel the touch in
/// its view and does not wait: it is the bar's claim on the touch, so no enclosing scroll view's pan can take it.
private final class ReelsSeekTouchRecognizer: UIGestureRecognizer {
    private var seekView: ReelsSeekTouchView? { view as? ReelsSeekTouchView }

    init() {
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard state == .possible, let touch = touches.first else { return }
        state = .began
        seekView?.began(touch)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard state == .began || state == .changed else { return }
        state = .changed
        seekView?.moved(touches)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        guard state == .began || state == .changed else { return }
        state = .ended
        seekView?.ended(touches)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        guard state == .began || state == .changed else { state = .failed; return }
        state = .cancelled
        seekView?.cancelled(touches)
    }
}
