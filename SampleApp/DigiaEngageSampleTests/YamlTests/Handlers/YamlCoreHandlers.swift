import SnapshotTesting
import SwiftUI
import UIKit
import Foundation
@testable import DigiaEngage

/// Boots the SDK and fires the CEP. Mirrors `handlers/core.dart`.
let yamlCoreHandlers: [String: YamlHandler] = [
    "launchApp": launchApp,
    "triggerCep": triggerCep,
    "triggerCeps": triggerCeps,
    "triggerAndCancel": triggerAndCancel,
    "liveTest": liveTest,
    "cancelCep": cancelCep,
    "retryInitialize": retryInitialize,
    "seedStorage": seedStorage,
    "registerCep": registerCep,
]

/// A second fake plugin through the public register call while the first is attached, as an app that switches CEP
/// vendor or registers again after login. `assertCep plugin: <id>` reads it.
@MainActor private func registerCep(_ world: YamlWorld, _ args: [String: Any]) async throws {
    _ = try world.sdk
    let id = args["id"] as? String ?? ""
    if let faults = args["cepFaults"] as? [Any], !faults.isEmpty {
        throw YamlTestFailure(
            "unsupported on ios: registerCep cepFaults: DigiaCEPPlugin callbacks are non-throwing Swift methods",
            line: world.step.line)
    }
    guard id != "first", world.extraCeps[id] == nil else {
        throw YamlTestFailure(
            "registerCep: a plugin \"\(id)\" is already registered", expected: "a new id", line: world.step.line)
    }
    let plugin = YamlRecordingCep(id: id)
    plugin.clockMs = world.cep.clockMs
    world.extraCeps[id] = plugin
    Digia.register(plugin)
    try await world.waitUntil("the plugin \"\(id)\" is attached", timeout: 5) { plugin.host != nil }
}

/// Boots the SDK serving what `mockApi: getCampaigns` set, under a plain
/// host screen. A second launch without `clearState` is a relaunch over the
/// same storage.
@MainActor private func launchApp(_ world: YamlWorld, _ args: [String: Any]) async throws {
    let host = args["host"] as? String ?? "plain"
    let sidewaysPhone = host == "phoneLandscape" && world.isSplashTest
    if host != "plain" && host != "phone" && host != "tablet" && host != "none" && host != "auto" && !sidewaysPhone {
        throw YamlTestFailure(
            "unknown host \"\(host)\"",
            expected: "plain, phone, tablet, none (no DigiaHost: nothing draws the SDK) or auto (Digia.attach(to:))",
            line: world.step.line)
    }
    let device = args["device"] as? [String: Any]
    let known: Set<String> = ["platform", "osVersion", "appVersion", "locale"]
    for key in device?.keys.sorted() ?? [] where !known.contains(key) {
        throw YamlTestFailure(
            "launchApp device: unknown key \"\(key)\"",
            expected: known.sorted().joined(separator: ", "),
            line: world.step.line)
    }
    let networkMode = args["network"] as? String ?? "fake"
    if networkMode != "fake" && networkMode != "real" {
        throw YamlTestFailure(
            "unknown network \"\(networkMode)\"",
            expected: "fake or real",
            line: world.step.line)
    }
    if let faults = args["cepFaults"] as? [Any], !faults.isEmpty {
        // A Swift plugin's callbacks are non-throwing (`DigiaCEPPlugin`): no plugin can throw into the SDK.
        throw YamlTestFailure(
            "unsupported on ios: launchApp cepFaults: DigiaCEPPlugin callbacks are non-throwing Swift methods, so a "
                + "plugin cannot throw from them",
            line: world.step.line)
    }
    // Per launch: a release build only when the test asks (the SDK reads the build type in `initialize`).
    DigiaDebugDetection.isDebugBuildOverrideForTesting = args["release"] as? Bool == true ? false : nil
    let config = args["config"] as? [String: Any]
    let analytics = try analyticsOverride(world, config)
    // Per launch: plugins `registerCep` added and what `setActionHandler` swapped in.
    world.extraCeps = [:]
    world.hostLinks = [:]
    // Splash tests only: the arguments that change this launch's splash.
    try noteSplashLaunchArgs(world, args)
    try await world.bootForTest(
        clearState: args["clearState"] as? Bool ?? false,
        mountPhone: host == "phone" || sidewaysPhone,
        mountTablet: host == "tablet",
        // auto: the app's screen draws no DigiaHost; Digia.attach(to:) adds the SDK's own.
        mountHost: host != "none" && host != "auto",
        background: args["background"] as? Bool ?? false,
        waitForReady: args["waitForReady"] as? Bool ?? true,
        device: device,
        withCep: args["cep"] as? Bool ?? true,
        wrapper: args["wrapper"] as? String,
        realNetwork: networkMode == "real",
        analytics: analytics,
        fontFamily: config?["fontFamily"] as? String,
        attachHost: host == "auto")
}

/// `launchApp config`: the DigiaConfig keys a test may override (`analytics: { enabled, maxBatchSize,
/// queueMaxEvents }`, and `fontFamily`, read by `launchApp`), over today's defaults; nil (today's analytics) when absent.
@MainActor private func analyticsOverride(_ world: YamlWorld, _ config: [String: Any]?) throws -> AnalyticsConfig? {
    guard let config else { return nil }
    for key in config.keys where key != "analytics" && key != "fontFamily" {
        throw YamlTestFailure(
            "launchApp config: unknown key \"\(key)\"", expected: "analytics, fontFamily", line: world.step.line)
    }
    guard let analytics = config["analytics"] as? [String: Any] else { return nil }
    let known: Set<String> = ["enabled", "maxBatchSize", "queueMaxEvents"]
    for key in analytics.keys.sorted() where !known.contains(key) {
        throw YamlTestFailure(
            "launchApp config.analytics: unknown key \"\(key)\"",
            expected: known.sorted().joined(separator: ", "),
            line: world.step.line)
    }
    let defaults = AnalyticsConfig()
    return AnalyticsConfig(
        enabled: analytics["enabled"] as? Bool ?? defaults.enabled,
        maxBatchSize: analytics["maxBatchSize"] as? Int ?? defaults.maxBatchSize,
        queueMaxEvents: analytics["queueMaxEvents"] as? Int ?? defaults.queueMaxEvents)
}

/// The host calls initialize again in the same process, as after a failed
/// fetch, and waits until the new fetch settles (or is held by a hang).
@MainActor private func retryInitialize(_ world: YamlWorld, _ args: [String: Any]) async throws {
    let sdk = try world.sdk
    let before = world.network.logSnapshot(from: 0).filter { $0.endpoint == "getCampaigns" }.count
    var finished = false
    Task { @MainActor in
        try? await Digia.initialize(DigiaConfig(
            apiKey: "test-api-key", fontFamily: GoldenFonts.family))
        finished = true
    }
    // A held fetch never finishes here: the test goes on once it is out.
    try await world.waitUntil("initialize to return", timeout: 10) {
        if world.network.isHolding("getCampaigns"),
           world.network.logSnapshot(from: 0).filter({ $0.endpoint == "getCampaigns" }).count > before
        {
            return true
        }
        return finished && sdk.sdkState != .initializing
    }
}

/// Before `launchApp`: a value a previous run left in storage.
@MainActor private func seedStorage(_ world: YamlWorld, _ args: [String: Any]) async throws {
    let key = args["key"] as? String ?? ""
    if key == "raw" {
        // An exact string at a logical key, mapped to this stack's own storage key (`applySeedsKeepingQueued`).
        guard let value = args["value"] as? [String: Any], let name = value["name"] as? String,
              let text = value["text"] as? String
        else {
            throw YamlTestFailure(
                "seedStorage raw: needs a { name, text } value", expected: "value: { name: sdk_config, text: nope }",
                line: world.step.line)
        }
        guard rawStorageKey(name) != nil else {
            throw YamlTestFailure(
                "seedStorage raw: unknown name \"\(name)\"",
                expected: "frequency.<campaignKey>, user_context.attributes or sdk_config",
                line: world.step.line)
        }
        world.seeds["raw:\(name)"] = text
        return
    }
    if key == "legacy_install" {
        guard let value = args["value"] as? [String: Any] else {
            throw YamlTestFailure(
                "seedStorage legacy_install: needs a map", expected: "value: { device_id: OLD-DEVICE }",
                line: world.step.line)
        }
        let known: Set<String> = [
            "device_id", "user_id", "analytics_queue", "frequency", "debug_bubble_visible", "live_test",
        ]
        for field in value.keys.sorted() where !known.contains(field) {
            throw YamlTestFailure(
                "seedStorage legacy_install: unknown field \"\(field)\"",
                expected: known.sorted().joined(separator: ", "), line: world.step.line)
        }
        world.seeds[key] = value
        world.restartsStorage = true
        return
    }
    if key == "analytics_database" {
        let value = args["value"] as? String ?? ""
        guard value == "corrupt" || value == "unavailable" else {
            throw YamlTestFailure(
                "seedStorage analytics_database: unknown value \"\(value)\"", expected: "corrupt or unavailable",
                line: world.step.line)
        }
        world.seeds[key] = value
        world.restartsStorage = true
        return
    }
    guard key == "app_opens" || key == "device_id" else {
        throw YamlTestFailure(
            "seedStorage: unknown key \"\(key)\"",
            expected: "app_opens, device_id, legacy_install, analytics_database, raw",
            line: world.step.line)
    }
    world.seeds[key] = args["value"] ?? NSNull()
}

/// The UserDefaults key (in the SDK's suite) a `seedStorage raw` logical name is stored under on iOS, or nil.
func rawStorageKey(_ name: String) -> String? {
    if name.hasPrefix("frequency."), name.count > "frequency.".count { return name }  // FrequencyManager, scoped "frequency"
    switch name {
    case "user_context.attributes": return "user.attributes"  // UserContextManager, scoped "user"
    case "sdk_config": return "sdk_config.test-api-key"  // SdkConfigStore, scoped "sdk_config", keyed by the API key
    default: return nil
    }
}

/// A reels campaign with a floating entry is a floater too: its window reads the device box from the app's window, which on a
/// larger simulator is not the 390 pt test window (its close lands outside the window and misses the touch). `YamlWorld.mount`
/// pins the geometry for pip and floaterStory campaigns only, so pin it here, the same way, before the entry is shown. A test
/// that also serves a nudge keeps the geometry it was written against (r06 taps through a nudge's backdrop at the floater's
/// unpinned place).
@MainActor private func pinFloatingReelsGeometry(_ world: YamlWorld, campaignKey: String?) {
    guard activeFloaterWindowGeometryOverride == nil, let window = world.window, let campaignKey else { return }
    func template(_ campaign: [String: Any]) -> String? { (campaign["templateConfig"] as? [String: Any])?["templateType"] as? String }
    let floatingReels = world.campaigns.contains { campaign in
        guard campaign["campaignKey"] as? String == campaignKey, template(campaign) == "reels" else { return false }
        return ((campaign["templateConfig"] as? [String: Any])?["entry"] as? [String: Any])?["kind"] as? String == "floating"
    }
    guard floatingReels, !world.campaigns.contains(where: { template($0) == "nudge" }) else { return }
    let insets = world.onTablet ? UIEdgeInsets(top: 24, left: 0, bottom: 20, right: 0) : ViewImageConfig.engageGolden.safeArea
    activeFloaterWindowGeometryOverride = (
        window.bounds, EdgeInsets(top: insets.top, leading: insets.left, bottom: insets.bottom, trailing: insets.right))
}

/// What a CEP does when its campaign fires.
@MainActor private func triggerCep(_ world: YamlWorld, _ args: [String: Any]) async throws {
    pinFloatingReelsGeometry(world, campaignKey: args["campaignKey"] as? String)
    try fireTrigger(world, args)
    if SDKInstance.shared.floaterOrchestrator.awaitingMedia {
        let deadline = Date().addingTimeInterval(0.3)
        while SDKInstance.shared.floaterOrchestrator.awaitingMedia && Date() < deadline {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }
}

/// Triggers the campaign and immediately cancels it before it displays, with
/// no settle between, as a CEP cancel landing while the window is still
/// loading its media does. The delivery drops as cancelled.
@MainActor private func triggerAndCancel(_ world: YamlWorld, _ args: [String: Any]) async throws {
    try fireTrigger(world, args)
    let key = args["campaignKey"] as? String ?? ""
    guard let delivery = world.cep.deliveries.last(where: { $0.trigger.campaignKey == key }) else {
        throw YamlTestFailure(
            "nothing delivered for \"\(key)\"",
            expected: "a triggerCep for \"\(key)\" before this step",
            line: world.step.line)
    }
    delivery.presentation.cancel()
}

/// Delivers several CEP triggers in one step, with no settle between them:
/// the later ones route while the earlier ones have not displayed yet, as a
/// CEP firing a burst. Queued when the SDK is not ready yet, like triggerCep.
@MainActor private func triggerCeps(_ world: YamlWorld, _ args: [String: Any]) async throws {
    guard let raw = args["triggers"] as? [Any], !raw.isEmpty else {
        throw YamlTestFailure(
            "triggerCeps: needs a non-empty triggers list",
            expected: "triggers: [{campaignKey: a}, {campaignKey: b}]",
            line: world.step.line)
    }
    for item in raw {
        guard let trigger = item as? [String: Any] else {
            throw YamlTestFailure(
                "triggerCeps: each trigger is a triggerCep map",
                expected: "{campaignKey: a}",
                line: world.step.line)
        }
        try fireTrigger(world, trigger)
    }
}

@MainActor func fireTrigger(_ world: YamlWorld, _ args: [String: Any]) throws {
    let key = args["campaignKey"] as? String ?? ""
    let cepId: String = {
        if let id = args["cepCampaignId"] as? String { return id }
        return "cep-\(key)"
    }()
    func strings(_ value: Any?) -> [String: String] {
        guard let map = value as? [String: Any] else { return [:] }
        return Dictionary(uniqueKeysWithValues: map.map { ($0.key, "\($0.value)") })
    }
    let variables: [String: String]? = {
        if let direct = args["variables"] as? [String: String] {
            return direct.isEmpty ? nil : direct
        }
        let mapped = strings(args["variables"])
        return mapped.isEmpty ? nil : mapped
    }()
    world.cep.fire(CEPTriggerPayload(
        cepCampaignId: cepId,
        campaignKey: key,
        cepMetadata: strings(args["cepMetadata"]),
        variables: variables))
}

/// The dashboard's "Test on device": routes a `campaign_test` payload through
/// the live-test entry, as the live stream would. The campaign renders
/// directly from `fixture`, never from the bundle.
@MainActor private func liveTest(_ world: YamlWorld, _ args: [String: Any]) async throws {
    let noCampaign = (args["noCampaign"] as? Bool) ?? false
    let unparsable = (args["unparsable"] as? Bool) ?? false
    if noCampaign && unparsable {
        throw YamlTestFailure(
            "liveTest: noCampaign and unparsable exclude each other",
            line: world.step.line)
    }
    var campaign: [String: Any]?
    if !noCampaign {
        guard let fixture = args["fixture"] else {
            throw YamlTestFailure(
                "liveTest: needs a fixture, or noCampaign: true",
                expected: "a .json path or inline campaign JSON",
                line: world.step.line)
        }
        guard var loaded = try world.json(fixture) as? [String: Any] else {
            throw YamlTestFailure(
                "liveTest: fixture is not one campaign object",
                expected: "a JSON object in \(fixture)",
                line: world.step.line)
        }
        if unparsable { loaded["templateConfig"] = "not-an-object" }
        campaign = loaded
    }
    let variables: [String: Any] = {
        guard let raw = args["variables"] as? [String: Any] else { return [:] }
        return Dictionary(uniqueKeysWithValues: raw.map { ($0.key, $0.value) })
    }()
    let sdk = try world.sdk
    // The reporter only posts once configured, which a held campaign fetch
    // never reaches; the harness configures it the same way.
    sdk.liveTestService.ackReporter.configure(config: DigiaConfig(apiKey: "test-api-key"))
    let invocationId = (args["invocationId"] as? String) ?? "inv-1"
    sdk.handleLiveTestCampaign(LiveTestInvocation(
        testInvocationId: invocationId,
        campaignId: campaign?["campaignKey"] as? String ?? "live-test",
        campaign: campaign,
        variables: variables))
    // ACKs ride Tasks that can land out of order; the invocation is over only
    // when its terminal ACK (anything but `received`) is on the wire — except
    // for a valid survey, whose start delay (150ms+) waits on the fake clock
    // (`advanceTime` in the next step), so waiting for `received` lets the
    // test advance time and display the survey.
    let isSurvey = !noCampaign && !unparsable
        && ((campaign?["templateConfig"] as? [String: Any])?["templateType"] as? String == "survey"
            || (campaign?["type"] as? String)?.lowercased() == "survey")
    let deadline = Date().addingTimeInterval(10)
    while true {
        await world.settle()
        let done = world.network.logSnapshot(from: 0).contains { record in
            guard record.endpoint == "liveTestAck",
                  let body = record.body as? [String: Any],
                  (body["testInvocationId"] as? String) == invocationId
            else { return false }
            let status = body["status"] as? String
            return isSurvey ? (status != nil) : (status != "received")
        }
        if done { return }
        if Date() > deadline {
            throw YamlTestFailure(
                "liveTest: no terminal ACK for \"\(invocationId)\"",
                expected: "a shown or failed ACK on liveTestAck",
                line: world.step.line)
        }
    }
}

/// The CEP ends its in-app for the campaign: cancel the last delivery of the
/// key, as CleverTap CustomTemplateClose or WebEngage native dismiss do.
@MainActor private func cancelCep(_ world: YamlWorld, _ args: [String: Any]) async throws {
    let key = args["campaignKey"] as? String ?? ""
    guard let delivery = world.cep.deliveries.last(where: { $0.trigger.campaignKey == key }) else {
        throw YamlTestFailure(
            "nothing delivered for \"\(key)\"",
            expected: "a triggerCep for \"\(key)\" before this step",
            actual: "none",
            line: world.step.line)
    }
    delivery.presentation.cancel()
}
