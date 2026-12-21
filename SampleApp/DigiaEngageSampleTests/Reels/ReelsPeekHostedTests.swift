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

    /// Counts consecutive frames at rest: the bouncy way back crosses rest more than once, so the hint is over when the page stays there.
    private struct Calm {
        var frames = 0
        mutating func settled(_ atRest: Bool) -> Bool {
            frames = atRest ? frames + 1 : 0
            return frames >= 12
        }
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
        var calm = Calm()
        let end = Date().addingTimeInterval(5)
        while Date() < end {
            samples.append(drawnOffset(pager))
            try? await Task.sleep(nanoseconds: 16_000_000)
            // The peek is over once the offset came back after having left.
            if (samples.max() ?? 0) > 5, calm.settled(abs(samples.last ?? 1) < 0.5) { break }
        }
        let peak = samples.max() ?? 0
        #expect(peak > height * 0.10 && peak < height * 0.16, "the peak is about 13 % of the page: \(peak / height)")
        #expect(samples.filter { $0 > 2 && $0 < peak - 2 }.count >= 4, "it passes through offsets between rest and peak")
        #expect(abs(pager.contentOffset.y) < 0.5, "back at offset 0")
        #expect((samples.min() ?? 0) > -0.5, "the first reel is never drawn past its start")
        #expect(samples.allSatisfy { $0 < height * 0.5 }, "never near a page change")
        #expect(controller.model.session.index == 0, "the same page")
        // No second peek on the next loops of the showing, and no swipe in the log.
        await rig.pause(1.5)
        #expect(abs(drawnOffset(pager)) < 0.5)
        #expect(lines.lines.isEmpty, "a peek is no swipe: \(lines.lines)")
        #expect(controller.model.session.index == 0)
    }

    // Fails if the hint is dropped when the player starts on a page other than 0 (Action.openReels with an index): the peek's base is the
    // settled page's offset, not 0.
    @Test("a player opened on reel 2 of 5 peeks from reel 2 and comes back to it")
    func peeksFromANonZeroStart() async throws {
        let rig = try ReelsHostedRig(
            count: 0, reels: [try image("a", sec: 5), try image("b", sec: 5), try image("c", sec: 1), try image("d", sec: 5), try image("e", sec: 5)],
            startIndex: 2)
        defer { rig.tearDown() }
        try #require(await rig.wait { rig.progress.contains { $0.page == 2 } }, "reel 2 drew")
        let pager = try #require(rig.pager)
        let controller = try #require(pagerController(rig))
        let height = pager.bounds.height
        try #require(abs(pager.contentOffset.y - 2 * height) < 1, "the pager rests on reel 2: \(pager.contentOffset.y)")
        // What the person sees: where reel 2's cell is drawn in the window, not only the scroll view's offset.
        func cellTop() -> CGFloat? {
            (pager as? UICollectionView ?? pagerController(rig)!.collectionView).visibleCells.first { $0.convert($0.bounds, to: rig.window).midY > 0 && abs($0.convert($0.bounds, to: rig.window).minY) < height * 0.5 }
                .map { $0.convert($0.bounds, to: rig.window).minY }
        }
        let restTop = try #require(cellTop())
        var drawnShift: CGFloat = 0
        var peak: CGFloat = 0
        var troughSeen: CGFloat = 0
        var calm = Calm()
        let end = Date().addingTimeInterval(5)
        while Date() < end {
            let drawn = drawnOffset(pager) - 2 * height
            peak = max(peak, drawn)
            if let top = cellTop() { drawnShift = max(drawnShift, restTop - top) }
            troughSeen = min(troughSeen, drawn)
            if peak > 5, calm.settled(abs(drawn) < 0.5) { break }
            try? await Task.sleep(nanoseconds: 16_000_000)
        }
        #expect(peak > height * 0.10 && peak < height * 0.16, "peeked about 13 % from reel 2: \(peak / height)")
        #expect(abs(pager.contentOffset.y - 2 * height) < 0.5, "back on reel 2, exactly")
        #expect(troughSeen < -height * 0.005 && troughSeen > -height * 0.12, "the spring overshoots past rest in the opposite direction: \(troughSeen / height)")
        #expect(drawnShift > height * 0.10, "the page itself is drawn higher by the peek: \(drawnShift / height)")
        #expect(controller.model.session.index == 2)
    }

    // Fails if a real video's loop is not read when the player opened on reel 2 of 5 (Action.openReels with an index): the same hint as
    // from reel 0, from reel 2's offset.
    @Test("a real video loop of a player opened on reel 2 of 5 peeks from reel 2")
    func videoWrapFromANonZeroStart() async throws {
        let rig = try ReelsHostedRig(count: 5, startIndex: 2)
        defer { rig.tearDown() }
        try #require(await rig.wait(12) { (rig.player(2)?.positionMs ?? 0) > 800 && rig.player(3) != nil }, "reel 2 plays, reel 3 is held")
        let pager = try #require(rig.pager)
        let controller = try #require(pagerController(rig))
        let height = pager.bounds.height
        let player = try #require(rig.player(2))
        // The video layer itself, as the window sees it: it must be drawn higher at the peak, not only the pager's offset.
        func videoTop() -> CGFloat? { rig.layer(of: 2).map { $0.convert($0.bounds, to: rig.window.layer).minY } }
        let restTop = try #require(videoTop())
        var videoShift: CGFloat = 0
        player.seek(toMillis: (player.durationMs ?? 0) - 1_500)
        var peak: CGFloat = 0
        var troughSeen: CGFloat = 0
        var calm = Calm()
        let end = Date().addingTimeInterval(8)
        while Date() < end {
            let drawn = drawnOffset(pager) - 2 * height
            peak = max(peak, drawn)
            if let top = videoTop() { videoShift = max(videoShift, restTop - top) }
            troughSeen = min(troughSeen, drawn)
            if peak > 5, calm.settled(abs(drawn) < 0.5) { break }
            try? await Task.sleep(nanoseconds: 16_000_000)
        }
        #expect(peak > height * 0.10 && peak < height * 0.16, "peeked about 13 % from reel 2: \(peak / height)")
        #expect(abs(pager.contentOffset.y - 2 * height) < 0.5, "back on reel 2, exactly")
        #expect(troughSeen < -height * 0.005 && troughSeen > -height * 0.12, "the spring overshoots past rest in the opposite direction: \(troughSeen / height)")
        #expect(videoShift > height * 0.10, "the video layer is drawn higher by the peek: \(videoShift / height)")
        #expect(controller.model.session.index == 2)
    }

    /// The mean absolute difference (0...255) between the top `rows` pixel rows of two renders of the same window.
    private func topRowsDifference(_ a: UIImage, _ b: UIImage, rows: Int) -> Double {
        func bytes(_ image: UIImage) -> (data: [UInt8], width: Int)? {
            guard let cg = image.cgImage else { return nil }
            let width = cg.width
            var data = [UInt8](repeating: 0, count: width * rows * 4)
            guard let context = CGContext(
                data: &data, width: width, height: rows, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return nil }
            // Draws the image so that its top rows land in the buffer.
            context.draw(cg, in: CGRect(x: 0, y: rows - cg.height, width: width, height: cg.height))
            return (data, width)
        }
        guard let x = bytes(a), let y = bytes(b), x.data.count == y.data.count, !x.data.isEmpty else { return 0 }
        var total = 0
        for index in 0 ..< x.data.count { total += abs(Int(x.data[index]) - Int(y.data[index])) }
        return Double(total) / Double(x.data.count)
    }

    // Fails if the pager's offset moves but nothing the person sees does (the pixels at the top of the window are those of the resting page,
    // although the cells are logged moving): the render at the peak must differ from the resting render.
    @Test("what is drawn moves with the peek, not only the pager's offset")
    func drawnPixelsMove() async throws {
        let rig = try ReelsHostedRig(
            count: 0, reels: [try image("a", sec: 5), try image("b", sec: 5), try image("c", sec: 2), try image("d", sec: 5), try image("e", sec: 5)],
            startIndex: 2)
        defer { rig.tearDown() }
        try #require(await rig.wait { rig.progress.contains { $0.page == 2 } }, "reel 2 drew")
        let pager = try #require(rig.pager)
        let height = pager.bounds.height
        await rig.pause(0.5)
        let resting = rig.snapshot()
        var best = 0.0
        let end = Date().addingTimeInterval(5)
        while Date() < end {
            if drawnOffset(pager) - 2 * height > height * 0.08 {
                best = max(best, topRowsDifference(resting, rig.snapshot(), rows: 120))
                break
            }
            try? await Task.sleep(nanoseconds: 8_000_000)
        }
        #expect(best > 2, "the render at the peak differs from the resting render at the top: \(best)")
    }

    // Fails if the hint goes back to UIKit animators, which a host that turns animations off (or runs layers at another speed) ends at once:
    // the page would jump out and back inside one frame and nothing would ever be drawn between (the real RN app: `reels_peek due=slide`, no movement).
    @Test("the hint is drawn although the host has UIKit animations switched off")
    func peeksWithAnimationsOff() async throws {
        let rig = try await rig()
        defer { rig.tearDown() }
        UIView.setAnimationsEnabled(false)
        defer { UIView.setAnimationsEnabled(true) }
        let pager = try #require(rig.pager)
        let height = pager.bounds.height
        var samples: [CGFloat] = []
        var calm = Calm()
        let end = Date().addingTimeInterval(5)
        while Date() < end {
            samples.append(drawnOffset(pager))
            try? await Task.sleep(nanoseconds: 16_000_000)
            if (samples.max() ?? 0) > 5, calm.settled(abs(samples.last ?? 1) < 0.5) { break }
        }
        let peak = samples.max() ?? 0
        #expect(peak > height * 0.10 && peak < height * 0.16, "peeked: \(peak / height)")
        #expect(samples.filter { $0 > 2 && $0 < peak - 2 }.count >= 4, "through offsets between rest and peak, frame by frame")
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

    // D24-r1-01. Fails if the pager leaving its window no longer ends the hint (`onLeftWindow` → `cancelPeek`): the peek's display link
    // keeps writing the offset of a view nobody sees.
    @Test("a pager that leaves its window mid-hint ends the hint, back at rest, with no link left")
    func leavingTheWindowEndsTheHint() async throws {
        let rig = try await rig(try image("a", sec: 1))
        defer { rig.tearDown() }
        let controller = try #require(pagerController(rig))
        try #require(await rig.wait(4) { controller.peeker.isActive }, "the hint started")
        let link = try #require(controller.peeker.link)
        controller.collectionView.removeFromSuperview()
        #expect(!controller.peeker.isActive, "the hint ended with the window")
        #expect(abs(controller.collectionView.contentOffset.y) < 0.5, "back at the reel's rest")
        await rig.pause(0.2)
        let stopped = link.timestamp
        await rig.pause(0.3)
        #expect(link.timestamp == stopped, "the link fires no more")
    }

    // D24-r1-01, the reviewer's reproduction. Fails if a player torn down mid-hint leaves its display link running (the link's
    // timestamp kept advancing after the controller and the peeker were freed).
    @Test("a player torn down mid-hint leaves no display link running")
    func tearDownMidHint() async throws {
        let rig = try await rig(try image("a", sec: 1))
        // Only the link is kept: the controller and the peeker are freed by the teardown.
        let link: CADisplayLink = try await {
            let controller = try #require(pagerController(rig))
            try #require(await rig.wait(4) { controller.peeker.isActive }, "the hint started")
            return try #require(controller.peeker.link)
        }()
        rig.tearDown()
        await rig.pause(0.3)
        let stopped = link.timestamp
        await rig.pause(0.3)
        #expect(link.timestamp == stopped, "no frame after the teardown: \(stopped) -> \(link.timestamp)")
    }
}
}
