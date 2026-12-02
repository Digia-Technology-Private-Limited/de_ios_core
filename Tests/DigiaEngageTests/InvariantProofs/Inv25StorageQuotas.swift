import Foundation
import Testing

@testable import DigiaEngage

// INV-25 — Bridge storage keys, values, and namespaces stay inside quota.
//
// Evidence: Sources/DigiaEngage/api/internal/gamification/GameBridgeStorage.swift:12-23
//   (key 1…64 ASCII letters/digits/_/./-; value 16 KiB; namespace 64 KiB;
//   namespace `digia.game.` + project/skinId/identity), :30-41 (namespaceFor and
//   clearAll), :66-96 (set refunds the delta on overwrite so re-setting the same
//   value is free; storedBytes counts the live namespace; violations answer
//   bad_request with the reason).
//
// Claim: isValidKey admits exactly the documented set; the default budgets are
//   16 KiB per value and 64 KiB per namespace; set/get/remove round-trip; an
//   over-cap value or a namespace over the budget refuses with "storage quota
//   exceeded"; overwriting with the same or a smaller value frees budget;
//   storedBytes counts only this namespace; clearAll removes only digia.game.*
//   keys; namespaces isolate users.
// Proof: 10,000-case key fuzz against the documented predicate + delta/boundary
//   tests on tiny budgets + default-budget boundary pins, all on one shared
//   UserDefaults suite (never per-iteration suites).
// Verdict: PROVEN (machine check below).

@Suite("INV-25 bridge storage quotas and namespaces", .serialized, .tags(.invariant, .unit, .storage))
@MainActor
struct Inv25StorageQuotas {
    // One shared suite for the whole file: per-iteration suites wedge cfprefsd.
    private static var shared: UserDefaults = {
        UserDefaults(suiteName: "digia.invproof.inv25")!
    }()

    private func clean(_ defaults: UserDefaults = shared) {
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("digia.game.") {
            defaults.removeObject(forKey: key)
        }
    }

    private func modelValidKey(_ s: String) -> Bool {
        guard (1...64).contains(s.utf8.count) else { return false }
        return s.unicodeScalars.allSatisfy { c in
            (c >= "A" && c <= "Z") || (c >= "a" && c <= "z") || (c >= "0" && c <= "9")
                || c == "_" || c == "." || c == "-"
        }
    }

    @Test("default budgets and namespace shape")
    func budgetsAndNamespace() {
        #expect(GameBridgeStorage.keyMaxLength == 64)
        #expect(GameBridgeStorage.valueMaxBytes == 16 * 1024)
        #expect(GameBridgeStorage.namespaceMaxBytes == 64 * 1024)
        #expect(GameBridgeStorage.keyPrefix == "digia.game.")
        #expect(GameBridgeStorage.namespaceFor(projectId: "p", skinId: "w", identity: "u") == "p/w/u")
    }

    @Test("10k keys match the documented predicate")
    func fuzzKeys() {
        var rng = InvProofRng(seed: 0x2511)
        let alphabet = ["a", "Z", "0", "_", ".", "-", "/", " ", "é", "\t", "\n", "k", "KEY"]
        var violations: [String] = []
        for i in 0..<10_000 {
            let n = rng.bound(70)
            let key = (0..<n).map { _ in rng.pick(alphabet) }.joined()
            if GameBridgeStorage.isValidKey(key) != modelValidKey(key) {
                if violations.count < 5 { violations.append("i=\(i) key=\(key.debugDescription)") }
            }
        }
        #expect(violations.isEmpty, "INV-25 COUNTEREXAMPLE: \(violations)")
    }

    @Test("set/get/remove round-trip; invalid keys refuse without storing")
    func roundTrip() {
        defer { clean() }
        let storage = GameBridgeStorage(defaults: Self.shared, namespace: "rt/proj/u")
        #expect(storage.set("hi.score", value: "42") == nil)
        #expect(storage.get("hi.score") == "42")
        #expect(storage.storedBytes() == 2)
        #expect(storage.set("hi.score", value: "100") == nil)
        #expect(storage.get("hi.score") == "100")
        #expect(storage.storedBytes() == 3)
        storage.remove("hi.score")
        #expect(storage.get("hi.score") == nil)
        #expect(storage.storedBytes() == 0)
        #expect(storage.set("a/b", value: "v") == "invalid key")
        #expect(storage.set("", value: "v") == "invalid key")
        #expect(storage.get("a/b") == nil)
    }

    @Test("quotas refuse with the reason; overwrites refund the delta")
    func quotasAndDelta() {
        defer { clean() }
        let storage = GameBridgeStorage(
            defaults: Self.shared, namespace: "q/proj/u",
            valueMaxBytes: 16, namespaceMaxBytes: 20)
        #expect(storage.set("a", value: String(repeating: "x", count: 10)) == nil)
        #expect(storage.set("b", value: String(repeating: "y", count: 10)) == nil)
        #expect(storage.storedBytes() == 20)
        #expect(storage.set("c", value: "z") == "storage quota exceeded")
        #expect(storage.set("big", value: String(repeating: "x", count: 17)) == "storage quota exceeded")
        // Re-setting the same value is free; shrinking frees budget.
        #expect(storage.set("a", value: String(repeating: "x", count: 10)) == nil)
        #expect(storage.set("a", value: String(repeating: "x", count: 5)) == nil)
        #expect(storage.storedBytes() == 15)
        #expect(storage.set("c", value: "12345") == nil)
        #expect(storage.storedBytes() == 20)
        storage.remove("b")
        #expect(storage.storedBytes() == 10)
        #expect(storage.set("c", value: String(repeating: "x", count: 15)) == nil)
        #expect(storage.storedBytes() == 20)
    }

    @Test("default budgets: 16 KiB per value, 64 KiB per namespace, exact boundaries")
    func defaultBoundaries() {
        defer { clean() }
        let storage = GameBridgeStorage(defaults: Self.shared, namespace: "dflt/proj/u")
        #expect(storage.set("max", value: String(repeating: "v", count: 16 * 1024)) == nil)
        #expect(storage.set("over", value: String(repeating: "v", count: 16 * 1024 + 1)) == "storage quota exceeded")
        storage.remove("max")
        for k in ["a", "b", "c", "d"] {
            #expect(storage.set(k, value: String(repeating: "v", count: 16 * 1024)) == nil)
        }
        #expect(storage.storedBytes() == 64 * 1024)
        #expect(storage.set("e", value: "x") == "storage quota exceeded")
    }

    @Test("namespaces isolate users; clearAll removes only skin keys")
    func isolationAndClearAll() {
        defer { clean() }
        let defaults = Self.shared
        let first = GameBridgeStorage(
            defaults: defaults,
            namespace: GameBridgeStorage.namespaceFor(projectId: "p", skinId: "w", identity: "u1"))
        let second = GameBridgeStorage(
            defaults: defaults,
            namespace: GameBridgeStorage.namespaceFor(projectId: "p", skinId: "w", identity: "u2"))
        #expect(first.set("k", value: "one") == nil)
        #expect(second.get("k") == nil)
        #expect(second.storedBytes() == 0)
        #expect(first.storedBytes() == 3)
        defaults.set("keep", forKey: "other.k")
        defaults.set("keep", forKey: "digia.gameX.k")
        GameBridgeStorage.clearAll(defaults: defaults)
        #expect(first.get("k") == nil)
        #expect(defaults.string(forKey: "other.k") == "keep")
        #expect(defaults.string(forKey: "digia.gameX.k") == "keep")
        defaults.removeObject(forKey: "other.k")
        defaults.removeObject(forKey: "digia.gameX.k")
    }
}
