import AVFoundation
import SwiftUI
import Testing
import UIKit

@testable import DigiaEngage
@testable import DigiaVideoEngine

extension HostedUITests {
@Suite("Reels cover resume", .serialized, .tags(.component, .media))
@MainActor
struct ReelsCoverResumeTests {
    private func positions(_ rig: ReelsInlineHostedRig, _ index: Int, for seconds: Double) async -> [Int64] {
        var out: [Int64] = []
        let start = Date()
        while Date().timeIntervalSince(start) < seconds {
            out.append(rig.player(index)?.positionMs ?? -1)
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return out
    }

    private func top(_ window: UIWindow) -> UIViewController? {
        var vc = window.rootViewController
        while let next = vc?.presentedViewController { vc = next }
        return vc
    }

    // Fails if the page borrows with `startMs: 0` on a remount of the settled page that already drew its first frame
    // (`ReelsVideoPage` `startMs`): a `.fullScreen` cover takes the story layer's view out of the window, the page
    // re-borrows and the reel restarts at 0 (P4i-r2-01).
    @Test("a screen presented over the open player, then dismissed, plays on from where it was", arguments: ["fullScreen", "overFullScreen"])
    func coverOverPlayer(style: String) async throws {
        let rig = try await ReelsInlineHostedRig(style: "canvasButton")
        defer { rig.tearDown() }
        _ = try rig.deliver()
        try await rig.harness.settle(1.0)
        try await rig.harness.tap(id: "watch_reel_3")
        _ = try #require(rig.surface.player)
        try await rig.wait("reel 3 plays", timeout: 10) { (rig.player(2)?.positionMs ?? 0) > 3_000 }
        let before = rig.player(2)?.positionMs ?? -1
        let presenter = try #require(top(rig.window))
        let cover = UIViewController()
        cover.view.backgroundColor = .systemRed
        cover.modalPresentationStyle = style == "fullScreen" ? .fullScreen : .overFullScreen
        presenter.present(cover, animated: false)
        _ = await positions(rig, 2, for: 1.0)
        cover.dismiss(animated: false)
        let after = await positions(rig, 2, for: 2.0)
        let firstSeen = after.first { $0 >= 0 } ?? -1
        #expect(firstSeen >= before - 300, "the reel plays on from where it was: before \(before), first seen after \(firstSeen)")
    }

    private func views<T: UIView>(_ type: T.Type, in root: UIView) -> [T] {
        var found: [T] = []
        if let match = root as? T { found.append(match) }
        for subview in root.subviews { found += views(type, in: subview) }
        return found
    }

    // Fails if the model forgets that the reel swiped to already drew its first frame while it was a parked neighbour
    // (`ReelsPlayerModel.pagerSettled` puts it back into `started`): after a `.fullScreen` cover it restarts at 0 (D16i-r1-01).
    @Test("a screen over a reel that was swiped to, then dismissed, plays on from where it was")
    func coverOverSwipedToReel() async throws {
        let rig = try await ReelsInlineHostedRig(style: "canvasButton")
        defer { rig.tearDown() }
        _ = try rig.deliver()
        try await rig.harness.settle(1.0)
        try await rig.harness.tap(id: "watch_reel_3")
        _ = try #require(rig.surface.player)
        try await rig.wait("reel 3 plays", timeout: 10) { (rig.player(2)?.positionMs ?? 0) > 800 }
        try await rig.wait("reel 2 neighbour held", timeout: 10) { rig.player(1) != nil }
        try await rig.harness.settle(1.0)
        let pager = try #require(views(ReelsPagerCollectionView.self, in: rig.window).first { $0.window != nil })
        try TouchSynthesizer.drag(
            from: CGPoint(x: 195, y: 844 * 0.3), by: CGVector(dx: 0, dy: 844 * 0.5), in: rig.window, duration: 0.3)
        try await rig.wait("on reel 2", timeout: 10) {
            Int((pager.contentOffset.y / max(pager.bounds.height, 1)).rounded()) == 1 && !pager.isDecelerating
        }
        try await rig.wait("reel 2 plays past 3 s", timeout: 10) { (rig.player(1)?.positionMs ?? 0) > 3_000 }
        let before = rig.player(1)?.positionMs ?? -1
        let cover = UIViewController()
        cover.view.backgroundColor = .systemRed
        cover.modalPresentationStyle = .fullScreen
        try #require(top(rig.window)).present(cover, animated: false)
        _ = await positions(rig, 1, for: 1.0)
        cover.dismiss(animated: false)
        let after = await positions(rig, 1, for: 2.0)
        let firstSeen = after.first { $0 >= 0 } ?? -1
        #expect(firstSeen >= before - 300, "the reel plays on from where it was: before \(before), first seen after \(firstSeen)")
    }

    private func nextButtonOverlay() throws -> CampaignCanvas {
        let json = """
            {"id":"c1","campaignKey":"k1","campaignType":"reels","templateConfig":{"templateType":"reels",
            "entry":{"kind":"direct"},"reels":[{"id":"a","videoUrl":"https://cdn.test/a.mp4","overlay":
            {"version":2,"canvasWidth":360,"canvasHeight":640,"children":[{"kind":"widget","id":"w",
            "rect":{"x":0.1,"y":0.88,"width":0.8,"height":0.12},"widget":{"type":"digia/button","props":
            {"label":{"spans":[{"text":"Next"}]},"onClick":{"steps":[{"type":"Action.next"}]}}}}]}}]}}
            """
        let object = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        guard case let .reels(config) = try #require(try CampaignModel.fromJson(object)).config else { throw CancellationError() }
        return try #require(config.reels.first?.overlay)
    }

    // Fails if a pager that left the window mid-move is not put on a page when it comes back
    // (`ReelsPagerViewController.restOnNearestPage`, from `ReelsPagerCollectionView.didMoveToWindow`): a programmatic move
    // settles only through its animation's end, which a `.fullScreen` cover cuts short, so the pager stays between two pages
    // and, with the anchor term of the play gate, no reel plays (D16i-r2-01).
    @Test("a screen over the full-screen player during a move to the next reel, then dismissed: the pager is on a page and one reel plays",
          arguments: [0.1, 0.15])
    func coverDuringMoveFullScreen(delay: Double) async throws {
        let rig = try ReelsHostedRig(count: 3, overlay: try nextButtonOverlay())
        defer { rig.tearDown() }
        try #require(await rig.waitPlaying())
        let h = rig.size.height
        let buttons = rig.accessibleElements().filter {
            $0.accessibilityTraits.contains(.button) && $0.accessibilityFrame.minY > h * 0.8
        }
        try #require(buttons.count == 1, "the Next button is reachable")
        buttons[0].accessibilityActivate()
        await rig.pause(delay)
        let mid = rig.pagerOffset ?? -1
        try #require(mid > 1 && mid < h - 1, "the move is still running when the cover comes: offset \(mid) of \(h)")
        let cover = UIViewController()
        cover.modalPresentationStyle = .fullScreen
        try #require(top(rig.window)).present(cover, animated: false)
        await rig.pause(1.0)
        cover.dismiss(animated: false)
        try #require(await rig.wait {
            guard let offset = rig.pagerOffset else { return false }
            return abs(offset - (offset / h).rounded() * h) < 1
        }, "the pager rests on a page: offset \(rig.pagerOffset ?? -1), page height \(h)")
        try #require(await rig.wait { (0 ..< 3).filter { rig.player($0)?.isPlaying == true }.count == 1 }, "exactly one reel plays")
    }

    // The same through the slot's own VoiceOver action, with the cover over a host screen.
    @Test("a screen over the slot during a move to the next reel, then dismissed: the pager is on a page and one reel plays",
          arguments: [0.1, 0.15])
    func coverDuringMoveSlot(delay: Double) async throws {
        let rig = try await ReelsInlineHostedRig(style: "inSlot", host: .plain)
        defer { rig.tearDown() }
        _ = try rig.deliver()
        try await rig.wait("reel 0 plays") { (rig.player(0)?.positionMs ?? 0) > 1_000 }
        let slot = try #require(rig.harness.element(id: "ReelsInSlotPlayer"))
        let next = try #require(slot.accessibilityCustomActions?.first { $0.name == "Next reel" })
        let pager = try #require(views(ReelsPagerCollectionView.self, in: rig.window).first)
        _ = next.actionHandler?(next)
        try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        let cover = UIViewController()
        cover.modalPresentationStyle = .fullScreen
        try #require(top(rig.window)).present(cover, animated: false)
        _ = await positions(rig, 0, for: 1.0)
        cover.dismiss(animated: false)
        try await rig.wait("the pager rests on a page") {
            let h = max(pager.bounds.height, 1)
            return abs(pager.contentOffset.y - (pager.contentOffset.y / h).rounded() * h) < 1
        }
        try await rig.wait("exactly one reel plays") { (0 ..< 3).filter { rig.player($0)?.isPlaying == true }.count == 1 }
    }
}
}
