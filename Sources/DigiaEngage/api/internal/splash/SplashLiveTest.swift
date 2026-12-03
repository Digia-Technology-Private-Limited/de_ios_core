import UIKit

/// The SDK's one logging style — see ``DigiaLogger``.
private let log = DigiaLogger()

/// Why a splash live test did not show. `code` is the pinned reason the dashboard shows.
struct SplashLiveTestFailure: Error {
    let code: DiagnosticReason
    let message: String
}

extension SplashController {
    /// The dashboard's "test on device" for a splash. It shows now on the foreground screen and also
    /// writes the test slot, so the next cold start shows it once more, from the cache, and clears it.
    /// Both shows send no analytics, skip the audience gate and the owner check, and leave the chosen
    /// slot alone. `onShown` is the live-test `shown` ack, sent at the first draw of the immediate show.
    func showNow(
        campaign: [String: Any],
        designTokens: [String: Any]?,
        themeMode: DigiaThemeMode,
        fontFamily: String?,
        onShown: @escaping @MainActor () -> Void
    ) async -> Result<Void, SplashLiveTestFailure> {
        guard #available(iOS 17, *) else {
            return .failure(.init(code: TimelineReason.splashSkipped, message: "splash needs iOS 17"))
        }
        guard phase != .showing, phase != .leaving else {
            return .failure(.init(code: DropReason.surfaceBusy, message: "a splash is already showing"))
        }
        // The foreground screen is checked before the downloads, so a test with nowhere to show fails at once.
        guard let scene = ViewControllerUtil.findWindowScene(), scene.activationState == .foregroundActive else {
            log.w("Splash live test — no foreground screen", stage: .render,
                  reason: TimelineReason.splashSkipped, extras: ["why": "no_host"])
            return .failure(.init(code: TimelineReason.splashSkipped, message: "no foreground screen to show the splash on"))
        }
        guard let campaignJSON = try? JSONSerialization.data(withJSONObject: campaign) else {
            return .failure(.init(code: TimelineReason.malformedCampaignSkipped, message: "campaign could not be read"))
        }
        let tokensJSON = designTokens.flatMap { try? JSONSerialization.data(withJSONObject: $0) }
        let entry = SplashEntry(
            id: campaign["id"] as? String ?? campaign["_id"] as? String ?? "live-test",
            campaignKey: campaign["campaignKey"] as? String ?? "live_test", updatedAt: nil, ownerUserId: nil,
            audienceGated: false, configFile: "", themeMode: themeMode.rawValue, fontFamily: fontFamily,
            assets: [:], isTest: true)
        let published = await store.publish(
            slot: .test, entry: entry, campaignJSON: campaignJSON, designTokensJSON: tokensJSON,
            download: SplashDownloader.download)
        if case .failure(let failure) = published {
            log.w("Splash live test download failed (cause=\(String(describing: failure)))", stage: .fetch,
                  reason: TimelineReason.splashDownloadFailed, extras: ["cause": String(describing: failure)])
            return .failure(.init(code: TimelineReason.splashDownloadFailed, message: String(describing: failure)))
        }
        guard phase != .showing, phase != .leaving,
              let loaded = store.loadValid(.test), let config = parseForLiveTest(loaded) else {
            return .failure(.init(code: TimelineReason.malformedCampaignSkipped, message: "splash could not be shown"))
        }
        liveTestShown = onShown
        showTest(loaded: loaded, config: config, scene: scene)
        return .success(())
    }
}
