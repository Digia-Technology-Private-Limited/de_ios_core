import SwiftUI

/// The splash canvas: the authored background full bleed, the content inset by the safe areas only
/// when `safeAreaMode` is `insetContent`, no actions. Sized from the splash window's own bounds, never from the host's key window.
struct SplashView: View {
    let config: SplashConfig
    let campaignKey: String
    @ObservedObject var gate: SplashGateReporter

    var body: some View {
        // The outer reader respects the safe area so it sees the real insets; the inner one ignores it
        // (which zeroes its own `safeAreaInsets`) to size the canvas full bleed.
        GeometryReader { outer in
        let insets = outer.safeAreaInsets
        GeometryReader { geometry in
            let safe = config.safeAreaMode == .insetContent ? insets : EdgeInsets()
            let safeSize = CGSize(
                width: max(1, geometry.size.width - safe.leading - safe.trailing),
                height: max(1, geometry.size.height - safe.top - safe.bottom))
            ZStack {
                CampaignCanvasBackgroundView(paint: config.canvas.background)
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .clipped()
                CampaignCanvasView(
                    canvas: config.canvas,
                    surface: config.surface,
                    designWidth: config.designWidth,
                    runtimeViewportWidth: geometry.size.width,
                    availableSize: safeSize,
                    onAction: { _ in },
                    showBackground: false,
                    largeScreen: isLargeScreen(shortestSide: min(geometry.size.width, geometry.size.height))
                )
                .frame(width: safeSize.width, height: safeSize.height)
                .clipped()
                .padding(EdgeInsets(top: safe.top, leading: safe.leading, bottom: safe.bottom, trailing: safe.trailing))
                .opacity(gate.revealed ? 1 : 0)
                .animation(.linear(duration: 0.2), value: gate.revealed)
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .ignoresSafeArea()
        }
        .environment(\.digiaCampaignKey, campaignKey)
        .environment(\.digiaVariables, nil)
        .environment(\.digiaSplashPlayback, true)
        .environment(\.digiaSplashGate, gate)
    }
}
