import Foundation
import Network
import SwiftUI

/// How an image reel loads, fails and tries again (D17, O42, O43): the rules of ``ReelsImagePage`` that are decisions rather
/// than drawing, kept out of the view so they are tested without a screen.
///
/// A `network` failure (the transport failed: offline, a refused connection, a failing TLS handshake) is not a failure of the
/// reel: the spinner stays, with no time limit, and the picture is asked for again when the connectivity really changes or the
/// page settles again. Every other failure shows the label, never advances and is not asked for again.

/// The label a failed image reel shows (PRD §6). The exact string both stacks use.
let reelImageFailureLabel = "Image unavailable"

/// The network as far as a retry cares: whether there is a usable path and over which interfaces.
struct ReelsNetworkPath: Equatable {
    let satisfied: Bool
    let interfaces: [String]

    init(satisfied: Bool, interfaces: [String]) {
        self.satisfied = satisfied
        self.interfaces = interfaces.sorted()
    }

    init(_ path: NWPath) {
        self.init(
            satisfied: path.status == .satisfied,
            interfaces: path.availableInterfaces.map { String(describing: $0.type) })
    }
}

/// When an image that failed for want of a network is asked for again (D17, O42, the rules of Android's R52). Pure: the clock is
/// passed in. Three things ask again, as they do for the video, which never stops retrying:
///
/// - a **settle** of the page, at once;
/// - a **real change** of path (reachability or interface) compared with the path the failed attempt STARTED under, so a switch
///   while the request was in flight counts. `NWPathMonitor` calls its handler with the current path as soon as it starts: that
///   first report is the path the attempt started under, never a change. A change resets the backoff, and waits for the floor:
///   two attempts are never less than 2 s apart;
/// - a **timer** that never ends: 2 s after the first failure, doubling to 30 s, so a recovery that changes no path (a timeout
///   then a working link, an always-on VPN) still loads. A failure while there is no path at all (an instant offline failure)
///   does not grow the backoff, so swiping about offline does not delay the load that follows the network's return.
struct ReelsImageRetry {
    static let firstFloorMs: Int64 = 2_000
    static let maxFloorMs: Int64 = 30_000

    private let firstFloor: Int64
    private let maxFloor: Int64
    private var backoffMs: Int64
    private var attemptStartMs: Int64 = 0
    /// The path the current attempt started under; nil until the monitor reports one.
    private var startPath: ReelsNetworkPath?
    /// The latest path the monitor reported.
    private var latest: ReelsNetworkPath?

    init(firstFloorMs: Int64 = ReelsImageRetry.firstFloorMs, maxFloorMs: Int64 = ReelsImageRetry.maxFloorMs) {
        firstFloor = firstFloorMs
        maxFloor = maxFloorMs
        backoffMs = firstFloorMs
    }

    /// An attempt starts at `nowMs`: the path it starts under is the latest one reported.
    mutating func attemptStarted(nowMs: Int64) {
        attemptStartMs = nowMs
        startPath = latest
    }

    /// A path update from the monitor. While the failed attempt waits (`waiting`), a path that differs from the one it started
    /// under is a real change: how long to wait before the next attempt (the floor from that attempt's start), else nil.
    mutating func pathUpdate(_ path: ReelsNetworkPath, nowMs: Int64, waiting: Bool) -> Int64? {
        latest = path
        guard let startPath else {
            self.startPath = path
            return nil
        }
        guard waiting, path != startPath else { return nil }
        backoffMs = firstFloor
        return max(attemptStartMs + firstFloor - nowMs, 0)
    }

    /// The attempt failed for want of a network, at `nowMs`: how long to wait for the next one. A path that changed while the
    /// request was in flight is a real change (the floor from its start, the backoff reset); otherwise the timer's backoff,
    /// which doubles for the next failure only while a path is known to be usable (none reported yet counts as none).
    mutating func failed(nowMs: Int64) -> Int64 {
        if let startPath, let latest, latest != startPath {
            backoffMs = firstFloor
            return max(attemptStartMs + firstFloor - nowMs, 0)
        }
        let wait = backoffMs
        if latest?.satisfied == true { backoffMs = min(backoffMs * 2, maxFloor) }
        return wait
    }

    /// The picture drew: the next failure starts from the first floor again.
    mutating func drew() { backoffMs = firstFloor }
}

/// The 4xx image links of this process (O43): a link the server answered with a 4xx is not asked for again in the same
/// session, on any page, as a video's is not (PRD §6). Only a 4xx: a 5xx or a transport failure may heal, and 408, 429 and 416
/// are 4xx that may heal too (the video engine keeps none of the three).
@MainActor
enum ReelsImageNegativeCache {
    private static var links = Set<String>()
    private static let transient: Set<Int> = [408, 429, 416]

    /// Whether a `http_4xx` failure with `status` (nil: unknown) is kept for the session.
    static func remembers(status: Int?) -> Bool { status.map { !transient.contains($0) } ?? true }

    static func contains(_ url: String) -> Bool { links.contains(url) }
    static func record(_ url: String) { links.insert(url) }
    static func reset() { links.removeAll() }
}

/// Watches the device's network path. The handler is called with the current path as soon as the watch starts (the platform's
/// behaviour), then at every change; ``ReelsImageRetry`` tells the two apart. `start` returns the call that stops it.
struct ReelsPathWatch {
    var start: @MainActor (_ onPath: @escaping @MainActor (ReelsNetworkPath) -> Void) -> (@MainActor () -> Void)

    static let system = ReelsPathWatch { onPath in
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { path in
            let reported = ReelsNetworkPath(path)
            Task { @MainActor in onPath(reported) }
        }
        monitor.start(queue: DispatchQueue(label: "tech.digia.engage.reels-image-path", qos: .utility))
        return { monitor.cancel() }
    }
}

/// What the image page's load depends on besides its picture: the path watch and the clock. Tests pass their own.
struct ReelsImageLoadTuning {
    var watch = ReelsPathWatch.system
    var nowMs: @MainActor () -> Int64 = { Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000) }  // trap-safe: monotonic clock
    // trap-safe: only called with a positive backoff constant
    var sleepMs: @MainActor (Int64) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0) * 1_000_000) }
    /// The monotonic clock the image's timer reads, in nanoseconds.
    var uptimeNs: @MainActor () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }
    var firstFloorMs = ReelsImageRetry.firstFloorMs
    var maxFloorMs = ReelsImageRetry.maxFloorMs
}

private struct ReelsImageLoadTuningKey: EnvironmentKey {
    static let defaultValue = ReelsImageLoadTuning()
}

extension EnvironmentValues {
    var reelsImageLoadTuning: ReelsImageLoadTuning {
        get { self[ReelsImageLoadTuningKey.self] }
        set { self[ReelsImageLoadTuningKey.self] = newValue }
    }
}

/// One image page's load: whether the picture drew, failed for good, or waits for the network; and the attempt that asks for
/// it again. The page draws what this says.
@MainActor
final class ReelsImageLoad: ObservableObject {
    /// Bumped to ask for the picture again; the page keys the picture on it.
    @Published private(set) var attempt = 0
    @Published private(set) var drawn = false
    /// The `failure_kind` of a failure that is final: the label shows. Nil while the picture loads or waits for the network.
    @Published private(set) var failedKind: String?
    /// Reported once per final failure.
    var onFailedForGood: (String) -> Void = { _ in }

    private var tuning = ReelsImageLoadTuning()
    private var retry = ReelsImageRetry()
    /// The attempt failed for want of a network and the next one is waiting (a timer, a change or a settle starts it).
    private var waiting = false
    private var stopWatch: (@MainActor () -> Void)?
    private var delayed: Task<Void, Never>?
    private var needsAttempt = false
    private var unreported = false
    /// The page is on screen (``begin`` sets it, ``stop`` clears it). A failure that lands after the page left must not start a
    /// watch or a timer: WebImage does not cancel an in-flight load when its view disappears.
    private var active = false

    deinit {
        // `NWPathMonitor.cancel` is thread-safe; the closure is the main actor's, so it is called from there.
        if let stop = stopWatch { Task { @MainActor in stop() } }
    }

    /// Loading: the spinner is up (after its delay), through every attempt.
    var loading: Bool { !drawn && failedKind == nil }

    func configure(_ tuning: ReelsImageLoadTuning) {
        guard stopWatch == nil, attempt == 0 else { return }
        self.tuning = tuning
        retry = ReelsImageRetry(firstFloorMs: tuning.firstFloorMs, maxFloorMs: tuning.maxFloorMs)
    }

    /// The page appeared: the first attempt starts, under the path the watch reports first.
    func begin() {
        active = true
        guard loading else { return }
        startWatching()
        retry.attemptStarted(nowMs: tuning.nowMs())
        if needsAttempt {
            needsAttempt = false
            attempt += 1
        }
    }

    /// The picture drew.
    func didDraw() {
        guard !drawn else { return }
        drawn = true
        failedKind = nil
        stopAll()
        retry.drew()
    }

    /// The picture failed with `kind` (the P5 `failure_kind` value) and, for a download, `status`. `url` is cached for the session
    /// when the server said 4xx, other than 408, 429 and 416.
    /// A `network` failure is not a failure of the reel: nothing is reported, and it is asked for again.
    func didFail(kind: String, url: String, status: Int? = nil) {
        guard failedKind == nil else { return }
        if kind == "network" {
            drawn = false
            // The page is gone: nothing watches or waits for it; it asks again when it is back (`begin`).
            guard active else {
                needsAttempt = true
                return
            }
            waiting = true
            startWatching()
            schedule(afterMs: retry.failed(nowMs: tuning.nowMs()))
            return
        }
        if kind == "http_4xx", ReelsImageNegativeCache.remembers(status: status) { ReelsImageNegativeCache.record(url) }
        failForGood(kind)
    }

    /// The link was already known to fail with a 4xx when the page was made (`knownFailure`): the label shows from the first
    /// frame and the picture is never built, so nothing is requested. The page reports it once it appears (``reportKnownFailure``).
    init(knownFailure: Bool = false) {
        guard knownFailure else { return }
        failedKind = "http_4xx"
        unreported = true
    }

    /// Reports the failure the load was made with, once.
    func reportKnownFailure() {
        guard unreported else { return }
        unreported = false
        onFailedForGood("http_4xx")
    }

    private func failForGood(_ kind: String) {
        guard failedKind == nil else { return }
        drawn = false
        stopAll()
        failedKind = kind
        onFailedForGood(kind)
    }

    /// The page is the settled one again: a picture that waits for the network is asked for again at once.
    func settledAgain() {
        guard waiting else { return }
        schedule(afterMs: 0)
    }

    /// The page let go of its picture (far from the page on screen): it has no frame until it draws again.
    func undraw() { if failedKind == nil { drawn = false } }

    /// The page left the screen: no watch, no timer.
    func stop() {
        active = false
        stopAll()
    }

    private func startWatching() {
        guard stopWatch == nil else { return }
        stopWatch = tuning.watch.start { [weak self] path in self?.pathUpdate(path) }
    }

    private func pathUpdate(_ path: ReelsNetworkPath) {
        guard let wait = retry.pathUpdate(path, nowMs: tuning.nowMs(), waiting: waiting) else { return }
        schedule(afterMs: wait)
    }

    /// One attempt waits at a time: asking again replaces the wait, so a burst of changes is one attempt.
    private func schedule(afterMs: Int64) {
        delayed?.cancel()
        delayed = Task { @MainActor [weak self] in
            if afterMs > 0, let self { await self.tuning.sleepMs(afterMs) }
            guard !Task.isCancelled, let self, waiting else { return }
            waiting = false
            retry.attemptStarted(nowMs: tuning.nowMs())
            attempt += 1
        }
    }

    private func stopAll() {
        // A page that leaves while the next attempt waits asks again when it is back: nothing else would.
        if waiting { needsAttempt = true }
        waiting = false
        delayed?.cancel()
        delayed = nil
        stopWatch?()
        stopWatch = nil
    }
}
