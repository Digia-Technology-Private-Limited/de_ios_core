import SwiftUI

/// The named places fault injection can fail (contract §8). In a release build
/// every check is a constant and compiles away.
@MainActor
enum ShieldPoint {
    enum Phase: String { case callback, timer }

    /// False when an armed fault fired here: the shield has handled it and the
    /// caller must not go on.
    static func pass(
        _ surface: ShieldSurface, _ phase: Phase, _ payload: CEPTriggerPayload?,
        file: String = #fileID, function: String = #function, line: Int = #line
    ) -> Bool {
#if DEBUG || DIGIA_FAULT_INJECTION
        guard let arm = DigiaFault.consume("\(surface.rawValue).\(phase.rawValue)", campaignKey: payload?.campaignKey)
        else { return true }
        CrashShield.handleFailure(
            source: phase == .timer ? .timer : .callback, error: DigiaFault.error(for: arm),
            surface: surface, campaign: payload.map(ShieldCampaign.init),
            site: shieldSite(file: file, function: function, line: line))
        return false
#else
        return true
#endif
    }

    /// The SDK-wide points (`api.setUserId`, `storage.read`, …). Not tied to a campaign.
    static func pass(_ point: String, source: ShieldSource) -> Bool {
#if DEBUG || DIGIA_FAULT_INJECTION
        guard let arm = DigiaFault.consume(point, campaignKey: nil) else { return true }
        CrashShield.handleFailure(source: source, error: DigiaFault.error(for: arm), site: point)
        return false
#else
        return true
#endif
    }
}

/// What a surface draws when it cannot draw its campaign: nothing, and a render
/// failure reported once it is in the tree (never from inside `body`), so the
/// campaign is closed rather than left blank.
struct ShieldRenderFailureView: View {
    let surface: ShieldSurface
    let payload: CEPTriggerPayload?
    let error: any Error
    let site: String

    init(
        surface: ShieldSurface, payload: CEPTriggerPayload?, error: any Error = DigiaRenderFailure(),
        file: String = #fileID, function: String = #function, line: Int = #line
    ) {
        self.surface = surface
        self.payload = payload
        self.error = error
        self.site = shieldSite(file: file, function: function, line: line)
    }

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onAppear {
                CrashShield.handleFailure(
                    source: .render, error: error, surface: surface,
                    campaign: payload.map(ShieldCampaign.init), site: site)
            }
    }
}

extension View {
    /// The `<surface>.render` fault point: armed, the surface takes its
    /// cannot-render path instead of drawing.
    @MainActor @ViewBuilder
    func shieldRenderPoint(
        _ surface: ShieldSurface, _ payload: CEPTriggerPayload?,
        file: String = #fileID, line: Int = #line
    ) -> some View {
#if DEBUG || DIGIA_FAULT_INJECTION
        if DigiaFault.isArmed("\(surface.rawValue).render", campaignKey: payload?.campaignKey) {
            ShieldInjectedRenderFailure(
                surface: surface, payload: payload, site: shieldSite(file: file, function: "render", line: line))
        } else {
            self
        }
#else
        self
#endif
    }
}

#if DEBUG || DIGIA_FAULT_INJECTION
/// Uses up the fault's count as it appears, not in `body`, which runs any number of times.
private struct ShieldInjectedRenderFailure: View {
    let surface: ShieldSurface
    let payload: CEPTriggerPayload?
    let site: String

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onAppear {
                guard let arm = DigiaFault.consume("\(surface.rawValue).render", campaignKey: payload?.campaignKey)
                else { return }
                CrashShield.handleFailure(
                    source: .render, error: DigiaFault.error(for: arm), surface: surface,
                    campaign: payload.map(ShieldCampaign.init), site: site)
            }
    }
}
#endif
