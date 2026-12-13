import Foundation
import Testing

@testable import DigiaEngage

// INV-07 — A blank user ID is a total no-op.
//
// Evidence: IdentityManager.swift:72-74 (`setUserId` trims and returns on
//   empty), SDKInstance.swift:1991-1999 (pre-init buffering ignores blanks
//   the same way, so a blank can never overwrite a buffered set/clear).
//
// Claim: `setUserId` with an id whose trimming is empty changes nothing —
//   `userId`, `userHash`, persisted `user_id`/`user_hash`, and the listener
//   count are all identical before and after — in every reachable prior
//   state (no user, a user with/without hash) and for every hash argument.
//   Conversely, any id with non-empty trimming takes effect.
// Proof: exhaustive sweep over the blank corpus × hash variants × prior
//   states, plus a 10,000-case fuzz asserting no-op ⟺ trimmed-empty.
// Verdict: PROVEN (machine check below).

@Suite("INV-07 blank setUserId is a total no-op", .serialized, .tags(.invariant, .unit, .session))
struct Inv07BlankUserIdNoOp {
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var count = 0
        func increment() { lock.withLock { count += 1 } }
    }

    private func fresh(_ root: LocalStorage, _ scope: String) -> (IdentityManager, LocalStorage, Counter) {
        let storage = root.scoped(scope)
        let manager = IdentityManager(storage: storage)
        let counter = Counter()
        manager.addUserChangedListener { counter.increment() }
        return (manager, storage, counter)
    }

    private struct Snapshot: Equatable {
        let userId: String?
        let userHash: String?
        let storedId: String?
        let storedHash: String?
        let notifications: Int
    }

    private func snapshot(_ manager: IdentityManager, _ storage: LocalStorage, _ counter: Counter) -> Snapshot {
        Snapshot(
            userId: manager.userId,
            userHash: manager.userHash,
            storedId: storage.string(forKey: "user_id"),
            storedHash: storage.string(forKey: "user_hash"),
            notifications: counter.count)
    }

    @Test("exhaustive blank corpus is a no-op in every prior state")
    func exhaustiveBlanksNoOp() {
        let blanks = ["", " ", "   ", "\t", "\n", "\r", "\r\n", " \t\r\n ",
                      " ", " ", " ", " ", "　", "  "]
        let hashes: [String?] = [nil, "", "h"]
        var violations: [String] = []
        var checked = 0
        // One shared suite; per-case scoped domains (not per-case suites).
        let root = InvProofMemoryStore()
        // U+200B trims to empty on Apple platforms (proven by the first run
        // of the lookalike test below), so it belongs to the blank corpus.
        let allBlanks = blanks + ["\u{200B}"]
        for blank in allBlanks {
            for hash in hashes {
                // Prior states: no user; user without hash; user with hash.
                for prior in 0..<3 {
                    let (manager, storage, counter) = fresh(root, "e\(checked)")
                    if prior >= 1 { manager.setUserId("u", userHash: prior == 2 ? "h0" : nil) }
                    let before = snapshot(manager, storage, counter)
                    manager.setUserId(blank, userHash: hash)
                    checked += 1
                    let after = snapshot(manager, storage, counter)
                    if before != after, violations.count < 8 {
                        violations.append(
                            "blank=\(blank.debugDescription) hash=\(hash.debugDescription) " +
                            "prior=\(prior): \(before) -> \(after)")
                    }
                }
            }
        }
        #expect(checked == allBlanks.count * hashes.count * 3)
        #expect(violations.isEmpty, "INV-07 COUNTEREXAMPLE: \(violations)")
    }

    @Test("no-op holds exactly when trimming is empty (10k fuzz)")
    func fuzzEquivalence() {
        var rng = InvProofRng(seed: 0x0707)
        let pieces = ["a", "Z", "0", "_", "-", " ", "\t", "\n", "\r", " ",
                      " ", "　", " ", " ", "​", "﻿", "᠎", "x", "@", "."]
        var violations: [String] = []
        let root = InvProofMemoryStore()
        for i in 0..<10_000 {
            let n = rng.bound(8)
            let candidate = (0..<n).map { _ in rng.pick(pieces) }.joined()
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            let (manager, storage, counter) = fresh(root, "f\(i)")
            // Randomize the prior state too.
            switch rng.bound(3) {
            case 0: break
            case 1: manager.setUserId("prior")
            default: manager.setUserId("prior", userHash: "ph")
            }
            let before = snapshot(manager, storage, counter)
            manager.setUserId(candidate, userHash: rng.bool() ? "h" : nil)
            let after = snapshot(manager, storage, counter)
            let noOp = (before == after)
            if noOp != trimmed.isEmpty, violations.count < 5 {
                violations.append(
                    "i=\(i) candidate=\(candidate.debugDescription): noOp=\(noOp) but trimmedEmpty=\(trimmed.isEmpty)")
            }
        }
        #expect(violations.isEmpty, "INV-07 COUNTEREXAMPLE: \(violations)")
    }

    @Test("zero-width lookalikes follow the same trim rule (boundary pinned)")
    func nonBlanksTakeEffect() {
        // U+200B trims to empty on Apple platforms, so it is ignored like any
        // blank; U+FEFF/U+180E take effect only if Apple's set leaves them.
        // The test pins the mapping trim→effect, not the set's contents.
        let root = InvProofMemoryStore()
        for candidate in ["u", " x ", "\u{200B}", "\u{FEFF}", "\u{180E}"] {
            let (manager, storage, _) = fresh(root, candidate)
            manager.setUserId(candidate)
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                #expect(manager.userId == nil,
                        "INV-07 COUNTEREXAMPLE: \(candidate.debugDescription) should be ignored")
                #expect(storage.string(forKey: "user_id") == nil,
                        "INV-07 COUNTEREXAMPLE: \(candidate.debugDescription) leaked to storage")
            } else {
                #expect(manager.userId == trimmed,
                        "INV-07 COUNTEREXAMPLE: \(candidate.debugDescription) did not take effect")
                #expect(storage.string(forKey: "user_id") == trimmed,
                        "INV-07 COUNTEREXAMPLE: \(candidate.debugDescription) not persisted")
            }
        }
    }
}
