import AVFoundation
import SwiftUI
import Testing
import UIKit

@testable import DigiaEngage
@testable import DigiaVideoEngine

extension HostedUITests {
/// The `inSlot` reels player inside real host screens, through real touches (reels plan R41, D16; port of Android
/// `ReelsInSlotPlayerTest`): a swipe in the slot changes reels, a tap pauses and resumes, the drag passes to the host at the
/// first and last reel, a horizontal drag and a drag outside the slot are the host's, the seek bar's drag is its own, and an idle
/// slot gives its players back and resumes where it was. Hosts: a SwiftUI `ScrollView`, a UIKit `UIScrollView` and a horizontal
/// paging scroll view. Never a full-screen player.
@Suite("Reels inSlot player", .serialized, .tags(.component, .media))
@MainActor
struct ReelsInSlotPlayerTests {
    // MARK: Helpers

    private func views<T: UIView>(_ type: T.Type, in root: UIView) -> [T] {
        var found: [T] = []
        if let match = root as? T { found.append(match) }
        for subview in root.subviews { found += views(type, in: subview) }
        return found
    }

    private func pagers(_ rig: ReelsInlineHostedRig) -> [ReelsPagerCollectionView] {
        views(ReelsPagerCollectionView.self, in: rig.window).filter { $0.window != nil }
            .sorted { $0.convert($0.bounds, to: rig.window).minY < $1.convert($1.bounds, to: rig.window).minY }
    }

    private func pager(_ rig: ReelsInlineHostedRig, _ index: Int = 0) throws -> ReelsPagerCollectionView {
        let all = pagers(rig)
        try #require(all.indices.contains(index), "the slot's pager is on screen")
        return all[index]
    }

    private func page(_ pager: ReelsPagerCollectionView) -> Int {
        Int((pager.contentOffset.y / max(pager.bounds.height, 1)).rounded())
    }

    /// The host app's own scroll view: the one that scrolls past the slot.
    private func hostScroll(_ rig: ReelsInlineHostedRig, horizontal: Bool = false) throws -> UIScrollView {
        let all = views(UIScrollView.self, in: rig.window).filter { !($0 is UICollectionView) && $0.window != nil }
        let match = all.first { horizontal ? $0.contentSize.width > $0.bounds.width + 100 : $0.contentSize.height > 1500 }
        return try #require(match, "the host's scroll view")
    }

    private func slotCentre(_ rig: ReelsInlineHostedRig, _ index: Int = 0) throws -> CGPoint {
        let frame = try pager(rig, index).convert(pager(rig, index).bounds, to: rig.window)
        return CGPoint(x: frame.midX, y: frame.midY)
    }

    private func drag(_ rig: ReelsInlineHostedRig, from start: CGPoint, dx: CGFloat = 0, dy: CGFloat) throws {
        try TouchSynthesizer.drag(from: start, by: CGVector(dx: dx, dy: dy), in: rig.window, duration: 0.3, hold: 0.25)
    }

    private func wait(_ rig: ReelsInlineHostedRig, _ what: String, _ condition: () -> Bool) async throws {
        try await rig.wait(what, timeout: 10, condition)
    }

    private func start(
        _ host: ReelsInlineHostedRig.Host, count: Int = 3, metered: Bool? = nil, startMuted: Bool = true,
        overlay: CampaignCanvas? = nil, chrome: [String: Any]? = nil
    ) async throws -> ReelsInlineHostedRig {
        let rig = try await ReelsInlineHostedRig(
            style: "inSlot", count: count, host: host, metered: metered, startMuted: startMuted, overlay: overlay, chrome: chrome)
        _ = try rig.deliver()
        return rig
    }

    private func playing(_ rig: ReelsInlineHostedRig, _ index: Int = 0, past ms: Int64 = 1_000) async throws {
        try await wait(rig, "reel \(index) plays") { (rig.player(index)?.positionMs ?? 0) > ms }
    }

    // MARK: Gestures

    // Fails if a vertical drag that starts in the slot does not drive the slot's pager, or also moves the host: the page would
    // scroll under the finger as the reels change. An outcome test: it does not depend on `pagerTakesDrag` (D16i-r1-03).
    @Test("a drag in the slot changes reels and leaves the host where it was", arguments: [ReelsInlineHostedRig.Host.swiftUIScroll, .uiKitScroll])
    func interiorDragChangesReels(host: ReelsInlineHostedRig.Host) async throws {
        let rig = try await start(host)
        defer { rig.tearDown() }
        try await playing(rig)
        let scroll = try hostScroll(rig)
        let before = scroll.contentOffset.y

        try drag(rig, from: slotCentre(rig), dy: -300)
        try await wait(rig, "reel 1 is the page") { page(try! pager(rig)) == 1 }
        #expect(abs(scroll.contentOffset.y - before) < 1, "the host did not move")
        try await wait(rig, "reel 1 plays") { (rig.player(1)?.positionMs ?? 0) > 500 }

        try drag(rig, from: slotCentre(rig), dy: 300)
        try await wait(rig, "back on reel 0") { page(try! pager(rig)) == 0 }
        #expect(abs(scroll.contentOffset.y - before) < 1)
        #expect(rig.surface.player == nil, "the slot never opens a full-screen player")
    }

    // Fails if the slot's reel keeps playing while the drag has taken it off the slot (its play gate follows the settled page
    // only): the sound of a reel that is no longer shown (R47).
    @Test("in the slot, past half a page the reel the drag started on goes quiet at once and the next plays once the pager rests")
    func startingReelGoesQuietMidDrag() async throws {
        let rig = try await start(.uiKitScroll)
        defer { rig.tearDown() }
        try await playing(rig)
        try await wait(rig, "reel 1 is held as the neighbour") { rig.player(1) != nil }
        let slot = try pager(rig)
        let centre = try slotCentre(rig)

        let finger = try TouchSynthesizer.Finger(window: rig.window, start: centre)
        for _ in 1 ... 10 {
            try finger.move(to: CGPoint(x: finger.location.x, y: finger.location.y - slot.bounds.height * 0.07))
        }
        try #require(slot.contentOffset.y > slot.bounds.height * 0.6, "past half, finger still down")
        try await wait(rig, "reel 0 is quiet while the pager moves") { rig.player(0)?.isPlaying == false }
        #expect(rig.player(1)?.isPlaying != true, "reel 1 waits for the settle")

        try finger.release()
        try await wait(rig, "reel 1 is the page") { page(try! pager(rig)) == 1 }
        try await wait(rig, "reel 1 plays") { rig.player(1)?.isPlaying == true }
    }

    // Fails if a drag at the slot's first or last reel does not reach the host: the page would not scroll past the slot, which
    // is nearly the whole screen (O30). It pins the outcome: on iOS 26.5 UIKit hands off by itself, so it passes even without
    // `pagerTakesDrag`; the override only counts on a runtime where UIKit does not (iOS 15-17 evidence: I10, D16i-r1-03).
    @Test("at the first reel a drag down and at the last a drag up scroll the host", arguments: [ReelsInlineHostedRig.Host.swiftUIScroll, .uiKitScroll])
    func endsPassToTheHost(host: ReelsInlineHostedRig.Host) async throws {
        let rig = try await start(host)
        defer { rig.tearDown() }
        try await playing(rig)
        let scroll = try hostScroll(rig)
        scroll.setContentOffset(CGPoint(x: 0, y: 200), animated: false)
        try await rig.harness.settle(0.6)
        let start = scroll.contentOffset.y

        // First reel, finger down: the host scrolls back up, the pager stays.
        try drag(rig, from: slotCentre(rig), dy: 150)
        #expect(scroll.contentOffset.y < start - 20, "the host scrolled: \(start) -> \(scroll.contentOffset.y)")
        #expect(page(try pager(rig)) == 0)

        // Last reel, finger up: the host scrolls on.
        scroll.setContentOffset(CGPoint(x: 0, y: 200), animated: false)
        try await rig.harness.settle(0.6)
        try drag(rig, from: slotCentre(rig), dy: -300)
        try drag(rig, from: slotCentre(rig), dy: -300)
        try await wait(rig, "the pager rests on the last reel") {
            let pager = try! self.pager(rig)
            return abs(pager.contentOffset.y - (pager.contentSize.height - pager.bounds.height)) < 1 && !pager.isDecelerating
        }
        let atLast = scroll.contentOffset.y
        try drag(rig, from: slotCentre(rig), dy: -150)
        let end = try pager(rig)
        #expect(
            scroll.contentOffset.y > atLast + 20,
            "the host scrolled on: \(atLast) -> \(scroll.contentOffset.y); pager at \(end.contentOffset.y) of \(end.contentSize.height - end.bounds.height)")
        #expect(page(try pager(rig)) == 2)
    }

    // Fails if a one-reel slot traps the page or a drag that starts outside the slot is not the host's. It pins the outcome:
    // on iOS 26.5 it passes even without `pagerTakesDrag`'s one-reel case (D16i-r1-03).
    @Test("a one-reel slot never traps the page; a drag outside the slot is the host's")
    func oneReelAndOutsideDrags() async throws {
        let rig = try await start(.uiKitScroll, count: 1)
        defer { rig.tearDown() }
        try await playing(rig)
        let scroll = try hostScroll(rig)
        scroll.setContentOffset(CGPoint(x: 0, y: 200), animated: false)
        try await rig.harness.settle(0.6)
        var offset = scroll.contentOffset.y

        try drag(rig, from: slotCentre(rig), dy: -200)
        #expect(scroll.contentOffset.y > offset + 20, "finger up in a one-reel slot scrolls the host")
        offset = scroll.contentOffset.y
        try drag(rig, from: slotCentre(rig), dy: 200)
        #expect(scroll.contentOffset.y < offset - 20, "finger down in a one-reel slot scrolls the host")

        // Outside: the slot starts at 300 - offset; touch above it.
        scroll.setContentOffset(CGPoint(x: 0, y: 0), animated: false)
        try await rig.harness.settle(0.6)
        let outside = CGPoint(x: 195, y: 150)
        try drag(rig, from: outside, dy: -120)
        #expect(scroll.contentOffset.y > 20, "a drag that starts above the slot scrolls the host")
    }

    // Fails if a horizontal drag that starts in the slot is trapped: a tab view or a horizontal pager around the slot could not
    // be swiped from most of the page (D16a-r1-01). It pins the outcome: on iOS 26.5 it passes even without `pagerTakesDrag`'s
    // horizontal case (D16i-r1-03).
    @Test("a horizontal drag in the slot goes to a horizontal parent")
    func horizontalDragGoesToTheParent() async throws {
        let rig = try await start(.horizontalPager)
        defer { rig.tearDown() }
        try await playing(rig)
        let scroll = try hostScroll(rig, horizontal: true)

        try drag(rig, from: slotCentre(rig), dx: -250, dy: 0)

        try await wait(rig, "the parent paged") { scroll.contentOffset.x > 300 }
        #expect(page(try pager(rig)) == 0, "the slot's pager did not change reel")
    }

    // Fails if a drag that starts on the seek bar moves the host or a horizontal parent (`ReelsSeekTouchView` holds every
    // enclosing pan off for its touch), or does not seek.
    @Test("a drag on the seek bar seeks and moves neither the host nor a horizontal parent", arguments: [ReelsInlineHostedRig.Host.uiKitScroll, .horizontalPager])
    func seekBarDragIsItsOwn(host: ReelsInlineHostedRig.Host) async throws {
        let rig = try await start(host)
        defer { rig.tearDown() }
        try await playing(rig, past: 600)
        let scroll = try hostScroll(rig, horizontal: host == .horizontalPager)
        // The slot's bottom edge, where the bar is, is below the screen at the host's top: bring it up.
        if host == .uiKitScroll { scroll.setContentOffset(CGPoint(x: 0, y: 200), animated: false) }
        try await rig.harness.settle(0.6)
        try await wait(rig, "the seek bar shows") { SdkHarness.find(in: rig.window) { SdkHarness.identifier(of: $0) == "ReelSeekBar" } != nil }
        let bar = try #require(SdkHarness.find(in: rig.window) { SdkHarness.identifier(of: $0) == "ReelSeekBar" })
        let frame = rig.window.convert(bar.accessibilityFrame, from: rig.window.screen.coordinateSpace)
        let offset = scroll.contentOffset

        // A drift upward as well: the bar keeps the touch.
        try drag(rig, from: CGPoint(x: frame.minX + frame.width * 0.2, y: frame.midY), dx: frame.width * 0.6, dy: -30)

        #expect(scroll.contentOffset == offset, "the host did not move: \(offset) -> \(scroll.contentOffset)")
        #expect(page(try pager(rig)) == 0)
        let position = rig.player(0)?.positionMs ?? 0
        let duration = rig.player(0)?.durationMs ?? 1
        #expect(Double(position) / Double(duration) > 0.5, "the drag sought toward the right of the bar: \(position)/\(duration)")
    }

    // Fails if the bar's fill stops following the finger between two seeks (`ReelsVideoPage.handle` ignoring `.move`): seeks go out
    // at most every 100 ms and the first one is at the first move past the slop, so the second move 16 ms later has none, and the
    // fill (read from the bar's own accessibility value) is the finger's, not the last seek's. The seeks while the finger is down
    // are loose (`exact: last`), and the one at the release is exact.
    @Test("the seek bar's fill follows the finger between two seeks")
    func seekBarFillFollowsTheFinger() async throws {
        let rig = try await start(.plain)
        defer { rig.tearDown() }
        try await playing(rig, past: 600)
        try await wait(rig, "the seek bar shows") { rig.harness.element(id: "ReelSeekBar") != nil }
        let bar = try #require(rig.harness.element(id: "ReelSeekBar"))
        let frame = rig.window.convert(bar.accessibilityFrame, from: rig.window.screen.coordinateSpace)
        func at(_ fraction: CGFloat) -> CGPoint { CGPoint(x: frame.minX + frame.width * fraction, y: frame.midY) }
        func percent() -> Int? {
            (rig.harness.element(id: "ReelSeekBar")?.accessibilityValue).flatMap { Int($0.split(separator: " ").first ?? "") }
        }

        let player = try #require(rig.player(0))
        let finger = try TouchSynthesizer.Finger(window: rig.window, start: at(0.2))
        try finger.move(to: at(0.8))
        try finger.move(to: at(0.4))
        let read = percent()
        let whileDragging = player.lastSeekTolerance
        try finger.release()
        let onRelease = player.lastSeekTolerance

        let value = try #require(read, "the bar reads a percent")
        #expect((35 ... 45).contains(value), "the fill is at the finger (40 %), not at the last seek (80 %): \(value)")
        // The drag's seeks may land on a nearby sync frame (`seek(toMillis:exact:)`, r1-11); the release lands on the frame.
        #expect(whileDragging == DigiaVideoPlayer.looseSeekTolerance, "a drag seek is loose: \(whileDragging.seconds) s")
        #expect(onRelease == .zero, "the release seeks exactly: \(onRelease.seconds) s")
    }

    // MARK: Sound, start and overlay

    // Fails if a tap on a playing slot stops pausing and resuming it (`ReelsPlayerModel.slotTap`, D21), or starts changing the
    // sound again (it is the mute button's), or the slot does not start muted although the campaign says `startMuted: false`
    // (`ReelsInSlotPlayer`'s forced config).
    @Test("a tap pauses and resumes and leaves the sound; the slot starts muted whatever the campaign says")
    func tapPausesAndResumes() async throws {
        let rig = try await start(.plain, startMuted: false)
        defer { rig.tearDown() }
        try await playing(rig)
        let player = try #require(rig.player(0))
        #expect(player.avPlayer.isMuted, "starts muted")

        try TouchSynthesizer.tap(at: slotCentre(rig), in: rig.window)
        try await wait(rig, "paused") { !player.isPlaying }
        #expect(player.avPlayer.isMuted, "the tap leaves the sound")
        try TouchSynthesizer.tap(at: slotCentre(rig), in: rig.window)
        try await wait(rig, "playing again") { player.isPlaying }
        #expect(player.avPlayer.isMuted, "still muted")
        #expect(rig.surface.player == nil, "a tap never opens a full-screen player")
    }

    // Fails if a metered link plays before a tap, or the first tap does not start it with sound (`ReelsSlotState.started`,
    // `ReelsPlayerModel.slotTap`).
    @Test("on a metered network the poster waits for a tap, which plays with sound")
    func meteredTapPlaysWithSound() async throws {
        let rig = try await start(.plain, metered: true)
        defer { rig.tearDown() }
        try await rig.harness.settle(1.5)
        #expect(rig.player(0) == nil, "poster only: no player")

        try TouchSynthesizer.tap(at: slotCentre(rig), in: rig.window)

        try await playing(rig, past: 500)
        #expect(rig.player(0)?.avPlayer.isMuted == false, "the first tap plays with sound")
    }

    // Fails if the overlay or the seek bar is missing in the slot, the slot draws a close, or an overlay `Action.dismiss`
    // closes anything (`ReelsPlayerModel.close`'s embedded guard).
    @Test("the overlay and the seek bar show inside the slot; there is no close, and Action.dismiss does nothing")
    func overlaySeekBarAndNoClose() async throws {
        let rig = try await start(.plain, overlay: try ReelsHostedRig.overlayWithDismissButton())
        defer { rig.tearDown() }
        try await playing(rig)
        let slotFrame = try pager(rig).convert(pager(rig).bounds, to: rig.window)
        try await wait(rig, "the seek bar shows") { rig.harness.element(id: "ReelSeekBar") != nil }

        let bar = try #require(rig.harness.element(id: "ReelSeekBar"))
        let barFrame = rig.window.convert(bar.accessibilityFrame, from: rig.window.screen.coordinateSpace)
        #expect(slotFrame.insetBy(dx: -1, dy: -1).contains(barFrame), "the seek bar is inside the slot")
        #expect(rig.harness.element(text: "Go") != nil, "the overlay shows")
        #expect(rig.harness.element(text: "Close reels") == nil, "no close button")
        #expect(rig.harness.element(text: "Unmute reels") != nil, "the SDK's mute is there")

        try await rig.harness.tap(text: "Go")
        try await rig.harness.settle(0.5)
        let current = try page(pager(rig))
        #expect(rig.player(0)?.isPlaying == true && current == 0, "Action.dismiss closed nothing")
    }

    // D22a. Fails if the slot stops drawing the campaign's authored `storyMute` at its rect with its colours (the slot's player config
    // carries it: `ReelsConfig.parse` reading `digia/storyMute` into `player.muteButton`, and `ReelsChromeLayer` drawing it only when
    // `embedded`), stops honouring `visible: false` (no mute at all), loses the default top-right mute for a chrome with no `storyMute`
    // child, or draws a close: the marketer's `storyClose` is never drawn in a slot (`let chrome = embedded ? nil : chrome` in
    // `ReelsChromeLayer` keeps the canvas out). The play button's rect is still read.
    @Test("a slot draws the authored mute at its rect and colours, none when it is hidden, the default one without a child, and never a close", arguments: ["authored", "hidden", "none"])
    func slotMuteFollowsTheChrome(case name: String) async throws {
        func child(_ id: String, _ type: String, _ x: Double, _ y: Double, _ w: Double, _ h: Double, _ props: [String: Any] = [:]) -> [String: Any] {
            ["kind": "widget", "id": id, "rect": ["x": x, "y": y, "width": w, "height": h], "widget": ["type": type, "props": props]]
        }
        var children = [
            child("close", "digia/storyClose", 0.05, 0.8, 0.2, 0.1),
            child("play", "digia/playButton", 0.7, 0.7, 0.2, 0.1),
            child("bar", "digia/seekBar", 0, 0.95, 1, 0.05),
        ]
        if name != "none" {
            children.append(child("mute", "digia/storyMute", 0.4, 0.8, 0.2, 0.1,
                ["visible": name == "authored", "iconColor": "#FFFFFF", "backgroundColor": "#FF00FF"]))
        }
        let chrome: [String: Any] = ["version": 2, "canvasWidth": 360, "canvasHeight": 640, "children": children]
        let rig = try await start(.plain, chrome: chrome)
        defer { rig.tearDown() }
        try await playing(rig)
        let slot = try pager(rig).convert(pager(rig).bounds, to: rig.window)
        #expect(rig.harness.element(text: "Close reels") == nil, "no close")
        var mutes = Set<ObjectIdentifier>()
        _ = SdkHarness.find(in: rig.window) { object in
            if object.accessibilityLabel == "Unmute reels" || object.accessibilityLabel == "Mute reels" { mutes.insert(ObjectIdentifier(object)) }
            return false
        }
        #expect(mutes.count == (name == "hidden" ? 0 : 1), "mutes: \(mutes.count)")
        if name != "hidden" {
            let mute = try #require(rig.harness.element(text: "Unmute reels"))
            let muteFrame = rig.window.convert(mute.accessibilityFrame, from: rig.window.screen.coordinateSpace)
            if name == "authored" {
                #expect(abs((muteFrame.midX - slot.minX) / slot.width - 0.5) < 0.03, "the authored mute's rect (x centre 0.5): \(muteFrame) in \(slot)")
                #expect(abs((muteFrame.midY - slot.minY) / slot.height - 0.85) < 0.03, "the authored mute's rect (y centre 0.85): \(muteFrame) in \(slot)")
                let image = rig.snapshot()
                let pixel = ReelsPageLayoutTests.pixel(image, at: CGPoint(x: muteFrame.midX - slot.width * 0.1, y: muteFrame.midY))
                #expect(pixel.r > 200 && pixel.g < 80 && pixel.b > 200, "its background colour: \(pixel)")
            } else {
                #expect(muteFrame.midX > slot.midX && muteFrame.minY < slot.minY + 60, "the SDK's default mute, top right: \(muteFrame)")
            }
        }

        try TouchSynthesizer.tap(at: slotCentre(rig), in: rig.window)
        let player = try #require(rig.player(0))
        try await wait(rig, "paused") { !player.isPlaying }
        try await wait(rig, "the play button shows") { rig.harness.element(id: "ReelPlayButton") != nil }
        let button = try #require(rig.harness.element(id: "ReelPlayButton"))
        let frame = rig.window.convert(button.accessibilityFrame, from: rig.window.screen.coordinateSpace)
        #expect(abs((frame.midX - slot.minX) / slot.width - 0.8) < 0.03, "the chrome's play button rect is read (x centre 0.8): \(frame) in \(slot)")
        #expect(abs((frame.midY - slot.minY) / slot.height - 0.75) < 0.03, "the chrome's play button rect is read (y centre 0.75): \(frame) in \(slot)")
        #expect(rig.harness.element(text: "Close reels") == nil, "still no close")
    }

    // Fails if VoiceOver cannot change the reel in the slot (`ReelsPlayerFrame`'s custom actions): the pager's own scroll is a
    // three-finger gesture, so the slot offers "Next reel" and "Previous reel" as actions.
    @Test("VoiceOver's actions change the reel in the slot")
    func voiceOverActionsChangeTheReel() async throws {
        let rig = try await start(.plain)
        defer { rig.tearDown() }
        try await playing(rig)
        let slot = try #require(rig.harness.element(id: "ReelsInSlotPlayer"))
        let names = (slot.accessibilityCustomActions ?? []).map(\.name)
        try #require(names.contains("Next reel") && names.contains("Previous reel"), "the slot's actions: \(names)")

        func run(_ name: String) {
            slot.accessibilityCustomActions?.first { $0.name == name }.map { _ = $0.actionHandler?($0) }
        }
        run("Next reel")
        try await wait(rig, "reel 2 is the page") { page(try! pager(rig)) == 1 }
        try await rig.harness.settle(1.0) // the session follows the pager when it rests
        run("Previous reel")
        try await wait(rig, "back on reel 1") { page(try! pager(rig)) == 0 }
    }

    // MARK: Idle and the pool

    // Fails if an idle slot keeps its players (`ReelsPlayerModel.releasePlayers`) or restarts the reel when it plays again
    // (the `started` remount rule, D16a-r1-03): scrolled below half, then back; a cover over the slot, then dismissed.
    @Test("an idle slot gives its players back and resumes the reel where it was", arguments: ["scroll", "cover"])
    func idleSlotResumes(how: String) async throws {
        let rig = try await start(.swiftUIScroll)
        defer { rig.tearDown() }
        try await playing(rig, past: 2_000)
        let scroll = try hostScroll(rig)
        let before = rig.player(0)?.positionMs ?? 0
        var cover: UIViewController?

        if how == "scroll" {
            scroll.setContentOffset(CGPoint(x: 0, y: 900), animated: false)
        } else {
            var top = try #require(rig.window.rootViewController)
            while let next = top.presentedViewController { top = next }
            let screen = UIViewController()
            screen.modalPresentationStyle = .overFullScreen
            top.present(screen, animated: false)
            cover = screen
        }
        try await wait(rig, "the idle slot holds no player") { rig.player(0) == nil && rig.player(1) == nil }

        if how == "scroll" { scroll.setContentOffset(.zero, animated: false) } else { cover?.dismiss(animated: false) }
        try await wait(rig, "the reel plays again") { rig.player(0) != nil }
        var first: Int64 = -1
        try await wait(rig, "a position is read") {
            first = rig.player(0)?.positionMs ?? -1
            return first >= 0
        }
        #expect(first >= before - 400, "it resumed where it was: before \(before), first seen after \(first)")
    }

    // Fails if the reel swiped to restarts when the slot plays again (`ReelsPlayerModel.pagerSettled` puts the settled page that
    // already drew while parked back into `started`, D16i-r1-01): scrolled below half, then back; a cover, then dismissed.
    @Test("an idle slot resumes a reel that was swiped to where it was", arguments: ["scroll", "cover"])
    func idleSlotResumesSwipedTo(how: String) async throws {
        let rig = try await start(.swiftUIScroll)
        defer { rig.tearDown() }
        try await playing(rig, past: 1_000)
        try await rig.harness.settle(0.5)
        let slotPager = try pager(rig)
        try drag(rig, from: slotCentre(rig), dy: -300)
        try await wait(rig, "on reel 2") { page(slotPager) == 1 && !slotPager.isDecelerating }
        try await playing(rig, 1, past: 2_500)
        let scroll = try hostScroll(rig)
        let before = rig.player(1)?.positionMs ?? 0
        var cover: UIViewController?

        if how == "scroll" {
            scroll.setContentOffset(CGPoint(x: 0, y: 900), animated: false)
        } else {
            var top = try #require(rig.window.rootViewController)
            while let next = top.presentedViewController { top = next }
            let screen = UIViewController()
            screen.modalPresentationStyle = .overFullScreen
            top.present(screen, animated: false)
            cover = screen
        }
        try await wait(rig, "the idle slot holds no player") { rig.player(1) == nil }

        if how == "scroll" { scroll.setContentOffset(.zero, animated: false) } else { cover?.dismiss(animated: false) }
        try await wait(rig, "the reel plays again") { rig.player(1) != nil }
        var first: Int64 = -1
        try await wait(rig, "a position is read") {
            first = rig.player(1)?.positionMs ?? -1
            return first >= 0
        }
        #expect(first >= before - 400, "it resumed where it was: before \(before), first seen after \(first)")
    }

    // Fails if a slot that lost the turn restarts when it gets it back (`ReelsPageInput.resumeAtMs`, D16a-r2-01): the other
    // slot borrowed the pool's players meanwhile, so the page's own start must seek the playhead it last reported, not just
    // keep a parked player's (a nil start). A at 3 s, a tap on B, a tap on A.
    @Test("a slot that lost the turn to another slot resumes where it was when it gets the turn back")
    func lostTurnResumes() async throws {
        let rig = try await ReelsInlineHostedRig(style: "inSlot", host: .twoSlots)
        defer { rig.tearDown() }
        _ = try rig.deliver()
        _ = try rig.deliverSecond()
        try await wait(rig, "a slot plays") { (rig.player(0)?.positionMs ?? 0) > 500 || (rig.player(0, second: true)?.positionMs ?? 0) > 500 }
        let aIsSecond = rig.player(0) == nil
        let a = aIsSecond ? 1 : 0
        try await wait(rig, "slot A passes 3 s") { (rig.player(0, second: aIsSecond)?.positionMs ?? 0) > 3_000 }
        let before = rig.player(0, second: aIsSecond)?.positionMs ?? 0

        try TouchSynthesizer.tap(at: slotCentre(rig, 1 - a), in: rig.window)
        try await wait(rig, "B plays and A holds nothing") {
            rig.player(0, second: !aIsSecond) != nil && (0 ..< 3).allSatisfy { rig.player($0, second: aIsSecond) == nil }
        }
        try await wait(rig, "B has played") { (rig.player(0, second: !aIsSecond)?.positionMs ?? 0) > 500 }

        try TouchSynthesizer.tap(at: slotCentre(rig, a), in: rig.window)
        var first: Int64 = -1
        // Past 0: the pool hands A a player at `borrow`, which reads 0 until the item is ready and `seekToStartIfReady` jumps
        // it to the resume point, so a first read of 0 is the moment before the seek, not a restart.
        try await wait(rig, "A plays again") {
            first = rig.player(0, second: aIsSecond)?.positionMs ?? -1
            return first > 0
        }
        #expect(first >= before - 400, "A resumed where it was: before \(before), first seen after \(first)")
    }

    // Fails if a new showing of the same campaign picks up the old showing's playhead (D16a-r2-02; Android
    // `aNewShowingOfTheSameCampaignStartsAtZero`): the pool keys are per campaign, not per showing, so reel 0 at 3 s, the showing
    // removed and the same campaign delivered again must play reel 0 from 0, not from 3 s.
    @Test("a new showing of the same campaign starts at 0")
    func aNewShowingOfTheSameCampaignStartsAtZero() async throws {
        let rig = try await ReelsInlineHostedRig(style: "inSlot", host: .plain)
        defer { rig.tearDown() }
        let showing = try rig.deliver()
        try await playing(rig, 0, past: 3_000)

        rig.sdk.inlineSurface.dismiss(showing.trigger)
        try await wait(rig, "the removed showing holds no player") { rig.player(0) == nil && rig.player(1) == nil }

        _ = try rig.deliver()
        var first: Int64 = -1
        try await wait(rig, "the new showing plays reel 0") {
            first = rig.player(0)?.positionMs ?? -1
            return first >= 0
        }
        #expect(first < 1_500, "the new showing started at 0, not at the old showing's 3 s: first seen at \(first)")
        try await wait(rig, "it plays on") { (rig.player(0)?.positionMs ?? 0) > 300 }
    }

    // Fails if the slot's state outlives its delivery (D16a-r3-03, iOS side; break line: `.id(deliveryID)` in `DigiaSlot.content`):
    // the payload of a showing swapped in place for one with a new presentation id (the slot never empties, so nothing but the
    // key rebuilds its state) comes back on reel 1, muted, and the old showing's reel 2 is quiet. Without the key it stays on
    // reel 2 with the sound on (probe D, D16i-r2-03).
    @Test("a showing swapped in place for a new delivery inherits neither the pager page nor the sound of the old one")
    func aRedeliveredShowingStartsClean() async throws {
        let rig = try await ReelsInlineHostedRig(style: "inSlot", host: .plain)
        defer { rig.tearDown() }
        _ = try rig.deliver()
        try await playing(rig)
        try drag(rig, from: slotCentre(rig), dy: -300)
        try await wait(rig, "reel 2 is the page") { page(try! pager(rig)) == 1 }
        try await wait(rig, "reel 2 plays") { (rig.player(1)?.positionMs ?? 0) > 500 }
        // The sound is the SDK mute button's now (D21: a tap on the slot pauses).
        // The accessibility element is read inside a closure: held to the end of the test it would keep the old delivery's view tree
        // (and with it the old slot's state, which holds the slot turn) alive after the swap, and the new delivery never gets the turn.
        let muteFrame: CGRect = try {
            let mute = try #require(rig.harness.element(text: "Unmute reels"))
            return rig.window.convert(mute.accessibilityFrame, from: rig.window.screen.coordinateSpace)
        }()
        try TouchSynthesizer.tap(at: CGPoint(x: muteFrame.midX, y: muteFrame.midY), in: rig.window)
        try await wait(rig, "the sound is on") { rig.player(1)?.avPlayer.isMuted == false }

        let current = try #require(rig.sdk.inlineController.getCampaign(ReelsInlineHostedRig.slotKey))
        rig.sdk.inlineController.setCampaign(
            ReelsInlineHostedRig.slotKey, payload: current.stamped(presentationId: "swapped-in-place"))
        try await wait(rig, "the new delivery plays reel 1 from the start") {
            (rig.player(0)?.positionMs ?? -1) >= 0 && (try? page(pager(rig))) == 0
        }
        try await wait(rig, "it plays") { (rig.player(0)?.positionMs ?? 0) > 300 }
        #expect(page(try pager(rig)) == 0, "the new delivery is on its first reel")
        #expect(rig.player(0)?.avPlayer.isMuted == true, "the new delivery starts muted")
        #expect(rig.player(1)?.isPlaying != true, "the old delivery's reel does not play")
    }

    // Fails if two slots on one screen both hold players (`ReelsSlotTurn`): up to six players past the pool, or if a tap on the
    // slot without the turn is ignored (D16a-r1-04: it takes the turn), or unmutes it (D16i-r1-02).
    @Test("two slots on one screen: one plays at a time, and a tap on the other takes the turn")
    func oneSlotAtATime() async throws {
        let rig = try await ReelsInlineHostedRig(style: "inSlot", host: .twoSlots)
        defer { rig.tearDown() }
        _ = try rig.deliver()
        _ = try rig.deliverSecond()
        try await wait(rig, "a slot plays") { (rig.player(0)?.positionMs ?? 0) > 500 || (rig.player(0, second: true)?.positionMs ?? 0) > 500 }
        try await rig.harness.settle(1.0)

        func holders() -> (first: Int, second: Int) {
            ((0 ..< 3).filter { rig.player($0) != nil }.count, (0 ..< 3).filter { rig.player($0, second: true) != nil }.count)
        }
        let before = holders()
        #expect((before.first > 0) != (before.second > 0), "exactly one slot holds players: \(before)")
        #expect(before.first + before.second <= 2, "never more players than a slot's window: \(before)")

        let idleIndex = before.first > 0 ? 1 : 0
        try TouchSynthesizer.tap(at: slotCentre(rig, idleIndex), in: rig.window)
        try await wait(rig, "the tapped slot plays") {
            let now = holders()
            return idleIndex == 0 ? now.first > 0 && now.second == 0 : now.second > 0 && now.first == 0
        }
        #expect(rig.surface.player == nil)
        // Android's branch: the tap that takes the turn does not unmute (D16i-r1-02).
        try await wait(rig, "the tapped slot's reel plays") { (rig.player(0, second: idleIndex == 1)?.positionMs ?? 0) > 300 }
        let tapped = try #require(rig.player(0, second: idleIndex == 1))
        #expect(tapped.avPlayer.isMuted, "the tap took the turn and did not unmute the slot")
    }

    // Fails if a slot that stopped wanting to play keeps the slot turn while something still holds its state (Android releases in
    // `ReelsInline.kt` `onDispose` and `LaunchedEffect(wantsToPlay)`): an accessibility client keeps the removed showing's view tree,
    // and with it the `ReelsSlotState`, alive, so the `deinit` release never runs; the turn comes back only if the exposure view
    // reports "left" although it is released at once (break line: `DispatchQueue.main.async { report?(next) }` in
    // `SlotExposureView.check`, as `{ [weak self] in self?.onChange?(next) }` it fails: B never plays).
    @Test("a slot that stops wanting to play gives the turn up although its state is still held, and the other slot plays")
    func idleSlotReleasesTheTurnWhileItsStateIsHeld() async throws {
        let rig = try await ReelsInlineHostedRig(style: "inSlot", host: .twoSlots)
        defer { rig.tearDown() }
        let showingA = try rig.deliver()
        try await playing(rig)
        // Held to the end of the test, as an accessibility client holds the element it last read.
        let held = try #require(rig.harness.element(text: "Unmute reels"))
        _ = try rig.deliverSecond()
        try await rig.harness.settle(1.0)
        #expect((0 ..< 3).allSatisfy { rig.player($0, second: true) == nil }, "B waits: A holds the turn")

        rig.sdk.inlineSurface.dismiss(showingA.trigger)
        try await wait(rig, "A holds no player") { (0 ..< 3).allSatisfy { rig.player($0) == nil } }
        try await wait(rig, "B takes the turn and plays") { (rig.player(0, second: true)?.positionMs ?? 0) > 500 }
        print("[slot-turn] A players \((0 ..< 3).map { rig.player($0) != nil }), B players \((0 ..< 3).map { rig.player($0, second: true) != nil }), B pos \(rig.player(0, second: true)?.positionMs ?? -1) ms, turn holder set \(ReelsSlotTurn.shared.holder != nil), held \(type(of: held))")
        withExtendedLifetime(held) {}
    }
}
}
