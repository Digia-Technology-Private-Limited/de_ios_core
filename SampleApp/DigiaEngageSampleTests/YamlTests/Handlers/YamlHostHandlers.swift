import Foundation
import SwiftUI
import UIKit
@testable import DigiaEngage

/// The host screen's own views (slots and anchors the test mounts), plus
/// commands that drive the host app rather than the SDK's public calls.
/// Mirrors `handlers/host.dart`.
let yamlHostHandlers: [String: YamlHandler] = [
    "mountSlot": { YamlReelsHostHeight.record($1); try await mount($0, "slot", $1["key"] as? String ?? "", align: $1["align"] as? String) },
    "unmountSlot": { try await unmount($0, "slot", $1["key"] as? String ?? "") },
    "mountAnchor": { try await mount($0, "anchor", $1["key"] as? String ?? "", align: $1["align"] as? String) },
    "unmountAnchor": { try await unmount($0, "anchor", $1["key"] as? String ?? "") },
    "tapAnchor": { try await tapAnchor($0, $1["key"] as? String ?? "") },
    "assertAnchorTapped": { try await assertAnchorTapped($0, $1["key"] as? String ?? "", count: $1["count"] as? Int ?? -1) },
    "tapSlot": { try await tapSlot($0, $1["key"] as? String ?? "", index: $1["index"] as? Int ?? 0) },
    "tapSlotCenter": { try await tapSlotCenter($0, $1["key"] as? String ?? "") },
    "swipeSlot": { try await swipeSlot($0, $1) },
    "resizeHost": { try await $0.resizeHost(width: $1["width"] as? Int ?? 0, height: $1["height"] as? Int ?? 0) },
    "holdSlot": { try await holdSlot($0, $1) },
    "repeat": repeatSteps,
    "remountHost": remountHost,
    "mountHost": mountHost,
    "unmountHost": unmountHost,
    "launchGame": launchGame,
    "closeGame": closeGame,
    "presentCampaignIgnoringMutex": presentCampaignIgnoringMutex,
    "triggerCampaign": { world, args in
        let key = args["campaignKey"] as? String ?? ""
        // Before launch (or after stopApp) there is no process yet: like any
        // host-app call, it runs at the next launch before initialize, when
        // core drops it as not_initialized.
        if !world.launched {
            world.preLaunch.append { _ = Digia.triggerCampaign(key) }
            return
        }
        _ = try world.sdk
        _ = Digia.triggerCampaign(key)
    },
]

@MainActor private func mount(_ world: YamlWorld, _ kind: String, _ key: String, align: String? = nil) async throws {
    let item = YamlHostMounts.Item(kind: kind, key: key)
    if world.mounts.items.contains(item) || world.mounts.belowFold.contains(item) {
        throw YamlTestFailure(
            "a \(kind) \"\(key)\" is already mounted",
            expected: "unmount it first",
            line: world.step.line)
    }
    if let align, !["left", "center", "right"].contains(align) {
        throw YamlTestFailure(
            "unknown align \"\(align)\"",
            expected: "left, center or right",
            line: world.step.line)
    }
    if kind == "anchor" { world.mounts.anchorTaps[key] = nil }
    world.mounts.aligns[item] = align
    world.mounts.items.append(item)
    await settleExposure(world)
}

/// A real tap at the centre of the mounted anchor's host box, delivered to
/// whatever is on top there (a guide scrim included): UIKit hit-tests it.
@MainActor private func tapAnchor(_ world: YamlWorld, _ key: String) async throws {
    _ = try world.sdk
    guard world.mounts.items.contains(YamlHostMounts.Item(kind: "anchor", key: key)),
          let window = world.window,
          let box = YamlWorld.find(in: window, where: { YamlWorld.shownText(of: $0) == "anchor \(key)" }),
          !box.accessibilityFrame.isEmpty
    else {
        throw YamlTestFailure(
            "no anchor \"\(key)\" is mounted",
            expected: "a mountAnchor before this step",
            line: world.step.line)
    }
    let f = box.accessibilityFrame
    try TouchSynthesizer.tap(at: CGPoint(x: f.midX, y: f.midY), in: window)
    await world.settle()
}

/// The real taps the mounted anchor's own box counted (see YamlHostHome).
@MainActor private func assertAnchorTapped(_ world: YamlWorld, _ key: String, count: Int) async throws {
    guard world.mounts.items.contains(YamlHostMounts.Item(kind: "anchor", key: key)) else {
        throw YamlTestFailure(
            "no anchor \"\(key)\" is mounted",
            expected: "a mountAnchor before this step",
            line: world.step.line)
    }
    await world.settle()
    let taps = world.mounts.anchorTaps[key] ?? 0
    guard taps == count else {
        throw YamlTestFailure(
            "anchor \"\(key)\" tap count",
            expected: "\(count)",
            actual: "\(taps)",
            line: world.step.line)
    }
}

/// Exposure is polled (`ExposureMonitor.interval`, 250 ms), not pushed: lets
/// the poll after the layout run, so the view's appearance has been judged.
@MainActor private func settleExposure(_ world: YamlWorld) async {
    await world.settle()
    ExposureMonitor.shared.check()
    await world.settle()
}

@MainActor private func unmount(_ world: YamlWorld, _ kind: String, _ key: String) async throws {
    let item = YamlHostMounts.Item(kind: kind, key: key)
    if world.mounts.belowFold.contains(item) {
        world.mounts.belowFold.removeAll { $0 == item }
        await settleExposure(world)
        return
    }
    guard world.mounts.items.contains(item) else {
        throw YamlTestFailure(
            "no \(kind) \"\(key)\" is mounted",
            expected: "a mount\(kind) before this step",
            line: world.step.line)
    }
    world.mounts.items.removeAll { $0 == item }
    await settleExposure(world)
}

/// A real tap near the mounted slot's top-left (40 points in), the way a
/// finger tapping its first content would (a story strip's first card, which
/// opens the viewer at the first item). With index, the index-th card of a
/// story strip, laid out from the parsed card config like the hand-written
/// card taps.
@MainActor private func tapSlot(_ world: YamlWorld, _ key: String, index: Int = 0) async throws {
    _ = try world.sdk
    guard !key.isEmpty, world.mounts.slotMounted(key) else {
        throw YamlTestFailure(
            "no slot \"\(key)\" is mounted",
            expected: "a mountSlot before this step",
            line: world.step.line)
    }
    guard let window = world.window else {
        throw YamlTestFailure(
            "nothing to tap",
            expected: "launchApp before this command",
            line: world.step.line)
    }
    var last: CGRect?
    var steadyReads = 0
    do {
        try await world.waitUntil("slot \"\(key)\" settled on screen", timeout: 8) {
            guard let frame = YamlWorld.find(in: window, where: { YamlWorld.identifier(of: $0) == "slot:\(key)" })?.accessibilityFrame,
                  !frame.isEmpty
            else {
                return false
            }
            steadyReads = frame == last ? steadyReads + 1 : 0
            last = frame
            return steadyReads >= 3
        }
    } catch {
        throw YamlTestFailure(
            "nothing to tap",
            expected: "a settled slot \"\(key)\" on screen",
            actual: "no match after 8s; texts on screen: \(world.visibleTexts)",
            line: world.step.line)
    }
    guard let frame = last else {
        throw YamlTestFailure(
            "nothing to tap",
            expected: "a settled slot \"\(key)\" on screen",
            actual: "no match",
            line: world.step.line)
    }
    let frameInWindow = window.convert(frame, from: window.screen.coordinateSpace)
    if let point = reelsRailTilePoint(key: key, index: index, slotFrame: frameInWindow, in: window) {
        try TouchSynthesizer.tap(at: point, in: window)
        return
    }
    // A canvas story rail's card is tapped where the rail draws it: on a wide
    // window the canvas card is capped and centred, so the slot's top-left is
    // empty margin (as Android taps the rail's first card, not a slot offset).
    if index == 0, let point = canvasRailCardPoint(key: key, index: 0, slotFrame: frameInWindow, in: window) {
        try TouchSynthesizer.tap(at: point, in: window)
    } else if index == 0 {
        try TouchSynthesizer.tap(
            at: CGPoint(x: frameInWindow.minX + 40, y: frameInWindow.minY + 40), in: window)
    } else {
        // The index-th card, laid out from the parsed card config the way the
        // hand-written card taps compute it.
        if let point = canvasRailCardPoint(key: key, index: index, slotFrame: frameInWindow, in: window) {
            try TouchSynthesizer.tap(at: point, in: window)
            await waitForStoryViewer(world)
            return
        }
        guard let config = SDKInstance.shared.inlineController.getStoryConfig(key) else {
            throw YamlTestFailure(
                "no story in slot \"\(key)\"",
                expected: "a story strip with more than \(index) cards",
                actual: "no story config",
                line: world.step.line)
        }
        let width = config.card.width
        let spacing = Double(config.card.spacing)
        try TouchSynthesizer.tap(
            at: CGPoint(
                x: frameInWindow.minX + spacing + Double(index) * (width + spacing) + width / 2,
                y: frameInWindow.midY),
            in: window)
    }
    if SDKInstance.shared.inlineController.getStoryConfig(key) != nil {
        await waitForStoryViewer(world)
    }
}

/// A story card opens the full-screen viewer: give it a beat to be presented
/// (and its cross-dissolve to finish, so the next touch reaches the viewer
/// rather than the page under it). The following assertStoryViewer is the
/// gatekeeper.
@MainActor private func waitForStoryViewer(_ world: YamlWorld) async {
    let deadline = Date().addingTimeInterval(3)
    while presentedStoryViewer(world) == nil, Date() <= deadline {
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    if presentedStoryViewer(world) != nil {
        TouchSynthesizer.drainRunLoop(for: 0.05)
    }
}

/// The centre of the index-th card of a canvas story rail in the slot, laid
/// out from the parsed canvas the way the rail lays it out: cards as tall as
/// the widget, `cardAspectRatio` wide, `cardSpacing` apart and at the start.
/// Measured from the rail's own scroll view, so a canvas card capped and
/// centred in a wide slot is hit where it draws; scaled by the rail's height
/// over the widget's. Nil when the slot holds no rail with that many cards.
@MainActor private func canvasRailCardPoint(key: String, index: Int, slotFrame: CGRect, in window: UIWindow) -> CGPoint? {
    guard let config = SDKInstance.shared.inlineController.getCanvasConfig(key),
          config.canvas.width > 0
    else { return nil }
    for child in config.canvas.children {
        guard case .widget(_, let rect, let widget) = child,
              case .story(_, let pages, let ratio, _, let spacing, let showRail, _, _, _) = widget,
              showRail, pages.indices.contains(index), rect.height > 0,
              let rail = railScrollFrame(in: window, within: slotFrame)
        else { continue }
        let scale = rail.height / rect.height
        let width = rect.height * ratio
        return CGPoint(
            x: rail.minX + (spacing + CGFloat(index) * (width + spacing) + width / 2) * scale,
            y: rail.midY)
    }
    return nil
}

/// The window frame of the story rail's horizontal scroll view: the first
/// scroll view lying wholly inside the slot (the host's own scroll view holds
/// the slot, so it is never inside it).
@MainActor private func railScrollFrame(in window: UIWindow, within slotFrame: CGRect) -> CGRect? {
    func walk(_ view: UIView) -> CGRect? {
        if let scroll = view as? UIScrollView, !scroll.isHidden {
            let frame = scroll.convert(scroll.bounds, to: window)
            if !frame.isEmpty, slotFrame.insetBy(dx: -0.5, dy: -0.5).contains(frame) { return frame }
        }
        for subview in view.subviews {
            if let found = walk(subview) { return found }
        }
        return nil
    }
    return walk(window)
}

/// A real tap at the centre of the mounted slot's frame, as a user tapping
/// the middle of its content would (a carousel's shown slide, which fills the
/// slot's middle but need not reach its top-left corner).
@MainActor private func tapSlotCenter(_ world: YamlWorld, _ key: String) async throws {
    _ = try world.sdk
    guard !key.isEmpty, world.mounts.slotMounted(key) else {
        throw YamlTestFailure(
            "no slot \"\(key)\" is mounted",
            expected: "a mountSlot before this step",
            line: world.step.line)
    }
    guard let window = world.window else {
        throw YamlTestFailure(
            "nothing to tap",
            expected: "launchApp before this command",
            line: world.step.line)
    }
    var last: CGRect?
    var steadyReads = 0
    do {
        try await world.waitUntil("slot \"\(key)\" settled on screen", timeout: 8) {
            guard let frame = YamlWorld.find(in: window, where: { YamlWorld.identifier(of: $0) == "slot:\(key)" })?.accessibilityFrame,
                  !frame.isEmpty
            else {
                return false
            }
            steadyReads = frame == last ? steadyReads + 1 : 0
            last = frame
            return steadyReads >= 3
        }
    } catch {
        throw YamlTestFailure(
            "nothing to tap",
            expected: "a settled slot \"\(key)\" on screen",
            actual: "no match after 8s; texts on screen: \(world.visibleTexts)",
            line: world.step.line)
    }
    guard let frame = last else {
        throw YamlTestFailure(
            "nothing to tap",
            expected: "a settled slot \"\(key)\" on screen",
            actual: "no match",
            line: world.step.line)
    }
    let frameInWindow = window.convert(frame, from: window.screen.coordinateSpace)
    try TouchSynthesizer.tap(
        at: CGPoint(x: frameInWindow.midX, y: frameInWindow.midY), in: window)
}

/// A real drag across the middle of the mounted slot's frame, as a user
/// swiping its content would: centred (harness geometry, mid ± distance/2,
/// both ends on-screen) and 240 pt like the harness's proven flick, so the
/// page turns promptly. A fling, not a slow drag: the carousel turns the
/// page on velocity, and an off-screen end starves it.
@MainActor private func swipeSlot(_ world: YamlWorld, _ args: [String: Any]) async throws {
    _ = try world.sdk
    let key = args["key"] as? String ?? ""
    guard !key.isEmpty, world.mounts.slotMounted(key) else {
        throw YamlTestFailure(
            "no slot \"\(key)\" is mounted",
            expected: "a mountSlot before this step",
            line: world.step.line)
    }
    guard let window = world.window else {
        throw YamlTestFailure(
            "nothing to swipe",
            expected: "launchApp before this command",
            line: world.step.line)
    }
    guard let direction = args["direction"] as? String,
          ["up", "down", "left", "right"].contains(direction) else {
        throw YamlTestFailure(
            "bad swipe direction",
            expected: "up, down, left or right",
            actual: "\(args["direction"] ?? "none")",
            line: world.step.line)
    }
    // The harness's flick (dx=240): fast enough to turn the page, slow
    // enough to settle inside the YAML waitForAnimation drain. A 300 pt
    // fling at 0.2 s releases at ~1500 pt/s and its deceleration + snap
    // outlasts swipeSlot's settle plus the 1.0 s drain, so Step Viewed
    // lands after assertEvents' flush.
    let distance = (args["distance"] as? NSNumber)?.doubleValue ?? 240
    let translation: CGVector = switch direction {
    case "down": CGVector(dx: 0, dy: distance)
    case "up": CGVector(dx: 0, dy: -distance)
    case "left": CGVector(dx: -distance, dy: 0)
    default: CGVector(dx: distance, dy: 0)
    }
    var last: CGRect?
    var steadyReads = 0
    do {
        try await world.waitUntil("slot \"\(key)\" settled on screen", timeout: 8) {
            guard let frame = YamlWorld.find(in: window, where: { YamlWorld.identifier(of: $0) == "slot:\(key)" })?.accessibilityFrame,
                  !frame.isEmpty
            else {
                return false
            }
            steadyReads = frame == last ? steadyReads + 1 : 0
            last = frame
            return steadyReads >= 3
        }
    } catch {
        throw YamlTestFailure(
            "nothing to swipe",
            expected: "a settled slot \"\(key)\" on screen",
            actual: "no match after 8s; texts on screen: \(world.visibleTexts)",
            line: world.step.line)
    }
    guard let frame = last else {
        throw YamlTestFailure(
            "nothing to swipe",
            expected: "a settled slot \"\(key)\" on screen",
            actual: "no match",
            line: world.step.line)
    }
    let frameInWindow = window.convert(frame, from: window.screen.coordinateSpace)
    // Centred on the slot's middle, like the harness's swipeCarousel
    // (centre ± dx/2): both start and end stay on-screen, so the fling
    // keeps the velocity that turns the page.
    let start = switch direction {
    case "down": CGPoint(x: frameInWindow.midX, y: frameInWindow.midY - distance / 2)
    case "up": CGPoint(x: frameInWindow.midX, y: frameInWindow.midY + distance / 2)
    case "left": CGPoint(x: frameInWindow.midX + distance / 2, y: frameInWindow.midY)
    default: CGPoint(x: frameInWindow.midX - distance / 2, y: frameInWindow.midY)
    }
    try TouchSynthesizer.drag(
        from: start,
        by: translation, in: window, duration: 0.2)
    ComponentTestHost.drainRunLoop(for: 0.35)
    // A fling can still be decelerating here, and the story rail reads card
    // visibility only once its scroll has rested 100 ms: wait for both, as a
    // finger lifted on a device would.
    func scrolling(_ view: UIView) -> Bool {
        if let scroll = view as? UIScrollView, scroll.isDragging || scroll.isDecelerating { return true }
        return view.subviews.contains(where: scrolling)
    }
    try? await world.waitUntil("the swipe to come to rest", timeout: 3) { !scrolling(window) }
    // Awaited, not a run-loop drain: the rail's 100 ms rest timer is a
    // main-actor task, and a drain running inside this main-actor step
    // cannot let it run, so the step could end before the rail re-reads
    // which cards are in view.
    try? await Task.sleep(nanoseconds: 200_000_000)
    await world.settle()
}

/// A finger pressing down near the mounted slot's top-left (40 points in) and
/// resting there for `for`, then lifting: an autoplay carousel holds its
/// advance while the finger rests and resumes after it lifts. The hold burns
/// real time, which is also what the carousel's own timer counts on.
@MainActor private func holdSlot(_ world: YamlWorld, _ args: [String: Any]) async throws {
    _ = try world.sdk
    let key = args["key"] as? String ?? ""
    guard !key.isEmpty, world.mounts.slotMounted(key) else {
        throw YamlTestFailure(
            "no slot \"\(key)\" is mounted",
            expected: "a mountSlot before this step",
            line: world.step.line)
    }
    guard let window = world.window else {
        throw YamlTestFailure(
            "nothing to hold",
            expected: "launchApp before this command",
            line: world.step.line)
    }
    var last: CGRect?
    var steadyReads = 0
    do {
        try await world.waitUntil("slot \"\(key)\" settled on screen", timeout: 8) {
            guard let frame = YamlWorld.find(in: window, where: { YamlWorld.identifier(of: $0) == "slot:\(key)" })?.accessibilityFrame,
                  !frame.isEmpty
            else {
                return false
            }
            steadyReads = frame == last ? steadyReads + 1 : 0
            last = frame
            return steadyReads >= 3
        }
    } catch {
        throw YamlTestFailure(
            "nothing to hold",
            expected: "a settled slot \"\(key)\" on screen",
            actual: "no match after 8s; texts on screen: \(world.visibleTexts)",
            line: world.step.line)
    }
    guard let frame = last else {
        throw YamlTestFailure(
            "nothing to hold",
            expected: "a settled slot \"\(key)\" on screen",
            actual: "no match",
            line: world.step.line)
    }
    let frameInWindow = window.convert(frame, from: window.screen.coordinateSpace)
    let seconds = Double((args["for"] as? YamlDuration)?.milliseconds ?? 0) / 1000.0
    try TouchSynthesizer.press(
        at: CGPoint(x: frameInWindow.midX, y: frameInWindow.midY),
        in: window, for: seconds)
    await world.settle()
}

/// Runs `commands` `times` times, each step as at the top level.
@MainActor private func repeatSteps(_ world: YamlWorld, _ args: [String: Any]) async throws {
    let times = args["times"] as? Int ?? 0
    let outer = world.step!
    let steps: [YamlStep] = try (args["commands"] as? [Any] ?? []).map { command in
        if let name = command as? String {
            return YamlStep(name: name, rawArg: nil, line: outer.line, written: name)
        }
        if let map = command as? [String: Any], map.count == 1, let (name, arg) = map.first {
            return YamlStep(
                name: name, rawArg: arg is NSNull ? nil : arg, line: outer.line,
                written: "\(name): \(arg)")
        }
        throw YamlTestFailure(
            "repeat: malformed command",
            expected: "a bare name or a one-key map",
            actual: "\(command)",
            line: outer.line)
    }
    let contract = try YamlDiscovery.contract()
    defer { world.step = outer }
    for round in 1...max(times, 1) where times > 0 {
        for step in steps {
            world.step = step
            do {
                let bound = try contract.bind(step)
                guard let handler = yamlAllHandlers[step.name] else {
                    throw YamlTestFailure("no handler registered for \"\(step.name)\"", line: outer.line)
                }
                try await handler(world, bound)
                await world.settle()
            } catch let failure as YamlTestFailure {
                throw YamlTestFailure(
                    "repeat round \(round), \(step.name): \(failure.message)",
                    expected: failure.expected, actual: failure.actual, line: outer.line)
            }
        }
    }
}

/// Tears down and remounts `DigiaHost` in the active window against the live SDK instance.
@MainActor private func remountHost(_ world: YamlWorld, _ args: [String: Any]) async throws {
    _ = try world.sdk
    guard let window = world.window else {
        throw YamlTestFailure(
            "recreateHost: no host window",
            expected: "launchApp before recreateHost",
            line: world.step.line)
    }
    let host = UIHostingController(
        rootView: DigiaHost { YamlHostHome(mounts: world.mounts) }
            .environment(\.canvasLottieRuntime, CanvasLottieRuntime(playbackMode: .frozen(progress: 0.5)))
            .transaction { $0.animation = nil; $0.disablesAnimations = true })
    window.rootViewController = host
    window.layoutIfNeeded()
    world.hostMounted = true
    await world.settle()
}

/// The plain host screen with or without a `DigiaHost` over it, over the same mounted slots and anchors.
@MainActor private func plainHostRoot(_ world: YamlWorld, withDigiaHost: Bool) -> UIViewController {
    let mounts = world.mounts
    let content = withDigiaHost ? AnyView(DigiaHost { YamlHostHome(mounts: mounts) }) : AnyView(YamlHostHome(mounts: mounts))
    return UIHostingController(
        rootView: content
            .environment(\.canvasLottieRuntime, CanvasLottieRuntime(playbackMode: .frozen(progress: 0.5)))
            .transaction { $0.animation = nil; $0.disablesAnimations = true })
}

@MainActor private func plainHostWindow(_ world: YamlWorld, _ command: String) throws -> UIWindow {
    _ = try world.sdk
    guard let window = world.window, !world.onPhone, !world.onTablet else {
        throw YamlTestFailure(
            "\(command): no plain host screen",
            expected: "launchApp with the plain host (or host: none) before \(command)",
            line: world.step.line)
    }
    return window
}

/// Mounts the `DigiaHost` late, over the same plain host screen (an app launched with `host: none`, or after `unmountHost`).
@MainActor private func mountHost(_ world: YamlWorld, _ args: [String: Any]) async throws {
    let window = try plainHostWindow(world, "mountHost")
    guard !world.hostMounted else {
        throw YamlTestFailure("mountHost: a host is already mounted", expected: "host: none or unmountHost before mountHost", line: world.step.line)
    }
    if let screen = yamlViewHostScreen(world) {
        screen.mountHost()
    } else {
        window.rootViewController = plainHostRoot(world, withDigiaHost: true)
    }
    window.layoutIfNeeded()
    world.hostMounted = true
    // The stand-in host the SDK reset registered may still be there (`host: none`): wait for the real one.
    try await world.waitUntil("the host to mount", timeout: 5) {
        HostRegistry.shared.activeId.map { $0 != SDKInstance.testHostId } ?? false
    }
    await world.settle()
}

/// Takes the plain host's `DigiaHost` down, keeping the app screen, as a host app that replaced its root with a screen that has none.
@MainActor private func unmountHost(_ world: YamlWorld, _ args: [String: Any]) async throws {
    let window = try plainHostWindow(world, "unmountHost")
    guard world.hostMounted else {
        throw YamlTestFailure("unmountHost: no plain host is mounted", expected: "a DigiaHost over the plain host screen", line: world.step.line)
    }
    if let screen = yamlViewHostScreen(world) {
        screen.unmountHost()
    } else {
        window.rootViewController = plainHostRoot(world, withDigiaHost: false)
    }
    window.layoutIfNeeded()
    world.hostMounted = false
    // The test reset registered a stand-in host (`SDKInstance.testHostId`); the SDK must see none at all.
    SDKInstance.shared.onHostUnmounted(SDKInstance.testHostId)
    try await world.waitUntil("the host to leave", timeout: 5) { HostRegistry.shared.isEmpty }
    await world.settle()
}

@MainActor private func launchGame(_ world: YamlWorld, _ args: [String: Any]) async throws {
    _ = try world.sdk
    let phase = (args["phase"] as? String) ?? "open"
    guard phase == "open" || phase == "opening" else {
        throw YamlTestFailure(
            "launchGame: unknown phase \"\(phase)\"",
            expected: "open or opening",
            actual: phase,
            line: world.step.line)
    }
    world.yamlGameLaunched = true
    if phase == "opening" {
        SDKInstance.shared.controller.setGameLoading(true)
    } else {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("digia-yaml-game", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let entry = dir.appendingPathComponent("index.html")
        if !FileManager.default.fileExists(atPath: entry.path) {
            try? "<!doctype html><html><body>Game</body></html>".write(to: entry, atomically: true, encoding: .utf8)
        }
        let payload = CEPTriggerPayload(cepCampaignId: "yaml-game", campaignKey: "yaml_test_game", cepMetadata: [:])
        let request = GameOpenRequest(
            campaignKey: "yaml_test_game",
            campaignId: "yaml_test_game_uid",
            skinId: "yaml_skin",
            skinVersion: 1,
            chanceId: "yaml_chance",
            testInvocationId: nil,
            projectId: "local-mock",
            userId: "yaml-user",
            entryFile: entry,
            bundleRoot: dir,
            payload: payload,
            entry: "direct")
        guard let presentation = GamePresentation(request: request) else {
            throw YamlTestFailure("launchGame failed to create GamePresentation", line: world.step.line)
        }
        // Claim the non-root GameLayerOwner layer so NudgeOverlayView's root .fullScreenCover
        // neither demands a live WKWebView preload nor collides with an already-presented
        // StoryLayerHostingController, while setting real `controller.activeGame` (`phase: open`).
        world.yamlGameLayerToken = GameLayerOwner.claim(existingGame: nil)
        SDKInstance.shared.controller.showGame(presentation)
    }
    // Let Combine observers & 0.2s hostCoverPoll run naturally.
    try? await Task.sleep(nanoseconds: 300_000_000)
    await world.settle()
}

@MainActor private func closeGame(_ world: YamlWorld, _ args: [String: Any]) async throws {
    _ = try world.sdk
    guard world.yamlGameLaunched else {
        throw YamlTestFailure(
            "no game to close",
            expected: "launchGame before closeGame",
            line: world.step.line)
    }
    world.yamlGameLaunched = false
    GamePresenter.dismiss(reason: "user")
    SDKInstance.shared.controller.setGameLoading(false)
    SDKInstance.shared.controller.dismissGame()
    if let token = world.yamlGameLayerToken {
        GameLayerOwner.release(token)
        world.yamlGameLayerToken = nil
    }
    try? await Task.sleep(nanoseconds: 300_000_000)
    await world.settle()
}

/// Presents a served campaign directly through `SDKInstance.shared.controller`,
/// bypassing `SurfaceRule`'s `floater_expanded` mutex (e.g. an action presenting
/// a nudge while an expanded PiP is up).
@MainActor private func presentCampaignIgnoringMutex(_ world: YamlWorld, _ args: [String: Any]) async throws {
    _ = try world.sdk
    let key = args["campaignKey"] as? String ?? ""
    guard let raw = world.campaigns.first(where: { ($0["campaignKey"] as? String) == key }) else {
        throw YamlTestFailure(
            "campaign \"\(key)\" not found in served campaigns",
            expected: "mockApi getCampaigns containing \"\(key)\"",
            line: world.step.line)
    }
    guard let model = try CampaignModel.fromJson(raw, devicePlatform: "ios") else {
        throw YamlTestFailure("campaign \"\(key)\" failed to parse", line: world.step.line)
    }
    let payload = CEPTriggerPayload(cepCampaignId: "direct-\(key)", campaignKey: key, cepMetadata: [:])
    if let nudgeConfig = model.nudgeConfig {
        SDKInstance.shared.controller.showNudge(
            DigiaNudgePresentation(config: nudgeConfig, payload: payload, variables: nil))
        try? await Task.sleep(nanoseconds: 300_000_000)
        await world.settle()
        return
    }
    throw YamlTestFailure(
        "presentCampaignIgnoringMutex: unsupported campaign type for \"\(key)\"",
        expected: "a nudge campaign",
        actual: model.campaignType,
        line: world.step.line)
}
