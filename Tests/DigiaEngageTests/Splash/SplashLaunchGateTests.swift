import Testing

#if canImport(DigiaEngage)
    @testable import DigiaEngage
#endif

/// Guards the iOS launch decision: the first trigger of the process decides, once.
@Suite("Splash launch gate", .tags(.unit, .splash))
struct SplashLaunchGateTests {
    @Test("the first trigger decides and the second is ignored")
    func firstWins() {
        var gate = SplashLaunchGate()
        #expect(gate.windowBecameVisible(isOwn: false, isPlainWindow: true, inBackground: false) == .decide)
        #expect(gate.windowBecameVisible(isOwn: false, isPlainWindow: true, inBackground: false) == .ignore)
        #expect(gate.sceneWillConnect(inBackground: false) == .ignore)
    }

    @Test("our own window and non-plain windows are never a trigger")
    func ignoresOtherWindows() {
        var gate = SplashLaunchGate()
        #expect(gate.windowBecameVisible(isOwn: true, isPlainWindow: true, inBackground: false) == .ignore)
        #expect(gate.windowBecameVisible(isOwn: false, isPlainWindow: false, inBackground: false) == .ignore)
        #expect(gate.sceneWillConnect(inBackground: false) == .decide)
    }

    @Test("a background launch waits for the first foreground, then decides once")
    func backgroundLaunch() {
        var gate = SplashLaunchGate()
        #expect(gate.sceneWillConnect(inBackground: true) == .deferToForeground)
        #expect(gate.windowBecameVisible(isOwn: false, isPlainWindow: true, inBackground: true) == .deferToForeground)
        #expect(gate.becameForeground() == .decide)
        #expect(gate.becameForeground() == .ignore)
        #expect(gate.sceneWillConnect(inBackground: false) == .ignore)
    }

    @Test("a foreground event with nothing deferred is ignored")
    func foregroundWithoutDeferral() {
        var gate = SplashLaunchGate()
        #expect(gate.becameForeground() == .ignore)
    }

    @Test("a late install does not arm")
    func lateInit() {
        #expect(SplashLaunchGate.shouldArm(uiAlreadyVisible: true) == false)
        #expect(SplashLaunchGate.shouldArm(uiAlreadyVisible: false) == true)
    }
}
