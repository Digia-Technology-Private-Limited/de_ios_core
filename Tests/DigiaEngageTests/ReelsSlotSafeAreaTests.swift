import Testing
import UIKit
@testable import DigiaEngage

struct ReelsSlotSafeAreaTests {
    private let window = CGRect(x: 0, y: 0, width: 400, height: 800)
    private let insets = UIEdgeInsets(top: 40, left: 24, bottom: 30, right: 0)

    @Test func slotOnlyConsumesSystemBarsItOverlaps() {
        #expect(overlap(CGRect(x: 0, y: 10, width: 400, height: 210)) == UIEdgeInsets(top: 30, left: 24, bottom: 0, right: 0))
        #expect(overlap(CGRect(x: 24, y: 40, width: 376, height: 730)) == .zero)
        #expect(overlap(CGRect(x: 40, y: 580, width: 300, height: 205)) == UIEdgeInsets(top: 0, left: 0, bottom: 15, right: 0))
    }

    @Test func scrollOffscreenDoesNotTurnViewportClippingIntoPadding() {
        #expect(overlap(CGRect(x: 40, y: -140, width: 300, height: 240)) == UIEdgeInsets(top: 40, left: 0, bottom: 0, right: 0))
        #expect(overlap(CGRect(x: 40, y: -240, width: 300, height: 240)) == .zero)
    }

    private func overlap(_ slot: CGRect) -> UIEdgeInsets {
        slotSafeAreaOverlap(slot: slot, window: window, insets: insets)
    }
}
