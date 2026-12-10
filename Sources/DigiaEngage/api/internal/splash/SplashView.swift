import SwiftUI

/// The splash canvas, no actions. `none`: background and content full bleed. `insetContent`: background
/// full bleed, content inside the safe areas. `insetSurface`: background and content inside the safe
/// areas, over an opaque black backdrop so the host never shows through the bars. Sized from the splash window's own bounds, never from the host's key window.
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
            let safe = config.safeAreaMode == .none ? EdgeInsets() : insets
            let insetSurface = config.safeAreaMode == .insetSurface
            let safeSize = CGSize(
                width: max(1, geometry.size.width - safe.leading - safe.trailing),
                height: max(1, geometry.size.height - safe.top - safe.bottom))
            ZStack {
                if insetSurface { Color.black }
                CampaignCanvasBackgroundView(paint: config.canvas.background)
                    .frame(
                        width: insetSurface ? safeSize.width : geometry.size.width,
                        height: insetSurface ? safeSize.height : geometry.size.height)
                    .clipped()
                    .padding(insetSurface ? EdgeInsets(top: safe.top, leading: safe.leading, bottom: safe.bottom, trailing: safe.trailing) : EdgeInsets())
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
