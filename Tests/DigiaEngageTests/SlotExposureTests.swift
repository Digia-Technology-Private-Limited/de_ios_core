import SwiftUI
import Testing
import UIKit

@testable import DigiaEngage

/// The in-slot exposure rule (`SlotExposureView`, D32): at least half of what the slot can ever show is on screen. A host that clips
/// the slot to less than half of its natural height (a React Native container of a fixed height around a 9:16 reel) must still count
/// when all of the room it gives is on screen; a scroll view's clip moves with the scroll and must not shrink what counts.
@MainActor
@Suite("Slot exposure", .serialized)
struct SlotExposureTests {
    // Fails if the denominator goes back to the full slot area (`reachableArea` ignored): 320 of a natural 693 is less than half of
    // it, so a slot clipped by a static container could never be exposed.
    @Test("a slot its container clips statically is exposed when all it can show is on screen; a scroll clip does not shrink the area")
    func geometry() {
        let window: CGFloat = 390 * 844
        let natural: CGFloat = 400 * 693
        let shown: CGFloat = 400 * 320
        #expect(SlotExposureGeometry.isExposed(visibleArea: shown, reachableArea: shown, windowArea: window), "static clip: reachable is the 320")
        #expect(!SlotExposureGeometry.isExposed(visibleArea: shown, reachableArea: natural, windowArea: window), "scroll clip: reachable is the whole slot")
        #expect(SlotExposureGeometry.isExposed(visibleArea: natural / 2, reachableArea: natural, windowArea: window), "half is enough")
        #expect(!SlotExposureGeometry.isExposed(visibleArea: natural / 2 - 1, reachableArea: natural, windowArea: window))
        #expect(!SlotExposureGeometry.isExposed(visibleArea: 0, reachableArea: 0, windowArea: window), "nothing to show is not exposed")
        #expect(SlotExposureGeometry.isExposed(visibleArea: window / 2, reachableArea: window * 3, windowArea: window), "taller than the screen: half the screen")
    }

    private final class Reports {
        var last: Bool?
    }

    private func makeWindow() -> UIWindow {
        let window = ComponentTestHost.makeWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.isHidden = false
        return window
    }

    /// Places a slot reader, `hostHeight` tall, with the app reported active; returns what it reported once settled.
    private func exposure(of slot: SlotExposureView, reports: Reports) async -> Bool {
        slot.check()
        for _ in 0..<3 { await Task.yield(); try? await Task.sleep(nanoseconds: 20_000_000) }
        return reports.last ?? false
    }

    private func reader(_ frame: CGRect, reports: Reports) -> SlotExposureView {
        let view = SlotExposureView()
        view.frame = frame
        view.onChange = { reports.last = $0 }
        return view
    }

    // Fails if a slot in a clipping, non-scroll container of 320 pt around a 693 pt slot stays unexposed (the RN container case).
    @Test("a 693 pt slot in a 320 pt clipping container is exposed")
    func staticClipHosted() async {
        let previous = SlotExposureView.applicationState
        SlotExposureView.applicationState = { .active }
        defer { SlotExposureView.applicationState = previous }
        let window = makeWindow()
        let container = UIView(frame: CGRect(x: 0, y: 100, width: 390, height: 320))
        container.clipsToBounds = true
        let reports = Reports()
        let slot = reader(CGRect(x: 0, y: 0, width: 390, height: 693), reports: reports)
        container.addSubview(slot)
        window.addSubview(container)
        container.layoutIfNeeded()
        #expect(await exposure(of: slot, reports: reports))
        window.isHidden = true
    }

    // Fails if a scroll view's clip counts as a static one: the slot half out of it would then read as fully visible.
    @Test("the same slot in a scroll view is exposed only once enough of it is scrolled in")
    func scrollClipHosted() async {
        let previous = SlotExposureView.applicationState
        SlotExposureView.applicationState = { .active }
        defer { SlotExposureView.applicationState = previous }
        let window = makeWindow()
        let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 800))
        scroll.contentSize = CGSize(width: 390, height: 1_500)
        let reports = Reports()
        // The slot starts 480 pt down: the scroll view shows its first 320 pt of 693 at offset 0.
        let slot = reader(CGRect(x: 0, y: 480, width: 390, height: 693), reports: reports)
        scroll.addSubview(slot)
        window.addSubview(scroll)
        scroll.layoutIfNeeded()
        #expect(await exposure(of: slot, reports: reports) == false, "320 of 693 scrolled in")

        scroll.contentOffset = CGPoint(x: 0, y: 480)
        scroll.layoutIfNeeded()
        #expect(await exposure(of: slot, reports: reports), "all of it scrolled in")
        window.isHidden = true
    }
}
