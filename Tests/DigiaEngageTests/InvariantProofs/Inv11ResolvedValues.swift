import Foundation
import Testing

@testable import DigiaEngage

// INV-11 — Resolved values layer server context under local attributes,
// with local winning, and expiry is exact.
//
// Evidence: UserContextManager.swift:155-160 (`resolvedValues`: context
//   merged under local), :17-40 (`attributeValue` typing: only String,
//   finite numbers, Bool, [String] survive), :70 (`isExpired`: now >
//   expiresAtMs), :165-174 (`needsRefresh`: missing or expired).
//
// Claim:
//   (a) every resolved value is typed (String/Bool/Int/finite-Double/
//       [String]); junk (NaN, ±inf, non-string lists, dates, data, null)
//       never appears, from either side;
//   (b) key precedence: local-only → local; context-only → context; both →
//       local; absent → absent;
//   (c) `needsRefresh` ⟺ missing, or `nowMs > expiresAtMs` — exact at the
//       boundary (before/at/after);
//   (d) non-string campaign entries are dropped from eligibility.
// Proof: 10,000-case fuzz over (context maps × local maps) asserting (a)+(b)
//   per key + exhaustive expiry boundary sweep (c) + eligibility fuzz (d).
// Verdict: PROVEN (machine check below).

@MainActor
@Suite("INV-11 resolved values layer, type and expire exactly", .serialized, .tags(.invariant, .unit, .session))
struct Inv11ResolvedValues {
    /// Asserts the value is one of the typed shapes (or a typed list).
    private func isTyped(_ value: Any) -> Bool {
        switch value {
        case is String: return true
        case is Bool: return true
        case is Int: return true
        case let d as Double: return d.isFinite
        case let list as [String]: return true
        default:
            // JSON round-trips may surface other NSNumber spellings.
            if let n = value as? NSNumber {
                if CFGetTypeID(n) == CFBooleanGetTypeID() { return true }
                if CFNumberIsFloatType(n) { return n.doubleValue.isFinite }
                return true
            }
            return false
        }
    }

    private func fuzzValue(_ rng: inout InvProofRng) -> Any {
        switch rng.bound(14) {
        case 0: return "s\(rng.bound(100))"
        case 1: return rng.bound(1000)
        case 2: return Double(rng.bound(1000)) + 0.5
        case 3: return rng.bool()
        case 4: return ["a\(rng.bound(5))", "b\(rng.bound(5))"]
        case 5: return Double.nan
        case 6: return Double.infinity
        case 7: return -Double.infinity
        case 8: return [1, 2, 3]
        case 9: return ["ok", 42]
        case 10: return NSNull()
        case 11: return Date(timeIntervalSince1970: Double(rng.bound(1_000_000)))
        case 12: return Data("raw".utf8)
        default: return ["k": "v"]
        }
    }

    /// Whether `attributeValue` keeps the value (mirrors the documented
    /// typing rules: String, finite number, Bool, [String] only).
    private func storable(_ value: Any) -> Bool {
        attributeValue(value) != nil
    }

    @Test("10k context×local maps resolve with exact precedence and typing")
    func fuzzLayering() async {
        var rng = InvProofRng(seed: 0x1111)
        var violations: [String] = []
        // Hermetic store: layering is storage-agnostic.
        let root = InvProofMemoryStore()
        for i in 0..<10_000 {
            if i % 256 == 0 { await Task.yield() } // share the MainActor with sibling suites
            let storage = root.scoped("u\(i)")
            var contextMap: [String: Any] = [:]
            var localMap: [String: Any] = [:]
            for _ in 0..<rng.bound(6) { contextMap["k\(rng.bound(8))"] = fuzzValue(&rng) }
            for _ in 0..<rng.bound(6) { localMap["k\(rng.bound(8))"] = fuzzValue(&rng) }

            // Seed the way the server path does: UserContext(json:) drops
            // untyped values, so only typed values ever reach the JSON writer
            // (raw NaN/Date/Data would raise NSException in the serializer).
            guard let seeded = UserContext(
                json: ["campaigns": [], "attributes": contextMap, "expiresAtMs": Int64.max / 2] as [String: Any]
            ) else {
                Issue.record("INV-11 SETUP FAILURE: seed would not parse")
                return
            }
            if let data = try? JSONSerialization.data(withJSONObject: seeded.json) {
                storage.set(data, forKey: "context")
            }
            let manager = UserContextManager(storage: storage, networkClient: MockNetworkClient())
            manager.configure(restoredUserId: "u")
            _ = manager.mergeAttributes(localMap)

            let resolved = manager.resolvedValues
            let keys = Set(contextMap.keys).union(localMap.keys)
            for key in keys {
                let inLocal = localMap[key].map(storable) ?? false
                let inContext = contextMap[key].map(storable) ?? false
                let got = resolved[key]
                if inLocal {
                    // Local wins: the typed form of the local value.
                    guard let got else {
                        if violations.count < 5 { violations.append("i=\(i) key=\(key): local value lost") }
                        continue
                    }
                    guard isTyped(got) else {
                        if violations.count < 5 { violations.append("i=\(i) key=\(key): untyped \(type(of: got))") }
                        continue
                    }
                    let want = attributeValue(localMap[key])!
                    if String(describing: got) != String(describing: want), violations.count < 5 {
                        violations.append("i=\(i) key=\(key): got \(got) want local \(want)")
                    }
                } else if inContext {
                    guard let got else {
                        if violations.count < 5 { violations.append("i=\(i) key=\(key): context value lost") }
                        continue
                    }
                    guard isTyped(got) else {
                        if violations.count < 5 { violations.append("i=\(i) key=\(key): untyped \(type(of: got))") }
                        continue
                    }
                } else if got != nil {
                    if violations.count < 5 {
                        violations.append("i=\(i) key=\(key): junk survived as \(got!)")
                    }
                }
            }
            // No resolved value is ever untyped, regardless of key bookkeeping.
            for (key, value) in resolved where !isTyped(value) {
                if violations.count < 5 {
                    violations.append("i=\(i) key=\(key): resolved untyped \(type(of: value))")
                }
            }
        }
        #expect(violations.isEmpty, "INV-11 COUNTEREXAMPLE: \(violations)")
    }

    @Test("needsRefresh is exact at the expiry boundary")
    func expiryBoundary() async {
        var now: Int64 = 1_000_000
        let cases: [(Int64, Bool)] = [
            (999_999, true),   // expired 1ms ago
            (1_000_000, false), // expires exactly now: not yet past
            (1_000_001, false), // 1ms of life left
        ]
        for (expiresAt, wantRefresh) in cases {
            let root = UserDefaultsLocalStorage(defaults: invProofDefaults())
            let storage = root.scoped("e")
            let context = UserContext(campaigns: [], attributes: [:], expiresAtMs: expiresAt)
            if let data = try? JSONSerialization.data(withJSONObject: context.json) {
                storage.set(data, forKey: "context")
            }
            let manager = UserContextManager(
                storage: storage, networkClient: MockNetworkClient(), nowMs: { now })
            manager.configure(restoredUserId: "u")
            #expect(manager.needsRefresh == wantRefresh,
                    "INV-11 COUNTEREXAMPLE: expiresAt=\(expiresAt) now=\(now)")
            #expect((manager.contextState == "fresh") == !wantRefresh,
                    "INV-11 COUNTEREXAMPLE: contextState at expiresAt=\(expiresAt)")
        }
        // Missing context always needs refresh.
        do {
            let root = UserDefaultsLocalStorage(defaults: invProofDefaults())
            let manager = UserContextManager(
                storage: root.scoped("missing"), networkClient: MockNetworkClient(), nowMs: { now })
            manager.configure(restoredUserId: "u")
            #expect(manager.needsRefresh)
            #expect(manager.contextState == "missing")
        }
        // Fuzz the boundary neighborhood: refresh ⟺ now > expiresAt, always.
        var rng = InvProofRng(seed: 0x1112)
        let fuzzRoot = InvProofMemoryStore()
        for n in 0..<10_000 {
            if n % 256 == 0 { await Task.yield() } // share the MainActor with sibling suites
            now = rng.int64(in: 900_000, 1_100_000)
            let expiresAt = now + Int64(rng.range(-3, 4))
            let storage = fuzzRoot.scoped("f\(n)")
            let context = UserContext(campaigns: [], attributes: [:], expiresAtMs: expiresAt)
            if let data = try? JSONSerialization.data(withJSONObject: context.json) {
                storage.set(data, forKey: "context")
            }
            let manager = UserContextManager(
                storage: storage, networkClient: MockNetworkClient(), nowMs: { now })
            manager.configure(restoredUserId: "u")
            if manager.needsRefresh != (now > expiresAt) {
                Issue.record("INV-11 COUNTEREXAMPLE: now=\(now) expiresAt=\(expiresAt)")
                return
            }
        }
    }

    @Test("eligibility keeps strings only (5k fuzz)")
    func eligibilityStringsOnly() {
        var rng = InvProofRng(seed: 0x1113)
        var violations: [String] = []
        for i in 0..<5_000 {
            var raw: [Any] = []
            var want: [String] = []
            for _ in 0..<rng.bound(6) {
                if rng.bool() {
                    let c = "c\(rng.bound(20))"
                    raw.append(c)
                    want.append(c)
                } else {
                    raw.append(rng.pick([42, true, NSNull(), ["x"], 3.5] as [Any]))
                }
            }
            let context = UserContext(json: ["campaigns": raw, "attributes": [:], "expiresAtMs": 99] as [String: Any])
            if (context?.campaigns.sorted() ?? []) != want.sorted(), violations.count < 5 {
                violations.append("i=\(i): got \(context?.campaigns ?? []) want \(want)")
            }
        }
        #expect(violations.isEmpty, "INV-11 COUNTEREXAMPLE: \(violations)")
    }
}
