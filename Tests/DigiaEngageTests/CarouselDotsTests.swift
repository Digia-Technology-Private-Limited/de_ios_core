import CoreGraphics
import Testing
@testable import DigiaEngage

/// The dots of each `indicatorEffect`, 10 wide and 6 apart, as Flutter's painters place them.
/// Android's `CarouselDotsTest` checks the same numbers.
@Suite("Carousel dots", .tags(.unit, .inline))
struct CarouselDotsTests {
    private func expectDots(_ effect: String, _ count: Int, _ offset: CGFloat, _ expected: [CarouselDot]) {
        let drawn = CarouselDots.at(effect: effect, count: count, offset: offset, dotWidth: 10, spacing: 6)
        #expect(drawn.count == expected.count)
        for (dot, want) in zip(drawn, expected) {
            #expect(abs(dot.left - want.left) < 0.001 && abs(dot.width - want.width) < 0.001)
            #expect(abs(dot.active - want.active) < 0.001 && abs(dot.scale - want.scale) < 0.001)
        }
    }

    private func dot(_ left: CGFloat, width: CGFloat = 10, active: CGFloat = 0, scale: CGFloat = 1) -> CarouselDot {
        CarouselDot(left: left, width: width, active: active, scale: scale)
    }

    @Test("slide carries the active dot across the resting ones")
    func slide() { expectDots("slide", 3, 0.25, [dot(0), dot(16), dot(32), dot(4, active: 1)]) }

    @Test("an unknown effect at rest is one shape per dot")
    func unknown() { expectDots("sparkle", 3, 1, [dot(0), dot(32), dot(16, active: 1)]) }

    @Test("worm stretches to the next dot, then draws in")
    func worm() {
        expectDots("worm", 2, 0.25, [dot(0), dot(16), dot(0, width: 18, active: 1)])
        expectDots("worm", 2, 0.75, [dot(0), dot(16), dot(8, width: 18, active: 1)])
    }

    @Test("jumping eases out of one dot and into the next")
    func jumping() { expectDots("jumping", 2, 0.25, [dot(0), dot(16), dot(2.343, active: 1)]) }

    @Test("swap trades places with the next dot")
    func swap() { expectDots("swap", 3, 0.25, [dot(32), dot(12), dot(4, active: 1)]) }

    @Test("expanding hands its width and colour to the next dot")
    func expanding() {
        expectDots("expanding", 3, 0.25, [
            dot(0, width: 25, active: 0.75), dot(31, width: 15, active: 0.25), dot(52),
        ])
        #expect(CarouselDots.rowWidth(effect: "expanding", count: 3, dotWidth: 10, spacing: 6) == 62)
    }

    @Test("scrolling shows five of many, small at the ends, and moves them under the active dot")
    func scrolling() {
        expectDots("scrolling", 7, 0, [dot(0, active: 1), dot(16), dot(32), dot(48), dot(64, scale: 0.66)])
        expectDots("scrolling", 9, 3.5, [
            dot(-8, scale: 0.33), dot(8, scale: 0.83), dot(24, active: 0.5), dot(40, active: 0.5),
            dot(56, scale: 0.83), dot(72, scale: 0.33),
        ])
        expectDots("scrolling", 7, 6, [dot(0, scale: 0.66), dot(16), dot(32), dot(48), dot(64, active: 1)])
        #expect(CarouselDots.rowWidth(effect: "scrolling", count: 9, dotWidth: 10, spacing: 6) == 74)
    }
}
