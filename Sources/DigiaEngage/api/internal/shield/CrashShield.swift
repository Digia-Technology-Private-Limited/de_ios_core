import Foundation

/// What the shield knows about one caught failure: the entry-point taxonomy,
/// the error's type name (never message text), the SDK frames that implicate
/// a campaign, whether the failure came from third-party (CEP plugin) code,
/// the implicated campaigns, the dashboard-authored campaign key (nil when
/// unknown — `campaignIds` are delivery ids, never sent, see
/// `HealthEventPayload.campaignKey`), and how the campaign was attributed
/// (`"hint"` when the call-site hint named it rather than the stack).
/// Phase 4 persists this as the crash record.
struct ShieldFailure: Sendable {
    let source: ShieldSource
    let errorName: String
    let sdkFrames: [String]
    let isThirdParty: Bool
    let campaignIds: [String]
    let campaignKey: String?
    let attribution: String?
}

/// The SDK's last line of defence: the host app must never crash because of us.
///
/// On an SDK failure the shield takes only the implicated campaign(s) off the
/// screen and keeps the SDK fully alive: every other campaign keeps rendering,
/// and the same campaign pushed again renders again. Nothing is blocklisted: a
/// second failure is caught, reported and dismissed exactly like the first. It
/// never removes host-owned controls wrapped by SDK anchor views — only
/// SDK-owned overlay/surface state.
///
/// The single coordinator ``EngageShield/onFailure`` calls. Every step below
/// is independently total (no `try`, no force unwrap, no unguarded indexing),
/// so the shield itself can neither throw nor trap; a re-entrancy guard stops
/// a failure raised while handling a failure from looping.
@MainActor
enum CrashShield {
    /// Where the shield reads what is on screen. Production resolves to
    /// ``SDKInstance/shared``; a test sets this to its own instance.
    /// Reset by ``resetForTesting()``.
    static var sdkOverride: SDKInstance?

    /// Persists the failure: set by ``install()`` to write a crash record off
    /// the main thread (and install the chained uncaught-exception handler).
    static var recordSink: ((ShieldFailure) -> Void)?

    /// A failure raised while handling a failure returns at once instead of
    /// recursing (e.g. a throwing `recordSink`, had it been allowed to throw,
    /// or dismissal re-entering the shield). Reset by ``resetForTesting()``.
    private static var handling = false

    private static var sdk: SDKInstance? { sdkOverride ?? SDKInstance.shared }

    /// Handles one entry-point failure: logs, attributes, dismisses the
    /// implicated campaign(s), and hands the failure to ``recordSink``. Never
    /// throws, never traps, never recurses.
    static func handleFailure(source: ShieldSource, error: any Error, campaignHint: String? = nil) {
        guard !handling else { return }
        handling = true
        defer { handling = false }
        // The default log line, kept as the handler's own log (Phase 3 sets
        // the hook to this, replacing the Phase 2 default).
        let errorName = ShieldErrorName.of(error)
        let shieldLog = DigiaLogger()
        shieldLog.e(
            "Shield caught entry-point failure",
            extras: ["source": source.rawValue, "error": errorName]
        )
        let frames: [String] = failureFrames(for: error)
        let thirdParty = source == .cepCallback
        let occupants: [SurfaceOccupant] = currentOccupants()
        let implicated: [SurfaceOccupant] = attributed(occupants: occupants, frames: frames, source: source, hint: campaignHint)
        var seenIds = Set<String>()
        var ids: [String] = []
        for occupant in implicated {
            if seenIds.insert(occupant.cepCampaignId).inserted {
                ids.append(occupant.cepCampaignId)
            }
        }
        if ids.isEmpty, let hint = campaignHint, !hint.isEmpty {
            // The call site knows the crashed delivery even when it left no
            // occupant (a crash between routing and first draw): settle its
            // presentation so the watchdog cannot hang, and forget its marks.
            // `cancelCampaign` no-ops when nothing is live.
            ids.append(hint)
        }
        let failure = ShieldFailure(
            source: source,
            errorName: errorName,
            sdkFrames: frames,
            isThirdParty: thirdParty,
            campaignIds: ids,
            // The dashboard-authored key, never a delivery id: with no
            // occupant there is only the hint's `cepCampaignId`, which must
            // not leak onto the wire (see `HealthEventPayload.campaignKey`).
            campaignKey: implicated.first?.campaignKey,
            // The campaign came from the call-site hint, not the stack —
            // Android's `CrashContextAttribution.ATTRIBUTION` ("context") arm.
            attribution: (campaignHint != nil && implicated.first?.campaignKey != nil) ? "hint" : nil
        )
        dismiss(ids: ids)
        record(failure)
    }

    /// Arms the shield: points ``EngageShield/onFailure`` at
    /// ``handleFailure(source:error:campaignHint:)``, persists each failure
    /// off the main thread, and installs the chained uncaught-exception
    /// handler. Called once from `SDKInstance.initialize(_:)`; idempotent.
    static func install() {
        EngageShield.onFailure = { source, error, campaign in
            handleFailure(source: source, error: error, campaignHint: campaign)
        }
        recordSink = { failure in
            Task.detached(priority: .utility) {
                _ = CrashRecordStore.write(failure)
            }
        }
        CrashRecordStore.installExceptionHandler()
    }

    /// Uploads previous-session crash records through the `HealthSink`
    /// pipeline. `nonisolated`: it is disk I/O and runs off the main thread
    /// (see `SDKInstance.initialize`). Never throws.
    nonisolated static func uploadPendingCrashes() {
        CrashRecordStore.uploadPendingCrashes()
    }

    /// Restores the Phase 2 default hook and clears the test seams. Tests that
    /// install or override must call this (or save/restore the hook).
    static func resetForTesting() {
        handling = false
        sdkOverride = nil
        recordSink = nil
        CrashRecordStore.resetExceptionChainForTesting()
        EngageShield.onFailure = EngageShield.defaultFailureLog
    }

    /// The SDK frames evidencing `error`: a caught ObjC exception's own stack
    /// (reduced at the trampoline), else this thread's SDK frames. Never traps.
    private static func failureFrames(for error: any Error) -> [String] {
        if let objc = error as? ObjCExceptionFailure {
            return objc.frames.filter { !ShieldFrames.isShieldSymbol($0) }.prefix(ShieldFrames.maxFrames).map { $0 }
        }
        return ShieldFrames.current()
    }

    /// What is on screen now, read together with the dismissal below. Empty
    /// when the SDK is gone or the read itself degrades — never a trap.
    private static func currentOccupants() -> [SurfaceOccupant] {
        guard let sdk else { return [] }
        return sdk.occupantsForCrash()
    }

    /// The occupants `frames` (or `hint`) implicate. Never traps.
    private static func attributed(
        occupants: [SurfaceOccupant], frames: [String], source: ShieldSource, hint: String?
    ) -> [SurfaceOccupant] {
        CampaignAttribution.implicated(occupants: occupants, sdkFrames: frames, source: source, campaignHint: hint)
    }

    /// Takes each implicated campaign off every surface and settles its CEP
    /// presentation, keeping everything else running. Synchronous and
    /// per-campaign: campaigns are main-thread state read and dismissed
    /// together, so a presentation change landing between the two can never
    /// dismiss the wrong campaign. Never throws.
    private static func dismiss(ids: [String]) {
        guard let sdk, !ids.isEmpty else { return }
        sdk.dismissCampaignsForFailure(ids)
    }

    /// Hands the failure to ``recordSink`` (nil until Phase 4). A sink that
    /// re-enters the shield hits the re-entrancy guard instead of looping.
    /// Never throws.
    private static func record(_ failure: ShieldFailure) {
        guard let sink = recordSink else { return }
        sink(failure)
    }
}
