import SwiftUI
internal import DigiaVideoEngine

/// The reels player's content (reels plan I5; Android `ReelsPlayerContent`): the session, the download plan and the
/// pager. One value is one player open: the session, the mute and the plan start fresh each time it appears.
/// ``ReelsRenderer`` presents it in `StoryLayer`.
///
/// `startIndex` is the reel it opens at (already clamped by P7; clamped again here, never a failure). `chrome` is the
/// canvas drawn once over the pager (nil: the SDK's own close alone, P9). `content` nil draws the real page
/// (``ReelsVideoPage``); a test passes its own. `videoPosters` is for a player with no presenting view (a `direct` entry
/// opened by a trigger): the posters reach the overlay's and the chrome's own videos only through the environment, so
/// the entry hands in the campaign's (P0r3-08); nil keeps the presenting view's.
///
/// **Handover (P11).** `handedOverIndex` is the reel whose player a rail tile holds under the same
/// pool key: that page mounts in the first frame, joins the held player (it opens with no start of its own, so the
/// playhead is kept: no black frame, no restart) and tells the host once it has (``ReelsPlayerHost/onHandoverJoined``).
///
/// **Embedded (D16).** With `embedded` the same player is the `inSlot` player: at the slot's size, in the page, never full
/// screen. No close, no escape action, no safe area, no marketer's chrome canvas (only the campaign's authored mute, or the SDK's top right, D22a); a tap toggles the
/// sound. It holds players only while the slot is ``ReelsEmbedded/active``; an idle slot gives every player back and shows
/// posters, and the settled reel resumes where it was when it plays again.
///
/// **Backgrounding, scene and size changes.** iOS has no activity recreate. The session lives as long as the view,
/// so the app in the background keeps everything: the reel pauses where it is and plays on from there. A size change
/// (rotation, a scene resize) re-lays the pager out pinned to the settled page.
/// What turns ``ReelsPlayer`` into the `inSlot` player (D16; Android `ReelsEmbedded`). `active`: the slot plays now (at least
/// half visible, nothing covers it, started, and it holds the slot turn); `started`: false on a metered network until the
/// first tap (posters only, no player, no download); `tap`: the slot's own part of a tap (take the slot turn, mark started); it returns whether the slot was playing before the tap.
struct ReelsEmbedded {
    var active: Bool
    /// The settled failure can be visible while another slot holds the playback turn.
    var exposed: Bool
    var started: Bool
    var tap: () -> Bool
}

struct ReelsPlayer: View {
    @StateObject private var model: ReelsPlayerModel
    private let embedded: ReelsEmbedded?
    /// Keeps the screen awake while the FULL-SCREEN player is shown (D24 6); the `inSlot` player does not.
    private let awake: ScreenAwake
    private let content: ReelsPageContent?
    private let chrome: CampaignCanvas?
    /// The campaign's authored `storyMute` for the `inSlot` player (D22a).
    private let slotMute: CampaignCanvasMuteButton?
    private let videoPosters: VideoPosters?
    /// The "network class changed" poll: the plan is driven again when the link turned slow, fast or metered.
    /// `@State`, so a parent that rebuilds this view keeps the one timer instead of starting another.
    @State private var networkPoll = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    @Environment(\.self) private var environment
    @Environment(\.mediaServices) private var services
    @Environment(\.digiaCampaignKey) private var campaignKey
    @Environment(\.digiaVariables) private var variables
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.volumeObserver) private var volume
    @ObservedObject private var theme = CampaignCanvasTheme.shared
    @Environment(\.storySlowNetwork) private var slowOverride
    @Environment(\.storyPlaybackAllowed) private var layerPlaybackAllowed
    @State private var applicationActive = UIApplication.shared.applicationState != .background

    init(
        reels: [Reel], startIndex: Int, config: ReelsPlayerConfig, chrome: CampaignCanvas? = nil,
        videoPosters: VideoPosters? = nil, host: ReelsPlayerHost = ReelsPlayerHost(),
        content: ReelsPageContent? = nil, handedOverIndex: Int? = nil, embedded: ReelsEmbedded? = nil,
        awake: ScreenAwake = .shared, memory: ReelsSlotMemory? = nil
    ) {
        self.awake = awake
        _model = StateObject(
            wrappedValue: ReelsPlayerModel(
                reels: reels, startIndex: startIndex, config: config, host: host, handedOverIndex: handedOverIndex,
                embedded: embedded != nil, memory: memory))
        self.embedded = embedded
        self.chrome = chrome
        slotMute = config.muteButton
        self.videoPosters = videoPosters
        self.content = content
    }

    var body: some View {
        var layerEnvironment = StoryLayerEnvironment(environment)
        if let videoPosters { layerEnvironment.videoPosters = videoPosters }
        let pageContent: ReelsPageContent = content ?? { [model] input, callbacks in
            input.reel.isImage
                ? AnyView(ReelsImagePage(input: input, callbacks: callbacks, env: model.pageEnv))
                : AnyView(ReelsVideoPage(input: input, callbacks: callbacks, env: model.pageEnv))
        }
        let isEmbedded = embedded != nil
        return ZStack {
            ReelsPager(
                model: model, namespace: campaignKey, environment: layerEnvironment, content: pageContent,
                embedded: isEmbedded)
            // A slot waiting for its first tap (metered) shows the poster alone.
            if embedded?.started ?? true {
                ReelsChromeLayer(
                    chrome: chrome, embedded: isEmbedded, slotMute: slotMute, reels: model.reels, session: model.session, state: model.state,
                    isDark: theme.isDark(colorScheme), onClose: { model.close(.userClose) },
                    onAction: { request in model.runPageAction(model.session.index, request, fromChrome: true) }
                )
                // The chrome sits beside the pager, not inside it: a player with no presenting view hands its posters to both.
                .environment(\.digiaVideoPosters, videoPosters ?? environment.digiaVideoPosters)
            }
        }
        .modifier(ReelsPlayerFrame(
            embedded: isEmbedded, onEscape: { [model] in model.close(.backGesture) },
            onMove: { [model] step in model.session.requestMove(model.session.index + step) }))
            .onAppear {
                model.setContext(variables: variables, campaignKey: campaignKey)
                model.setPlaybackAllowed(playbackAllowed)
                if let embedded { model.setEmbedded(started: embedded.started, tap: embedded.tap) }
                model.playerAppeared()
                if embedded?.active == true { model.slotActivated() }
                if embedded?.active ?? true {
                    model.start(services: services, namespace: campaignKey, slow: reelsSlowSource(override: slowOverride))
                    model.startVolumeWatch(volume)
                }
            }
            .onDisappear {
                model.stop()
                model.stopVolumeWatch()
            }
            .keepsScreenAwake(embedded == nil, awake: awake)
            .onChange(of: layerPlaybackAllowed) { _ in model.setPlaybackAllowed(playbackAllowed) }
            .onChange(of: applicationActive) { _ in model.setPlaybackAllowed(playbackAllowed) }
            .onChange(of: embedded?.exposed) { exposed in
                if exposed == true { model.slotExposed() }
            }
            .onChange(of: embedded?.active) { active in
                guard let active else { return }
                model.setPlaybackAllowed(active)
                if active {
                    model.slotActivated()
                    model.start(services: services, namespace: campaignKey, slow: reelsSlowSource(override: slowOverride))
                    model.startVolumeWatch(volume)
                } else {
                    model.releasePlayers()
                    model.stopVolumeWatch()
                }
            }
            .onChange(of: embedded?.started) { started in
                if let started, let embedded { model.setEmbedded(started: started, tap: embedded.tap) }
            }
            // Only the background pauses (D24-3): a Control Center or notification shade pull, or another app's PiP, resigns active
            // without leaving, and the reel plays on with its sound.
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
                applicationActive = false
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                applicationActive = true
            }
            .onReceive(networkPoll) { _ in
                guard ShieldPoint.pass(.reels, .timer, SDKInstance.shared.reelsSurface.player?.payload) else { return }
                model.replanIfNetworkChanged()
            }
    }

    /// Whether the pages may play: nothing covers the layer and the app is in front. A slot plays while it is active, which
    /// already means nothing covers it and the app is in front (its exposure and cover probes).
    private var playbackAllowed: Bool {
        embedded?.active ?? (layerPlaybackAllowed && applicationActive)
    }
}

/// The player's frame: full screen edge to edge on a black ground, or (the `inSlot` player) at the slot's own size, clipped
/// to it, with no escape action: iOS has no back button, and a slot has nothing to leave.
private struct ReelsPlayerFrame: ViewModifier {
    let embedded: Bool
    let onEscape: () -> Void
    /// A move of `step` reels (VoiceOver's actions in the slot).
    let onMove: (Int) -> Void

    func body(content: Content) -> some View {
        if embedded {
            content
                .background(Color.black)
                .clipped()
                // VoiceOver: the mute button toggles the sound; the slot's own actions change the reel (a swipe past the
                // first or last reel does nothing there, and the page's own scrolling is the host's).
                .accessibilityElement(children: .contain)
                .accessibilityAction(named: "Next reel") { onMove(1) }
                .accessibilityAction(named: "Previous reel") { onMove(-1) }
                .accessibilityIdentifier("ReelsInSlotPlayer")
        } else {
            content
                // The pager fills the screen: a scroll view ignores the bottom safe area, or pages rest off their position. The
                // safe area the overlay and the chrome keep to is read by the pager's own controller (``ReelsPlayerModel/setSafeInsets(_:)``).
                .ignoresSafeArea()
                .background(Color.black.ignoresSafeArea())
                // iOS has no back button: VoiceOver's escape gesture is the back (the same idempotent close).
                .accessibilityAction(.escape, onEscape)
        }
    }
}
