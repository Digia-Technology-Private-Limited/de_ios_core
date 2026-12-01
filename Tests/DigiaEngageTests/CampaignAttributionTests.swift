import Foundation
import Testing
@testable import DigiaEngage

/// The crash-shield attribution contract: which occupants a failure implicates.
///
/// Production lines under test:
/// - `CampaignAttribution.implicated`'s hint short-circuit, dedupe loop,
///   `candidates.count > 1` early return, frame-hint narrowing, and the
///   narrow-or-all fallback.
/// - `ShieldFrames.sdkSymbols` / `symbolName`: module filtering, shield
///   exclusion, the 10-frame cap, and totality on garbage input.
///
/// Break-once validation: each test names its line below; breaking that line
/// makes the test fail, restoring it makes the suite pass again.
@Suite("Campaign attribution")
@MainActor
struct CampaignAttributionTests {
    private func occupant(_ kind: SurfaceKind, _ id: String, key: String? = nil) -> SurfaceOccupant {
        SurfaceOccupant(
            kind: kind,
            campaignKey: key ?? "key-\(id)",
            cepCampaignId: id,
            isLiveTest: false,
            hasDisplayed: true)
    }

    // Production line: the `guard candidates.count > 1 else { return candidates }`
    // early return (with the dedupe loop above it producing the empty set).
    // Break-once: returning `[sentinel]` for the empty case fails this;
    // restoring passes. (Inverting the guard cannot fail this test without
    // changing the return type, so the break synthesises the only other
    // behaviour the line could have: returning something for nothing.)
    @Test("zero occupants implicate nothing")
    func zeroOccupantsImplicateNothing() {
        #expect(CampaignAttribution.implicated(occupants: [], sdkFrames: ["NudgeOrchestrator.show"], source: .surface).isEmpty)
        #expect(CampaignAttribution.implicated(occupants: [], sdkFrames: [], source: .route, campaignHint: "cep-1").isEmpty)
    }

    // Production line: the same early return with one candidate.
    // Break-once: `return []` in the guard fails this (and keeps zero green).
    @Test("one occupant is the answer by itself")
    func oneOccupantIsTheAnswer() {
        let only = occupant(.survey, "cep-1")
        let result = CampaignAttribution.implicated(occupants: [only], sdkFrames: ["Unrelated.frame"], source: .surface)
        #expect(result == [only])
    }

    // Production line: the `seenIds.insert(...).inserted` dedupe loop.
    // Break-once: appending without the insert check returns both copies.
    @Test("occupants are deduped by campaign id")
    func occupantsDedupedByCampaignId() {
        let first = occupant(.nudge, "cep-1")
        let result = CampaignAttribution.implicated(
            occupants: [first, occupant(.nudge, "cep-1")], sdkFrames: [], source: .surface)
        #expect(result == [first])
    }

    // Production line: the `narrowed` filter over `hintsFor`.
    // Break-once: `return candidates` unconditionally keeps both.
    @Test("several occupants narrow by frame hints")
    func severalNarrowByFrameHints() {
        let nudge = occupant(.nudge, "cep-n")
        let survey = occupant(.survey, "cep-s")
        let result = CampaignAttribution.implicated(
            occupants: [nudge, survey],
            sdkFrames: ["$s11DigiaEngage16NudgeOrchestratorC11reportNudgeyyF"],
            source: .surface)
        #expect(result == [nudge])
    }

    // Production line: `return narrowed.isEmpty ? candidates : narrowed`.
    // Break-once: `return narrowed` returns empty here.
    @Test("several occupants with no hint implicate all")
    func severalWithNoHintImplicateAll() {
        let nudge = occupant(.nudge, "cep-n")
        let survey = occupant(.survey, "cep-s")
        let result = CampaignAttribution.implicated(
            occupants: [nudge, survey], sdkFrames: ["SomeHostApp.ViewController.viewDidLoad"], source: .route)
        #expect(result == [nudge, survey])
    }

    // Production line: the `campaignHint` short-circuit at the top.
    // Break-once: removing the branch narrows by frames instead (wrong answer).
    @Test("a campaign hint short-circuits to exactly that campaign")
    func campaignHintShortCircuits() {
        let nudge = occupant(.nudge, "cep-n")
        let survey = occupant(.survey, "cep-s")
        let result = CampaignAttribution.implicated(
            occupants: [nudge, survey],
            sdkFrames: ["$s11DigiaEngage16NudgeOrchestratorC11reportNudgeyyF"],
            source: .surface,
            campaignHint: "cep-s")
        #expect(result == [survey])
    }

    // Production line: the same short-circuit when nothing matches.
    // Break-once: falling through to narrowing implicates both.
    @Test("an unknown campaign hint implicates nothing")
    func unknownCampaignHintImplicatesNothing() {
        let result = CampaignAttribution.implicated(
            occupants: [occupant(.nudge, "cep-n"), occupant(.survey, "cep-s")],
            sdkFrames: [],
            source: .surface,
            campaignHint: "cep-gone")
        #expect(result.isEmpty)
    }

    // Production line: `ShieldFrames.sdkSymbols`'s `!isShieldSymbol` guard —
    // a shield frame must never count as SDK evidence.
    // Break-once: dropping the guard keeps the shield's own frame, and (with
    // no other SDK frame present) attribution sees no evidence either way —
    // so this test pins collection directly: the shield line must be gone.
    @Test("shield frames are not SDK evidence")
    func shieldFramesAreNotEvidence() {
        let lines = [
            "4   DigiaEngage   0x0000000100abcdef $s11DigiaEngage12CrashShieldC13handleFailureyyF + 100",
            "5   DigiaEngage   0x0000000100abcdef $s11DigiaEngage16NudgeOrchestratorC11reportNudgeyyF + 44",
            "6   DigiaEngageTests   0x0000000100abcdef $s16DigiaEngageTests27CampaignAttributionTestsV33shieldFramesAreNotEvidenceyyF + 8",
            "7   UIKitCore   0x00000001a2b3c4d -[UIView layoutSubviews] + 200",
            "garbage without columns",
        ]
        let symbols = ShieldFrames.sdkSymbols(from: lines)
        #expect(symbols.count == 1)
        #expect(symbols.first?.contains("NudgeOrchestrator") == true)
    }

    // Production line: `if out.count >= maxFrames { break }`.
    // Break-once: removing the cap returns all 11.
    @Test("SDK frames are capped at ten")
    func sdkFramesCappedAtTen() {
        let lines = (0..<11).map { i in
            "4   DigiaEngage   0x0000000100abcde\(i) $s11DigiaEngage16NudgeOrchestratorC\(i)yyF + \(i)"
        }
        #expect(ShieldFrames.sdkSymbols(from: lines).count == 10)
    }

    // Production line: the trailing `+ offset` strip in `symbolName`.
    // Break-once: keeping the offset leaks the `+ N` into the symbol.
    @Test("symbols carry no addresses or offsets")
    func symbolsCarryNoAddressesOrOffsets() {
        let symbol = ShieldFrames.symbolName(
            from: "4   DigiaEngage   0x0000000100abcdef $s11DigiaEngage16NudgeOrchestratorC11reportNudgeyyF + 44")
        #expect(symbol == "$s11DigiaEngage16NudgeOrchestratorC11reportNudgeyyF")
    }
}
