import Foundation
import Testing
@testable import DigiaEngage

/// Guards `GameHaptics`' throttle and gate: the production lines are the
/// `isAllowed` check and the `timestamp - last <= throttleInterval`
/// comparison in `play`.
@Suite("Game haptics", .tags(.unit, .game))
@MainActor
struct GameHapticsTests {

    @Test("second haptic within 30 ms is dropped")
    func throttleDropsSecondHapticWithin30ms() {
        var now = 100.0
        var fired: [GameHapticStyle] = []
        let haptics = GameHaptics(now: { now }, fire: { fired.append($0) }, isAllowed: { true })

        #expect(haptics.play(.light))
        now += 0.029
        #expect(!haptics.play(.medium))
        #expect(fired == [.light])
        now += 0.001
        #expect(haptics.play(.medium))
        #expect(fired == [.light, .medium])
    }

    @Test("haptic is ignored when disallowed")
    func ignoredWhenDisallowed() {
        var fired: [GameHapticStyle] = []
        let haptics = GameHaptics(now: { 0 }, fire: { fired.append($0) }, isAllowed: { false })

        // Guards the isAllowed check in play.
        #expect(!haptics.play(.success))
        #expect(fired.isEmpty)
    }

    @Test("all seven bridge styles fire")
    func allStylesFire() {
        var fired: [GameHapticStyle] = []
        var now = 0.0
        let haptics = GameHaptics(
            now: { now }, fire: { fired.append($0) }, isAllowed: { true })

        for style in GameHapticStyle.allCases {
            now += 1
            #expect(haptics.play(style))
        }
        #expect(fired == GameHapticStyle.allCases)
    }
}

/// Guards the device-tier rules: mirrors Android's `GameDeviceTierTest`.
@Suite("Game device tier", .tags(.unit, .game))
struct GameDeviceTierTests {
    /// A flagship on a good day: every level high, nothing flagged.
    private let flagship: [String: TierOperand] = [
        "isLowRamDevice": .bool(false),
        "isSystemLowOnMemory": .bool(false),
        "isPowerSaveMode": .bool(false),
        "isReduceMotionEnabled": .bool(false),
        "cpuLevel": .number(4),
        "memoryLevel": .number(4),
        "thermalLevel": .number(4),
        "batteryLevel": .number(4),
    ]

    private func tier(_ facts: [String: TierOperand], _ config: DeviceTierConfig = .default) -> String {
        GameDeviceTier.evaluate(GameDeviceTier.scored(facts, config: config), config: config)
    }

    private func with(_ changes: [String: TierOperand]) -> [String: TierOperand] {
        flagship.merging(changes) { _, new in new }
    }

    private func json(_ text: String) -> [String: Any] {
        try! JSONSerialization.jsonObject(with: Data(text.utf8)) as! [String: Any]
    }

    private func config(rules: String) -> DeviceTierConfig {
        DeviceTierConfig.parse(json(#"{"weights":{"cpuLevel":1},"rules":"# + rules + #","fallback":"low"}"#))
    }

    // MARK: default rules

    @Test("a flagship is high")
    func flagshipHigh() {
        #expect(tier(flagship) == "high")
    }

    @Test("one low flag drops a flagship to low, because low is checked first")
    func lowFlag() {
        #expect(tier(with(["isPowerSaveMode": .bool(true)])) == "low")
        #expect(tier(with(["thermalLevel": .number(1)])) == "low")
    }

    @Test("a strong device on a flat battery is mid, not high")
    func flatBattery() {
        #expect(tier(with(["batteryLevel": .number(1)])) == "mid")
    }

    @Test("average levels are mid")
    func average() {
        #expect(tier(with(["cpuLevel": .number(2), "memoryLevel": .number(2), "thermalLevel": .number(2)])) == "mid")
    }

    @Test("no facts at all falls back to low")
    func empty() {
        #expect(tier([:]) == "low")
    }

    // MARK: performanceScore

    @Test("score is the weighted mean of known levels, skipping unknown ones")
    func score() {
        // cpu 4x3 + memory 2x3 = 18 over weight 6; thermal unknown (0), battery missing.
        let scored = GameDeviceTier.scored(
            ["cpuLevel": .number(4), "memoryLevel": .number(2), "thermalLevel": .number(0)], config: .default)
        #expect(scored["performanceScore"] == .number(3))
        #expect(GameDeviceTier.scored([:], config: .default)["performanceScore"] == .number(0))
    }

    // MARK: rule semantics

    @Test("any needs one condition, all needs every one")
    func anyAll() {
        let c = config(rules: #"[{"tier":"high","all":[{"fact":"a","eq":1},{"fact":"b","eq":1}]},{"tier":"mid","any":[{"fact":"a","eq":1},{"fact":"b","eq":1}]}]"#)
        #expect(GameDeviceTier.evaluate(["a": .number(1), "b": .number(1)], config: c) == "high")
        #expect(GameDeviceTier.evaluate(["a": .number(1), "b": .number(0)], config: c) == "mid")
        #expect(GameDeviceTier.evaluate(["a": .number(0), "b": .number(0)], config: c) == "low")
    }

    @Test("the first matching rule wins")
    func firstWins() {
        let c = config(rules: #"[{"tier":"mid","all":[{"fact":"a","gte":1}]},{"tier":"high","all":[{"fact":"a","gte":2}]}]"#)
        #expect(GameDeviceTier.evaluate(["a": .number(5)], config: c) == "mid")
    }

    @Test("numeric operators compare at the boundary")
    func boundaries() {
        let c = config(rules: #"[{"tier":"high","all":[{"fact":"a","gt":2,"lte":4}]},{"tier":"mid","all":[{"fact":"a","lt":2}]}]"#)
        #expect(GameDeviceTier.evaluate(["a": .number(2)], config: c) == "low")
        #expect(GameDeviceTier.evaluate(["a": .number(4)], config: c) == "high")
        #expect(GameDeviceTier.evaluate(["a": .number(4.5)], config: c) == "low")
        #expect(GameDeviceTier.evaluate(["a": .number(1)], config: c) == "mid")
    }

    @Test("in matches any listed value")
    func inOperator() {
        let c = config(rules: #"[{"tier":"high","all":[{"fact":"os","in":["a","b"]}]}]"#)
        #expect(GameDeviceTier.evaluate(["os": .string("b")], config: c) == "high")
        #expect(GameDeviceTier.evaluate(["os": .string("c")], config: c) == "low")
    }

    @Test("a missing fact, a type mismatch or an unknown operator never matches")
    func neverMatches() {
        let c = config(rules: #"[{"tier":"high","any":[{"fact":"missing","eq":true},{"fact":"s","gte":1},{"fact":"a","near":1}]}]"#)
        #expect(GameDeviceTier.evaluate(["s": .string("1"), "a": .number(1)], config: c) == "low")
    }

    @Test("a JSON boolean is not the number 1")
    func boolIsNotNumber() {
        let c = config(rules: #"[{"tier":"high","all":[{"fact":"a","eq":true}]}]"#)
        #expect(GameDeviceTier.evaluate(["a": .number(1)], config: c) == "low")
        #expect(GameDeviceTier.evaluate(["a": .bool(true)], config: c) == "high")
    }

    // MARK: parse

    @Test("a valid config is used as sent")
    func valid() {
        let c = config(rules: #"[{"tier":"mid","all":[{"fact":"a","eq":1}]}]"#)
        #expect(c.rules.count == 1)
        #expect(c.rules.first?.tier == "mid")
        #expect(c.rules.first?.any == nil)
    }

    @Test("a malformed config falls back whole to the default")
    func malformed() {
        let bad = [
            #"{}"#,
            #"{"weights":{"cpuLevel":0},"rules":[],"fallback":"low"}"#,
            #"{"weights":{"cpuLevel":-1},"rules":[],"fallback":"low"}"#,
            #"{"weights":{"cpuLevel":1},"rules":[],"fallback":"full"}"#,
            #"{"weights":{"cpuLevel":1},"rules":[{"tier":"lite","all":[{"fact":"a","eq":1}]}],"fallback":"low"}"#,
            #"{"weights":{"cpuLevel":1},"rules":[{"tier":"mid"}],"fallback":"low"}"#,
            #"{"weights":{"cpuLevel":1},"rules":[{"tier":"mid","all":[]}],"fallback":"low"}"#,
            #"{"weights":{"cpuLevel":1},"rules":[{"tier":"mid","all":[{"fact":"a"}]}],"fallback":"low"}"#,
            #"{"weights":{"cpuLevel":1},"rules":[{"tier":"mid","all":[{"fact":"a","gte":"2"}]}],"fallback":"low"}"#,
            #"{"weights":{"cpuLevel":true},"rules":[],"fallback":"low"}"#,
        ]
        for text in bad {
            #expect(DeviceTierConfig.parse(json(text)) == .default, "\(text)")
        }
        #expect(DeviceTierConfig.parse(nil) == .default)
    }

    // MARK: levels

    @Test("memory pressure lowers the level by one, never below 1")
    func memoryLevel() {
        #expect(GameDeviceInfo.memoryLevel(totalMb: 12_288, availableMb: 6_000) == 4)
        #expect(GameDeviceInfo.memoryLevel(totalMb: 12_288, availableMb: 1_024) == 3)
        #expect(GameDeviceInfo.memoryLevel(totalMb: 2_048, availableMb: 100) == 1)
        #expect(GameDeviceInfo.memoryLevel(totalMb: 8_192, availableMb: nil) == 3)
        #expect(GameDeviceInfo.memoryLevel(totalMb: 8_192, availableMb: 0) == 3, "0 available is unknown, not pressure")
        #expect(GameDeviceInfo.memoryLevel(totalMb: 0, availableMb: nil) == 0)
    }

    @Test("charging lowers the battery thresholds")
    func batteryLevel() {
        #expect(GameDeviceInfo.batteryLevel(percentage: 75, charging: false) == 3)
        #expect(GameDeviceInfo.batteryLevel(percentage: 75, charging: true) == 4)
        #expect(GameDeviceInfo.batteryLevel(percentage: 37, charging: false) == 1)
        #expect(GameDeviceInfo.batteryLevel(percentage: 37, charging: true) == 2)
        #expect(GameDeviceInfo.batteryLevel(percentage: nil, charging: true) == 0)
    }

    @Test("thermal state maps nominal 4 down to critical 1")
    func thermalLevel() {
        #expect(GameDeviceInfo.thermalLevel(.nominal) == 4)
        #expect(GameDeviceInfo.thermalLevel(.fair) == 3)
        #expect(GameDeviceInfo.thermalLevel(.serious) == 2)
        #expect(GameDeviceInfo.thermalLevel(.critical) == 1)
    }

    @Test("cpu level follows cores and RAM, 0 when either is unknown")
    func cpuLevel() {
        #expect(GameDeviceInfo.cpuLevel(cores: 6, ramMb: 8_192) == 4)
        #expect(GameDeviceInfo.cpuLevel(cores: 6, ramMb: 4_096) == 3)
        #expect(GameDeviceInfo.cpuLevel(cores: 6, ramMb: 3_072) == 2)
        #expect(GameDeviceInfo.cpuLevel(cores: 2, ramMb: 8_192) == 1)
        #expect(GameDeviceInfo.cpuLevel(cores: 0, ramMb: 8_192) == 0)
    }
}

/// Guards the server-driven measurement cutoffs: mirrors the Android
/// `GameDeviceFacts` level math over the same thresholds.
@Suite("Game measurement thresholds", .tags(.unit, .game))
struct GameMeasurementThresholdsTests {
    /// The cross-stack parity thresholds (see `SdkConfigGameMeasurementTests`).
    private static let parity = GameMeasurementThresholds(
        ramLowGb: 3.0, ramMidGb: 7.0, ramHighGb: 11.0,
        heapLowMb: 100, heapMidMb: 180, heapHighMb: 300,
        heapPressureRatio: 0.8, availThresholdFactor: 2.0,
        batteryHigh: 85, batteryHighCharging: 75,
        batteryMid: 60, batteryMidCharging: 55,
        batteryLow: 45, batteryLowCharging: 40,
        cpuScoreLow: 25, cpuScoreMid: 40, cpuScoreHigh: 60,
        cpuCapRamLowGb: 3.0, cpuCapRamMidGb: 4.0,
        cpuCapHeapLow: 110, cpuCapHeapMid: 170,
        lowRamDeviceMb: 2048
    )

    private func custom(_ mutate: (inout GameMeasurementThresholds) -> Void) -> GameMeasurementThresholds {
        var t = GameMeasurementThresholds.defaults
        mutate(&t)
        return t
    }

    @Test("the RAM bands follow the server cutoffs")
    func ramBands() {
        // Guards the switch bounds in memoryLevel: moving ramLowGb moves the 1/2 line.
        let t = custom { $0.ramLowGb = 4.0 }
        #expect(GameDeviceInfo.memoryLevel(totalMb: 3_072, availableMb: nil, thresholds: t) == 1)
        #expect(GameDeviceInfo.memoryLevel(totalMb: 3_072, availableMb: nil) == 2)
        let u = custom { $0.ramHighGb = 8.0 }
        #expect(GameDeviceInfo.memoryLevel(totalMb: 9_216, availableMb: nil, thresholds: u) == 4)
        #expect(GameDeviceInfo.memoryLevel(totalMb: 9_216, availableMb: nil) == 3)
    }

    @Test("the battery bands follow the server cutoffs")
    func batteryBands() {
        // Guards the comparisons in batteryLevel, charging and not.
        let t = custom { $0.batteryHigh = 90; $0.batteryHighCharging = 80 }
        #expect(GameDeviceInfo.batteryLevel(percentage: 85, charging: false, thresholds: t) == 3)
        #expect(GameDeviceInfo.batteryLevel(percentage: 85, charging: false) == 4)
        #expect(GameDeviceInfo.batteryLevel(percentage: 78, charging: true, thresholds: t) == 3)
        #expect(GameDeviceInfo.batteryLevel(percentage: 78, charging: true) == 4)
    }

    @Test("the CPU RAM caps follow the server cutoffs")
    func cpuCaps() {
        // Guards the comparisons in cpuLevel: moving the caps moves the 1/2 and 2/3 lines.
        let t = custom { $0.cpuCapRamLowGb = 4.0 }
        #expect(GameDeviceInfo.cpuLevel(cores: 6, ramMb: 3_072, thresholds: t) == 1)
        #expect(GameDeviceInfo.cpuLevel(cores: 6, ramMb: 3_072) == 2)
        let u = custom { $0.cpuCapRamMidGb = 5.0 }
        #expect(GameDeviceInfo.cpuLevel(cores: 6, ramMb: 4_608, thresholds: u) == 2)
        #expect(GameDeviceInfo.cpuLevel(cores: 6, ramMb: 4_608) == 3)
    }

    @Test("lowRamDeviceMb compares against total RAM, absent stays missing")
    func lowRamMath() {
        // Guards the comparison in lowRamDevice: strict <, nil when unset.
        let t = custom { $0.lowRamDeviceMb = 2048 }
        #expect(GameDeviceInfo.lowRamDevice(totalRamMb: 1_024, thresholds: t) == true)
        #expect(GameDeviceInfo.lowRamDevice(totalRamMb: 4_096, thresholds: t) == false)
        #expect(GameDeviceInfo.lowRamDevice(totalRamMb: 2_048, thresholds: t) == false)
        #expect(GameDeviceInfo.lowRamDevice(totalRamMb: 1_024) == nil)
    }

    @Test("the parity thresholds place one device the same way on both stacks")
    func parityVectorLevels() {
        // 12 GiB, half free, 6 cores, 75% unplugged: the RAM, battery and CPU
        // bands Android's GameDeviceFacts reads give 4/3/4, and so does iOS.
        #expect(GameDeviceInfo.memoryLevel(
            totalMb: 12 * 1024, availableMb: 6 * 1024, thresholds: Self.parity) == 4)
        #expect(GameDeviceInfo.batteryLevel(percentage: 75, charging: false, thresholds: Self.parity) == 3)
        #expect(GameDeviceInfo.cpuLevel(cores: 6, ramMb: 8 * 1024, thresholds: Self.parity) == 4)
    }

    @Test("the iOS-only lines ignore the server fields with no iOS API")
    func iosOnlyLinesStay() {
        // Guards the pressure fraction and the top CPU band: extreme server
        // values that would move Android's heap/score math don't move iOS,
        // which has no heap class or per-core tables.
        var t = Self.parity
        t.heapPressureRatio = 0.1
        t.availThresholdFactor = 4.0
        t.cpuScoreLow = 199
        t.cpuScoreMid = 199
        t.cpuScoreHigh = 200
        t.cpuCapHeapLow = 16
        t.cpuCapHeapMid = 16
        #expect(GameDeviceInfo.memoryLevel(totalMb: 12_288, availableMb: 1_024, thresholds: t) == 3)
        #expect(GameDeviceInfo.cpuLevel(cores: 6, ramMb: 8_192, thresholds: t) == 4)
    }
}

/// Guards the motion unit math and rate clamp: the production lines are
/// `clampedHz` and `accelerometerMS2`.
@Suite("Game motion source", .tags(.unit, .game))
@MainActor
struct GameMotionSourceTests {
    @Test("hz clamps into 1 to 60, defaulting to 30")
    func hzClamp() {
        #expect(GameMotionSource.clampedHz(nil) == 30)
        #expect(GameMotionSource.clampedHz(30) == 30)
        // Guards the range clamp in clampedHz.
        #expect(GameMotionSource.clampedHz(100) == 60)
        #expect(GameMotionSource.clampedHz(0) == 30)
        #expect(GameMotionSource.clampedHz(-5) == 30)
        #expect(GameMotionSource.clampedHz(0.5) == 1)
        #expect(GameMotionSource.clampedHz(Double.nan) == 30)
    }

    @Test("the wire names match Android's GAME_SENSOR_TYPES")
    func wireNamesMatchAndroid() {
        // Guards orderedSensorNames: the init sensors list and the sampler
        // read one name list, character-identical to Android. The motion
        // intake accepts only gyroscope + accelerometer (see the bridge
        // tests) — the rest are feature detection for skins.
        #expect(GameMotionSource.orderedSensorNames == [
            "gyroscope", "accelerometer", "gravity", "linear_acceleration",
            "rotation_vector", "magnetic_field", "pressure", "light", "proximity",
        ])
        #expect(GameMotionSource.allSensorNames == Set(GameMotionSource.orderedSensorNames))
    }

    @Test("unknown names, light and pressure are never available")
    func unknownLightAndPressureUnavailable() {
        // Guards the default, light and pressure arms of hardwareAvailable:
        // unknown names never start, and light and pressure are never
        // offered — all answer `unsupported` at subscribe, never a crash.
        #expect(!GameMotionSource.hardwareAvailable(sensor: "lidar"))
        #expect(!GameMotionSource.hardwareAvailable(sensor: ""))
        #expect(!GameMotionSource.hardwareAvailable(sensor: "light"))
        #expect(!GameMotionSource.hardwareAvailable(sensor: "pressure"))
    }

    @Test("only the motion source imports Core Motion, and only for CMMotionManager")
    func coreMotionOnlyThroughMotionManager() throws {
        // Guards Sources/: a Core Motion import in any other file, or any
        // Core Motion type besides CMMotionManager, fails here.
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
        let files = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" }
        var motionFiles: [String] = []
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            guard text.contains("import CoreMotion") else { continue }
            motionFiles.append(file.lastPathComponent)
            let types = Set(text.split { !$0.isLetter && !$0.isNumber }
                .filter { $0.hasPrefix("CM") && $0.dropFirst(2).first?.isUppercase == true }
                .map(String.init))
            #expect(types == ["CMMotionManager"], "\(file.lastPathComponent)")
        }
        #expect(motionFiles == ["GameSensors.swift"])
    }

    @Test("unknown sensors never start")
    func unknownSensorUnsupported() {
        let source = GameMotionSource()
        // Guards the name check in start: no hardware is touched.
        #expect(!source.start(sensor: "lidar", hz: 30) { _ in })
    }

    @Test("subscribe-all validates every sensor before starting any")
    func startAllValidatesFirst() {
        // Availability is stubbed: gyroscope present, everything else missing.
        let source = GameMotionSource(isAvailable: { $0 == GameMotionSource.gyroscopeName })
        defer { source.stopAll() }
        var events: [GameMotionEvent] = []
        // Guards the gate in startAll: lidar is missing, so gyroscope must
        // never start even though it is listed first and available.
        #expect(!source.startAll(sensors: ["gyroscope", "lidar"], hz: 30) { events.append($0) })
        #expect(source.activeSensorNames.isEmpty)
        #expect(events.isEmpty)
    }

    @Test("subscribe-all starts every sensor when all are available")
    func startAllStartsAll() {
        let source = GameMotionSource(isAvailable: { _ in true })
        defer { source.stopAll() }
        // Guards the start loop in startAll: every listed sensor streams.
        #expect(source.startAll(sensors: ["gyroscope"], hz: 30) { _ in })
        #expect(source.activeSensorNames == ["gyroscope"])
    }

    @Test("subscribe without the hardware starts nothing")
    func subscribeWithoutHardwareStartsNothing() {
        // Availability is stubbed: accelerometer present, gyroscope missing.
        let source = GameMotionSource(isAvailable: { $0 == GameMotionSource.accelerometerName })
        defer { source.stopAll() }
        var events: [GameMotionEvent] = []
        // Guards the availability loop in startAll: gyroscope is missing, so
        // the accelerometer must never start even though it is listed first
        // and available — like Android's motion subscribe answering
        // unsupported with nothing started.
        #expect(!source.startAll(sensors: ["accelerometer", "gyroscope"], hz: 30) { events.append($0) })
        #expect(source.activeSensorNames.isEmpty)
        #expect(events.isEmpty)
    }

    // Fails if `motion` stops starting and stopping every named sensor: the
    // loops in `startAll` and `stop`. Mirrors Android
    // `GameBridgeSessionTest:326` (subscribe drives each sensor at 60 Hz with
    // an empty result, unsubscribe stops each one).
    @Test("motion subscribe and unsubscribe drive each named sensor")
    func motionSubscribeUnsubscribeDriveEachSensor() {
        let source = GameMotionSource(isAvailable: { _ in true })
        defer { source.stopAll() }
        var events: [GameMotionEvent] = []
        // Android clamps the skin's 120 Hz to 60; the iOS clamp is the same
        // `clampedHz` line the subscribe path runs through.
        #expect(GameMotionSource.clampedHz(120) == 60)
        #expect(source.startAll(sensors: GameMotionSource.orderedSensorNames, hz: 120) {
            events.append($0)
        })
        // Guards the start loop in startAll: every named sensor streams, with
        // no error result — an empty reply, like Android's empty result.
        #expect(source.activeSensorNames == GameMotionSource.allSensorNames)
        #expect(events.isEmpty)

        source.stop(sensor: GameMotionSource.gyroscopeName)
        #expect(source.activeSensorNames == GameMotionSource.allSensorNames.subtracting([
            GameMotionSource.gyroscopeName]))
        source.stop(sensor: GameMotionSource.accelerometerName)
        #expect(source.activeSensorNames == GameMotionSource.allSensorNames.subtracting([
            GameMotionSource.gyroscopeName, GameMotionSource.accelerometerName]))
        source.stopAll()
        #expect(source.activeSensorNames.isEmpty)
        #expect(events.isEmpty)
    }
}

/// Guards the `@` split in `GameDeviceInfo.bcp47(identifier:)`: without it, iOS's region
/// override reaches the skin as `en-US@rg=inzzzz` and the skin's `Intl` throws.
@Suite("Game device locale", .tags(.unit, .game))
struct GameDeviceLocaleTests {

    @Test("ICU keywords after @ are dropped and _ becomes -")
    func dropsKeywords() {
        #expect(GameDeviceInfo.bcp47(identifier: "en_US@rg=inzzzz") == "en-US")
        #expect(GameDeviceInfo.bcp47(identifier: "en_IN@calendar=gregorian;rg=inzzzz") == "en-IN")
        #expect(GameDeviceInfo.bcp47(identifier: "zh-Hans_CN") == "zh-Hans-CN")
        #expect(GameDeviceInfo.bcp47(identifier: "") == "en")
        #expect(GameDeviceInfo.bcp47(identifier: "@rg=inzzzz") == "en")
    }
}
