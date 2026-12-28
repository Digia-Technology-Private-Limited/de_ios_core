import SwiftUI

/// The SDK's one logging style — see ``DigiaLogger``.
private let log = DigiaLogger()

/// The reels layer, mounted once in `DigiaHost` beside the nudge layer (reels plan I7; Android `ReelsRenderer`):
/// presents the player the reels surface holds in the one `StoryLayer` every story opens in, so it opens above a
/// floater, a nudge's window or the host. It draws nothing itself.
///
/// **One open, one player.** The open lives in the surface (``ReelsPlayerShowing``), not here. The layer's content is
/// built per open and keys ``ReelsPlayer`` by the open's token, so a second open never reuses the first one's
/// session (the player's model is fixed at its first init).
///
/// **Closing.** The SDK's close button, an overlay `Action.dismiss`, the hardware Escape key and VoiceOver's escape
/// gesture all end in ``ReelsSurface/closePlayer(token:reason:)`` (idempotent per open). iOS has no back button; a
/// vertical swipe pages the reels, so there is no swipe-down dismissal. A layer the app took down (it presented
/// over or replaced its root) ends the open as `cancelled`.
@MainActor
struct ReelsRenderer: View {
    @ObservedObject private var surface: ReelsSurface
    @Environment(\.self) private var environment
    @State private var layer = StoryLayer()
    /// The open the layer shows now.
    @State private var presentedToken: Int64?

    init(surface: ReelsSurface = SDKInstance.shared.reelsSurface) {
        _surface = ObservedObject(wrappedValue: surface)
    }

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onAppear(perform: sync)
            .onChange(of: surface.player?.token) { _ in sync() }
            .onDisappear {
                // The host left the screen: nothing draws the open any more, and a blocking occupant with no
                // layer must not stay behind.
                layer.dismiss()
                if let token = presentedToken { surface.closePlayer(token: token, reason: .cancelled) }
                presentedToken = nil
            }
    }

    private func sync() {
        guard let showing = surface.player else {
            if presentedToken != nil {
                presentedToken = nil
                layer.dismiss()
            }
            return
        }
        guard presentedToken != showing.token else { return }
        presentedToken = showing.token
        let token = showing.token
        let surface = surface
        layer.onEndedOutside = { [self] in
            presentedToken = nil
            surface.closePlayer(token: token, reason: .cancelled)
        }
        let layerEnvironment = StoryLayerEnvironment(environment)
        let presented = layer.present(
            fadeIn: true, onEscape: { surface.closePlayer(token: token, reason: .backGesture) }
        ) {
            ReelsPlayerLayerContent(showing: showing, surface: surface, environment: layerEnvironment)
        }
        if presented {
            // The open returned before the layer presented: the entry's click (`reels_open`) goes out now.
            surface.playerPresented(token: token)
        } else {
            presentedToken = nil
            surface.playerRefused(token: token, cause: layer.refusal ?? "no screen to present from")
        }
    }
}

/// What the story layer shows for one open: the player, with the campaign's own variables, key and posters (the layer
/// is a controller of its own and inherits nothing from the view that presented it).
private struct ReelsPlayerLayerContent: View {
    let showing: ReelsPlayerShowing
    let surface: ReelsSurface
    let environment: StoryLayerEnvironment

    var body: some View {
        content.shieldRenderPoint(.reels, showing.payload)
    }

    private var content: some View {
        environment.apply(
            to: ReelsPlayer(
                reels: showing.config.reels, startIndex: showing.startIndex, config: showing.config.player,
                chrome: showing.config.chrome, videoPosters: showing.config.videoPosters,
                host: ReelsPlayerHost(
                    onDismiss: { [surface, token = showing.token] reason in
                        surface.closePlayer(token: token, reason: reason)
                    },
                    onHandoverJoined: { [surface, token = showing.token] in surface.handoverJoined(token: token) },
                    handoverHeld: { [weak showing] in showing?.holdsHandover ?? false },
                    observer: showing.stats,
                    onAction: { [surface, weak showing] page, request in
                        if let showing { surface.onPlayerAction(showing, page: page, request: request) }
                    }),
                handedOverIndex: showing.handedOverIndex
            )
            .id(showing.token)
            .environment(\.digiaVariables, showing.variables)
            .environment(\.digiaCampaignKey, showing.payload.campaignKey)
        )
        // The `direct` entry is shown when its player first draws, whatever the video does (PRD §8): a loading or
        // offline player keeps its spinner and no watchdog takes it off. Idempotent per open.
        .onAppear { surface.markPlayerShown(token: showing.token) }
    }
}
