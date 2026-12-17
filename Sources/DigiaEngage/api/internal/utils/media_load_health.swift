import Foundation

internal import DigiaVideoEngine
internal import Lottie
internal import SDWebImageSwiftUI

private let log = DigiaLogger()

/// The `media_kind` wire value of `media_load_failed`, mapped explicitly.
enum HealthMediaKind: String {
    case image, lottie, video
}

/// Reports a media content fault, against its campaign when the surface named one. A `nil` cause
/// is a network or server fault, which is not reported.
func reportMediaLoadFailed(_ kind: HealthMediaKind, cause: String?, campaignKey: String?) {
    guard let cause else { return }
    log.w(
        "Media failed to load (media_kind=\(kind.rawValue), cause=\(cause))",
        campaign: campaignKey,
        stage: .render,
        reason: TimelineReason.mediaLoadFailed,
        extras: ["media_kind": kind.rawValue, "cause": cause]
    )
}

/// The cause for a download that returned no usable media: a 4xx, or a 2xx that did not decode.
func mediaFailureCause(httpStatus: Int?) -> String? {
    switch httpStatus {
    case (400..<500)?: "http_4xx"
    case (200..<300)?: "decode"
    default: nil
    }
}

/// The cause for an SDWebImage load error.
func mediaFailureCause(imageError: Error) -> String? {
    let error = imageError as NSError
    guard error.domain == SDWebImageErrorDomain else { return nil }
    switch SDWebImageError.Code(rawValue: error.code) {
    case .invalidURL: return "invalid_url"
    case .badImageData: return "decode"
    case .invalidDownloadStatusCode:
        return mediaFailureCause(httpStatus: error.userInfo[SDWebImageErrorDownloadStatusCodeKey] as? Int)
    default: return nil
    }
}

/// The HTTP status the image loader's error carries, nil for any other failure.
func mediaFailureHTTPStatus(imageError: Error) -> Int? {
    let error = imageError as NSError
    guard error.domain == SDWebImageErrorDomain,
          SDWebImageError.Code(rawValue: error.code) == .invalidDownloadStatusCode else { return nil }
    return error.userInfo[SDWebImageErrorDownloadStatusCodeKey] as? Int
}

/// The `failure_kind` analytics value of a failed picture (reels plan P5), from the image loader's error, the same values as a
/// video's: a 4xx status is `http_4xx`, a 5xx `http_5xx`, an unusable URL `invalid_url`, bytes that are not a picture (also
/// a 2xx the loader could not read) `decode`, and `network` is every other failure: the loader's own errors are all of its
/// domain, so anything outside it is the transport (offline, a refused or reset connection, a failing TLS handshake, a timeout).
func mediaFailureKind(imageError: Error) -> String {
    let error = imageError as NSError
    guard error.domain == SDWebImageErrorDomain else { return "network" }
    switch SDWebImageError.Code(rawValue: error.code) {
    case .invalidURL: return "invalid_url"
    case .badImageData: return "decode"
    case .invalidDownloadStatusCode:
        switch error.userInfo[SDWebImageErrorDownloadStatusCodeKey] as? Int {
        case (400..<500)?: return "http_4xx"
        case (500..<600)?: return "http_5xx"
        case (200..<300)?: return "decode"
        default: return "network"
        }
    default: return "network"
    }
}

/// The cause for a failed video, from the engine's `VideoFailure`: only a 4xx and a decode
/// failure are the author's to fix. Any other status (a 5xx, or a 2xx the range cache kept) and a
/// network fault report nothing. It does not go through `mediaFailureCause(httpStatus:)`, which
/// would turn a 2xx into `decode`.
func mediaFailureCause(videoFailure: VideoFailure) -> String? {
    switch videoFailure {
    case let .http(status): (400..<500).contains(status) ? "http_4xx" : nil
    case .decode: "decode"
    case .network, .decoderBusy: nil
    // A failure kind added in a later engine has no health cause yet.
    @unknown default: nil
    }
}

/// The `failure_kind` analytics value of a failed showing (reels plan P5), the same on both stacks: an
/// HTTP 4xx is `http_4xx`, a 5xx `http_5xx`, an unusable URL `invalid_url`, a decode failure `decode`,
/// and `network` is any other failure (an HTTP status outside 400–599, or a load error the engine gives
/// up on without a status). Decoder-busy never reaches a failure callback and has no value. Separate
/// from `mediaFailureCause`, whose health causes it does not change.
func mediaFailureKind(of failure: VideoShowingFailure) -> String? {
    switch failure {
    case .invalidURL: "invalid_url"
    case let .player(cause):
        switch cause {
        case let .http(status):
            switch status {
            case 400..<500: "http_4xx"
            case 500..<600: "http_5xx"
            default: "network"
            }
        case .decode: "decode"
        case .network: "network"
        case .decoderBusy: nil
        // A failure kind added in a later engine has no analytics value yet.
        @unknown default: nil
        }
    // Likewise for a showing failure added in a later engine.
    @unknown default: nil
    }
}

/// Loads a remote Lottie or dotLottie file through the session's HTTP cache.
/// On failure, returns the health cause from the download's HTTP status.
func loadLottieSource(_ url: URL) async -> (source: LottieAnimationSource?, failureCause: String?) {
    // A cached splash plays from its file: no HTTP rules, no network.
    if url.isFileURL {
        if url.pathExtension.lowercased() == "lottie" {
            if let file = try? await DotLottieFile.loadedFrom(filepath: url.path, dotLottieCache: nil) {
                return (file.animationSource, nil)
            }
        } else if let animation = LottieAnimation.filepath(url.path) {
            return (animation.animationSource, nil)
        }
        return (nil, "decode")
    }
    let session = StatusRecordingLottieSession()
    // A parsed-cache hit would skip HTTP freshness and revalidation checks.
    if url.pathExtension.lowercased() == "lottie" {
        if let file = try? await DotLottieFile.loadedFrom(url: url, session: session, dotLottieCache: nil) {
            return (file.animationSource, nil)
        }
    } else if let animation = await LottieAnimation.loadedFrom(url: url, session: session, animationCache: nil) {
        return (animation.animationSource, nil)
    }
    return (nil, mediaFailureCause(httpStatus: session.statusCode))
}

/// Keeps remote animations on disk under the HTTP rules, separate from the host's `URLCache.shared`.
///
/// A `URLCache`'s capacity is fixed when it is created, so the session is rebuilt whenever the
/// server-driven cap changes. Every generation keeps the same policy, memory capacity and
/// directory, so entries cached on disk survive the swap; an in-flight download keeps the
/// session it started on.
private let lottieSessionLock = NSLock()
private nonisolated(unsafe) var lottieDiskBytes: Int = SdkConfig.defaultMediaDiskCacheBytes
private nonisolated(unsafe) var currentLottieSession: URLSession = makeLottieDownloadSession(
    diskBytes: SdkConfig.defaultMediaDiskCacheBytes, extraProtocols: [])
/// Test fakes routed into the dedicated session, first in its protocol list. Empty in production.
private nonisolated(unsafe) var lottieExtraProtocols: [AnyClass] = []

/// The session `loadLottieSource` downloads through, at the currently applied disk cap.
func lottieDownloadSession() -> URLSession {
    lottieSessionLock.withLock { currentLottieSession }
}

/// Applies the resolved Lottie cap. A no-op when the cap did not change, so the defaults path
/// and repeats of the same config never rebuild the session.
func setLottieDiskCacheBytes(_ bytes: Int) {
    lottieSessionLock.withLock {
        guard bytes != lottieDiskBytes else { return }
        lottieDiskBytes = bytes
        currentLottieSession = makeLottieDownloadSession(
            diskBytes: bytes, extraProtocols: lottieExtraProtocols)
    }
}

/// Test-only: routes fake origins into the dedicated Lottie session, by rebuilding it with the
/// given protocols first. Production never calls this, so the shipped session keeps the
/// system's protocols only. Fakes that registered globally (which the shared session honors
/// but a custom-configured session does not) must be routed here to reach Lottie downloads.
func setLottieExtraProtocolClassesForTests(_ classes: [AnyClass]) {
    lottieSessionLock.withLock {
        guard !lottieExtraProtocols.elementsEqual(classes, by: ===) else { return }
        lottieExtraProtocols = classes
        currentLottieSession = makeLottieDownloadSession(
            diskBytes: lottieDiskBytes, extraProtocols: classes)
    }
}

private func makeLottieDownloadSession(diskBytes: Int, extraProtocols: [AnyClass]) -> URLSession {
    let configuration = URLSessionConfiguration.default
    configuration.requestCachePolicy = .useProtocolCachePolicy
    let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
        .appendingPathComponent("DigiaEngageLottie", isDirectory: true)
    configuration.urlCache = URLCache(
        memoryCapacity: 0,
        // URLCache accepts responses up to about 5% of capacity, or about 5 MiB here.
        diskCapacity: diskBytes,
        directory: directory
    )
    if !extraProtocols.isEmpty {
        configuration.protocolClasses = extraProtocols + (configuration.protocolClasses ?? [])
    }
    return URLSession(configuration: configuration)
}

/// Records the HTTP status of the one download Lottie makes through it.
private final class StatusRecordingLottieSession: LottieURLSession, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: Int?

    var statusCode: Int? { lock.withLock { recorded } }

    func lottieDataTask(
        with url: URL,
        completionHandler: @escaping @Sendable (Data?, URLResponse?, Error?) -> Void
    ) -> URLSessionDataTask? {
        lottieDownloadSession().dataTask(with: url) { data, response, error in
            self.lock.withLock { self.recorded = (response as? HTTPURLResponse)?.statusCode }
            completionHandler(data, response, error)
        }
    }
}
