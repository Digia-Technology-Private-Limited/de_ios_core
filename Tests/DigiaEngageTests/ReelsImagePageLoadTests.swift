import SwiftUI
import Testing

@testable import DigiaEngage

/// The image reel's page over the real image loader (``MediaOrigin`` scripts only the HTTP layer under it), mounted in a window
/// (D17): what it reports, when its timer asks to advance, and how a failed or an offline load goes. The touches are the hosted
/// suite's. Nested in `RenderedUITests`: it installs `MediaOrigin`.
extension RenderedUITests {
@MainActor
@Suite("Reels image page load", .serialized, .tags(.integration, .media))
struct ReelsImagePageLoadTests {
    /// What the page reported, in order.
    @MainActor
    final class Reports {
        var firstFrames: [Bool] = []
        var failed: [String?] = []
        var ended = 0
        var progress: [Int64] = []
        var endedAt: Date?
        var firstProgressAt: Date?

        var callbacks: ReelsPageCallbacks {
            ReelsPageCallbacks(
                onFirstFrame: { [self] in firstFrames.append($0) },
                onEnded: { [self] in
                    ended += 1
                    endedAt = Date()
                },
                onFailed: { [self] in failed.append($0) },
                onMutedByOther: {},
                onProgress: { [self] position, _ in
                    if progress.isEmpty { firstProgressAt = Date() }
                    progress.append(position)
                })
        }
    }

    /// The page's input, changed by the test while it is mounted.
    @MainActor
    final class Input: ObservableObject {
        @Published var value: ReelsPageInput
        init(_ value: ReelsPageInput) { self.value = value }
    }

    private struct Stage: View {
        @ObservedObject var input: Input
        let reports: Reports
        let tuning: ReelsImageLoadTuning

        var body: some View {
            ReelsImagePage(
                input: input.value, callbacks: reports.callbacks,
                env: ReelsPageEnv(showSeekBar: true, onAction: { _, _ in })
            )
            .environment(\.reelsImageLoadTuning, tuning)
            .environment(\.digiaCampaignKey, "reels_k")
        }
    }

    /// What reached `sdk_health` through the media services (D19: media failures are health, not analytics), as
    /// `"<campaign key> <media kind> <cause>"`.
    final class HealthLog: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String] = []
        var all: [String] { lock.withLock { entries } }
        func record(_ key: String?, _ kind: HealthMediaKind, _ cause: String) {
            lock.withLock { entries.append("\(key ?? "-") \(kind.rawValue) \(cause)") }
        }
    }

    private func input(
        _ url: String, durationMs: Int = 1_000, settled: Bool = true, resumeAtMs: Int64? = nil, slotActive: Bool = true
    ) -> ReelsPageInput {
        var input = ReelsPageInput(
            reel: Reel(id: "i", videoUrl: nil, posterUrl: nil, overlay: nil, imageUrl: url, imageDurationMs: durationMs),
            index: 0, count: 2, mountsPlayer: false, rank: .viewerPage, isSettled: settled, playing: settled, muted: true,
            loop: false, playerKey: "k", releasesHeavy: false)
        input.resumeAtMs = resumeAtMs
        input.slotActive = slotActive
        return input
    }

    private func mount(
        _ input: Input, _ reports: Reports, tuning: ReelsImageLoadTuning = ReelsImageLoadTuning()
    ) -> UIWindow {
        MediaStage.mount(Stage(input: input, reports: reports, tuning: tuning))
    }

    private func png(_ origin: URL) throws {
        MediaOrigin.set(.status(200, solidPNG(.red)), for: origin)
    }

    // Fails if the saved elapsed time of a slot's reel is not where its timer starts (D16's resume rule, tied to the reel).
    @Test("a slot's image resumes at the elapsed time it saved and asks to advance when the rest is up")
    func resumesAtTheSavedTime() async throws {
        MediaOrigin.install()
        defer { MediaOrigin.end() }
        let url = MediaOrigin.url("resume.png")
        try png(url)
        let reports = Reports()
        let window = mount(Input(input(url.absoluteString, durationMs: 1_000, resumeAtMs: 700)), reports)
        defer { ComponentTestHost.unmount(window) }

        #expect(await waitUntilMedia { reports.ended == 1 }, "it asked to advance")
        #expect(reports.progress.first == 700, "the first report is the saved time: \(reports.progress.prefix(3))")
        let rest = reports.endedAt.flatMap { end in reports.firstProgressAt.map { end.timeIntervalSince($0) } } ?? 99
        #expect(rest < 0.65, "300 ms were left, not the whole second: \(rest)")
        #expect(reports.progress.last == 1_000)
    }

    // Fails if an image in an idle slot counts as shown (its `Step Viewed` second would run behind a slot nobody sees), or never
    // counts once the slot is active.
    @Test("an image in an idle slot reports no frame; once the slot is active it does")
    func idleSlotReportsNoFrame() async throws {
        MediaOrigin.install()
        defer { MediaOrigin.end() }
        let url = MediaOrigin.url("idle.png")
        try png(url)
        let reports = Reports()
        let box = Input(input(url.absoluteString, slotActive: false))
        let window = mount(box, reports)
        defer { ComponentTestHost.unmount(window) }

        try await Task.sleep(nanoseconds: 800_000_000)
        #expect(!reports.firstFrames.contains(true), "the picture drew, but the slot is idle")
        box.value = input(url.absoluteString, slotActive: true)
        #expect(await waitUntilMedia { reports.firstFrames.contains(true) })
    }

    // Fails if a 4xx is asked for again by the page, or in the same session by another page (O43), if it reports anything but its
    // own kind, or if it advances.
    @Test("a 404 reports `http_4xx` once, is not asked for again, and never advances")
    func notFound() async throws {
        MediaOrigin.install()
        ReelsImageNegativeCache.reset()
        defer { MediaOrigin.end(); ReelsImageNegativeCache.reset() }
        let url = MediaOrigin.url("missing.png")
        MediaOrigin.set(.status(404, Data()), for: url)
        let health = HealthLog()
        MediaServices.override(reportHealth: health.record)
        defer { MediaServices.reset() }
        let reports = Reports()
        let window = mount(Input(input(url.absoluteString, durationMs: 1_000)), reports)
        defer { ComponentTestHost.unmount(window) }

        #expect(await waitUntilMedia { !reports.failed.isEmpty })
        try await Task.sleep(nanoseconds: 1_500_000_000)
        #expect(reports.failed == ["http_4xx"])
        #expect(health.all == ["reels_k image http_4xx"], "the failure is health, against the campaign")
        #expect(reports.ended == 0 && !reports.firstFrames.contains(true))
        #expect(MediaOrigin.requests(for: url).count == 1, "not asked for again")

        let second = Reports()
        let other = mount(Input(input(url.absoluteString)), second)
        defer { ComponentTestHost.unmount(other) }
        #expect(await waitUntilMedia { !second.failed.isEmpty }, "another page of the session")
        #expect(second.failed == ["http_4xx"])
        // The picture's request would land after the label shows (WebImage starts it with the body), so wait for it.
        try await Task.sleep(nanoseconds: 1_500_000_000)
        #expect(MediaOrigin.requests(for: url).count == 1, "fails from the session's cache, with no request")
    }

    // Fails if the status of the real loader's error never reaches the page's cache decision (I11-r1-03): a 429 would be kept.
    @Test("a 429 reports `http_4xx` and is not remembered; a 404 is")
    func rateLimitedIsNotRemembered() async throws {
        MediaOrigin.install()
        ReelsImageNegativeCache.reset()
        defer { MediaOrigin.end(); ReelsImageNegativeCache.reset() }
        for (name, status, remembered) in [("busy.png", 429, false), ("gone.png", 404, true)] {
            let url = MediaOrigin.url(name)
            MediaOrigin.set(.status(status, Data()), for: url)
            let reports = Reports()
            let window = mount(Input(input(url.absoluteString)), reports)
            defer { ComponentTestHost.unmount(window) }
            #expect(await waitUntilMedia { !reports.failed.isEmpty })
            #expect(reports.failed == ["http_4xx"], Comment(rawValue: "\(status)"))
            #expect(ReelsImageNegativeCache.contains(url.absoluteString) == remembered, Comment(rawValue: "\(status)"))
        }
    }

    /// Whether the window shows a spinner (the page's `ProgressView`, an activity indicator in the hierarchy).
    private func showsSpinner(_ window: UIWindow) -> Bool {
        func walk(_ view: UIView) -> Bool {
            if view is UIActivityIndicatorView || String(describing: type(of: view)).contains("ActivityIndicator"), !view.isHidden {
                return true
            }
            return view.subviews.contains(where: walk)
        }
        return walk(window)
    }

    // Fails if a retry hides the spinner again (`.task(id:)` keyed on the attempt): a load that fails for want of a network would
    // flash empty for 400 ms at every attempt (I11-r1-05b).
    @Test("the spinner stays up across the attempts of one load")
    func spinnerStaysAcrossAttempts() async throws {
        MediaOrigin.install()
        defer { MediaOrigin.end() }
        let url = MediaOrigin.url("spinner.png")
        MediaOrigin.queue([.fail(.notConnectedToInternet), .fail(.notConnectedToInternet), .fail(.notConnectedToInternet)], for: url)
        try png(url)
        let watch = ReelsImageLoadTests.FakeWatch()
        let reports = Reports()
        let window = mount(Input(input(url.absoluteString, durationMs: 1_000)), reports, tuning: watch.tuning)
        defer { ComponentTestHost.unmount(window) }

        #expect(await waitUntilMedia { MediaOrigin.requests(for: url).count == 1 }, "the first attempt, which failed")
        #expect(await waitUntilMedia { showsSpinner(window) }, "the spinner comes after its delay")
        for attempt in 2 ... 3 {
            await watch.clock.advance(by: attempt == 2 ? 2_100 : 4_100)
            #expect(await waitUntilMedia { MediaOrigin.requests(for: url).count == attempt }, "attempt \(attempt)")
            // The attempt was asked for and failed again: the spinner is up now and for the 400 ms the delay would take.
            for _ in 0 ..< 12 {
                #expect(showsSpinner(window), "the spinner stayed up through attempt \(attempt)")
                try await Task.sleep(nanoseconds: 40_000_000)
            }
        }
    }

    // Fails if the timer counts the step it asked to sleep instead of the time that passed (a busy main thread would make a picture
    // stay longer than its duration): a clock that runs four times as fast ends a 2 s picture in about half a second.
    @Test("the timer counts the time that passed, not the step it slept")
    func timerCountsElapsedTime() async throws {
        MediaOrigin.install()
        defer { MediaOrigin.end() }
        let url = MediaOrigin.url("elapsed.png")
        try png(url)
        var tuning = ReelsImageLoadTuning()
        let start = DispatchTime.now().uptimeNanoseconds
        tuning.uptimeNs = { start + (DispatchTime.now().uptimeNanoseconds - start) * 4 }
        let reports = Reports()
        let window = mount(Input(input(url.absoluteString, durationMs: 2_000)), reports, tuning: tuning)
        defer { ComponentTestHost.unmount(window) }

        #expect(await waitUntilMedia { reports.ended == 1 })
        let run = reports.endedAt.flatMap { end in reports.firstProgressAt.map { end.timeIntervalSince($0) } } ?? 99
        #expect(run < 1.2, "2 s of a clock four times as fast: \(run)")
    }

    // Fails if offline is a failure of the reel (a label, a `failure_kind`), if it is not asked for again when a real change comes
    // and when the timer is due, or if the timer starts before the picture has drawn. The loader is the real one; its transport
    // answers `NSURLErrorNotConnectedToInternet`, then the network is back.
    @Test("an offline image shows nothing failed, loads when the network changes, and its timer starts at the draw")
    func offlineThenBack() async throws {
        MediaOrigin.install()
        defer { MediaOrigin.end() }
        let url = MediaOrigin.url("offline.png")
        MediaOrigin.queue([.fail(.notConnectedToInternet), .fail(.notConnectedToInternet)], for: url)
        try png(url)
        let watch = ReelsImageLoadTests.FakeWatch()
        let health = HealthLog()
        MediaServices.override(reportHealth: health.record)
        defer { MediaServices.reset() }
        let reports = Reports()
        let window = mount(Input(input(url.absoluteString, durationMs: 1_000)), reports, tuning: watch.tuning)
        defer { ComponentTestHost.unmount(window) }

        #expect(await waitUntilMedia { MediaOrigin.requests(for: url).count == 1 }, "the first attempt")
        let wifi = ReelsNetworkPath(satisfied: true, interfaces: ["wifi"])
        watch.fire(ReelsNetworkPath(satisfied: false, interfaces: []))
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(reports.failed.isEmpty && !reports.firstFrames.contains(true), "offline is not a failure, and nothing drew")
        #expect(reports.progress.isEmpty && reports.ended == 0, "the timer has not started")

        // The first retry waits for its floor, then the network changes: the second attempt (offline again), then the third.
        await watch.clock.advance(by: 2_100)
        #expect(await waitUntilMedia { MediaOrigin.requests(for: url).count == 2 }, "the timer asked again")
        watch.fire(wifi)
        await watch.clock.advance(by: 2_100)
        #expect(await waitUntilMedia { MediaOrigin.requests(for: url).count == 3 }, "and the change did")
        #expect(await waitUntilMedia { reports.firstFrames.contains(true) }, "the network was back: the picture drew")
        #expect(reports.failed.isEmpty)
        #expect(health.all.isEmpty, "a transport failure that keeps its spinner is no failure of the reel: nothing in sdk_health")
        #expect(await waitUntilMedia { reports.ended == 1 }, "its timer ran from the draw")
    }

    private struct ImageStage: View {
        let input: ReelsPageInput
        let callbacks: ReelsPageCallbacks
        var body: some View {
            ReelsImagePage(input: input, callbacks: callbacks, env: ReelsPageEnv(showSeekBar: true, onAction: { _, _ in }))
        }
    }

    private final class Sentinel {}

    // Fails without the `[callbacks]` capture list on `load.onFailedForGood`: the closure then holds the page, the page its
    // `load`, the load the closure (a cycle), and with it every callback's context, for every showing that builds an image page.
    @Test("an unmounted image page lets go of what its callbacks hold (no cycle through its load)")
    func unmountedPageFreesItsCallbacks() async throws {
        MediaOrigin.install()
        defer { MediaOrigin.end() }
        let url = MediaOrigin.url("leak.png")
        try png(url)
        let pageInput = input(url.absoluteString, durationMs: 60_000)
        let reports = Reports()
        weak var weakSentinel: Sentinel?
        var window: UIWindow?
        do {
            let sentinel = Sentinel()
            weakSentinel = sentinel
            // Only the callbacks hold the sentinel: it lives as long as anything keeps them.
            let callbacks = ReelsPageCallbacks(
                onFirstFrame: { [sentinel] shown in
                    _ = sentinel
                    reports.firstFrames.append(shown)
                },
                onEnded: {}, onFailed: { _ in }, onMutedByOther: {})
            window = MediaStage.mount(ImageStage(input: pageInput, callbacks: callbacks))
        }
        #expect(await waitUntilMedia { reports.firstFrames.contains(true) }, "the picture drew")
        ComponentTestHost.unmount(try #require(window))
        window = nil
        for _ in 0 ..< 10 {
            ComponentTestHost.drainRunLoop(for: 0.05)
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(weakSentinel == nil, "the unmounted page's callbacks are still held")
    }
}
}
