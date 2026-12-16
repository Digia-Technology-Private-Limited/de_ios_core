import SwiftUI
internal import DigiaVideoEngine

/// The reels player's content (reels plan I5; Android `ReelsPlayerContent`): the session, the download plan and the
/// pager. One value is one player open: the session, the mute and the plan start fresh each time it appears. The
/// entry point I7 presents in `StoryLayer`; no entry opens it yet.
///
/// `startIndex` is the reel it opens at (already clamped by P7; clamped again here, never a failure).
///
/// **Backgrounding, scene and size changes.** iOS has no activity recreate. The session lives as long as the view,
/// so the app in the background keeps everything: the reel pauses where it is and plays on from there. A size change
/// (rotation, a scene resize) re-lays the pager out pinned to the settled page.
struct ReelsPlayer: View {
    @StateObject private var model: ReelsPlayerModel
    private let content: ReelsPageContent
    /// The "network class changed" poll: the plan is driven again when the link turned slow, fast or metered.
    private let networkPoll = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    @Environment(\.self) private var environment
    @Environment(\.mediaServices) private var services
    @Environment(\.digiaCampaignKey) private var campaignKey
    @Environment(\.storySlowNetwork) private var slowOverride
    @Environment(\.storyPlaybackAllowed) private var layerPlaybackAllowed
    @State private var applicationActive = UIApplication.shared.applicationState == .active

    init(
        reels: [Reel], startIndex: Int, config: ReelsPlayerConfig,
        content: @escaping ReelsPageContent = { input, callbacks in
            AnyView(DefaultReelsPage(input: input, callbacks: callbacks))
        }
    ) {
        _model = StateObject(wrappedValue: ReelsPlayerModel(reels: reels, startIndex: startIndex, config: config))
        self.content = content
    }

    var body: some View {
        ReelsPager(
            model: model, namespace: campaignKey, environment: StoryLayerEnvironment(environment), content: content)
            // The pager fills the screen: a scroll view ignores the bottom safe area, or pages rest off their position.
            .ignoresSafeArea()
            .background(Color.black.ignoresSafeArea())
            .onAppear {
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
