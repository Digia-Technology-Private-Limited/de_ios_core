import Combine
import SwiftUI
import Testing
import UIKit

@testable import DigiaEngage

// AV-14 (#438): a story viewer under a game, a nudge, survey or guide, or a screen the host
// presented over its layer holds exactly as under a finger — clock frozen, video paused, no page
// advance and no Step Viewed — and resumes on the same page from the same point.

@MainActor
private final class AllowedModel: ObservableObject {
    @Published var allowed = true
    @Published var progress = 0.0
    var shown: [Int] = []
    var completed = 0
}

@MainActor
private struct NoReporter: StoryViewerReporter {
    let model: AllowedModel
    func onCompleted(total: Int, timeToCompleteMs: Int64) { model.completed += 1 }
    func onDismissed(index: Int) {}
}

/// A viewer of image pages (they run their own time, so the test needs no network) whose
/// `playbackAllowed` follows the model, as an entry point's cover signal does.
@MainActor
private struct GatedViewer: View {
    @ObservedObject var model: AllowedModel
    let pageMs: Int

    var body: some View {
        StoryViewer(entry: StoryViewerEntry(
            stories: (0..<3).map { StoryItemConfig(type: .image, url: "https://viewer.test/\($0).jpg", duration: pageMs) },
            startIndex: 0, handover: nil, restartOnCompleted: false, startMuted: true,
            defaultDurationMs: pageMs, reporter: NoReporter(model: model), onDismiss: {},
            onPageShown: { model.shown.append($0) },
            playbackAllowed: model.allowed
        )) { context in
            Color.clear
                .onAppear { model.progress = context.progress }
                .onChange(of: context.progress) { model.progress = $0 }
        }
    }
}

@MainActor
@Suite("Story viewer: playbackAllowed (AV-14)", .serialized, .tags(.inline, .media, .unit))
struct StoryPlaybackAllowedTests {

    private func mount<V: View>(_ view: V) -> UIWindow {
        let host = UIHostingController(rootView: view)
        host.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        return ComponentTestHost.mount(host)
    }

    // MARK: The viewer

    @Test("playbackAllowed = false freezes the page clock and fires no page advance or Step Viewed; true resumes on the same page from the same point")
    func coveredViewerHoldsAndResumes() {
        let model = AllowedModel()
        let window = mount(GatedViewer(model: model, pageMs: 1_500))
        defer { ComponentTestHost.unmount(window) }

        ComponentTestHost.drainRunLoop(for: 0.6)
        #expect(model.shown == [0])
        let before = model.progress
        #expect(before > 0.15 && before < 0.8, "the first page runs (progress \(before))")

        model.allowed = false
        ComponentTestHost.drainRunLoop(for: 0.1)
        let frozen = model.progress
        // Covered for longer than a whole page: nothing moves.
        ComponentTestHost.drainRunLoop(for: 2.5)
        #expect(model.shown == [0], "no page advance and no Step Viewed while covered")
        #expect(abs(model.progress - frozen) < 0.001, "the clock is frozen (\(frozen) -> \(model.progress))")

        model.allowed = true
        ComponentTestHost.drainRunLoop(for: 0.15)
        #expect(model.shown == [0], "resumes on the same page")
        #expect(model.progress >= frozen - 0.001 && model.progress < frozen + 0.2,
                "resumes from where it stopped (\(frozen) -> \(model.progress)), no jump")
        ComponentTestHost.drainRunLoop(for: 1.5)
        #expect(model.shown == [0, 1], "and goes on to the next page once its time is up")
    }

    @Test("the story layer's cover reaches the viewer through the environment")
    func layerEnvironmentHoldsTheViewer() {
        let model = AllowedModel()
        let gate = CurrentValueSubject<Bool, Never>(true)
        struct Env: View {
            @ObservedObject var model: AllowedModel
            let gate: CurrentValueSubject<Bool, Never>
            @State private var allowed = true
            var body: some View {
                GatedViewer(model: model, pageMs: 1_000)
                    .environment(\.storyPlaybackAllowed, allowed)
                    .onReceive(gate) { allowed = $0 }
            }
        }
        let window = mount(Env(model: model, gate: gate))
        defer { ComponentTestHost.unmount(window) }
        ComponentTestHost.drainRunLoop(for: 0.3)
        gate.send(false)
        ComponentTestHost.drainRunLoop(for: 0.1)
        let frozen = model.progress
        ComponentTestHost.drainRunLoop(for: 1.5)
        #expect(model.shown == [0])
        #expect(abs(model.progress - frozen) < 0.001)
        gate.send(true)
        ComponentTestHost.drainRunLoop(for: 1.3)
        #expect(model.shown == [0, 1])
    }

    // MARK: What covers a layer

    @Test("an occupant already up when the story opened does not hold it until it has gone once")
    func baseline() {
        var open = StoryCoverBaseline(occupiedAtOpen: true)
        #expect(open.covers(occupied: true) == false, "a rail's story opened over its own nudge plays")
        #expect(open.covers(occupied: false) == false)
        #expect(open.covers(occupied: true) == true, "a nudge that arrives later covers it")
        var clear = StoryCoverBaseline(occupiedAtOpen: false)
        #expect(clear.covers(occupied: true) == true)
        #expect(clear.covers(occupied: false) == false)
    }

    @Test("a game, a later nudge/survey/guide, or a presented screen each hold the layer; all gone resumes it")
    func layerCover() async {
        var occupants: (game: Bool, blocking: Bool) = (false, false)
        let changes = PassthroughSubject<Void, Never>()
        let cover = StoryLayerCover(occupants: { occupants }, changes: changes.eraseToAnyPublisher())
        #expect(cover.playbackAllowed)

        occupants.game = true
        cover.syncOccupants(occupants)
        #expect(!cover.playbackAllowed, "game open")
        occupants.game = false
        cover.syncOccupants(occupants)
        #expect(cover.playbackAllowed, "game closed")

        occupants.blocking = true
        changes.send()
        ComponentTestHost.drainRunLoop(for: 0.05)
        #expect(!cover.playbackAllowed, "nudge up (read on the next turn)")
        cover.setHostCovered(true)
        occupants.blocking = false
        cover.syncOccupants(occupants)
        #expect(!cover.playbackAllowed, "the host sheet still covers it")
        cover.setHostCovered(false)
        #expect(cover.playbackAllowed)
    }

    @Test("the SDK's game and nudge reach a story layer's cover")
    func sdkOccupantsDriveTheCover() {
        SDKInstance.shared.resetForTesting()
        defer { SDKInstance.shared.resetForTesting() }
        let cover = StoryLayerCover()
        let controller = SDKInstance.shared.controller

        controller.setGameLoading(true)
        ComponentTestHost.drainRunLoop(for: 0.05)
        #expect(!cover.playbackAllowed, "a game opening from the story's CTA")
        controller.setGameLoading(false)
        ComponentTestHost.drainRunLoop(for: 0.05)
        #expect(cover.playbackAllowed)

        let config = try? NudgeConfig.fromJson([
            "container": ["displayType": "bottomSheet"],
            "layout": ["type": "digia/column", "props": [:], "children": []],
        ])
        guard let config else { Issue.record("nudge config"); return }
        controller.showNudge(DigiaNudgePresentation(
            config: config,
            payload: CEPTriggerPayload(cepCampaignId: "av14", campaignKey: "av14", cepMetadata: [:]),
            variables: nil))
        ComponentTestHost.drainRunLoop(for: 0.05)
        #expect(!cover.playbackAllowed, "a nudge over the story")
        controller.forceNudgeDismiss()
        ComponentTestHost.drainRunLoop(for: 0.05)
        #expect(cover.playbackAllowed)
    }

    @Test("a screen presented over the story layer holds the viewer in it")
    func presentedScreenHoldsTheLayer() {
        let root = UIViewController()
        root.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let window = ComponentTestHost.makeWindow(frame: root.view.frame)
        window.rootViewController = root
        window.makeKeyAndVisible()
        storyLayerContainerOverride = root
        defer {
            storyLayerContainerOverride = nil
            window.rootViewController = nil
            window.isHidden = true
        }
        let model = AllowedModel()
        model.allowed = true
        let layer = StoryLayer()
        #expect(layer.present(fadeIn: false) { GatedViewer(model: model, pageMs: 1_000) })
        defer { layer.dismiss() }
        ComponentTestHost.drainRunLoop(for: 0.3)
        let host = root.children.last
        #expect(host != nil)

        let sheet = UIViewController()
        host?.present(sheet, animated: false)
        ComponentTestHost.drainRunLoop(for: 0.1)
        let frozen = model.progress
        ComponentTestHost.drainRunLoop(for: 1.3)
        #expect(model.shown == [0], "no advance under the sheet")
        #expect(abs(model.progress - frozen) < 0.001, "frozen under the sheet")

        // The package's test bundle has no app, so a modal dismissal never completes here; the
        // resume after the sheet goes is shown on the simulator by the AV-14 hosted harness.
        sheet.dismiss(animated: false)
    }

    // MARK: The presence

    // Guards the weak `StoryLayerPresence.open`: a layer freed without UIKit reporting it gone
    // must not keep the host's inline media covered (`anyOpen`) forever.
    @Test("a story layer freed without closing no longer counts as open")
    func presenceForgetsFreedLayer() {
        let presence = StoryLayerPresence.shared
        presence.reset()
        defer { presence.reset() }
        autoreleasepool {
            let layer = UIViewController()
            presence.opened(layer)
            #expect(presence.anyOpen)
        }
        presence.refresh()
        #expect(!presence.anyOpen)
    }

    // MARK: The floater

    @Test("the floater story holds behind a game and behind a nudge (obscured), and resumes", arguments: ["game", "nudge"])
    func floaterStoryHolds(_ cover: String) {
        // The floater passes `!controller.gameOpen && !orchestrator.obscured` to its
        // `CanvasStoryViewer`; this drives that expression from the SDK's own state.
        SDKInstance.shared.resetForTesting()
        defer { SDKInstance.shared.resetForTesting() }
        struct Floater: View {
            @ObservedObject var model: AllowedModel
            @ObservedObject var controller = SDKInstance.shared.controller
            @ObservedObject var obscured: ObscuredFlag
            var body: some View {
                GatedViewer(model: model, pageMs: 1_000)
                    .onAppear { model.allowed = true }
                    .onChange(of: controller.gameOpen || obscured.value) { model.allowed = !$0 }
            }
        }
        let model = AllowedModel()
        let flag = ObscuredFlag()
        let window = mount(Floater(model: model, obscured: flag))
        defer { ComponentTestHost.unmount(window) }
        ComponentTestHost.drainRunLoop(for: 0.3)

        if cover == "game" { SDKInstance.shared.controller.setGameLoading(true) } else { flag.value = true }
        ComponentTestHost.drainRunLoop(for: 0.1)
        #expect(!model.allowed)
        let frozen = model.progress
        ComponentTestHost.drainRunLoop(for: 1.3)
        #expect(model.shown == [0])
        #expect(abs(model.progress - frozen) < 0.001)

        if cover == "game" { SDKInstance.shared.controller.setGameLoading(false) } else { flag.value = false }
        ComponentTestHost.drainRunLoop(for: 1.3)
        #expect(model.allowed)
        #expect(model.shown == [0, 1])
    }
}

@MainActor
private final class ObscuredFlag: ObservableObject {
    @Published var value = false
}
