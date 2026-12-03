import Foundation

/// The SDK's one logging style — see ``DigiaLogger``.
private let log = DigiaLogger()

/// What selection needs from the running SDK, read fresh each time so a re-run sees current state.
struct SplashSelectionInputs {
    let bundle: CampaignBundle
    let eligibleKeys: [String]
    /// The current user, nil when anonymous.
    let userId: String?
    /// An identified user whose audience context is missing: the selection cannot be trusted, so it
    /// changes nothing.
    let deferSelection: Bool
    let themeMode: DigiaThemeMode
    let fontFamily: String?
}

extension SplashController {
    /// Picks the splash for the current user and caches it for the next launch. Cheap to call: the
    /// SDK calls it when the bundle arrives, when the user context settles and when the user changes.
    /// Runs one at a time; a request made while one is running makes it run once more afterwards.
    func requestSelection() {
        guard #available(iOS 17, *) else { return }
        selectionRerun = true
        guard !isSelecting else { return }
        isSelecting = true
        Task { @MainActor in
            while selectionRerun {
                selectionRerun = false
                await runSelection()
            }
            isSelecting = false
        }
    }

    /// The user changed: forget which splash is chosen, but keep the files. The next selection runs
    /// at once for an anonymous user, and once the context settles for an identified one.
    func userChanged() {
        guard #available(iOS 17, *) else { return }
        guard store.entry(.chosen) != nil else { return }
        store.dropPointer(.chosen)
        log.i("Splash choice dropped (why=user_changed)", stage: .fetch,
              reason: TimelineReason.splashCleared, extras: ["why": "user_changed"])
    }

    private func runSelection() async {
        guard let inputs = selectionInputs?() else { return }
        let candidates = inputs.bundle.campaigns.compactMap { campaign -> SplashCandidate? in
            guard let config = campaign.splashConfig else { return nil }
            return SplashCandidate(
                id: campaign.id, campaignKey: campaign.campaignKey, audienceGated: campaign.audienceGated,
                priority: config.priority, updatedAt: campaign.updatedAt)
        }
        let winner = SplashSelector.select(candidates, eligibleKeys: inputs.eligibleKeys)
        let stored = store.entry(.chosen).map {
            SplashCachePlan.Stored(id: $0.id, updatedAt: $0.updatedAt, ownerUserId: $0.ownerUserId)
        }
        switch SplashCachePlan.decide(
            winner: winner, stored: stored, ownerNow: inputs.userId, deferSelection: inputs.deferSelection)
        {
        case .keep:
            return
        case .clear:
            store.clear(.chosen)
            log.i("Splash cleared (why=no_splash)", stage: .fetch,
                  reason: TimelineReason.splashCleared, extras: ["why": "no_splash"])
        case .download:
            guard let winner else { return }
            await download(winner, inputs: inputs)
        }
    }

    private func download(_ winner: SplashCandidate, inputs: SplashSelectionInputs) async {
        guard let raw = inputs.bundle.rawCampaigns.first(where: {
            ($0["id"] as? String ?? $0["_id"] as? String) == winner.id
        }) else { return }
        log.i("Splash selected (id=\(winner.id))", campaign: winner.campaignKey, stage: .fetch,
              reason: TimelineReason.splashSelected)
        let entry = SplashEntry(
            id: winner.id, campaignKey: winner.campaignKey, updatedAt: winner.updatedAt,
            ownerUserId: inputs.userId, audienceGated: winner.audienceGated, configFile: "",
            themeMode: inputs.themeMode.rawValue, fontFamily: inputs.fontFamily, assets: [:], isTest: false)
        guard let campaignJSON = try? JSONSerialization.data(withJSONObject: raw) else { return }
        let tokensJSON = inputs.bundle.rawDesignTokens.flatMap { try? JSONSerialization.data(withJSONObject: $0) }
        let result = await store.publish(
            slot: .chosen, entry: entry, campaignJSON: campaignJSON, designTokensJSON: tokensJSON,
            download: SplashDownloader.download)
        switch result {
        case .success:
            log.i("Splash cache ready (id=\(winner.id))", campaign: winner.campaignKey, stage: .fetch,
                  reason: TimelineReason.splashCacheReady)
        case .failure(let failure):
            log.w("Splash download failed — keeping the previous splash (cause=\(String(describing: failure)))",
                  campaign: winner.campaignKey, stage: .fetch, reason: TimelineReason.splashDownloadFailed,
                  extras: ["cause": String(describing: failure)])
        }
    }
}

/// Downloads splash media with a plain session, not the SDK's network client: the client adds the
/// SDK's headers to every request, and media sits on hosts the app's author chose.
enum SplashDownloader {
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60
        return URLSession(configuration: configuration)
    }()

    struct BadResponse: Error {}

    @Sendable static func download(_ urlString: String) async throws -> Data {
        guard let url = URL(string: urlString), ["http", "https"].contains(url.scheme?.lowercased()) else {
            throw BadResponse()
        }
        let (file, response) = try await session.download(from: url)
        defer { try? FileManager.default.removeItem(at: file) }
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else { throw BadResponse() }
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.intValue ?? 0
        // Past the cap the store refuses it; reading 10 MiB more than needed is not worth it.
        if size > SplashStore.perFileMaxBytes { return Data(count: SplashStore.perFileMaxBytes + 1) }
        return try Data(contentsOf: file)
    }
}
