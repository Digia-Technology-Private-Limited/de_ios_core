import Foundation
import Testing

@testable import DigiaEngage

// INV-31 — Links open only through the policy; the bridge canonicalizes them.
//
// Evidence: Sources/DigiaEngage/api/internal/gamification/GameLinkPolicy.swift:12-42
//   (blocked schemes never open; web links need a host; control characters are
//   stripped before parsing so a scheme break cannot smuggle a blocked scheme),
//   api/internal/gamification/GameBridge.swift:415-431 (the intake canonicalizes
//   openUrl/openDeeplink through the policy — unopenable URLs are malformed,
//   never passed through — stage-only steps never run in a game).
//
// Claim: openableURL returns nil exactly for blocked schemes, scheme-less and
//   host-less web URLs, and control-smuggled schemes; the bridge answers
//   malformed for javascript:/control-smuggled links, accepts https and app
//   deep links with the canonical URL preserved, runs mixed batches in order,
//   and drops pure stage-only batches as unsupported.
// Proof: 10,000-case link fuzz against the documented policy + blocked-scheme
//   table + bridge canonicalization matrix.
// Verdict: PROVEN (machine check below).

@Suite("INV-31 link policy and bridge canonicalization", .serialized, .tags(.invariant, .unit, .game))
@MainActor
struct Inv31LinkPolicy {
    private static let blocked: Set<String> = [
        "javascript", "vbscript", "data", "blob", "file", "content", "about", "intent",
    ]

    private func modelOpenable(_ raw: String) -> Bool {
        let stripped = String(raw.unicodeScalars.filter {
            !(($0.value <= 0x1F) || $0.value == 0x7F || (0x80...0x9F).contains($0.value))
        })
        let trimmed = stripped.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed) else { return false }
        guard let scheme = url.scheme?.lowercased(), !scheme.isEmpty else { return false }
        if scheme == "http" || scheme == "https" { return !(url.host ?? "").isEmpty }
        return !Self.blocked.contains(scheme)
    }

    private func msg(_ type: String, id: String? = nil, payload: [String: Any] = [:]) -> String {
        var object: [String: Any] = ["type": type, "payload": payload]
        if let id { object["id"] = id }
        return String(data: try! JSONSerialization.data(withJSONObject: object), encoding: .utf8)!
    }

    private func decode(_ script: String) throws -> [String: Any] {
        let prefix = "window.DigiaBridge.__receive("
        let start = script.index(script.startIndex, offsetBy: prefix.count)
        let literal = String(script[start...].dropLast())
        let literalData = try #require(literal.data(using: .utf8))
        let encoded = try JSONDecoder().decode(String.self, from: literalData)
        let messageData = try #require(encoded.data(using: .utf8))
        return try #require(JSONSerialization.jsonObject(with: messageData) as? [String: Any])
    }

    @Test("blocked schemes never open, whatever the surface sends")
    func blockedSchemes() {
        for scheme in ["javascript", "JAVASCRIPT", "vbscript", "data", "blob",
                       "file", "content", "about", "intent"] as [String] {
            #expect(GameLinkPolicy.openableURL("\(scheme):alert(1)") == nil, "scheme=\(scheme)")
            #expect(GameLinkPolicy.openableURL("\(scheme)://host/x") == nil, "scheme=\(scheme)")
        }
        #expect(GameLinkPolicy.openableURL("https://example.com/a") != nil)
        #expect(GameLinkPolicy.openableURL("http://example.com/a") != nil)
        #expect(GameLinkPolicy.openableURL("https://") == nil)
        #expect(GameLinkPolicy.openableURL("https://") == nil)
        #expect(GameLinkPolicy.openableURL("//example.com/a") == nil)
        #expect(GameLinkPolicy.openableURL("medihub://cart") != nil)
        #expect(GameLinkPolicy.openableURL("myapp://open?x=1") != nil)
        #expect(GameLinkPolicy.openableURL("") == nil)
    }

    @Test("control characters are stripped before the check, never smuggled past it")
    func controlStripping() {
        #expect(GameLinkPolicy.openableURL("java\nscript:alert(1)") == nil)
        #expect(GameLinkPolicy.openableURL("java\u{0}script:alert(1)") == nil)
        #expect(GameLinkPolicy.openableURL("java\u{7F}script:alert(1)") == nil)
        #expect(GameLinkPolicy.openableURL("java\u{85}script:alert(1)") == nil)
        #expect(GameLinkPolicy.openableURL("  https://example.com/a  ")?.absoluteString == "https://example.com/a")
        #expect(GameLinkPolicy.isOpenableLink("https://example.com/a"))
        #expect(!GameLinkPolicy.isOpenableLink("javascript:alert(1)"))
    }

    @Test("10k raw strings match the documented policy")
    func fuzzPolicy() {
        var rng = InvProofRng(seed: 0x3111)
        let alphabet = ["a", "Z", "0", ":", "/", ".", "?", "#", "@", " ", "\t", "\n",
                        "\u{0}", "\u{7F}", "\u{85}", "é", "https", "http", "javascript",
                        "data", "medihub", "example.com", "cart", "alert(1)", "://"]
        var violations: [String] = []
        for i in 0..<10_000 {
            let n = rng.range(0, 40)
            let raw = (0..<n).map { _ in rng.pick(alphabet) }.joined()
            let got = GameLinkPolicy.openableURL(raw) != nil
            let want = modelOpenable(raw)
            if got != want {
                if violations.count < 5 { violations.append("i=\(i) raw=\(raw.debugDescription)") }
                continue
            }
            if let url = GameLinkPolicy.openableURL(raw) {
                if !GameLinkPolicy.isOpenableLink(url) {
                    if violations.count < 5 { violations.append("i=\(i): openable but not openable") }
                }
                if url.absoluteString.unicodeScalars.contains(where: {
                    ($0.value <= 0x1F) || $0.value == 0x7F || (0x80...0x9F).contains($0.value)
                }) {
                    if violations.count < 5 { violations.append("i=\(i): canonical leaks controls") }
                }
            }
        }
        #expect(violations.isEmpty, "INV-31 COUNTEREXAMPLE: \(violations)")
    }

    @Test("bridge: dangerous links are malformed, good links canonicalize in order")
    func bridgeCanonicalization() throws {
        // javascript: and control-smuggled schemes are malformed with an id.
        for url in ["javascript:alert(1)", "java\nscript:alert(1)", "data:text/plain,x"] {
            let bridge = GameBridge()
            var requests = 0
            var scripts: [String] = []
            bridge.onRequest = { _ in requests += 1 }
            bridge.onSend = { scripts.append($0) }
            bridge.receive(msg("action", id: "a", payload: ["steps": [
                ["type": "Action.openUrl", "data": ["url": url, "launchMode": "externalApplication"]],
            ]]))
            #expect(requests == 0, "url=\(url.debugDescription)")
            #expect(scripts.count == 1, "url=\(url.debugDescription)")
            let firstDanger = try #require(scripts.first)
            let code = try #require(try decode(firstDanger)["payload"] as? [String: Any])
            #expect(code["code"] as? String == "bad_request")
        }
        // https and deep links canonicalize; mixed batches keep order; dismiss is filtered.
        let bridge = GameBridge()
        var requests: [GameBridgeRequest] = []
        bridge.onRequest = { requests.append($0) }
        bridge.receive(msg("action", id: "m", payload: ["steps": [
            ["type": "Action.copyToClipBoard", "data": ["text": "CODE"]],
            ["type": "Action.openUrl", "data": ["url": "https://example.com/a", "launchMode": "externalApplication"]],
            ["type": "deep_link", "data": ["url": "medihub://cart"]],
            ["type": "Action.dismiss", "data": [:]],
        ]]))
        guard case .actionSteps(let id, let actions) = requests.first else {
            Issue.record("mixed batch lost")
            return
        }
        #expect(id == "m")
        #expect(actions == [.copyToClipboard("CODE"), .openUrl("https://example.com/a"),
                            .openDeeplink("medihub://cart")])
        // Pure stage-only steps never run in a game.
        for type in ["next", "previous", "Action.openGame", "Action.showStory"] {
            let stage = GameBridge()
            var reqs = 0
            var scripts: [String] = []
            stage.onRequest = { _ in reqs += 1 }
            stage.onSend = { scripts.append($0) }
            stage.receive(msg("action", id: "s", payload: ["steps": [["type": type, "data": [:]]]]))
            #expect(reqs == 0, "type=\(type)")
            #expect(scripts.count == 1, "type=\(type)")
            let firstStage = try #require(scripts.first)
            let code = try #require(try decode(firstStage)["payload"] as? [String: Any])
            #expect(code["code"] as? String == "unsupported")
        }
    }
}
