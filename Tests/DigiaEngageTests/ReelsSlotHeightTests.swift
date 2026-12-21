import SwiftUI
import Testing

@testable import DigiaEngage

/// The height rule of an `inSlot` reels player (`reelsSlotHeight`, D16/D17/D25). The OFF table is pinned as it shipped: a slot
/// never takes more than the campaign's height, and a host that offers less caps it. D25's flag only adds the ON rows.
@Suite("The inSlot player's height rule")
struct ReelsSlotHeightTests {
    private let width: CGFloat = 360
    private let ratio: CGFloat = 480.0 / 360.0  // a campaign height of 480 at 360 wide

    // MARK: flag off (the pinned shipped table)

    // Fails if the off rule changes: min(offered, wanted), never negative, a non-finite or missing offer keeps the campaign's.
    @Test("flag off: the campaign height, capped by a smaller finite offer, never grown by a larger one")
    func offTable() {
        let off = { (offered: CGFloat?) in reelsSlotHeight(width: width, offeredHeight: offered, heightPerWidth: ratio) }
        #expect(off(nil) == 480, "no offer: the campaign's height")
        #expect(off(.infinity) == 480, "an unbounded offer (a scroll view)")
        #expect(off(.nan) == 480, "a non-finite offer is no offer")
        #expect(off(300) == 300, "a smaller offer caps it")
        #expect(off(480) == 480)
        #expect(off(700) == 480, "a larger offer is not taken")
        #expect(off(0) == 0)
        #expect(off(-20) == 0, "never negative")
    }

    @Test("flag off: without a campaign height the 9:16 height is the wanted one, the same rule")
    func offTableWithoutCampaignHeight() {
        let off = { (offered: CGFloat?) in reelsSlotHeight(width: width, offeredHeight: offered) }
        #expect(off(nil) == 640)
        #expect(off(.infinity) == 640)
        #expect(off(300) == 300)
        #expect(off(900) == 640)
    }
}
