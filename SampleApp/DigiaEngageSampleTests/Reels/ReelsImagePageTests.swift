import AVFoundation
import SwiftUI
import Testing
import UIKit

@testable import DigiaEngage
@testable import DigiaVideoEngine

extension HostedUITests {
/// The image reel's page under real touches (D17): its timer, what a tap does, what it does not draw (no seek bar, no sound
/// control), and a failed picture. A real pager, plan and image loader over local pictures; the timer is the real clock, so the
/// durations are the 1 s the wire allows at least.
@Suite("Reels image page", .serialized, .tags(.component, .media))
@MainActor
struct ReelsImagePageTests {
    private static func asset(_ name: String) throws -> String {
        let workspace = try #require(FixtureLoader.workspaceURL())
        return workspace.appendingPathComponent("testkit/mock-server/assets/\(name)").absoluteString
    }

    private func image(_ id: String, sec: Int, fit: StoryMediaFit = .cover, link: String? = nil) throws -> Reel {
        Reel(
            id: id, videoUrl: nil, posterUrl: nil, overlay: nil, imageUrl: try link ?? Self.asset("strawberry.jpg"),
            imageDurationMs: sec * 1000, fit: fit)
    }

    private func video(_ id: String) throws -> Reel {
        Reel(id: id, videoUrl: try Self.asset("movie.mp4"), posterUrl: nil, overlay: nil)
    }

    private func settledPage(_ rig: ReelsHostedRig) -> Int? {
        guard let pager = rig.pager, pager.bounds.height > 0, !rig.pagerIsMoving else { return nil }
        return Int((pager.contentOffset.y / pager.bounds.height).rounded())
    }

    private func swipe(_ rig: ReelsHostedRig, up: Bool) throws {
        try TouchSynthesizer.drag(
            from: CGPoint(x: rig.size.width / 2, y: rig.size.height * (up ? 0.7 : 0.3)),
            by: CGVector(dx: 0, dy: (up ? -1 : 1) * rig.size.height * 0.5), in: rig.window, duration: 0.3)
    }

    /// The image of `page` has drawn and its timer has reported (the page reads its elapsed time once when it draws).
    private func waitDrawn(_ rig: ReelsHostedRig, page: Int = 0) async -> Bool {
        await rig.wait { rig.progress.contains { $0.page == page } }
    }

    private func centre(_ rig: ReelsHostedRig) -> CGPoint { CGPoint(x: rig.size.width / 2, y: rig.size.height / 2) }

    private func elapsed(_ rig: ReelsHostedRig, page: Int) -> Int64 {
        rig.progress.last { $0.page == page }?.position ?? 0
    }

    // Fails if the timer stops asking to advance, runs on the wrong clock, or the last reel moves on (there is none) or ends the
    // player.
    @Test("with `advance` an image moves on after its duration and the last reel stays at 100 %")
    func advancesAndTheLastStays() async throws {
        var config = ReelsPlayerConfig()
        config.endBehavior = .advance
        let rig = try ReelsHostedRig(count: 0, config: config, recordsPage: true, reels: [image("a", sec: 1), image("b", sec: 1)])
        defer { rig.tearDown() }
        try #require(await waitDrawn(rig))
        let started = Date()
        #expect(await rig.wait(6) { settledPage(rig) == 1 }, "the first image moved on")
        #expect(Date().timeIntervalSince(started) > 0.8, "not before its second was up")
        try #require(await waitDrawn(rig, page: 1))
        await rig.pause(1.8)
        #expect(settledPage(rig) == 1, "the last reel stays")
        #expect(elapsed(rig, page: 1) == 1000, "at its full duration")
        #expect(rig.dismissals.isEmpty)
    }

    private final class ReadinessLines: DiagnosticSink, @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [String] = []
        var lines: [String] { lock.withLock { seen } }
        func accepts(_ record: TimelineRecord) -> Bool { record.message.hasPrefix("neighbour_ready_at_swipe") }
        func emit(_ record: TimelineRecord) { lock.withLock { seen.append(record.message) } }
    }

    /// What the pager draws, every few milliseconds, from the moment its offset property changes (a requested move's slide sets it once).
    @MainActor
    private final class SlideSampler: NSObject {
        private let pager: UIScrollView
        private let index: () -> Int
        private var timer: Timer?
        private var observation: NSKeyValueObservation?
        /// Seconds since the slide began, the drawn offset and the session's page.
        private(set) var samples: [(t: Double, y: CGFloat, page: Int)] = []
        private(set) var startedAt: CFTimeInterval?

        init(_ pager: UIScrollView, page: @escaping () -> Int) {
            self.pager = pager
            index = page
            super.init()
            observation = pager.observe(\.contentOffset, options: [.new]) { [weak self] _, change in
                guard let self, startedAt == nil, let y = change.newValue?.y, y > 0 else { return }
                MainActor.assumeIsolated { self.startedAt = CACurrentMediaTime() }
            }
            // A timer, not a display link: the system stops a display link when nothing is drawn, and the layer's presentation
            // value is computed at the moment it is read.
            let timer = Timer(timeInterval: 0.004, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }

        private func tick() {
            guard let startedAt else { return }
            samples.append((CACurrentMediaTime() - startedAt, pager.layer.presentation()?.bounds.origin.y ?? pager.contentOffset.y, index()))
        }

        func stop() { timer?.invalidate(); observation?.invalidate() }

        /// The drawn offset at `t` seconds, as a fraction of `height`, linearly between the two samples around it.
        func fraction(at t: Double, height: CGFloat) -> CGFloat? {
            guard let after = samples.firstIndex(where: { $0.t >= t }), after > 0 else { return nil }
            let (a, b) = (samples[after - 1], samples[after])
            let share = b.t > a.t ? (t - a.t) / (b.t - a.t) : 0
            return (a.y + (b.y - a.y) * CGFloat(share)) / height
        }
    }

    // Fails if the requested move is not a FIXED 0.55 s ease-in-out slide (`ReelsPagerViewController.reelsAdvanceDuration`: a
    // different duration, a linear curve, or UIKit's own ~0.3 s animated offset), if the session settles before the slide has
    // arrived (the completion is the settle) or never, if the advance becomes a swipe in the log (a `neighbour_ready_at_swipe`
    // line for the video it lands on: only `scrollViewWillBeginDragging` starts a swipe), or if Reduce Motion stops jumping.
    @Test("an image's advance slides 0.55 s ease-in-out, settles when it arrives and is still no swipe; under Reduce Motion it jumps")
    func advanceSlidesAndReduceMotionJumps() async throws {
        let lines = ReadinessLines()
        let level = DigiaLogger.level
        DigiaLogger.configure(.info)
        DigiaLogger.registerSink(lines)
        defer { DigiaLogger.unregisterSink(lines); DigiaLogger.configure(level) }
        let normal = ReelsPagerViewController.reduceMotion
        defer { ReelsPagerViewController.reduceMotion = normal }

        for reduceMotion in [false, true] {
            var config = ReelsPlayerConfig()
            config.endBehavior = .advance
            let rig = try ReelsHostedRig(count: 0, config: config, recordsPage: true, reels: [image("a", sec: 1), try video("v")])
            defer { rig.tearDown() }
            ReelsPagerViewController.reduceMotion = { reduceMotion } // after the rig, which pins the sliding move
            try #require(await waitDrawn(rig))
            let pager = try #require(rig.pager)
            let height = pager.bounds.height
            let sampler = SlideSampler(pager) { rig.sessionPage }
            defer { sampler.stop() }
            try #require(await rig.wait(6) { settledPage(rig) == 1 }, "the image moved on")
            await rig.pause(0.5) // a video landing's readiness line (a swipe's) is written at the settle
            let between = sampler.samples.filter { $0.y > 1 && $0.y < height - 1 }
            if reduceMotion {
                #expect(between.isEmpty, "Reduce Motion: an instant jump, no drawn offset between the pages: \(between)")
            } else {
                let ys = sampler.samples.map(\.y)
                #expect(zip(ys, ys.dropFirst()).allSatisfy { $0 <= $1 + 0.5 }, "the slide only moves forward: \(ys)")
                let arrived = try #require(sampler.samples.first { $0.y >= height - 1 }, "the slide arrived").t
                #expect(arrived > 0.5 && arrived < 0.55 + 0.15, "it takes the fixed 0.55 s (+ a frame or two): \(arrived)")
                // The ease-in-out curve (0.42, 0, 0.58, 1) at 0.1 s, the middle and 0.45 s of 0.55 s; linear would be 0.18, 0.5, 0.82.
                let early = try #require(sampler.fraction(at: 0.1, height: height))
                let middle = try #require(sampler.fraction(at: 0.275, height: height))
                let late = try #require(sampler.fraction(at: 0.45, height: height))
                #expect(early < 0.12, "slow at the start: \(early)")
                #expect(abs(middle - 0.5) < 0.1, "half way at the middle: \(middle)")
                #expect(late > 0.88, "slow at the end: \(late)")
                #expect(
                    sampler.samples.filter { $0.y < height - 1 }.allSatisfy { $0.page == 0 },
                    "the session settles only when the slide has arrived: \(between)")
                #expect(sampler.samples.last?.page == 1, "and it does settle")
            }
            #expect(lines.lines.isEmpty, "an advance is no swipe: \(lines.lines)")
        }
    }

    // Fails if a touch during an advance does not stop it where it is (the slide would run on to the next page under the finger,
    // or the content would jump to the target as the drag takes over).
    @Test("a touch during the slide stops it where it is, without a jump")
    func touchTakesOverTheSlide() async throws {
        var config = ReelsPlayerConfig()
        config.endBehavior = .advance
        let rig = try ReelsHostedRig(count: 0, config: config, recordsPage: true, reels: [image("a", sec: 1), try image("b", sec: 5)])
        defer { rig.tearDown() }
        try #require(await waitDrawn(rig))
        let pager = try #require(rig.pager)
        let height = pager.bounds.height
        let sampler = SlideSampler(pager) { rig.sessionPage }
        defer { sampler.stop() }
        try #require(await rig.wait(6) { sampler.startedAt != nil }, "the slide began")
        await rig.pause(0.12)
        try TouchSynthesizer.drag(
            from: CGPoint(x: rig.size.width / 2, y: rig.size.height * 0.5), by: CGVector(dx: 0, dy: 40), in: rig.window, duration: 0.3)
        try #require(await rig.wait(6) { !rig.pagerIsMoving }, "the pager came to rest")
        await rig.pause(0.8)
        let ys = sampler.samples.map(\.y)
        #expect((ys.max() ?? height) < height - 1, "the slide did not run on to the next page: \(ys)")
        let steps = zip(ys, ys.dropFirst()).map { abs($1 - $0) }
        #expect((steps.max() ?? 0) < height * 0.12, "no frame jumps as the touch takes over: \(steps)")
        #expect(rig.sessionPage == 0, "the drag's own settle ran: back on the first page")
    }

    // Fails if a looping image moves on, which is `loop`'s whole meaning for a picture.
    @Test("with `loop` an image stays")
    func loopStays() async throws {
        let rig = try ReelsHostedRig(count: 0, recordsPage: true, reels: [image("a", sec: 1), image("b", sec: 1)])
        defer { rig.tearDown() }
        try #require(await waitDrawn(rig))
        await rig.pause(2.4)
        #expect(settledPage(rig) == 0)
        #expect(elapsed(rig, page: 0) == 1000, "it ran its second and reported 100 %")
    }

    // Fails if a tap stops pausing the timer in the full-screen player, or the second tap does not resume it where it was.
    @Test("a tap pauses the timer and a second tap resumes it")
    func tapPausesTheTimer() async throws {
        var config = ReelsPlayerConfig()
        config.endBehavior = .advance
        let rig = try ReelsHostedRig(count: 0, config: config, recordsPage: true, reels: [image("a", sec: 2), image("b", sec: 2)])
        defer { rig.tearDown() }
        try #require(await waitDrawn(rig))
        await rig.pause(0.5)
        try TouchSynthesizer.tap(at: centre(rig), in: rig.window)
        await rig.pause(0.3)
        let held = elapsed(rig, page: 0)
        await rig.pause(3)
        #expect(settledPage(rig) == 0, "paused for longer than the duration: no advance")
        #expect(abs(elapsed(rig, page: 0) - held) < 120, "the timer stood still")
        try TouchSynthesizer.tap(at: centre(rig), in: rig.window)
        #expect(await rig.wait(6) { settledPage(rig) == 1 }, "and runs on after the second tap")
    }

    // Fails if a swipe away and back starts the timer over (D21b rule 4: a reel resumes where the person left it): the first
    // report of the return must be the 1.3 s the run had reached (`ReelsImagePage` `onLeaving` and the settle's `rememberedMs`),
    // and the timer must not have run while the page was away.
    @Test("a swipe away and back resumes the image's timer where it stopped")
    func swipeBackResumes() async throws {
        var config = ReelsPlayerConfig()
        config.endBehavior = .advance
        let rig = try ReelsHostedRig(
            count: 0, config: config, recordsPage: true, reels: [image("a", sec: 3), image("b", sec: 20), image("c", sec: 20)])
        defer { rig.tearDown() }
        try #require(await waitDrawn(rig))
        await rig.pause(1.3)
        try swipe(rig, up: true)
        try #require(await rig.wait { settledPage(rig) == 1 })
        await rig.pause(2.5)
        // Nothing of page 0 is reported while it is away: the first report after this mark is the one of its return.
        let mark = rig.progress.count
        try swipe(rig, up: false)
        try #require(await rig.wait { settledPage(rig) == 0 })
        try #require(await rig.wait { rig.progress[mark...].contains { $0.page == 0 } })
        let first = try #require(rig.progress[mark...].first { $0.page == 0 })
        #expect(first.position >= 1_000 && first.position < 2_200, "it resumes where the 1.3 s run left it, not at 0 and not run on: \(first.position)")
    }

    // Fails if a completed image resumes at its end instead of starting again (D21b rule 4: `reelsResumeMs` reads a finished
    // timer as ended): a swipe back to an image that moved on by itself would sit at 100 % and advance at once.
    @Test("an image that completed starts again at 0 on a swipe back")
    func completedImageStartsAgain() async throws {
        var config = ReelsPlayerConfig()
        config.endBehavior = .advance
        let rig = try ReelsHostedRig(
            count: 0, config: config, recordsPage: true, reels: [image("a", sec: 1), image("b", sec: 20), image("c", sec: 20)])
        defer { rig.tearDown() }
        try #require(await waitDrawn(rig))
        try #require(await rig.wait(6) { settledPage(rig) == 1 }, "the first image moved on by itself")
        try #require(await waitDrawn(rig, page: 1))
        let mark = rig.progress.count
        try swipe(rig, up: false)
        try #require(await rig.wait { settledPage(rig) == 0 })
        try #require(await rig.wait { rig.progress[mark...].contains { $0.page == 0 } })
        let first = try #require(rig.progress[mark...].first { $0.page == 0 })
        #expect(first.position < 300, "it starts again at 0: \(first.position)")
    }

    // Fails if a page that was covered by a `.fullScreen` screen and is back stays unreported (`onAppear` must say a page that is
    // still drawn is shown again): the neighbours' holds and warms, and a Step Viewed, wait on that report (I11-r1-02).
    @Test("a full-screen cover over the image page, dismissed, leaves the page reported as drawn")
    func coverThenBackReportsDrawn() async throws {
        let rig = try ReelsHostedRig(count: 0, recordsPage: true, reels: [image("a", sec: 20), image("b", sec: 20)])
        defer { rig.tearDown() }
        try #require(await waitDrawn(rig))
        try #require(await rig.wait { rig.pageEvents.contains { $0.page == 0 && $0.shown } })
        var presenter = try #require(rig.window.rootViewController)
        while let next = presenter.presentedViewController { presenter = next }
        let cover = UIViewController()
        cover.modalPresentationStyle = .fullScreen
        presenter.present(cover, animated: false)
        await rig.pause(0.6)
        #expect(rig.pageEvents.last { $0.page == 0 }?.shown == false, "while covered the page is not shown")
        cover.dismiss(animated: false)
        #expect(await rig.wait { rig.pageEvents.last { $0.page == 0 }?.shown == true }, "back: reported as drawn again")
    }

    // Fails if a long press stops holding the timer.
    @Test("a long press holds the timer while the finger is down")
    func longPressHolds() async throws {
        var config = ReelsPlayerConfig()
        config.endBehavior = .advance
        let rig = try ReelsHostedRig(count: 0, config: config, recordsPage: true, reels: [image("a", sec: 1), image("b", sec: 5)])
        defer { rig.tearDown() }
        try #require(await waitDrawn(rig))
        try TouchSynthesizer.press(at: centre(rig), in: rig.window, for: 2.2)
        #expect(settledPage(rig) == 0, "held for more than its duration")
        #expect(await rig.wait(6) { settledPage(rig) == 1 }, "released: it runs on")
    }

    // Fails if a failed picture advances, shows no label, or reacts to a tap; `invalid_url` stands for every final kind.
    @Test("a failed image shows the label, reports its kind, never advances and ignores a tap")
    func failedImage() async throws {
        var config = ReelsPlayerConfig()
        config.endBehavior = .advance
        let rig = try ReelsHostedRig(
            count: 0, config: config, recordsPage: true, reels: [image("a", sec: 1, link: "reel.jpg"), image("b", sec: 1)])
        defer { rig.tearDown() }
        try #require(await rig.wait { !rig.failures.isEmpty })
        #expect(rig.failures == ["invalid_url"])
        #expect(rig.accessibleElements().contains { $0.accessibilityLabel == reelImageFailureLabel }, "the label shows")
        try TouchSynthesizer.tap(at: centre(rig), in: rig.window)
        await rig.pause(2.2)
        #expect(settledPage(rig) == 0, "a failed reel is never moved on from by itself")
        #expect(rig.progress.isEmpty, "and its timer never ran")
    }

    // Fails if the SDK's mute stays on an image page, or does not come back on a video; the page has no seek bar either.
    @Test("no sound control and no seek bar on an image page; both are back on the video")
    func noSoundControlOnAnImage() async throws {
        let rig = try ReelsHostedRig(count: 0, recordsPage: true, reels: [image("a", sec: 20), try video("v")])
        defer { rig.tearDown() }
        try #require(await waitDrawn(rig))
        func hasMute() -> Bool {
            rig.accessibleElements().contains { ["Mute reels", "Unmute reels"].contains($0.accessibilityLabel ?? "") }
        }
        func hasSeekBar() -> Bool {
            rig.accessibleElements().contains { ($0.accessibilityLabel ?? "").lowercased().contains("seek") || ($0.accessibilityLabel ?? "").lowercased().contains("progress") }
        }
        #expect(!hasMute(), "the image has no sound to mute")
        #expect(!hasSeekBar())
        try swipe(rig, up: true)
        try #require(await rig.wait { settledPage(rig) == 1 })
        #expect(await rig.wait { hasMute() }, "the SDK's mute is back for the video")
        try swipe(rig, up: false)
        try #require(await rig.wait { settledPage(rig) == 0 })
        #expect(await rig.wait { !hasMute() }, "and gone again for the image")
    }

    /// A chrome canvas with a magenta `storyMute` widget in its top right quarter.
    private func chromeWithMute() throws -> CampaignCanvas {
        try CampaignCanvasParser().parse([
            "version": 2, "canvasWidth": 360, "canvasHeight": 640,
            "background": ["type": "solid", "color": ["value": "#00000000"]],
            "children": [[
                "kind": "widget", "id": "mute", "rect": ["x": 0.6, "y": 0.1, "width": 0.3, "height": 0.15],
                "widget": ["type": "digia/storyMute", "props": [
                    "visible": true, "iconColor": "#FFFFFF", "backgroundColor": "#FF00FF"]],
            ]],
        ])
    }

    /// Whether the screen shows the widget's magenta anywhere in its top half.
    private func showsMagenta(_ rig: ReelsHostedRig) -> Bool {
        let image = rig.snapshot()
        let size = rig.size
        for y in stride(from: size.height * 0.05, to: size.height * 0.5, by: 6) {
            for x in stride(from: size.width * 0.4, to: size.width * 0.95, by: 6) {
                let pixel = ReelsPageLayoutTests.pixel(image, at: CGPoint(x: x, y: y))
                if pixel.r > 220, pixel.g < 60, pixel.b > 220 { return true }
            }
        }
        return false
    }

    // Fails if the chrome canvas's own `storyMute` stays on an image page (the dashboard's default chrome has one, so every
    // default reels campaign would show a sound toggle on a picture), or does not come back on the video.
    @Test("the chrome's storyMute widget draws nothing on an image page and is back on the video")
    func chromeMuteWidgetHidden() async throws {
        let rig = try ReelsHostedRig(
            count: 0, chrome: try chromeWithMute(), recordsPage: true, reels: [image("a", sec: 20), try video("v")])
        defer { rig.tearDown() }
        try #require(await waitDrawn(rig))
        await rig.pause(0.5)
        #expect(!showsMagenta(rig), "no mute widget over the picture")
        try swipe(rig, up: true)
        try #require(await rig.wait { settledPage(rig) == 1 })
        #expect(await rig.wait { showsMagenta(rig) }, "the widget is drawn on the video")
        try swipe(rig, up: false)
        try #require(await rig.wait { settledPage(rig) == 0 })
        #expect(await rig.wait { !showsMagenta(rig) }, "and gone again on the picture")
    }
}
}
