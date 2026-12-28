import Foundation
import UIKit
@testable import DigiaEngage

/// Public `Digia` calls, app lifecycle and the clock.
/// Mirrors `handlers/sdk.dart`.
let yamlSdkHandlers: [String: YamlHandler] = [
    "setCurrentScreen": { world, args in
        Digia.setCurrentScreen(name: args["name"] as? String ?? "")
        await Task.yield()
        await world.settle()
    },
    "setUserId": { world, args in
        let userId = args["userId"] as? String ?? ""
        let userHash = args["userHash"] as? String
        whenRunning(world) {
            if let userHash {
                Digia.setUserId(userId, userHash: userHash)
            } else {
                Digia.setUserId(userId)
            }
        }
        guard world.launched else { return }
        // Fire and forget on iOS, awaited on Flutter: wait for the context
        // sync it started, as the awaited call would; a held /userContext
        // leaves it running and the test goes on.
        try await world.waitUntil("setUserId to finish", timeout: 10) {
            !SDKInstance.shared.engine.isAwaitingContext || world.network.isHolding("userContext")
        }
    },
    "clearUserId": { world, _ in whenRunning(world) { Digia.clearUserId() } },
    "burst": burst,
    "setWindowFocus": unsupported("iOS has no window-focus signal separate from the app's active state"),
    "setNetworkOnline": { _, args in
        guard let online = args["online"] as? Bool else { return }
        PathNetworkMonitor.setSimulatedOnlineForTesting(online)
    },
    "setUserAttributes": { world, args in
        let attributes = args["attributes"] as? [String: Any] ?? [:]
        guard world.launched else {
            // Before initialize the SDK ignores it, as a host app would see.
            world.preLaunch.append { setUserAttributes(attributes) }
            return
        }
        // The awaitable public call, so the sync it starts has answered; a
        // held /userContext leaves it running and the test goes on.
        try await world.untilDoneOrHeld("setUserAttributes", endpoint: "userContext") {
            await Digia.setUserAttributes(attributes)
        }
    },
    "trackEvent": { world, args in
        let name = args["name"] as? String ?? ""
        let properties = args["properties"] as? [String: Any] ?? [:]
        whenRunning(world) { Digia.trackEvent(name: name, properties: properties) }
    },
    "setCampaignsSuppressed": { world, args in
        let suppressed = args["suppressed"] as? Bool ?? false
        whenRunning(world) { Digia.setCampaignsSuppressed(suppressed) }
    },
    "clearInlineContent": { _, args in
        Digia.clearInlineContent((args["keys"] as? [Any] ?? []).map { "\($0)" })
    },
    "clearAllInlineContent": { _, _ in Digia.clearAllInlineContent() },
    "setThemeMode": { world, args in
        Digia.setThemeMode(try themeMode(world, args["mode"] as? String ?? ""))
    },
    // The OS dark-mode switch: the host window's interface style, which the SDK reads off the key window. Each launch
    // mounts a new window, so the next launchApp starts from the system style again.
    "setSystemAppearance": { world, args in
        let mode = args["mode"] as? String ?? ""
        guard mode == "light" || mode == "dark" else {
            throw YamlTestFailure("setSystemAppearance: unknown mode \"\(mode)\"", expected: "light or dark",
                                  line: world.step.line)
        }
        guard let window = world.window else {
            throw YamlTestFailure("setSystemAppearance: no host window", expected: "a launchApp first",
                                  line: world.step.line)
        }
        window.overrideUserInterfaceStyle = mode == "dark" ? .dark : .light
    },
    // iOS has no public `Digia.flushAnalytics`; this is what one would call.
    "flushAnalytics": { world, _ in
        whenRunning(world) { SDKInstance.shared.services?.flushAnalytics() }
    },
    "stopApp": { world, _ in world.stop() },
    "background": { world, _ in
        world.inBackground = true
        // Real iOS posts willResignActive before didEnterBackground; the
        // story rail pauses on the former (like the harness's resignActive),
        // sessions on the latter. Post both, in order.
        NotificationCenter.default.post(
            name: UIApplication.willResignActiveNotification, object: nil)
        NotificationCenter.default.post(
            name: UIApplication.didEnterBackgroundNotification, object: nil)
    },
    "foreground": { world, _ in
        world.inBackground = false
        // Real iOS posts both when coming back; the story views and video
        // playback resume on didBecomeActive (a willEnterForeground alone
        // leaves strip videos paused, so the rotation would never restart).
        NotificationCenter.default.post(
            name: UIApplication.willEnterForegroundNotification, object: nil)
        NotificationCenter.default.post(
            name: UIApplication.didBecomeActiveNotification, object: nil)
        // Let the async notification observers kick off any foreground refresh
        // before settle() checks network.inFlightCount.
        try? await Task.sleep(nanoseconds: 20_000_000)
    },
    "setAppLifecycle": { world, args in
        let state = args["state"] as? String ?? ""
        switch state {
        case "inactive":
            world.resignedActive = true
            NotificationCenter.default.post(
                name: UIApplication.willResignActiveNotification, object: nil)
            try? await Task.sleep(nanoseconds: 20_000_000)
        case "background":
            world.inBackground = true
            world.resignedActive = true
            NotificationCenter.default.post(
                name: UIApplication.willResignActiveNotification, object: nil)
            NotificationCenter.default.post(
                name: UIApplication.didEnterBackgroundNotification, object: nil)
            try? await Task.sleep(nanoseconds: 20_000_000)
        case "foregroundInactive":
            world.inBackground = false
            world.resignedActive = true
            // Posts ONLY willEnterForegroundNotification (NOT didBecomeActiveNotification!)
            // so tests can observe foreground-inactive state (R-26B, R-31).
            NotificationCenter.default.post(
                name: UIApplication.willEnterForegroundNotification, object: nil)
            // Force any newly-created splash window to mount its SwiftUI content
            // synchronously (so SplashVideoSurface attaches SplashLifecyclePause immediately)
            // without sleeping across async AVPlayerItem preparation.
            for win in world.splashWindows {
                win.layoutIfNeeded()
            }
            CATransaction.flush()
        case "active":
            world.inBackground = false
            world.resignedActive = false
            NotificationCenter.default.post(
                name: UIApplication.didBecomeActiveNotification, object: nil)
            try? await Task.sleep(nanoseconds: 20_000_000)
        default:
            throw YamlTestFailure(
                "setAppLifecycle: unknown state \"\(state)\"",
                expected: "inactive, background, foregroundInactive or active",
                actual: state,
                line: world.step.line)
        }
    },
    "advanceTime": { world, args in
        let by = (args["by"] as! YamlDuration).milliseconds
        // The wall clock moves first, whole: what the survey stamps while the
        // waits below fire (a question viewed) reads the end of the step, as
        // a frame drawn after the jump would.
        world.time.advance(byMs: by)
        let (nanoseconds, overflow) = UInt64(by).multipliedReportingOverflow(by: 1_000_000)
        await world.clock.advance(byNanoseconds: overflow ? UInt64.max / 2 : nanoseconds)
        // Fires every wait that came due on the moved clock (in the
        // foreground; a backgrounded app fires them on `foreground`).
        if world.launched { SDKInstance.shared.engine.waits.schedule() }
        await world.settle()
    },
    "waitRealTime": { world, args in
        // Real seconds with the main actor free: SDK tasks sleeping on the
        // real clock (the live-test reconnect backoff) wake and run.
        // Held requests count this time against their own read timeout, in
        // small slices so one ends near its limit, as on Android.
        let by = Int64((args["by"] as! YamlDuration).milliseconds)
        // Measured on a monotonic clock: a 10 ms sleep really takes longer,
        // so the step ends at `by` and counts the time that truly passed.
        let start = DispatchTime.now().uptimeNanoseconds
        var waited: Int64 = 0
        while waited < by {
            let slice = min(10, by - waited)
            do {
                try await Task.sleep(nanoseconds: UInt64(slice) * 1_000_000)
            } catch {
                break
            }
            let now = Int64((DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
            world.network.addRealWait(ms: now - waited)
            waited = now
        }
        await world.settle()
    },
    "setTime": { world, args in
        let text = args["time"] as? String ?? ""
        let formatter = ISO8601DateFormatter()
        var date = formatter.date(from: text)
        if date == nil {
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            date = formatter.date(from: text)
        }
        guard let date else {
            throw YamlTestFailure(
                "setTime: not an ISO-8601 time",
                expected: "like 2026-09-30T10:00:00Z",
                actual: text,
                line: world.step.line)
        }
        world.time.setWall(Int64(date.timeIntervalSince1970 * 1000))
    },
    "assertAnonymousId": assertAnonymousId,
]

/// The anonymous ID the SDK reports: empty before initialize, the install's
/// saved ID after, never one made up early. Before any launch the SDK is
/// reset first (with seeded storage applied but kept for the launch), as a
/// fresh process reading the ID before initializing it would.
@MainActor private func assertAnonymousId(_ world: YamlWorld, _ args: [String: Any]) throws {
    guard let want = args["value"] as? String else {
        throw YamlTestFailure(
            "assertAnonymousId: needs a value",
            expected: "value: the expected anonymous ID (\"\" before initialize)",
            line: world.step.line)
    }
    if !world.launched {
        world.applySeedsKeepingQueued()
        SDKInstance.shared.resetForTesting()
    }
    let got = Digia.anonymousId
    if got != want {
        throw YamlTestFailure(
            "anonymous ID",
            expected: want.isEmpty ? "empty (before initialize)" : want,
            actual: got.isEmpty ? "empty" : got,
            line: world.step.line)
    }
}

/// The synchronous public `setUserAttributes`, not its async overload.
/// Mirrors what a host app calling it before `initialize` gets.
private func setUserAttributes(_ attributes: [String: Any]) {
    Digia.setUserAttributes(attributes)
}

/// SDK calls back to back in one tick, with no settling between them: each step makes the public call its own
/// handler makes, without that handler's wait. Settles once after the last, waiting for a context sync it started.
@MainActor private func burst(_ world: YamlWorld, _ args: [String: Any]) async throws {
    _ = try world.sdk
    let allowed: Set<String> = ["setUserId", "clearUserId", "setUserAttributes", "trackEvent", "setCurrentScreen", "triggerCep"]
    guard let contract = world.contract else { throw YamlTestFailure("burst: no contract", line: world.step.line) }
    var calls: [@MainActor () throws -> Void] = []
    for item in args["steps"] as? [Any] ?? [] {
        // A bare `- clearUserId` is one command with no argument.
        let map: [String: Any]
        if let bare = item as? String { map = [bare: NSNull()] } else if let one = item as? [String: Any] { map = one } else { map = [:] }
        guard map.count == 1, let name = map.keys.first else {
            throw YamlTestFailure(
                "burst: each step is one command", expected: "- setUserId: meera", line: world.step.line)
        }
        guard allowed.contains(name) else {
            throw YamlTestFailure(
                "burst: \"\(name)\" is not an SDK call", expected: allowed.sorted().joined(separator: ", "),
                line: world.step.line)
        }
        let value = map[name].flatMap { $0 is NSNull ? nil : $0 }
        let a = try contract.bind(YamlStep(name: name, rawArg: value, line: world.step.line, written: "- \(name)"))
        switch name {
        case "setUserId":
            let userId = a["userId"] as? String ?? ""
            let userHash = a["userHash"] as? String
            calls.append {
                if let userHash { Digia.setUserId(userId, userHash: userHash) } else { Digia.setUserId(userId) }
            }
        case "clearUserId": calls.append { Digia.clearUserId() }
        case "setUserAttributes":
            let attributes = a["attributes"] as? [String: Any] ?? [:]
            calls.append { setUserAttributes(attributes) }
        case "trackEvent":
            let event = a["name"] as? String ?? ""
            let properties = a["properties"] as? [String: Any] ?? [:]
            calls.append { Digia.trackEvent(name: event, properties: properties) }
        case "setCurrentScreen":
            let screen = a["name"] as? String ?? ""
            calls.append { Digia.setCurrentScreen(name: screen) }
        default:
            calls.append { try fireTrigger(world, a) }
        }
    }
    for call in calls { try call() }
    await world.settle()
    try await world.waitUntil("the burst's context sync to finish", timeout: 10) {
        !SDKInstance.shared.engine.isAwaitingContext || world.network.isHolding("userContext")
    }
}

/// Runs [call] now while the app runs; before `launchApp` (or after
/// `stopApp`) there is no process yet, so the next launch makes the call
/// after its reset and before `initialize`, as a host app that calls the SDK
/// before initializing it does.
@MainActor private func whenRunning(_ world: YamlWorld, _ call: @escaping @MainActor () -> Void) {
    if world.launched {
        call()
    } else {
        world.preLaunch.append { call() }
    }
}

@MainActor private func themeMode(_ world: YamlWorld, _ mode: String) throws -> DigiaThemeMode {
    switch mode {
    case "light": return .light
    case "dark": return .dark
    case "system", "auto": return .auto
    default:
        throw YamlTestFailure(
            "setThemeMode: unknown mode",
            expected: "light, dark or system",
            actual: mode,
            line: world.step.line)
    }
}
