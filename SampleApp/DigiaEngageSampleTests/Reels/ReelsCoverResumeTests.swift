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
}
}
