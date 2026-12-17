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
/// **Handover (P11).** `handedOverIndex` is the reel whose player an `inSlot` preview or a rail tile holds under the same
/// pool key: that page mounts in the first frame, joins the held player (it opens with no start of its own, so the
/// playhead is kept: no black frame, no restart) and tells the host once it has (``ReelsPlayerHost/onHandoverJoined``).
///
/// **Backgrounding, scene and size changes.** iOS has no activity recreate. The session lives as long as the view,
/// so the app in the background keeps everything: the reel pauses where it is and plays on from there. A size change
/// (rotation, a scene resize) re-lays the pager out pinned to the settled page.
struct ReelsPlayer: View {
    @StateObject private var model: ReelsPlayerModel
    private let content: ReelsPageContent?
    private let chrome: CampaignCanvas?
    private let videoPosters: VideoPosters?
    /// The "network class changed" poll: the plan is driven again when the link turned slow, fast or metered.
    /// `@State`, so a parent that rebuilds this view keeps the one timer instead of starting another.
    @State private var networkPoll = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    @Environment(\.self) private var environment
    @Environment(\.mediaServices) private var services
    @Environment(\.digiaCampaignKey) private var campaignKey
    @Environment(\.digiaVariables) private var variables
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var theme = CampaignCanvasTheme.shared
    @Environment(\.storySlowNetwork) private var slowOverride
    @Environment(\.storyPlaybackAllowed) private var layerPlaybackAllowed
    @State private var applicationActive = UIApplication.shared.applicationState == .active

    init(
        reels: [Reel], startIndex: Int, config: ReelsPlayerConfig, chrome: CampaignCanvas? = nil,
        videoPosters: VideoPosters? = nil, host: ReelsPlayerHost = ReelsPlayerHost(),
        content: ReelsPageContent? = nil, handedOverIndex: Int? = nil
    ) {
        _model = StateObject(
            wrappedValue: ReelsPlayerModel(
                reels: reels, startIndex: startIndex, config: config, host: host, handedOverIndex: handedOverIndex))
        self.chrome = chrome
        self.videoPosters = videoPosters
        self.content = content
    }

    var body: some View {
        var layerEnvironment = StoryLayerEnvironment(environment)
        if let videoPosters { layerEnvironment.videoPosters = videoPosters }
        let pageContent: ReelsPageContent = content ?? { [model] input, callbacks in
            AnyView(ReelsVideoPage(input: input, callbacks: callbacks, env: model.pageEnv))
        }
        return ZStack {
            ReelsPager(model: model, namespace: campaignKey, environment: layerEnvironment, content: pageContent)
            ReelsChromeLayer(
                chrome: chrome, session: model.session, state: model.state,
                isDark: theme.isDark(colorScheme), onClose: { model.close(.userClose) },
                onAction: { request in model.runPageAction(model.session.index, request, fromChrome: true) }
            )
            // The chrome sits beside the pager, not inside it: a player with no presenting view hands its posters to both.
            .environment(\.digiaVideoPosters, videoPosters ?? environment.digiaVideoPosters)
        }
        // The pager fills the screen: a scroll view ignores the bottom safe area, or pages rest off their position. The
        // safe area the overlay and the chrome keep to is read by the pager's own controller (``ReelsPlayerModel/setSafeInsets(_:)``).
        .ignoresSafeArea()
        .background(Color.black.ignoresSafeArea())
            // iOS has no back button: VoiceOver's escape gesture is the back (the same idempotent close).
            .accessibilityAction(.escape) { model.close(.backGesture) }
            .onAppear {
                model.setContext(variables: variables, campaignKey: campaignKey)
                model.setPlaybackAllowed(layerPlaybackAllowed && applicationActive)
                model.start(services: services, namespace: campaignKey, slow: slowOverride ?? PathSlowNetworkSource.shared)
            }
            .onDisappear { model.stop() }
            .onChange(of: layerPlaybackAllowed) { model.setPlaybackAllowed($0 && applicationActive) }
            .onChange(of: applicationActive) { model.setPlaybackAllowed(layerPlaybackAllowed && $0) }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
                applicationActive = false
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                applicationActive = true
            }
            .onReceive(networkPoll) { _ in model.replanIfNetworkChanged() }
    }
}
