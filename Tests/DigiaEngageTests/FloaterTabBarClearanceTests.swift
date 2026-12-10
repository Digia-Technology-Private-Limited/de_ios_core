import SwiftUI
@testable import DigiaEngage
import Testing

@Suite("Story floater clears the host tab bar")
struct FloaterTabBarClearanceTests {
    // MARK: - floaterStoryWindowSafeInsets (pins floater_story_overlay_view.swift)

    private let deviceSafe = EdgeInsets(top: 24, leading: 0, bottom: 20, trailing: 0)
    private let tabletScreen = CGSize(width: 1024, height: 768)

    // Fails if the bar inset is not applied to `bottom`: the window would sit on the host's tab bar.
    // Fails if another edge is replaced: the window would lose its top or side clearance.
    @Test("a bar taller than the safe area raises only the bottom inset")
    func barRaisesBottomOnly() {
        let result = floaterStoryWindowSafeInsets(
            safe: deviceSafe, screenSize: tabletScreen, hostBottomBarInset: 83)
        #expect(result.bottom == 83)
        #expect(result.top == 24)
        #expect(result.leading == 0)
        #expect(result.trailing == 0)
    }

    // Fails if `> safe.bottom` becomes `>=` or is dropped: the window would be nudged by a bar that
    // reaches no higher than the home indicator, or lowered below the device's own inset.
    @Test("a bar no taller than the safe area changes nothing")
    func lowBarIsIgnored() {
        for bar: CGFloat in [0, 10, 20] {
            let result = floaterStoryWindowSafeInsets(
                safe: deviceSafe, screenSize: tabletScreen, hostBottomBarInset: bar)
            #expect(result.bottom == 20)
        }
    }

    // Fails if `<= screenSize.height / 2` is changed: a bar read as filling the screen (a host that
    // puts something tall at the bottom) would push the window off, or a legitimate one be dropped.
    @Test("a bar up to half the screen height is trusted, above it is ignored")
    func tallBarIsBounded() {
        let half = floaterStoryWindowSafeInsets(
            safe: deviceSafe, screenSize: tabletScreen, hostBottomBarInset: 384)
        #expect(half.bottom == 384)
        let over = floaterStoryWindowSafeInsets(
            safe: deviceSafe, screenSize: tabletScreen, hostBottomBarInset: 385)
        #expect(over.bottom == 20)
    }
}
