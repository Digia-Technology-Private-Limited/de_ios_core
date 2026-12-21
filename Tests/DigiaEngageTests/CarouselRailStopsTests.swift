import CoreGraphics
import Foundation
import Testing
@testable import DigiaEngage

/// Pins `CarouselRailStops`, the arithmetic of a start-aligned carousel (#489), against the vectors every
/// stack shares: `testkit/contracts/carousel-rail-stops.json`, read in place so there is one copy.
@Suite("Carousel rail stops")
struct CarouselRailStopsTests {
    struct Case: Decodable, Sendable, CustomTestStringConvertible {
        struct Expected: Decodable, Sendable {
            let `static`: Bool
            let stops: [Double]
            let dotCount: Int
            let visibleAtStop: [[Int]]
        }

        let name: String
        let width: Double
        let viewportFraction: Double
        let itemSpacing: Double
        let slideCount: Int
        let infiniteScroll: Bool
        let expected: Expected

        var testDescription: String { name }

        var model: CarouselRailStops {
            CarouselRailStops(
                width: width,
                viewportFraction: viewportFraction,
                itemSpacing: itemSpacing,
                slideCount: slideCount,
                infiniteScroll: infiniteScroll
            )
        }
    }

    /// The workspace's `testkit/`, found by walking up from this file.
    static let cases: [Case] = {
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for _ in 0 ..< 8 {
            let file = dir.appendingPathComponent("testkit/contracts/carousel-rail-stops.json")
            if let data = try? Data(contentsOf: file) {
                struct Vectors: Decodable { let cases: [Case] }
                return (try? JSONDecoder().decode(Vectors.self, from: data).cases) ?? []
            }
            dir.deleteLastPathComponent()
        }
        return []
    }()

    @Test("the shared vectors are found and read")
    func vectorsLoad() {
        #expect(!Self.cases.isEmpty, "testkit/contracts/carousel-rail-stops.json is missing or unreadable")
    }

    @Test("stops, dots, the static case and the slides on screen at each stop match the shared vectors",
          arguments: CarouselRailStopsTests.cases)
    func matchesVector(_ vector: Case) {
        let model = vector.model
        #expect(model.isStatic == vector.expected.static)
        #expect(model.stops.count == vector.expected.stops.count)
        for (actual, expected) in zip(model.stops, vector.expected.stops) {
            #expect(abs(actual - expected) < 0.01, "stops \(model.stops)")
        }
        #expect(model.dotCount == vector.expected.dotCount)
        #expect(model.stops.map { model.visibleSlides(at: $0) } == vector.expected.visibleAtStop)
        // Each stop is the nearest stop to itself: the resting logic maps a strip clamped at
        // maxOffset onto the last stop, not a fractional page.
        #expect(model.stops.indices.map { model.nearestStop(to: model.stops[$0]) } == Array(model.stops.indices))
    }

    @Test("autoplay walks every stop once, then stops on a finite strip and wraps on a loop", arguments: CarouselRailStopsTests.cases)
    func autoPlayWalk(_ vector: Case) {
        let model = vector.model
        var walked = [0]
        while walked.count <= model.stops.count, let next = model.nextStop(after: walked.last!) {
            walked.append(next)
        }
        if model.isStatic {
            #expect(walked == [0])
        } else if model.loops {
            #expect(walked == Array(model.stops.indices) + [0])
        } else {
            #expect(walked == Array(model.stops.indices))
        }
    }

    @Test("a strip left between stops resolves to the nearer stop, a looping one across the wrap too")
    func nearestBetweenStops() {
        // Stops 0, 108, 216, 288: the short last step.
        let finite = CarouselRailStops(width: 360, viewportFraction: 0.3, itemSpacing: 12, slideCount: 6, infiniteScroll: false)
        #expect(finite.nearestStop(to: 260) == 3)
        #expect(finite.nearestStop(to: 240) == 2)
        #expect(finite.nearestStop(to: 400) == 3)
        // Stops 0…450, a 540 lap: 500 is nearer the wrap to stop 0 than stop 5.
        let loop = CarouselRailStops(width: 360, viewportFraction: 0.25, itemSpacing: 12, slideCount: 6, infiniteScroll: true)
        #expect(loop.nearestStop(to: 500) == 0)
        #expect(loop.nearestStop(to: 480) == 5)
        #expect(loop.nearestStop(to: 540 + 95) == 1)
    }

    @Test("a swipe moves one stop at most, however far it would fling")
    func swipeMovesOneStop() {
        let stops: [CGFloat] = [0, 90, 180, 270]
        #expect(carouselRailSwipeTarget(from: 0, proposed: 900, stops: stops) == 90)
        #expect(carouselRailSwipeTarget(from: 270, proposed: -400, stops: stops) == 180)
        // A short drag that does not pass halfway springs back.
        #expect(carouselRailSwipeTarget(from: 90, proposed: 120, stops: stops) == 90)
        #expect(carouselRailSwipeTarget(from: 90, proposed: 150, stops: stops) == 180)
    }
}
