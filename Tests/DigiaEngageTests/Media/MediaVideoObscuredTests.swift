import AVFoundation
import SwiftUI
import Testing
import UIKit

@testable import DigiaEngage
@testable import DigiaVideoEngine

@Suite("Media cover rules (AV-17b)", .tags(.media, .unit))
@MainActor
struct MediaCoverRuleTests {
    @Test("a cover pauses unless the view is drawn inside that surface")
    func coveredUnlessExempt() {
        let state = MediaCoverState()
        #expect(!state.covered(exempt: []))
        state.set([.nudge])
        #expect(state.covered(exempt: []))
        #expect(!state.covered(exempt: [.nudge]))
        state.set([.nudge, .game])
        #expect(state.covered(exempt: [.nudge]), "a game over the nudge still covers its video")
        state.set([.expandedPip])
        #expect(!state.covered(exempt: [.expandedPip]))
        #expect(state.covered(exempt: [.nudge]))
    }

    @Test("a view is under a presented screen only while one is up over its controller")
    func underPresentedScreen() {
        let window = ComponentTestHost.makeWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let root = CoverPresentingRoot()
        let child = UIViewController()
        root.addChild(child)
        root.view.addSubview(child.view)
        child.didMove(toParent: root)
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { ComponentTestHost.unmount(window) }
        let probe = UIView()
        child.view.addSubview(probe)
        #expect(!probe.isUnderPresentedScreen)

        let sheet = UIViewController()
        let inside = UIView()
        sheet.view.addSubview(inside)
        // The package bundle has no UIApplication, so UIKit never finishes a real presentation
        // here; a root that reports one stands in (the hosted AV-17 harness drives a real sheet).
        root.sheet = sheet
        #expect(probe.isUnderPresentedScreen, "the root presents for its child")
        #expect(!inside.isUnderPresentedScreen, "a view inside the sheet is not covered by it")

        root.sheet = nil
        #expect(!probe.isUnderPresentedScreen)
    }
}

/// A root that reports a presented screen: the package bundle has no UIApplication, so UIKit never
/// finishes a real presentation or dismissal there.
final class CoverPresentingRoot: UIViewController {
    var sheet: UIViewController?
    override var presentedViewController: UIViewController? { sheet }
}

extension RenderedUITests {
/// AV-17b (Scenario 3A): an inline canvas or nudge video (`pausesWhenHidden`) and the story rail
/// pause while a Digia nudge, survey, guide, game, story viewer or expanded PiP covers them, or the
/// host presents a sheet, alert or modal over them, and play on when the cover leaves. A video drawn
/// inside a nudge is not paused by that nudge. The Digia covers are put up through the production
/// controllers, so `SDKInstance.syncFloatersObscured` is under test.
@MainActor
@Suite("Inline video and story rail pause behind covers (AV-17b)", .serialized,
       .tags(.media, .component), .enabled(if: testkitAvailable, testkitSkipReason))
struct MediaVideoObscuredTests {

    private func install() throws -> URL {
        MediaOrigin.install()
        MediaServices.override(videoSession: MediaOrigin.session())
        let video = MediaOrigin.url("obscured.mp4")
        MediaOrigin.set(.status(200, try testkitAsset("movie.mp4")), for: video)
        return video
    }

    private let storyContainer = UIViewController()

    private func end() {
        storyLayerContainerOverride = nil
        let controller = SDKInstance.shared.controller
        controller.dismissNudge()
        controller.setGameLoading(false)
        controller.dismissStoryOverlay()
        SDKInstance.shared.syncFloatersObscured()
        MediaCoverState.shared.set([])
        MediaOrigin.end()
    }

    private func rate(_ key: String) -> Float {
        MediaServices.current.videoPool.heldPlayer(for: key)?.avPlayer.rate ?? 0
    }

    /// The controllers' changes reach `syncFloatersObscured` on the next main-queue turn.
    private func settle() {
        ComponentTestHost.drainRunLoop(for: 0.1)
    }

    private struct Cover {
        let name: String
        let on: @MainActor () -> Void
        let off: @MainActor () -> Void
    }

    private func digiaCovers() throws -> [Cover] {
        // The package bundle has no window scene to present the story layer from.
        storyLayerContainerOverride = storyContainer
        let controller = SDKInstance.shared.controller
        let payload = CEPTriggerPayload(cepCampaignId: "av17", campaignKey: "av17", cepMetadata: [:])
        let json = try #require(FixtureLoader.loadFixture(campaignType: "nudge_dialog", fileName: "nudge_dialog"))
        let config = try #require(try NudgeConfig.fromJson(json["templateConfig"] as! [String: Any]))
        return [
            Cover(name: "nudge",
                  on: { controller.showNudge(DigiaNudgePresentation(config: config, payload: payload, variables: nil)) },
                  off: { controller.dismissNudge() }),
            Cover(name: "game", on: { controller.setGameLoading(true) }, off: { controller.setGameLoading(false) }),
            Cover(name: "story viewer",
                  on: { _ = controller.showStoryOverlay(
                      config: InlineStoryConfig(slotKey: "av17", items: []), initialIndex: 0, payload: payload) },
                  off: { controller.dismissStoryOverlay() }),
            Cover(name: "expanded PiP",
                  on: { MediaCoverState.shared.set([.expandedPip]) }, off: { MediaCoverState.shared.set([]) }),
        ]
    }

    private func hostSheet(_ window: UIWindow) -> Cover {
        let root = window.rootViewController as! CoverPresentingRoot
        return Cover(name: "host sheet", on: { root.sheet = UIViewController() }, off: { root.sheet = nil })
    }

    /// Mounts `content` in a child of a `CoverPresentingRoot`, as a host screen inside the app's root.
    private func mount<Content: View>(_ content: Content) -> UIWindow {
        let window = ComponentTestHost.makeWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let root = CoverPresentingRoot()
        let child = UIHostingController(rootView: content
            .environment(\.digiaCampaignKey, MediaStage.campaign)
            .frame(width: MediaStage.size.width, height: MediaStage.size.height))
        root.addChild(child)
        root.view.addSubview(child.view)
        child.view.frame = CGRect(origin: CGPoint(x: 20, y: 100), size: MediaStage.size)
        child.didMove(toParent: root)
        window.rootViewController = root
        window.makeKeyAndVisible()
        root.view.layoutIfNeeded()
        ComponentTestHost.drainRunLoop(for: 0.05)
        return window
    }

    private func expectPausesAndResumes(_ key: String, behind cover: Cover) async {
        cover.on()
        settle()
        #expect(await waitUntilMedia { rate(key) == 0 }, "\(key) pauses behind the \(cover.name)")
        cover.off()
        settle()
        #expect(await waitUntilMedia { rate(key) > 0 }, "\(key) plays on when the \(cover.name) leaves")
    }

    @Test("an inline canvas video pauses behind each Digia cover and a host sheet, and plays on after")
    func canvasVideo() async throws {
        let video = try install()
        defer { end() }
        let window = mount(
            MediaVideo(url: video.absoluteString, loop: true, pausesWhenHidden: true, playerKey: "canvas"))
        defer { ComponentTestHost.unmount(window) }
        #expect(await waitUntilMedia { rate("canvas") > 0 })

        for cover in try digiaCovers() + [hostSheet(window)] {
            await expectPausesAndResumes("canvas", behind: cover)
        }
    }

    @Test("a video that does not pause when hidden keeps playing behind a cover")
    func optOutKeepsPlaying() async throws {
        let video = try install()
        defer { end() }
        let window = mount(MediaVideo(url: video.absoluteString, loop: true, playerKey: "plain"))
        defer { ComponentTestHost.unmount(window) }
        #expect(await waitUntilMedia { rate("plain") > 0 })
        MediaCoverState.shared.set([.nudge])
        ComponentTestHost.drainRunLoop(for: 0.5)
        #expect(rate("plain") > 0)
    }

    @Test("a video inside a nudge is not paused by it, but is by a game or a host sheet over it")
    func videoInsideNudge() async throws {
        let video = try install()
        defer { end() }
        let window = mount(
            MediaVideo(url: video.absoluteString, loop: true, pausesWhenHidden: true, playerKey: "in-nudge")
                .mediaCoverExempt(.nudge))
        defer { ComponentTestHost.unmount(window) }
        #expect(await waitUntilMedia { rate("in-nudge") > 0 })
        let covers = try digiaCovers()
        let nudge = covers[0]

        nudge.on()
        #expect(await waitUntilMedia { MediaCoverState.shared.covers == [.nudge] },
                "nudge active: \(SDKInstance.shared.controller.activeNudge != nil)")
        ComponentTestHost.drainRunLoop(for: 0.5)
        #expect(rate("in-nudge") > 0, "its own nudge does not pause it")

        await expectPausesAndResumes("in-nudge", behind: covers[1])
        await expectPausesAndResumes("in-nudge", behind: hostSheet(window))
        #expect(rate("in-nudge") > 0)
        nudge.off()
    }

    @Test("a video that was not playing stays paused when the cover leaves")
    func notPlayingStaysPaused() async throws {
        let video = try install()
        defer { end() }
        let window = mount(
            MediaVideo(url: video.absoluteString, loop: true, autoplay: false, pausesWhenHidden: true,
                       playerKey: "held"))
        defer { ComponentTestHost.unmount(window) }
        #expect(await waitUntilMedia { MediaServices.current.videoPool.heldPlayer(for: "held") != nil })
        MediaCoverState.shared.set([.game])
        ComponentTestHost.drainRunLoop(for: 0.3)
        MediaCoverState.shared.set([])
        ComponentTestHost.drainRunLoop(for: 0.8)
        #expect(rate("held") == 0)
    }

    @Test("the story rail pauses behind each Digia cover and a host sheet, and plays on after")
    func storyRail() async throws {
        let video = try install()
        defer { end() }
        let window = mount(
            StoryRail(items: [StoryItemConfig(type: .video, url: video.absoluteString, duration: nil)],
                      cardWidth: 100, cardHeight: 110, cardCornerRadius: 8, cardSpacing: 4,
                      overlayOpen: false, onOpen: { _, _ in }))
        defer { ComponentTestHost.unmount(window) }
        let key = storyPoolKey(namespace: MediaStage.campaign, index: 0)
        #expect(await waitUntilMedia { rate(key) > 0 })

        for cover in try digiaCovers() + [hostSheet(window)] {
            await expectPausesAndResumes(key, behind: cover)
        }
    }
}
}
