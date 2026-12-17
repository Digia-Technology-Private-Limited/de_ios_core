import Foundation
import Testing

@testable import DigiaEngage

// `watch_ms` on a story's Step Dismissed and `engaged_ms` on its Experience Completed (D19 item 6, option A): the
// foreground time on the page quit on, and the foreground time the story was open. The viewer's session counts it on a fake
// monotonic clock; the inline story's and the canvas (inline canvas / floater) story's reporters carry it to the wire.

@MainActor
private final class TimingReporter: StoryViewerReporter {
    var watch: [Int64] = []
    var engaged: [Int64] = []
    func onCompleted(total: Int, timeToCompleteMs: Int64, engagedMs: Int64) { engaged.append(engagedMs) }
    func onDismissed(index: Int, watchMs: Int64) { watch.append(watchMs) }
}

@MainActor
@Suite("Story engagement time", .serialized, .tags(.unit))
struct StoryEngagementTimeTests {
    private func session(_ reporter: TimingReporter, pages: Int = 3) -> StoryViewerSession {
        StoryViewerSession(
            stories: (0 ..< pages).map { _ in StoryItemConfig(type: .image, url: "https://viewer.test/i.jpg", duration: 5_000) },
            startIndex: 0, restartOnCompleted: false, reportsCompletionOnLoop: true, startMuted: false,
            reporter: reporter, now: 0, onDismiss: {})
    }

    /// The fake clock stands in for `StoryPageTimer.clock`, which the session reads when the page changes.
    private func withClock(_ now: @escaping () -> TimeInterval, _ body: () -> Void) {
        StoryPageTimer.uptimeForTesting = now
        defer { StoryPageTimer.uptimeForTesting = nil }
        body()
    }

    // Fails if the dismissal's `watch_ms` counts the time on earlier pages, or the time the app was backgrounded.
    @Test("watch_ms is the foreground time on the page quit on only")
    func watchMsIsThePageQuitOn() {
        var t: TimeInterval = 0
        let reporter = TimingReporter()
        let s = session(reporter)
        withClock({ t }) {
            t = 3
            s.showPage(index: 1)  // 3 s on page 1 are not page 2's
            t = 4
            s.setForeground(false, now: 4)  // backgrounded after 1 s on page 2
            t = 40
            s.setForeground(true, now: 40)
            t = 41.5  // 1.5 s more
            s.reportDismissalIfOpen(now: 41.5)
        }
        #expect(reporter.watch == [2_500])
    }

    // Fails if `engaged_ms` is wall time (`time_to_complete_ms`) rather than the foreground part, or counts a covered stretch.
    @Test("engaged_ms is the foreground time from the open to the completion")
    func engagedMsIsForegroundTime() {
        var t: TimeInterval = 0
        let reporter = TimingReporter()
        let s = session(reporter, pages: 2)
        withClock({ t }) {
            t = 2
            s.showPage(index: 1)
            s.setForeground(false, now: 2)  // covered for 10 s
            s.setForeground(true, now: 12)
            s.advance(now: 15)  // the last page ends: 2 + 3 s in the foreground, 15 s on the wall
        }
        #expect(reporter.engaged == [5_000])
    }

    // Fails if a closed story that completed also reports a dismissal with `watch_ms`, or Completed repeats.
    @Test("a completed story reports no dismissal and Completed once")
    func completedOnce() {
        var t: TimeInterval = 0
        let reporter = TimingReporter()
        let s = session(reporter, pages: 1)
        withClock({ t }) {
            t = 1
            s.advance(now: 1)
            t = 2
            s.reportDismissalIfOpen(now: 2)
            s.advance(now: 2)
        }
        #expect(reporter.engaged == [1_000] && reporter.watch.isEmpty)
    }

    // MARK: Surfaces

    private func makeSdk() async throws -> SDKInstance {
        let suite = { UserDefaults(suiteName: "digia.test.\(UUID().uuidString)")! }
        let sdk = SDKInstance(defaults: suite(), legacyDefaults: suite(), makeNetworkClient: { _ in MockNetworkClient() })
        sdk.onHostMounted(SDKInstance.testHostId)
        try await sdk.initialize(DigiaConfig(apiKey: "test_key"))
        return sdk
    }

    private func wire(_ sdk: SDKInstance, _ name: String) async throws -> [String: Any] {
        try? await Task.sleep(nanoseconds: 100_000_000)
        let analytics = try #require(sdk.services?.analyticsService)
        let entry = await analytics.queue.peek(maxCount: 200).last { $0.payload["event_name"] as? String == name }
        let props = try #require(entry?.payload["properties"] as? [String: Any])
        print("TRACE \(name) \(props.sorted { $0.key < $1.key })")
        // The event's own keys: the SDK adds the device context to every event.
        let context: Set<String> = [
            "app_locale", "app_version", "device_make", "device_model", "device_platform", "os_version",
            "sdk_platform", "sdk_version",
        ]
        return props.filter { !context.contains($0.key) }
    }

    private let payload = CEPTriggerPayload(cepCampaignId: "cep-1", campaignKey: "story_k", cepMetadata: [:])

    // Fails if the inline story's reporter drops `watch_ms`/`engaged_ms`, or sends them as anything but integers.
    @Test("inline story: Step Dismissed carries watch_ms, Completed carries engaged_ms, both integers")
    func inlineStoryOnTheWire() async throws {
        let sdk = try await makeSdk()
        let reporter = InlineStoryReporter(payload: payload, stories: sdk.storyReporter)
        reporter.onDismissed(index: 1, watchMs: 2_500)
        reporter.onCompleted(total: 3, timeToCompleteMs: 9_000, engagedMs: 7_250)
        let dismissed = try await wire(sdk, "Digia Step Dismissed")
        #expect(Set(dismissed.keys) == ["item_index", "watch_ms"])
        #expect(dismissed["item_index"] as? Int == 2 && (dismissed["watch_ms"] as? Int64) == 2_500)
        let completed = try await wire(sdk, "Digia Experience Completed")
        #expect(Set(completed.keys) == ["item_total", "time_to_complete_ms", "engaged_ms"])
        #expect((completed["engaged_ms"] as? Int64) == 7_250)
    }

    // Fails if the canvas story reporter (inline canvas and floater story) loses the timings on their way to the host's
    // interaction, where `Step Dismissed` and `Completed` are built from them.
    @Test("canvas/floater story: the reporter hands watch_ms and engaged_ms to the interaction")
    func canvasStoryInteraction() {
        var seen: [CanvasInteraction] = []
        let reporter = CanvasStoryReporter(total: 3, report: CanvasInteractionReporter { seen.append($0) })
        reporter.onDismissed(index: 1, watchMs: 2_500)
        reporter.onCompleted(total: 3, timeToCompleteMs: 9_000, engagedMs: 7_250)
        #expect(seen == [
            .storyPageDismissed(index: 1, total: 3, watchMs: 2_500),
            .storyCompleted(total: 3, timing: StoryCompletionTiming(timeToCompleteMs: 9_000, engagedMs: 7_250)),
        ])
    }

    // The floater/canvas host builds the events from the interaction through the shared `StoryReporter`.
    @Test("floater story: the interaction's timings reach Step Dismissed and Completed on the wire")
    func floaterStoryOnTheWire() async throws {
        let sdk = try await makeSdk()
        sdk.storyReporter.reportStoryStepDismissed(payload, itemIndex: 2, watchMs: 1_200)
        sdk.storyReporter.reportStoryCompleted(payload, itemTotal: 3, timeToCompleteMs: 4_000, engagedMs: 3_900)
        #expect((try await wire(sdk, "Digia Step Dismissed"))["watch_ms"] as? Int64 == 1_200)
        #expect((try await wire(sdk, "Digia Experience Completed"))["engaged_ms"] as? Int64 == 3_900)
    }
}
