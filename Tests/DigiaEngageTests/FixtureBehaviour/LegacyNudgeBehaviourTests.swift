import SwiftUI
import Testing
@testable import DigiaEngage

extension RenderedUITests {
/// Classic (pre-canvas) nudges were removed. An old payload that still carries one (a
/// `templateConfig.layout` column tree, no `layoutMode: canvas`) must be skipped before anything is
/// drawn, never thrown on. Fixture: `legacy_nudge/legacy_nudge_dialog`.
@Suite("Classic nudge (column tree): skipped", .serialized, .tags(.integration, .behaviour, .nudge))
@MainActor
struct LegacyNudgeBehaviourTests {

    private static let dialogKey = "test_legacy_nudge_dialog"
    private static let dialogTitle = "Hi Asha, your reward is ready"

    // Fails if `NudgeConfig.fromJson` stops rejecting a non-canvas nudge: the classic payload
    // would be stored and shown (or crash the renderer) instead of being skipped.
    @Test("a classic nudge payload is skipped at parse and never shows")
    func classicNudgeIsSkipped() async throws {
        let campaign = try legacyFixture("legacy_nudge/legacy_nudge_dialog") { _ in }
        let sdk = try await SdkHarness.legacyStart([campaign])
        defer { sdk.tearDown() }

        let presentation = try sdk.deliver(Self.dialogKey, variables: ["first_name": "Asha"])
        try await sdk.waitUntil("the delivery settled") { presentation.outcome.settledValue != nil }

        #expect(presentation.dropReason == .unknownCampaignKey)
        #expect(sdk.sdk.controller.activeNudge == nil)
        #expect(!sdk.isShowing(Self.dialogTitle))
    }
}
}
