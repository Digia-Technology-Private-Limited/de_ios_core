import SwiftUI
import Testing
import UIKit

@testable import DigiaEngage
@testable import DigiaVideoEngine

extension HostedUITests {
/// The play button of a user-paused reel (`digia/playButton`, D21 / R21-I1a) and the shared chrome buttons, in a real full-screen
/// reels player.
@Suite("Reels play button", .serialized, .tags(.component, .media))
@MainActor
struct PlayButtonTests {
    private func identifier(_ object: NSObject) -> String? {
        let selector = NSSelectorFromString("accessibilityIdentifier")
        guard object.responds(to: selector) else { return nil }
        return object.perform(selector)?.takeUnretainedValue() as? String
    }

    private func frame(_ rig: ReelsHostedRig, where match: (NSObject) -> Bool) -> CGRect? {
        rig.accessibleElements().first(where: match).map {
            rig.window.convert($0.accessibilityFrame, from: rig.window.screen.coordinateSpace)
        }
    }

    // Fails if a paused reel stops drawing the play button (the page's `shown` term, ISHOWN), if the button is not at the default
    // place (the box's centre), or if it takes touches itself: a long press on it must reach the page as a hold (no resume), and a
    // tap on it must resume (IHIT: a button that is hit-testable would resume on the long press's release).
    @Test("a tap pauses and shows the play button at the centre; a long press on it does not resume; a tap on it does")
    func playButtonOnPause() async throws {
        let rig = try ReelsHostedRig()
        defer { rig.tearDown() }
        try #require(await rig.waitPlaying())
        let player = try #require(rig.player())
        let centre = CGPoint(x: rig.size.width / 2, y: rig.size.height / 2)

        #expect(frame(rig, where: { identifier($0) == "ReelPlayButton" }) == nil, "a playing reel has no button")
        try TouchSynthesizer.tap(at: centre, in: rig.window)
        #expect(await rig.wait { !player.isPlaying }, "a tap pauses")
        #expect(await rig.wait { frame(rig, where: { identifier($0) == "ReelPlayButton" }) != nil }, "and the play button shows")
        let button = try #require(frame(rig, where: { identifier($0) == "ReelPlayButton" }))
        let box = CGSize(width: rig.size.width - rig.insets.left - rig.insets.right, height: rig.size.height - rig.insets.top - rig.insets.bottom)
        #expect(abs(button.midX - (rig.insets.left + box.width / 2)) < 3 && abs(button.midY - (rig.insets.top + box.height / 2)) < 0.03 * box.height, "at the default place: \(button)")

        try TouchSynthesizer.press(at: CGPoint(x: button.midX, y: button.midY), in: rig.window, for: 0.8)
        await rig.pause(0.4)
        #expect(!player.isPlaying, "a long press on the button is the page's hold, not a resume")

        try TouchSynthesizer.tap(at: CGPoint(x: button.midX, y: button.midY), in: rig.window)
        #expect(await rig.wait { player.isPlaying }, "a tap on the button resumes")
        #expect(await rig.wait { frame(rig, where: { identifier($0) == "ReelPlayButton" }) == nil }, "and the button goes")
    }

    // Fails if the image page stops drawing the button for a paused picture (its `shown` term in `ReelsImagePage`).
    @Test("a paused image reel shows the play button too")
    func imagePageShowsTheButton() async throws {
        let workspace = try #require(FixtureLoader.workspaceURL())
        let url = workspace.appendingPathComponent("testkit/mock-server/assets/strawberry.jpg").absoluteString
        let rig = try ReelsHostedRig(
            count: 0, recordsPage: true,
            reels: [Reel(id: "a", videoUrl: nil, posterUrl: nil, overlay: nil, imageUrl: url, imageDurationMs: 30_000)])
        defer { rig.tearDown() }
        try #require(await rig.wait { rig.progress.contains { $0.page == 0 } })
        try TouchSynthesizer.tap(at: CGPoint(x: rig.size.width / 2, y: rig.size.height / 2), in: rig.window)
        #expect(await rig.wait { frame(rig, where: { identifier($0) == "ReelPlayButton" }) != nil }, "the picture's pause shows the button")
    }

    // Fails if the reels chrome stops opting into the shared chrome button (`sharedChromeButtons: true` in `ReelsChromeLayer`,
    // ISHARED): a marketer's `storyClose` would draw its own capsule with no label and a touch as small as its rect.
    @Test("a marketer's close in the reels chrome is the shared button: labelled, with a 48 pt touch though its rect is smaller")
    func chromeCloseIsTheSharedButton() async throws {
        let json = """
            {"id":"c1","campaignKey":"k1","campaignType":"reels","templateConfig":{"templateType":"reels",
            "entry":{"kind":"direct"},"reels":[{"id":"a","videoUrl":"https://cdn.test/a.mp4"}],
            "chrome":{"version":2,"canvasWidth":360,"canvasHeight":640,"children":[{"kind":"widget","id":"x",
            "rect":{"x":0.05,"y":0.05,"width":0.08,"height":0.045},"widget":{"type":"digia/storyClose","props":{}}}]}}}
            """
        let object = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        guard case let .reels(config) = try #require(try CampaignModel.fromJson(object)).config else { throw CancellationError() }
        let rig = try ReelsHostedRig(chrome: try #require(config.chrome))
        defer { rig.tearDown() }
        try #require(await rig.waitPlaying())
        let close = try #require(frame(rig, where: { $0.accessibilityLabel == "Close reels" }), "the shared button's label")
        #expect(abs(close.width - 48) < 1.5 && abs(close.height - 48) < 1.5, "a 48 pt touch: \(close)")
    }
}
}
