import Foundation
import SwiftUI
import UIKit

// The story floater's window: a small canvas floating over the host app, and the
// full-screen story a tap on it opens.
//
// The window is a plain SwiftUI sibling in `DigiaHost`'s own `ZStack`, beside
// `FloaterOverlayView`. Its own view rather than a branch inside that one: the two
// floater subtypes are separate campaigns with separate orchestrators, and neither knows
// anything about the other's state. The story it opens is not drawn there: hero and viewer
// open in the one `StoryLayer` every story uses, so a story opens the same way from a rail or
// from this window, and above a nudge's own modal.
//
// The window itself — drag, fling, snap, entry/exit, shadow — is the shared `FloatingWindow`
// (`api/internal/floating/FloatingWindow.swift`), the same one the PiP floats in. What this
// surface passes in is its own: the window's size, its content (the author's canvas, and the
// story a tap opens), its × and what each reports. The story uses the same hero shape as the
// PiP's grow: mount the viewer first, clip it through the floating window's aperture, then grow
// that aperture to the screen — from the window's rect on the screen, inside the story layer.

@MainActor
struct FloaterStoryOverlayView: View {
    @ObservedObject private var orchestrator = SDKInstance.shared.floaterStoryOrchestrator
    @ObservedObject private var controller = SDKInstance.shared.controller

    var body: some View {
        if let state = orchestrator.state, !orchestrator.awaitingArt {
            FloaterStorySessionView(state: state, orchestrator: orchestrator)
                .shieldRenderPoint(.floaterStory, state.payload)
                .id(state.token)
                // The game cover has a clear background, so a gamification entry would show
                // through it, and the loading spinner sits where it would be. Hidden from the moment
                // the game starts opening, not removed: the window keeps its place, drag and timers
                // and is back as the game closes. Touches pass through to the game or the host.
                .opacity(controller.gameOpen ? 0 : 1)
                .allowsHitTesting(!controller.gameOpen)
                // Full-bleed, so `geo.size` below is the device's screen and not whatever region
                // the host app happened to give `DigiaHost`. The window is then placed inside the
                // real safe area explicitly, from `activeFloaterWindowSafeAreaInsets`. Letting the
                // container decide instead is what left a small window inset twice over — once by
                // the host's own safe area and again by its margins — so it floated far further in
                // from the top and bottom edges than the author had asked for.
                .ignoresSafeArea()
        }
    }
}

@MainActor
private struct FloaterStorySessionView: View {
    let state: ActiveFloaterStoryState
    @ObservedObject var orchestrator: FloaterStoryOrchestrator
    @ObservedObject private var canvasTheme = CampaignCanvasTheme.shared
    @Environment(\.colorScheme) private var colorScheme

    /// The shared floating window (T9), kept for the whole showing: opening and closing the story
    /// swaps what is drawn, never the window.
    @StateObject private var window = FloatingWindow()
    /// 0 is "still the window", 1 is "full screen". One value for both directions, because the two
    /// are the same journey — a collapse interrupted by a re-open resumes from where it had got to
    /// rather than snapping back to the window first.
    @State private var storyPhase: CGFloat = 0
    /// Outlives `orchestrator.storyOpen`: the orchestrator flips that the instant the user closes,
    /// but the viewer has to stay mounted until the collapse has finished running.
    @State private var viewerMounted = false
    /// The page overlay and full-screen chrome appear only after the media aperture has landed.
    @State private var storyOverlayRevealToken = 0
    /// The story layer the hero and viewer are drawn in, and what drives them from here.
    @State private var storyLayer = StoryLayer()
    @State private var hero = FloaterStoryHeroModel()

    private var config: FloaterStoryConfig { state.config }
    private var isDark: Bool { canvasTheme.isDark(colorScheme) }

    var body: some View {
        GeometryReader { geo in
            // The device's screen and the device's insets, from the same window — never this
            // reader's own numbers. A `GeometryReader` at the root of a hosting controller reports
            // a size that has *already* had the safe area carved out of it; subtracting real
            // insets from that again is what inset the window twice over, which on a small window
            // is most of what you see.
            let deviceGeometry = activeFloaterWindowGeometry
            let screenSize = deviceGeometry.bounds.size
            let safe = deviceGeometry.safeArea
            // In the device's own coordinates, so it means the same thing wherever the host app
            // put `DigiaHost`.
            let windowSize = storyWindowSize(config: config, screenSize: screenSize)
            let bounds = FloatingWindowBounds(
                screenSize: screenSize, safeInsets: safe, margin: config.window.margin,
                windowSize: windowSize)
            let resting = floatingRestingRect(
                windowSize: windowSize, bounds: bounds, position: config.window.position,
                dragFraction: orchestrator.dragFraction)
            let delta = window.delta
            // This reader's offset within the screen. Zero in the ordinary case — the view above
            // is full-bleed — but subtracted rather than assumed, so a host that nests `DigiaHost`
            // somewhere smaller still draws the window where the screen coordinates say it is
            // rather than that much further in again.
            let globalOrigin = geo.frame(in: .global).origin
            // Deliberately unclamped during an active drag — a fast flick can carry the
            // box past the safe area while the finger is still moving, the same
            // rubber-band feel the PiP has. `FloatingWindow.dragEnded` is what snaps it back.
            let left = resting.minX - globalOrigin.x
                + delta.width + window.flyOffsetFraction.width * resting.width
            let top = resting.minY - globalOrigin.y
                + delta.height + window.flyOffsetFraction.height * resting.height
            let activeTransition = orchestrator.storyOpen
                ? config.behavior.expandTransition
                : config.behavior.collapseTransition
            let windowAlpha = floaterStoryWindowAlpha(
                type: activeTransition.type,
                phase: storyPhase
            )
            // `nil` while the story viewer is mounted, for the same reason the window itself is
            // not the active touch target then: a host's `hitTest` trusts this rect to claim
            // touches, and a rect published for a window behind a full-screen hero would claim
            // only a small part of an actually modal surface. While the story aperture is up,
            // `Digia.hasActiveOverlay` claims the screen.
            let publishedActiveRect: CGRect? =
                viewerMounted || orchestrator.storyOpen
                ? nil
                : CGRect(
                    x: left + globalOrigin.x, y: top + globalOrigin.y,
                    width: resting.width, height: resting.height
                ).union(
                    // The inflated × can reach past a small-margin window's edge, and a host's
                    // `hitTest` only claims touches inside this rect.
                    closeHitRect(in: CGRect(
                        x: left + globalOrigin.x, y: top + globalOrigin.y,
                        width: resting.width, height: resting.height
                    )) ?? .null
                )
            // The window's box in this reader's own space, which is what the shield below is
            // positioned in.
            let localWindowRect = CGRect(
                x: left, y: top, width: resting.width, height: resting.height
            )
            // The same box on the screen, which is where the hero in the story layer starts from:
            // the layer is a controller of its own, so it has no use for this reader's space.
            let screenWindowRect = CGRect(
                x: left + globalOrigin.x, y: top + globalOrigin.y,
                width: resting.width, height: resting.height
            )

            // Only the window draws here; the story opens in the story layer. The `@State` above
            // stays put, so the window returns exactly where the user left it.
            ZStack {
                // Drag-to-reposition and tap-to-open, through the PiP's own UIKit shield:
                // a SwiftUI `DragGesture` re-evaluates this whole body on every touch-move
                // and cannot keep pace with the finger.
                if !orchestrator.storyOpen {
                    let activeRect = localWindowRect
                    FloaterCollapsedInteractionView(
                        activeRect: activeRect,
                        draggable: config.controls.draggable,
                        tapExpands: true,
                        closing: orchestrator.closing,
                        onDragChanged: { translation in
                            window.dragChanged(
                                translation, draggable: config.controls.draggable,
                                closing: orchestrator.closing || orchestrator.storyOpen)
                        },
                        onDragEnded: { translation, velocity in
                            window.dragEnded(
                                translation: translation, velocity: velocity, resting: resting,
                                bounds: bounds, draggable: config.controls.draggable,
                                closing: orchestrator.closing,
                                snapToCorner: config.controls.snapToCorner,
                                onCommit: { orchestrator.moveTo($0) })
                        },
                        onTap: openStory,
                        chromeButtonBounds: closeButtonRects(activeRect: activeRect)
                    )
                    // Fills this reader rather than the device screen: the rect it hit-tests
                    // against is in this reader's space, so the two have to be measured the same
                    // way or a nested host would offset every touch.
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }

                if windowAlpha > 0 {
                    windowBox(width: resting.width)
                        .frame(width: resting.width, height: resting.height, alignment: .topLeading)
                        .clipShape(ClampedRoundedRectangle(cornerRadius: config.window.cornerRadiusDp))
                        .floatingWindowShadow(config.window.shadow)
                        .overlay(
                            ClampedRoundedRectangle(cornerRadius: config.window.cornerRadiusDp)
                                .stroke(
                                    config.window.borderColor.map {
                                        canvasTheme.color($0, isDark: isDark)
                                    } ?? .white,
                                    lineWidth: config.window.borderWidthDp
                                )
                                // Decoration, never a target: a stroked `Shape` hit-tests
                                // its own stroked path, so an authored border would quietly
                                // eat the ring of touches around the window's edge instead
                                // of letting them reach the shield that opens the story.
                                .allowsHitTesting(false)
                        )
                        .overlay(alignment: .topTrailing) {
                            if config.controls.showClose { closeButton }
                        }
                        .position(x: left + resting.width / 2, y: top + resting.height / 2)
                        // The window's own entry/exit alpha, times how far the story has covered
                        // it. Keyed on the phase rather than on `storyOpen` because a hero grows
                        // *out of* this box: cutting it the instant the flag flips would leave the
                        // story rising from a hole.
                        .opacity(window.alpha * windowAlpha)
                }
            }
            // Publishes this window's real on-screen frame so an RN/UIKit host's
            // `hitTest` can tell a touch on it apart from empty space. Computed from
            // `left`/`top` directly rather than read back after `.position(...)`, which
            // reports the whole available space — see the PiP's own note.
            .onAppear {
                hero.windowRect = screenWindowRect
                DispatchQueue.main.async { orchestrator.activeRect = publishedActiveRect }
            }
            .onChange(of: publishedActiveRect) { newRect in
                orchestrator.activeRect = newRect
            }
            .onChange(of: screenWindowRect) { hero.windowRect = $0 }
        }
        .onAppear {
            window.runEntry(config.window.entryAnimation, fullscreen: false)
            // The impression is the first painted frame, not the routing decision.
            orchestrator.markVisible(token: state.token)
            // A start-expanded showing is already open, so `onChange(of: storyOpen)` below never
            // fires for it; grow the story out of the window from here instead.
            if orchestrator.storyOpen { runStoryTransition(opening: true) }
        }
        .onChange(of: orchestrator.closing) { closing in
            if closing { window.runExit(config.window.exitAnimation, fullscreen: false) }
        }
        .onDisappear {
            orchestrator.activeRect = nil
            orchestrator.setStoryOverlayActive(false)
            storyLayer.dismiss()
        }
        .onChange(of: orchestrator.storyOpen) { open in runStoryTransition(opening: open) }
    }

    /// Runs the expand or the collapse, and keeps the viewer mounted for as long as it takes.
    ///
    /// The unmount is deferred by the collapse's own duration rather than driven by a completion
    /// handler: `withAnimation`'s completion is not available on every OS this SDK supports, and a
    /// timer that agrees with the animation it accompanies is simpler than one that has to be
    /// cancelled. A re-open inside that window is safe — `viewerMounted` is already true and the
    /// deferred close checks the orchestrator before acting.
    private func runStoryTransition(opening: Bool) {
        storyOverlayRevealToken += 1
        let revealToken = storyOverlayRevealToken
        if opening {
            let expand = config.behavior.expandTransition
            viewerMounted = true
            orchestrator.setStoryOverlayActive(true)
            hero.overlaysVisible = false
            presentStoryLayerIfNeeded()
            if expand.isInstant || FloaterStoryOrchestrator.disableExitAnimationForTesting {
                storyPhase = 1
                hero.run(to: 1, duration: 0)
                hero.overlaysVisible = true
                return
            }
            withAnimation(floatingEaseInOutQuart(duration: expand.duration)) { storyPhase = 1 }
            hero.run(to: 1, duration: expand.duration)
            DispatchQueue.main.asyncAfter(deadline: .now() + expand.duration) {
                if storyOverlayRevealToken == revealToken, orchestrator.storyOpen {
                    hero.overlaysVisible = true
                }
            }
            return
        }
        let collapse = config.behavior.collapseTransition
        hero.overlaysVisible = false
        if collapse.isInstant || FloaterStoryOrchestrator.disableExitAnimationForTesting {
            storyPhase = 0
            hero.run(to: 0, duration: 0)
            viewerMounted = false
            orchestrator.setStoryOverlayActive(false)
            storyLayer.dismiss()
            return
        }
        // Mirror image of the expand: the story stays mounted inside the aperture while the
        // aperture shrinks back to the window behind it, then unmounts — the layer stays
        // presented until then.
        withAnimation(floatingEaseInOutQuart(duration: collapse.duration)) { storyPhase = 0 }
        hero.run(to: 0, duration: collapse.duration)
        DispatchQueue.main.asyncAfter(deadline: .now() + collapse.duration) {
            // Only if the user has not re-opened it in the meantime.
            if !orchestrator.storyOpen {
                viewerMounted = false
                orchestrator.setStoryOverlayActive(false)
                storyLayer.dismiss()
            }
        }
    }

    /// Presents the hero and viewer in the story layer, unless they are already up (a re-open
    /// during the collapse). No fade: the hero growing out of the window is the transition.
    private func presentStoryLayerIfNeeded() {
        guard !storyLayer.isPresented else { return }
        // The app dismissed the layer (or the screen under it): the story is gone, so close it
        // here too, or `storyOverlayActive` keeps `hasActiveOverlay` true and the host takes
        // every touch.
        storyLayer.onEndedOutside = { [orchestrator] in
            storyOverlayRevealToken += 1
            storyPhase = 0
            hero.run(to: 0, duration: 0)
            hero.overlaysVisible = false
            viewerMounted = false
            orchestrator.closeStory()
            orchestrator.setStoryOverlayActive(false)
        }
        storyLayer.present(fadeIn: false) {
            FloaterStoryHeroLayer(
                state: state, orchestrator: orchestrator, hero: hero,
                onAction: runCanvasAction
            )
        }
    }

    /// The author's canvas, scaled to the window.
    ///
    /// Scaled rather than fitted: the window's box IS the canvas's box — the dashboard
    /// derives the window's aspect ratio from it — so the two differ only by the
    /// uniform scale between design units and this device's points. Going through
    /// `CampaignCanvasView` instead would re-fit the canvas against the viewport, which
    /// is the screen rather than this window.
    ///
    /// The width is passed in rather than read from `UIScreen`, and the post-scale
    /// `.frame` is not optional. `scaleEffect` does not change a view's layout size, so
    /// without that frame the stage lays out at its authored size and is *centred*
    /// inside the window's box — which offsets every child's hit region from where it
    /// is drawn, so taps on a button land next to it. This is the same three-modifier
    /// idiom `CampaignCanvasView` uses, for the same reason.
    private func windowBox(width: CGFloat) -> some View {
        let scale = width / max(config.canvas.width, 1)
        return CampaignCanvasStage(
            canvas: config.canvas,
            authoredCornerRadius: 0,
            isDark: isDark,
            showBackground: true,
            onAction: runCanvasAction,
            // Only elements act: an empty canvas falls through to the shield
            // below, which opens the story when this window has one and does
            // nothing when it is a gamification entry; a button or tap region
            // on the same canvas still takes its own touch, because children
            // opt into hit testing individually.
            backgroundTakesTouches: false
        )
        .frame(width: config.canvas.width, height: config.canvas.height, alignment: .topLeading)
        .scaleEffect(scale, anchor: .topLeading)
        .frame(
            width: config.canvas.width * scale,
            height: config.canvas.height * scale,
            alignment: .topLeading
        )
        .environment(\.digiaVariables, state.variableContext)
        .environment(\.digiaCampaignKey, state.payload.campaignKey)
        .environment(\.digiaVideoPosters, state.config.videoPosters)
    }

    /// The built-in ×, pinned top-right.
    ///
    /// Always that corner, like the PiP's: on a box this small there is nowhere else for
    /// it to go, and an affordance that moves per campaign is one the user has to re-find.
    private var closeButton: some View {
        Button {
            SDKInstance.shared.floaterStoryReporter.reportFloaterStoryClicked(
                elementId: "floater_close", actionType: "close", ctaRole: "secondary"
            )
            orchestrator.dismiss(.userClose)
        } label: {
            FloaterVectorIcon(glyph: .close)
                .fill(Color.white)
                .frame(
                    width: config.controls.iconSize,
                    height: config.controls.iconSize
                )
                .padding(config.controls.iconSize * 0.3)
                .background(Color.black.opacity(0.55))
                .clipShape(Circle())
        }
        // Inflated to a 44pt target around the unchanged glyph: a 12pt × is too small to hit
        // reliably, and a miss falls through to the canvas tap region and opens the game.
        .frame(width: closeHitSide, height: closeHitSide)
        .contentShape(Rectangle())
        .padding(.top, config.controls.margin.top - closeHitInset)
        .padding(.trailing, config.controls.margin.right - closeHitInset)
    }

    /// Side of the × glyph's own circle.
    private var closeVisualSide: CGFloat { config.controls.iconSize * 1.6 }
    private var closeHitSide: CGFloat { max(44, closeVisualSide) }
    private var closeHitInset: CGFloat { (closeHitSide - closeVisualSide) / 2 }

    /// The ×'s inflated tap box for a window at `activeRect`, which may extend past it.
    private func closeHitRect(in activeRect: CGRect) -> CGRect? {
        guard config.controls.showClose else { return nil }
        return CGRect(
            x: activeRect.maxX - config.controls.margin.right - closeVisualSide - closeHitInset,
            y: activeRect.minY + config.controls.margin.top - closeHitInset,
            width: closeHitSide, height: closeHitSide
        )
    }

    // MARK: - Interaction

    private func openStory() {
        guard !orchestrator.storyOpen, !orchestrator.closing else { return }
        // No whole-card tap: only an authored `Action.showStory` on an element
        // opens the story. A window with no story (a gamification entry) does
        // nothing here — its elements open the game through `Action.openGame`.
        guard config.story != nil else { return }
        SDKInstance.shared.floaterStoryReporter.reportFloaterStoryClicked(
            elementId: "floater_window", actionType: "show_story", ctaRole: "primary"
        )
        orchestrator.openStory()
    }

    /// Runs an authored action from the window's canvas or from inside a story.
    ///
    /// `Action.showStory` opens this floater's story at an authored page, and
    /// `Action.openGame` opens the game of the gamification campaign this
    /// window is the entry of. A tap on the window itself does nothing — there
    /// is no whole-card tap, only element actions.
    private func runCanvasAction(_ request: CampaignCanvasActionRequest) {
        // The click's action is the first that is not `Action.openReels`: a tap that opens reels in a campaign that is not reels
        // is an ordinary tap (P4r2-02), and its URL must not be lost behind the open.
        let action = request.actions.first(where: { !$0.isOpenReels })?.resolved(with: state.variableContext)
        // Which level of the funnel this tap belongs to, decided by where it came from.
        //
        // A story page is a *step*, so a CTA on one reports the way it does in an inline story,
        // with the page it came from. The window is not a step — it is the campaign's only visible
        // surface, the thing the whole showing consists of — so a button the author drew on it is
        // a click on the experience itself, exactly like a tap on the window's empty canvas
        // already was.
        //
        // Exactly one event either way. Emitting both, which is what happened when the action
        // runner reported a step click of its own, put two identically-named "Digia Step Clicked"
        // events on the wire for a single tap on a story page.
        //
        // A tap on a reels entry that opens reels is decided here, synchronously, and sends no generic
        // click whether the open is refused or not: the reels click is the surface's (`reels_open`, once presented). Another campaign type keeps
        // its own click (P4r1-03).
        if SDKInstance.shared.reelsEntryTap(request.actions, payload: state.payload) == .notReels {
            if let step = request.step, step.kind == .storyPage {
                SDKInstance.shared.storyReporter.reportStoryStepClicked(
                    state.payload,
                    itemIndex: step.index + 1,
                    ctaLabel: request.label,
                    actionType: action?.analyticsType,
                    actionUrl: action?.analyticsURL
                )
            } else {
                SDKInstance.shared.floaterStoryReporter.reportFloaterStoryClicked(
                    elementId: request.elementId,
                    actionType: action?.analyticsType ?? "",
                    ctaRole: request.isPrimary ? "primary" : "secondary",
                    ctaLabel: request.label,
                    actionUrl: action?.analyticsURL
                )
            }
        }
        SDKInstance.shared.runFloaterStoryAction(state: state, request: request)
    }

    /// The × button's box, so the shield's tap does not also fire when the × is tapped.
    private func closeButtonRects(activeRect: CGRect) -> [CGRect] {
        closeHitRect(in: activeRect).map { [$0] } ?? []
    }
}

/// The window's size for the given screen.
///
/// Width is a fraction of the screen's shortest side (of the design width on a large screen, see
/// `floaterStoryWindowWidth`) and height follows the authored aspect ratio — which
/// the dashboard derives from the window canvas's own shape, so the box is always the box
/// the author drew. Where it rests is the shared window's `floatingRestingRect`.
private func storyWindowSize(config: FloaterStoryConfig, screenSize: CGSize) -> CGSize {
    let width = floaterStoryWindowWidth(
        screenWidth: screenSize.width,
        screenHeight: screenSize.height,
        widthFraction: config.window.widthFraction,
        designWidth: config.designWidth,
        largeScreen: isLargeScreen(shortestSide: min(screenSize.width, screenSize.height))
    )
    return CGSize(width: width, height: width / config.window.aspectRatio)
}

/// What drives the hero in the story layer from the window: where the window is on the screen,
/// where the grow/collapse is heading, and whether the page overlay and chrome are showing.
///
/// The layer is a hosting controller of its own, so a static snapshot would freeze the hero; the
/// layer observes this instead. The target phase is run by the layer itself, with the same
/// duration and curve as the window's own phase, rather than animated here: an animation
/// belongs to the view tree that draws it.
@MainActor
final class FloaterStoryHeroModel: ObservableObject {
    /// The window's box in screen (global) coordinates.
    @Published var windowRect: CGRect = .zero
    @Published var overlaysVisible = false
    /// 0 is "still the window", 1 is "full screen".
    @Published private(set) var target: CGFloat = 0
    private(set) var duration: TimeInterval = 0

    /// Heads for `phase` over `duration` seconds; zero is instant.
    func run(to phase: CGFloat, duration: TimeInterval) {
        self.duration = duration
        target = phase
    }
}

/// The story floater's hero and viewer, drawn inside the story layer.
///
/// A box grown from the window's rect on the screen to the whole screen (phase 0 to 1) with the
/// viewer inside, clipped through it. The layer stays presented until the collapse has finished,
/// which the window's session decides.
@MainActor
private struct FloaterStoryHeroLayer: View {
    let state: ActiveFloaterStoryState
    @ObservedObject var orchestrator: FloaterStoryOrchestrator
    @ObservedObject var hero: FloaterStoryHeroModel
    let onAction: (CampaignCanvasActionRequest) -> Void
    @ObservedObject private var canvasTheme = CampaignCanvasTheme.shared
    /// A game opened from the story pauses it underneath (AV-14).
    @ObservedObject private var controller = SDKInstance.shared.controller
    @Environment(\.colorScheme) private var colorScheme

    /// This layer's own copy of the story phase, run from `hero`.
    @State private var phase: CGFloat = 0

    private var config: FloaterStoryConfig { state.config }
    private var isDark: Bool { canvasTheme.isDark(colorScheme) }

    var body: some View {
        GeometryReader { geo in
            // The device's screen and insets, as the window computes them.
            let deviceGeometry = activeFloaterWindowGeometry
            let screenSize = deviceGeometry.bounds.size
            // The window's screen rect in this layer's own space. The layer is full-bleed, so the
            // origin is zero in the ordinary case, but it is subtracted rather than assumed.
            let layerOrigin = geo.frame(in: .global).origin
            let window = hero.windowRect.offsetBy(dx: -layerOrigin.x, dy: -layerOrigin.y)
            let heroRect = floaterStoryHeroRect(window: window, screen: screenSize, phase: phase)
            let heroRadius = floaterStoryHeroCornerRadius(
                windowRadius: config.window.cornerRadiusDp, phase: phase)
            let activeTransition = orchestrator.storyOpen
                ? config.behavior.expandTransition
                : config.behavior.collapseTransition
            let heroAlpha = floaterStoryHeroAlpha(type: activeTransition.type, phase: phase)

            ZStack {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture {}

                ZStack(alignment: .topLeading) {
                    Color.black
                    storyViewer(
                        safeAreaInsets: deviceGeometry.safeArea,
                        showsOverlays: hero.overlaysVisible
                    )
                    .frame(width: screenSize.width, height: screenSize.height)
                    .transition(.identity)
                }
                .frame(width: heroRect.width, height: heroRect.height, alignment: .topLeading)
                .clipShape(RoundedRectangle(cornerRadius: heroRadius))
                .position(x: heroRect.midX, y: heroRect.midY)
                .opacity(heroAlpha)
            }
        }
        .ignoresSafeArea()
        .onAppear(perform: runPhase)
        .onChange(of: hero.target) { _ in runPhase() }
    }

    private func runPhase() {
        if hero.duration <= 0 {
            phase = hero.target
        } else {
            withAnimation(floatingEaseInOutQuart(duration: hero.duration)) { phase = hero.target }
        }
    }

    /// The story itself.
    ///
    /// Every story host uses full-bleed bounds and supplies the device insets so media can cover
    /// the screen while authored chrome and page content remain inside the safe area.
    @ViewBuilder
    private func storyViewer(safeAreaInsets: EdgeInsets, showsOverlays: Bool) -> some View {
        if case .story(
            _, let pages, _, _, _, _, let restartOnCompleted, let startMuted, let chrome
        ) = state.config.story {
            // The floater keeps its own `FloaterEvent` vocabulary rather than the inline story's,
            // so it maps only the one interaction that has no equivalent there: reaching the end.
            // Everything else it already reports from the orchestrator.
            CanvasStoryViewer(
                pages: pages,
                chrome: chrome,
                initialIndex: orchestrator.storyInitialIndex,
                restartOnCompleted: restartOnCompleted,
                startMuted: startMuted,
                isDark: isDark,
                onAction: onAction,
                onDismiss: { orchestrator.closeStory() },
                showsOverlays: showsOverlays,
                safeAreaInsets: safeAreaInsets,
                // A game opened from the story's CTA, or a nudge, survey or guide over it: the
                // story holds underneath and resumes where it stopped (#438, AV-14).
                playbackAllowed: !controller.gameOpen && !orchestrator.obscured
            )
            .environment(\.digiaVariables, state.variableContext)
            .environment(\.digiaCampaignKey, state.payload.campaignKey)
            .environment(\.digiaVideoPosters, state.config.videoPosters)
            // Two vocabularies, and the split is by subject rather than by campaign type.
            //
            // `FloaterEvent` describes the *window's* life — it appeared, it was tapped, it was
            // dragged, the showing ended. `StoriesEvent` describes the *story's* — which page is
            // showing, which one the viewer left on, whether they reached the end. A story opened
            // from a floating window is the same story a rail opens, so it reports the same way,
            // and the two funnels stay comparable.
            //
            // The wire event names are unchanged by this: "Digia Step Viewed" already fired once
            // when the story opened, and now fires once per page — the first of which is that same
            // open. So this adds granularity rather than replacing a signal.
            .environment(\.canvasInteractions, CanvasInteractionReporter { interaction in
                let payload = state.payload
                switch interaction {
                case let .storyPageViewed(index, total):
                    SDKInstance.shared.storyReporter.reportStoryStepViewed(
                        payload, itemIndex: index + 1, itemTotal: total
                    )
                case let .storyPageDismissed(index, _, watchMs):
                    SDKInstance.shared.storyReporter.reportStoryStepDismissed(
                        payload, itemIndex: index + 1, watchMs: watchMs.map(Int64.init))
                case let .storyCompleted(total, timing):
                    SDKInstance.shared.storyReporter.reportStoryCompleted(
                        payload, itemTotal: total, timeToCompleteMs: timing.timeToCompleteMs.map(Int64.init),
                        engagedMs: timing.engagedMs.map(Int64.init)
                    )
                    // And the floater's own serving signal, which is what a
                    // `stopOn: experienceCompleted` frequency rule retires on.
                    SDKInstance.shared.floaterStoryOrchestrator.complete()
                // The window's tap already reports the open as an experience click, so a second
                // one here would double-count it.
                case .storyOpened, .carouselSlideViewed, .carouselRailViewed:
                    break
                }
            })
        }
    }
}
