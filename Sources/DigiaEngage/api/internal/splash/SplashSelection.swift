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
        logCleared("user_changed", stage: .fetch)
    }

    private func runSelection() async {
        guard let inputs = selectionInputs?() else { return }
        let candidates = inputs.bundle.campaigns.compactMap { campaign -> SplashCandidate? in
            guard let config = campaign.splashConfig else { return nil }
            return SplashCandidate(
                id: campaign.id, campaignKey: campaign.campaignKey, audienceGated: campaign.audienceGated,
                priority: config.priority, updatedAt: campaign.updatedAt)
        }
        let rawById = Self.rawCampaignsById(inputs.bundle.rawCampaigns)
        // The synced splash config still names these files, so they count as used.
        store.touch(urls: candidates.compactMap { rawById[$0.id] }.flatMap { SplashMedia.urls(in: $0) })
        let winner = SplashSelector.select(candidates, eligibleKeys: inputs.eligibleKeys)
        if inputs.deferSelection {
            log.i("Splash selection deferred — the audience list is not known yet", stage: .fetch,
                  reason: TimelineReason.splashSelectionDeferred)
            return
        }
        let stored = store.entry(.chosen).map {
            SplashCachePlan.Stored(id: $0.id, updatedAt: $0.updatedAt, ownerUserId: $0.ownerUserId)
        }
        switch SplashCachePlan.decide(winner: winner, stored: stored, ownerNow: inputs.userId) {
        case .keep:
            return
        case .clear:
            store.dropPointer(.chosen)
            logCleared("no_splash", stage: .fetch)
        case .download:
            guard let winner, let raw = rawById[winner.id] else { return }
            await download(winner, raw: raw, inputs: inputs)
        }
    }

    /// A raw campaign's id: `id`, else `_id`.
    static func rawId(_ raw: [String: Any]) -> String? { raw["id"] as? String ?? raw["_id"] as? String }

    private static func rawCampaignsById(_ raws: [[String: Any]]) -> [String: [String: Any]] {
        var byId: [String: [String: Any]] = [:]
        for raw in raws {
            guard let id = rawId(raw), byId[id] == nil else { continue }
            byId[id] = raw
        }
        return byId
    }

    private func download(_ winner: SplashCandidate, raw: [String: Any], inputs: SplashSelectionInputs) async {
        log.i("Splash selected (id=\(winner.id))", campaign: winner.campaignKey, stage: .fetch,
              reason: TimelineReason.splashSelected, extras: ["id": winner.id])
        let entry = SplashEntry(
            id: winner.id, campaignKey: winner.campaignKey, updatedAt: winner.updatedAt,
            ownerUserId: inputs.userId, audienceGated: winner.audienceGated, configFile: "",
            themeMode: inputs.themeMode.rawValue, fontFamily: inputs.fontFamily,
            endsAt: SplashSelector.parseEndsAt(raw["endsAt"], campaignKey: winner.campaignKey), assets: [:])
        guard let campaignJSON = try? JSONSerialization.data(withJSONObject: raw) else { return }
        let tokensJSON = inputs.bundle.rawDesignTokens.flatMap { try? JSONSerialization.data(withJSONObject: $0) }
        let result = await store.publish(
            slot: .chosen, entry: entry, campaignJSON: campaignJSON, designTokensJSON: tokensJSON,
            download: downloader)
        switch result {
        case .success:
            log.i("Splash cache ready (id=\(winner.id))", campaign: winner.campaignKey, stage: .fetch,
                  reason: TimelineReason.splashCacheReady)
        case .failure(let failure):
            log.w("Splash download failed — keeping the previous splash (cause=\(String(describing: failure)))",
                  campaign: winner.campaignKey, stage: .fetch, reason: TimelineReason.splashDownloadFailed,
                  extras: ["why": failure.rawValue])
        }
    }
}

/// Downloads splash media with a plain session, not the SDK's network client: the client adds the
/// SDK's headers to every request, and media sits on hosts the app's author chose.
///
/// Rejects early from `Content-Length` when the server sends it, and otherwise stops streaming the
/// moment the body passes the per-file cap, so a huge file is never held or downloaded to the end.
enum SplashDownloader {
    @Sendable static func download(_ urlString: String) async throws -> Data {
        guard let url = URL(string: urlString) else { throw SplashDownloadError.badResponse }
        let fetch = SplashFetch(cap: SplashStore.perFileMaxBytes)
        return try await fetch.run(url)
    }
}

private final class SplashFetch: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let cap: Int
    private var data = Data()
    private var continuation: CheckedContinuation<Data, Error>?
    private var failure: SplashDownloadError?
    private var session: URLSession?

    init(cap: Int) { self.cap = cap }

    func run(_ url: URL) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 30
            configuration.timeoutIntervalForResource = 60
            let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
            self.session = session
            session.dataTask(with: url).resume()
        }
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            failure = .badResponse
            completionHandler(.cancel)
            return
        }
        // -1 when the length is unknown: then the stream is cut at the cap instead.
        if http.expectedContentLength > Int64(cap) {
            failure = .tooBig
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        data.append(chunk)
        if data.count > cap {
            failure = .tooBig
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        session.finishTasksAndInvalidate()
        guard let continuation else { return }
        self.continuation = nil
        if let failure {
            continuation.resume(throwing: failure)
        } else if error != nil {
            continuation.resume(throwing: SplashDownloadError.network)
        } else {
            continuation.resume(returning: data)
        }
    }
}
