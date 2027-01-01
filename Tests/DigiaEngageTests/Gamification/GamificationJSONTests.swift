import Foundation
import Testing

@testable import DigiaEngage

/// `GamificationJSON.value` decides how a skin's server-supplied config values are typed before the
/// skin sees them: a JSON `true` must stay a boolean (not `1`), a whole number must stay an integer
/// only while a Swift `Int` is exact for it, and anything no JSON decoder can produce must make the
/// whole value fail (nil) rather than be guessed.
@Suite("Gamification JSON typing", .tags(.unit, .gamification))
struct GamificationJSONTests {
    private func parse(_ json: String) throws -> Any {
        try JSONSerialization.jsonObject(with: Data(json.utf8), options: [.fragmentsAllowed])
    }

    // Fails if the boolean check in `value` is dropped: a JSON `true` bridges to NSNumber, so it
    // would read as `.int(1)` and a skin flag would arrive as the number 1.
    @Test("a JSON boolean stays a boolean, 1 and 0 stay numbers")
    func booleansAreNotNumbers() throws {
        #expect(GamificationJSON.value(try parse("true")) == .bool(true))
        #expect(GamificationJSON.value(try parse("false")) == .bool(false))
        #expect(GamificationJSON.value(try parse("1")) == .int(1))
        #expect(GamificationJSON.value(try parse("0")) == .int(0))
    }

    // Fails if the exactness bound changes (`9_007_199_254_740_992`): 2^53 is the last integer a
    // double holds exactly, one past it must not be turned into a (silently rounded) Int.
    @Test("whole numbers are integers up to 2^53, doubles beyond it or with a fraction")
    func integerBoundary() throws {
        #expect(GamificationJSON.value(try parse("9007199254740992")) == .int(9_007_199_254_740_992))
        #expect(GamificationJSON.value(try parse("-9007199254740992")) == .int(-9_007_199_254_740_992))
        #expect(GamificationJSON.value(try parse("9007199254740994")) == .double(9_007_199_254_740_994))
        #expect(GamificationJSON.value(try parse("-9007199254740994")) == .double(-9_007_199_254_740_994))
        #expect(GamificationJSON.value(try parse("1e19")) == .double(1e19))
        #expect(GamificationJSON.value(try parse("-1e19")) == .double(-1e19))
        #expect(GamificationJSON.value(try parse("2.5")) == .double(2.5))
        // A whole-valued double written with a fraction is still a whole number to the skin.
        #expect(GamificationJSON.value(try parse("3.0")) == .int(3))
    }

    // Fails if a nested value that cannot be mapped is skipped instead of failing the container:
    // the `guard let mapped` in the array and object arms.
    @Test("an unmappable value anywhere makes the whole value nil")
    func unmappableValuePoisonsTheContainer() throws {
        #expect(GamificationJSON.value(Date()) == nil)
        #expect(GamificationJSON.value([1, Date()] as [Any]) == nil)
        #expect(GamificationJSON.value(["ok": 1, "bad": Date()] as [String: Any]) == nil)
        #expect(GamificationJSON.value(["a": [["b": Date()] as [String: Any]]] as [String: Any]) == nil)
    }

    @Test("nested arrays, objects and null keep their shape")
    func nestedShapeIsKept() throws {
        let value = GamificationJSON.value(
            try parse(#"{"a":[1,"x",null,{"b":false}],"c":{}}"#))
        #expect(value == .object([
            "a": .array([.int(1), .string("x"), .null, .object(["b": .bool(false)])]),
            "c": .object([:]),
        ]))
    }
}
