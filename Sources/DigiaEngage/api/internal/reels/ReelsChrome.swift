import SwiftUI

/// The SDK's own close and mute are the floater's button (white on black 55 %): a 32 pt disc with a 48 pt touch target.
private let chromeButtonDisc: CGFloat = 32
private let chromeButtonTouch: CGFloat = 48

/// The chrome drawn once over every reel (reels plan I6, P9; port of Android `ReelsChromeLayer`): the marketer's chrome
/// canvas, and the SDK's own close and mute for whatever it lacks. The canvas's `storyClose` and `storyMute` widgets
/// work through the story viewer's environment, so a placed close closes the player and a placed mute flips the
/// session's mute. Without a visible close widget or a visible `Action.dismiss` element (``chromeProvidesClose(_:)``)
/// the SDK draws its close at the top right (physical, also in right-to-left), so the person can always leave. The
/// mute goes beside it (top left when the chrome brought its own close, so the two never overlap, O20).
///
/// **In the `inSlot` player (D16, D22a)** the marketer's chrome canvas is not drawn and there is never a close. The mute is the
/// campaign's authored `storyMute` (``CampaignCanvasMuteButton``: its rect, colours and `visible`, drawn with the shared button as full
/// screen does), none when it is authored `visible: false`, and the SDK's own at the top right when the chrome has no `storyMute`.
struct ReelsChromeLayer: View {
    let chrome: CampaignCanvas?
    var embedded = false
    /// The `inSlot` player's authored mute (D22a); nil: the chrome has none, the SDK's default mute.
    var slotMute: CampaignCanvasMuteButton?
    /// The reels: the SDK's mute and the chrome's `storyMute` draw nothing while the settled reel is an image (D17).
    var reels: [Reel] = []
    @ObservedObject var session: ReelsSession
    /// Where the safe area is: the chrome lives inside it.
    @ObservedObject var state: ReelsPlayerState
    let isDark: Bool
    let onClose: @MainActor () -> Void
    let onAction: (CampaignCanvasActionRequest) -> Void

    var body: some View {
        let chrome = embedded ? nil : chrome
        // Decided by the settled reel only: it changes once per settle, never during a drag.
        let muteHidden = reels.indices.contains(session.index) && reels[session.index].isImage
        let defaultClose = !embedded && !chromeProvidesClose(chrome)
        // D22a: an authored slot mute replaces the SDK's own (drawn at its rect, or at the default place when its rect is unreadable);
        // `visible: false` is no mute.
        let authoredMute = embedded ? slotMute : nil
        let defaultMute = !muteHidden && (embedded ? (authoredMute?.visible ?? true) : !chromeProvidesMute(chrome))
        let muteTint = canvasColor(authoredMute?.iconColor, isDark, .white)
        let muteScrim = canvasColor(authoredMute?.backgroundColor, isDark, chromeDefaultScrim)
        let insets = embedded ? EdgeInsets() : state.safeInsets
        let toggleMute: @MainActor () -> Void = { session.chooseMuted(!session.muted) }
        GeometryReader { proxy in
            let width = max(proxy.size.width - insets.leading - insets.trailing, 0)
            let placedMute = authoredMute.flatMap { defaultMute ? $0.place(in: CGSize(width: width, height: proxy.size.height)) : nil }
            ZStack(alignment: .topLeading) {
                if let chrome, width > 0 {
                    let scale = chrome.width > 0 ? width / chrome.width : 1
                    ScaledCanvasStage(
                        canvas: chrome, width: width, height: max(chrome.height * scale, 0), cornerRadius: 0,
                        isDark: isDark, onAction: onAction,
                        // Transparent: the reel shows through.
                        showBackground: false)
                }
                if defaultClose {
                    HStack(spacing: 8) {
                        Spacer(minLength: 0)
                        if defaultMute { muteButton(toggleMute) }
                        closeButton
                    }
                    .padding(8)
                    .frame(width: width)
                } else if let placedMute {
                    muteButton(toggleMute, tint: muteTint, scrim: muteScrim, size: placedMute.size)
                        .frame(width: placedMute.width, height: placedMute.height)
                        .position(x: placedMute.midX, y: placedMute.midY)
                } else if defaultMute {
                    HStack(spacing: 8) {
                        if embedded { Spacer(minLength: 0) }
                        muteButton(toggleMute, tint: muteTint, scrim: muteScrim)
                        if !embedded { Spacer(minLength: 0) }
                    }
                    .padding(8)
                    .frame(width: width)
                }
            }
            .frame(width: width, alignment: .topLeading)
            .padding(.top, insets.top)
            .padding(.leading, insets.leading)
            // The SDK's own buttons sit at physical corners, and so does the canvas (its coordinates are physical).
            .environment(\.layoutDirection, .leftToRight)
            .environment(
                \.canvasStoryViewer,
                CanvasStoryViewerState(
                    index: session.index, pageCount: session.count, progress: 0, muted: session.muted,
                    muteAvailable: !muteHidden, sharedChromeButtons: true,
                    stageScale: chrome.map { $0.width > 0 ? width / $0.width : 1 } ?? 1)
            )
            // trap-safe: run by a SwiftUI button on the main thread
            .environment(\.canvasStoryClose, CanvasStoryCallback(run: { MainActor.assumeIsolated { onClose() } }))
            // trap-safe: run by a SwiftUI button on the main thread
            .environment(\.canvasStoryToggleMute, CanvasStoryCallback(run: { MainActor.assumeIsolated { toggleMute() } }))
        }
    }

    private var closeButton: some View {
        ChromeButton(
            glyph: .close, size: chromeButtonDisc, label: "Close reels", minTouch: chromeButtonTouch,
            action: { onClose() })
    }

    /// The mute: the SDK's 32 pt disc, or (`size`) the authored rect's own size with its 48 pt touch.
    private func muteButton(
        _ toggle: @escaping @MainActor () -> Void, tint: Color = .white, scrim: Color = chromeDefaultScrim, size: CGSize? = nil
    ) -> some View {
        ChromeButton(
            glyph: session.muted ? .volumeOff : .volumeUp, size: size == nil ? chromeButtonDisc : nil, tint: tint, scrim: scrim,
            label: session.muted ? "Unmute reels" : "Mute reels", minTouch: chromeButtonTouch,
            action: { toggle() })
    }
}
