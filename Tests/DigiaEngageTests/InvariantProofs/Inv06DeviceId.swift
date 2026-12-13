import Foundation
import Testing

@testable import DigiaEngage

// INV-06 — The device ID is a stable, non-empty, write-once identity.
//
// Evidence: IdentityManager.swift:17 (`deviceId` immutable, non-nil),
//   :29-35 (reuse a stored non-blank id; otherwise mint once via the
//   generator and persist), :46-47 in SDKInstance+DMC / SDKServices
//   (services scope the manager at `identity`, so restarts read the same key).
//
// Claim:
//   (a) a fresh install mints exactly one id (generator called once),
//       non-empty, persisted, and reused without calling the generator again;
//   (b) for 10,000 adversarial pre-existing stored values (blanks, padded,
//       unicode, wrong-typed), the resolved id is never empty: a stored
//       non-blank value (trimmed) is reused verbatim, otherwise one fresh id
//       is minted, stored, and stable across restarts;
//   (c) no user operation (10,000 fuzzed set/clear cycles) changes it.
// Proof: property fuzz (b, c) + call-counting generator (a). One shared
//   UserDefaults suite per test with per-iteration scoped domains.
// Verdict: PROVEN (machine check below).

@Suite("INV-06 deviceId is stable, non-empty and write-once", .serialized, .tags(.invariant, .unit, .session))
struct Inv06DeviceId {
    private final class CountingGenerator: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var calls = 0
        func next() -> String {
            lock.withLock { calls += 1 }
            return "gen-\(UUID().uuidString)"
        }
    }

    @Test("fresh install mints once, persists, and reuses")
    func freshInstallMintsOnce() {
        let storage = UserDefaultsLocalStorage(defaults: invProofDefaults())
        let scoped = storage.scoped("identity")
        let gen = CountingGenerator()
        let first = IdentityManager(storage: scoped, idGenerator: { gen.next() })
        #expect(!first.deviceId.isEmpty)
        #expect(gen.calls == 1)
        #expect(scoped.string(forKey: "device_id") == first.deviceId)

        let second = IdentityManager(storage: scoped, idGenerator: { gen.next() })
        #expect(second.deviceId == first.deviceId)
        #expect(gen.calls == 1)
    }

    @Test("10k adversarial stored values never yield an empty or unstable id")
    func adversarialStoredValues() {
        var rng = InvProofRng(seed: 0x0606)
        // Hermetic store: per-iteration scoped domains isolate rows with no daemon.
        let root = InvProofMemoryStore()
        var violations: [String] = []
        var checked = 0
        for i in 0..<10_000 {
            let domain = "case\(i)"
            let scoped = root.scoped(domain)
            let mode = i % 10
            var storedTrimmed: String?
            switch mode {
            case 0:
                break // absent
            case 1:
                let v = "valid-\(rng.bound(1_000_000))"
                root.setRaw(v, forKey: "\(domain).device_id")
                storedTrimmed = v
            case 2:
                let v = rng.pick([
                    "", " ", "   ", "\t", "\n", "\r\n", " \t\r\n ",
                    "\u{00A0}", "\u{2000}", "\u{2003}", "\u{202F}", "\u{3000}",
                ])
                root.setRaw(v, forKey: "\(domain).device_id")
                storedTrimmed = v.trimmingCharacters(in: .whitespacesAndNewlines)
                if storedTrimmed!.isEmpty { storedTrimmed = nil }
            case 3:
                let v = "  padded-\(rng.bound(1_000))  "
                root.setRaw(v, forKey: "\(domain).device_id")
                storedTrimmed = v.trimmingCharacters(in: .whitespacesAndNewlines)
            case 4:
                let v = "üser-\(rng.bound(100))-\u{1F600}"
                root.setRaw(v, forKey: "\(domain).device_id")
                storedTrimmed = v
            case 5:
                root.setRaw(42, forKey: "\(domain).device_id")
            case 6:
                root.setRaw(true, forKey: "\(domain).device_id")
            case 7:
                root.setRaw(Data("raw".utf8), forKey: "\(domain).device_id")
            case 8:
                root.setRaw(["a"], forKey: "\(domain).device_id")
            default:
                let v = String(repeating: "x", count: rng.range(1, 300))
                root.setRaw(v, forKey: "\(domain).device_id")
                storedTrimmed = v
            }

            let gen = CountingGenerator()
            let manager = IdentityManager(storage: scoped, idGenerator: { gen.next() })
            checked += 1
            let report: String? = {
                guard manager.deviceId.isEmpty else { return nil }
                return "empty deviceId (mode=\(mode))"
            }() ?? {
                if let expected = storedTrimmed, !expected.isEmpty {
                    guard manager.deviceId == expected else {
                        return "stored \(expected.debugDescription) not reused: got \(manager.deviceId.debugDescription)"
                    }
                    guard gen.calls == 0 else { return "generator called despite stored id" }
                    return nil
                }
                guard gen.calls == 1 else { return "generator calls=\(gen.calls), want 1" }
                guard scoped.string(forKey: "device_id") == manager.deviceId else {
                    return "fresh id not persisted"
                }
                // Stable across a restart on the same storage.
                let again = IdentityManager(storage: scoped, idGenerator: { gen.next() })
                guard again.deviceId == manager.deviceId, gen.calls == 1 else {
                    return "restart changed id or re-minted"
                }
                return nil
            }()
            if let report, violations.count < 5 {
                violations.append("i=\(i) mode=\(mode): \(report)")
            }
        }
        #expect(checked == 10_000)
        #expect(violations.isEmpty, "INV-06 COUNTEREXAMPLE: \(violations)")
    }

    @Test("10k user ops never change the deviceId")
    func userOpsNeverChangeDeviceId() {
        let storage = InvProofMemoryStore()
        let manager = IdentityManager(storage: storage.scoped("identity"))
        let pinned = manager.deviceId
        var rng = InvProofRng(seed: 0x0607)
        let users = ["alice", "bob", "carol", "dave"]
        var violations: [String] = []
        for i in 0..<10_000 {
            switch rng.bound(4) {
            case 0: manager.setUserId(rng.pick(users), userHash: rng.bool() ? "h\(rng.bound(3))" : nil)
            case 1: manager.setUserId(rng.pick(users))
            case 2: manager.clearUserId()
            default: manager.setUserId("   ")
            }
            if manager.deviceId != pinned, violations.count < 5 {
                violations.append("i=\(i): deviceId moved \(pinned.debugDescription) -> \(manager.deviceId.debugDescription)")
            }
        }
        #expect(violations.isEmpty, "INV-06 COUNTEREXAMPLE: \(violations)")
        #expect(manager.deviceId == pinned)
    }
}
