import Foundation

/// On an SDK failure, closes only the campaign that failed, settles its CEP
/// presentation and records the failure. The SDK stays alive: nothing is
/// blocklisted, and the same campaign shows again when it is triggered again.
///
/// Swift traps cannot be caught here (they are read on a later launch, see
/// ``CrashDiagnostics``). Host and plugin code is never wrapped: its crash is
/// its own.
@MainActor
enum CrashShield {
    /// A test's SDK instance; production uses ``SDKInstance/shared``.
    static var sdkOverride: SDKInstance?

    /// Records the failure off the main thread. Set by ``install(healthSink:)``.
    static var recordSink: ((ShieldFailure) -> Void)?

    private static var handling = false

    private static var sdk: SDKInstance { sdkOverride ?? SDKInstance.shared }

    static func install(healthSink: HealthSink) {
        CrashRecordStore.healthSink = healthSink
        recordSink = { failure in
            Task.detached(priority: .utility) { CrashRecordStore.persist(failure) }
        }
        CrashRecordStore.installExceptionHandler()
        CrashDiagnostics.install()
#if DEBUG || DIGIA_FAULT_INJECTION
        DigiaFault.armFromEnvironment()
#endif
    }

    /// One failure in SDK code. Safe to call from a render callback: the
    /// dismissal is posted to the main queue, never run inside the caller.
    static func handleFailure(
        source: ShieldSource, error: any Error, surface: ShieldSurface? = nil,
        campaign: ShieldCampaign? = nil, site: String? = nil
    ) {
        // A cancelled task is normal teardown.
        if error is CancellationError || handling { return }
        handling = true
        defer { handling = false }
        let errorName = ShieldErrorName.of(error)
        DigiaLogger().e(
            "Shield caught an SDK failure",
            extras: ["source": source.rawValue, "error": errorName])

        let sdk = sdk
        let attribution = CampaignAttribution.attribute(
            occupants: sdk.shieldOccupants(), hint: campaign, mark: CampaignMark.current,
            surface: surface, isRender: source == .render)
        if !attribution.targets.isEmpty {
            DispatchQueue.main.async {
                // trap-safe: on DispatchQueue.main
                MainActor.assumeIsolated { sdk.dismissCampaignsForFailure(attribution.targets) }
            }
        }
        recordSink?(
            ShieldFailure(
                source: source,
                errorName: errorName,
                // An ObjC exception carries its own throw-site stack. A Swift
                // error carries none, and the stack here is the catch site's.
                sdkFrames: (error as? ObjCExceptionFailure)?.frames ?? [site].compactMap { $0 },
                campaignKey: attribution.campaignKey,
                surfaceType: attribution.surface?.wire,
                attribution: attribution.by))
    }

    /// Runs one leaf UIKit/Foundation call that can raise `NSException`
    /// (nothing else goes inside). False when it raised.
    @discardableResult
    static func leaf(
        _ source: ShieldSource, surface: ShieldSurface? = nil, campaign: ShieldCampaign? = nil,
        _ call: () -> Void
    ) -> Bool {
        guard let raised = ObjCGuard.run(call) else { return true }
        handleFailure(source: source, error: raised, surface: surface, campaign: campaign)
        return false
    }

    static func resetForTesting() {
        handling = false
        sdkOverride = nil
        recordSink = nil
        CrashRecordStore.resetForTesting()
    }
}
