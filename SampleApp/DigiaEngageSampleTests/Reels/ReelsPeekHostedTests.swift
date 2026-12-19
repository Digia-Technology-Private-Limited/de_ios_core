import SwiftUI
import Testing
import UIKit

@testable import DigiaEngage
@testable import DigiaVideoEngine

extension HostedUITests {
/// The swipe hint of a loop reel (D23) on a real pager: the page peeks through offsets between the page and the next and springs
/// back to the same page, no page change is reported, a touch takes over, and Reduce Motion shows a chevron instead. Image reels
/// (the first loop of a picture is its `durationSec`) keep the tests short.
@Suite("Reels swipe hint", .serialized, .tags(.component, .media))
@MainActor
struct ReelsPeekHostedTests {
    private static func asset(_ name: String) throws -> String {
        let workspace = try #require(FixtureLoader.workspaceURL())
        return workspace.appendingPathComponent("testkit/mock-server/assets/\(name)").absoluteString
    }

    private func image(_ id: String, sec: Int) throws -> Reel {
        Reel(
            id: id, videoUrl: nil, posterUrl: nil, overlay: nil, imageUrl: try Self.asset("strawberry.jpg"),
            imageDurationMs: sec * 1000, fit: .cover)
    }

    private final class ReadinessLines: DiagnosticSink, @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [String] = []
        var lines: [String] { lock.withLock { seen } }
        func accepts(_ record: TimelineRecord) -> Bool { record.message.hasPrefix("neighbour_ready_at_swipe") }
        func emit(_ record: TimelineRecord) { lock.withLock { seen.append(record.message) } }
    }

    private func pagerController(_ rig: ReelsHostedRig) -> ReelsPagerViewController? {
        func find(_ controller: UIViewController) -> ReelsPagerViewController? {
            if let found = controller as? ReelsPagerViewController { return found }
            return controller.children.lazy.compactMap(find).first
        }
        return rig.window.rootViewController.flatMap(find)
    }

    /// The offset as drawn (the presentation layer of the scroll view while an animator moves it).
    private func drawnOffset(_ pager: UIScrollView) -> CGFloat {
        pager.layer.presentation()?.bounds.origin.y ?? pager.contentOffset.y
    }

    private func chevron(_ rig: ReelsHostedRig) -> UIView? {
        func find(_ view: UIView) -> UIView? {
            if view.accessibilityIdentifier == "ReelsPeekChevron" { return view }
            return view.subviews.lazy.compactMap(find).first
        }
        return find(rig.window)
    }

    /// Starts a rig of two pictures, the first with a 1 s timer, and waits until the pager and the next picture are ready.
    private func rig(_ first: Reel? = nil) async throws -> ReelsHostedRig {
        let rig = try ReelsHostedRig(count: 0, reels: [try first ?? image("a", sec: 1), try image("b", sec: 5), try image("c", sec: 5)])
        try #require(await rig.wait { rig.progress.contains { $0.page == 0 } }, "the first picture drew")
        return rig
    }

    // Fails if the loop end of a picture stops asking for the hint, the slide stops going through the peek offsets (`reelsPeekFraction`
    // of the page) or does not return to offset 0 on the same page, the session or the log takes the peek for a swipe (a settle, a
    // `neighbour_ready_at_swipe` line), or the hint repeats on the next loop.
    @Test("the first loop of a looping picture peeks about 13 % of the page and springs back to the same page, once, and is no swipe")
    func peeksOnceAndReturns() async throws {
        let lines = ReadinessLines()
        let level = DigiaLogger.level
        DigiaLogger.configure(.info)
        DigiaLogger.registerSink(lines)
        defer { DigiaLogger.unregisterSink(lines); DigiaLogger.configure(level) }
        let rig = try await rig()
        defer { rig.tearDown() }
        let pager = try #require(rig.pager)
        let controller = try #require(pagerController(rig))
        let height = pager.bounds.height
        var samples: [CGFloat] = []
        let end = Date().addingTimeInterval(5)
        while Date() < end {
            samples.append(drawnOffset(pager))
            try? await Task.sleep(nanoseconds: 16_000_000)
            // The peek is over once the offset came back after having left.
            if (samples.max() ?? 0) > 5, samples.last.map({ $0 < 0.5 }) ?? false { break }
        }
        let peak = samples.max() ?? 0
        #expect(peak > height * 0.10 && peak < height * 0.16, "the peak is about 13 % of the page: \(peak / height)")
        #expect(samples.filter { $0 > 2 && $0 < peak - 2 }.count >= 4, "it passes through offsets between rest and peak")
        #expect(abs(pager.contentOffset.y) < 0.5, "back at offset 0")
        #expect(controller.model.session.index == 0, "the same page")
        // No second peek on the next loops of the showing, and no swipe in the log.
        await rig.pause(1.5)
        #expect(abs(drawnOffset(pager)) < 0.5)
        #expect(lines.lines.isEmpty, "a peek is no swipe: \(lines.lines)")
        #expect(controller.model.session.index == 0)
    }

    // Fails if a touch during the peek no longer stops it (`scrollViewWillBeginDragging` → `ReelsPeekPlayer.cancel`): the animator would
    // pull the page back under the finger, or the swipe that follows would not land on the next page.
    @Test("a swipe that starts during the peek takes it over, and the gesture works as normal")
    func touchCancels() async throws {
        let rig = try await rig(try image("a", sec: 1))
        defer { rig.tearDown() }
        let pager = try #require(rig.pager)
        let controller = try #require(pagerController(rig))
        let height = pager.bounds.height
        try #require(await rig.wait(4) { drawnOffset(pager) > 8 }, "the peek started")
        let finger = try TouchSynthesizer.Finger(window: rig.window, start: CGPoint(x: rig.size.width / 2, y: height * 0.8))
        for step in 1 ... 10 { try finger.move(to: CGPoint(x: rig.size.width / 2, y: height * (0.8 - 0.05 * CGFloat(step)))) }
        // The finger took the page where it was: the peek's animator is gone, so nothing pulls the page back to 0 under the finger.
        await rig.pause(0.8)
        #expect((rig.pagerOffset ?? 0) > height * 0.3, "the finger holds the page, nothing returned it to rest: \(rig.pagerOffset ?? -1)")
        try finger.release()
        let rested = await rig.wait(4) { rig.pagerOffset.map { abs($0 - height) < 1 } ?? false }
        #expect(rested, "the swipe lands on the next reel (offset \(rig.pagerOffset ?? -1))")
        #expect(await rig.wait(2) { controller.model.session.index == 1 }, "the session follows the swipe")
    }

    // Fails if Reduce Motion no longer replaces the slide by the chevron (`reelsPeekDue` → `.chevron`): the pager would move, or no
    // chevron (with its label) would show.
    @Test("under Reduce Motion the pager does not move and a chevron with a label fades in and out")
    func reduceMotionShowsChevron() async throws {
        let normal = ReelsPagerViewController.reduceMotion
        defer { ReelsPagerViewController.reduceMotion = normal }
        let rig = try await rig()
        defer { rig.tearDown() }
        ReelsPagerViewController.reduceMotion = { true } // after the rig, which pins the sliding move
        let pager = try #require(rig.pager)
        var peakOffset: CGFloat = 0
        var peakAlpha: CGFloat = 0
        var label: String?
        let end = Date().addingTimeInterval(4)
        while Date() < end {
            peakOffset = max(peakOffset, abs(drawnOffset(pager)))
            if let chevron = chevron(rig) {
                let alpha = CGFloat(chevron.layer.presentation()?.opacity ?? Float(chevron.alpha))
                peakAlpha = max(peakAlpha, alpha)
                if alpha > 0.1 { label = chevron.accessibilityLabel }
                if peakAlpha > 0.9, alpha < 0.05 { break }
            }
            try? await Task.sleep(nanoseconds: 16_000_000)
        }
        #expect(peakAlpha > 0.5, "the chevron faded in: \(peakAlpha)")
        #expect(peakOffset < 0.5, "the pager did not move: \(peakOffset)")
        #expect(label == "Swipe up for the next reel")
        #expect(chevron(rig)?.isUserInteractionEnabled == false)
        // It is laid out: a real size, near the bottom centre of the pager (a chevron never laid out sits at the origin, invisible).
        let drawn = try #require(chevron(rig))
        let box = drawn.convert(drawn.bounds, to: rig.window)
        #expect(box.width > 10 && box.height > 5, "the chevron has a size: \(box)")
        #expect(abs(box.midX - rig.window.bounds.midX) < 2 && box.midY > rig.window.bounds.height * 0.7, "near the bottom centre: \(box)")
    }
}
}
