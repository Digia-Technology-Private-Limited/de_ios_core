import SwiftUI
import Testing
import UIKit

@testable import DigiaEngage

extension HostedUITests {
/// A MEASUREMENT HARNESS for the image reels (D17, manual visual check), not a regression test: skipped unless
/// `DIGIA_REELS_IMAGE_OUT=<folder>` is in the test runner's environment
/// (`TEST_RUNNER_DIGIA_REELS_IMAGE_OUT=... xcodebuild test -only-testing:DigiaEngageSampleTests/HostedUITests/ReelsImageVisualProbe ...`).
/// It writes PNGs of the screen: an image page with its overlay, the three fits of a picture and of a poster, the `inSlot` player
/// at a campaign height of 480 over 360, and an image whose link cannot connect (the spinner stays, no label).
@Suite("Reels image visual probe", .serialized, .tags(.component, .media))
@MainActor
struct ReelsImageVisualProbe {
    private nonisolated static let out = ProcessInfo.processInfo.environment["DIGIA_REELS_IMAGE_OUT"]

    @Test("image pages, fits, the slot height and the offline spinner", .enabled(if: ReelsImageVisualProbe.out != nil))
    func probe() async throws {
        let folder = try #require(Self.out)
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("reels-image-probe-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let workspace = try #require(FixtureLoader.workspaceURL())
        let strawberry = workspace.appendingPathComponent("testkit/mock-server/assets/strawberry.jpg").absoluteString
        let bands = try ReelsFitTests.bandsForProbe(in: scratch)

        // 1. An image page with an overlay: no mute, no seek bar, the SDK's close.
        do {
            let rig = try ReelsHostedRig(
                count: 0, config: ReelsPlayerConfig(), overlay: try ReelsHostedRig.overlayWithDismissButton(),
                reels: [Reel(
                    id: "a", videoUrl: nil, posterUrl: nil, overlay: try ReelsHostedRig.overlayWithDismissButton(),
                    imageUrl: strawberry, imageDurationMs: 30_000)])
            await rig.pause(1.5)
            rig.snapshot(to: folder + "/image-page.png")
            rig.tearDown()
        }
        // 2. The three fits, of a picture and of a poster the video has not replaced.
        for fit in [StoryMediaFit.cover, .contain, .fill] {
            for image in [true, false] {
                let reel = image
                    ? Reel(id: "a", videoUrl: nil, posterUrl: nil, overlay: nil, imageUrl: bands, imageDurationMs: 30_000, fit: fit)
                    : Reel(id: "a", videoUrl: ReelsPageLayoutTests.never, posterUrl: bands, overlay: nil, fit: fit)
                let rig = try ReelsHostedRig(count: 0, reels: [reel])
                await rig.pause(1.5)
                rig.snapshot(to: folder + "/fit-\(fit.rawValue)-\(image ? "image" : "poster").png")
                rig.tearDown()
            }
        }
        // 3. The `inSlot` player at 480 over 360, in a scrolling page.
        do {
            let rig = try await ReelsInlineHostedRig(
                style: "inSlot", poster: true, host: .swiftUIScroll, imageAt: [0],
                slotEntry: ["canvasHeight": 480, "designWidth": 360])
            _ = try rig.deliver()
            try await rig.harness.settle(2.0)
            func views<T: UIView>(_ type: T.Type, in root: UIView) -> [T] {
                var found: [T] = []
                if let match = root as? T { found.append(match) }
                for subview in root.subviews { found += views(type, in: subview) }
                return found
            }
            if let scroll = views(UIScrollView.self, in: rig.window).first(where: { !($0 is UICollectionView) && $0.contentSize.height > 1500 }) {
                scroll.setContentOffset(CGPoint(x: 0, y: 200), animated: false)
            }
            try await rig.harness.settle(0.8)
            rig.snapshot(to: folder + "/slot-height-480.png")
            rig.tearDown()
        }
        // 4. A link that cannot connect: the spinner after 400 ms and no failure label, for as long as the link fails.
        do {
            let rig = try ReelsHostedRig(
                count: 0, reels: [Reel(id: "a", videoUrl: nil, posterUrl: nil, overlay: nil,
                                       imageUrl: "https://127.0.0.1:1/offline.jpg", imageDurationMs: 30_000)])
            await rig.pause(1.2)
            rig.snapshot(to: folder + "/offline-spinner-1.2s.png")
            await rig.pause(5.0)
            rig.snapshot(to: folder + "/offline-spinner-6s-after-retries.png")
            rig.tearDown()
        }
        print("[REELS-IMAGE] done: \(folder)")
    }
}
}
