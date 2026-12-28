import Foundation
@testable import DigiaEngage

/// The host-app side of the authored actions: what the SDK asked the phone
/// (clipboard, share sheet, review prompt) or handed the app (customKV) to do.
/// Clipboard, share and review come from the `RecordingPlatform` the world
/// already swaps in as `ActionPlatform.current`; customKV is recorded by the
/// handler `bootForTest` installs. Mirrors `handlers/actions.dart`.
let yamlActionHandlers: [String: YamlHandler] = [
    "assertClipboard": assertClipboard,
    "assertCustomKV": assertCustomKV,
    "assertShare": assertShare,
    "assertReview": assertReview,
    "setActionHandler": setActionHandler,
    "assertHostHandled": assertHostHandled,
]

private struct YamlHostHandlerThrew: Error {}

/// Swaps a host action handler while the SDK runs: `record` (what launch gives the host), `throws` or `clear` (no
/// handler: the SDK's own fallback runs). On iOS launch installs a recording customKV handler only; deep links and
/// URLs go to the SDK's own opener, which the driver's `ActionPlatform` records. So `record` for those two installs a
/// recording handler, and from that swap on `assertHostHandled` reads what it received after what the opener had.
@MainActor private func setActionHandler(_ world: YamlWorld, _ args: [String: Any]) async throws {
    _ = try world.sdk
    let kind = args["kind"] as? String ?? ""
    let handler = args["handler"] as? String ?? ""
    guard ["record", "throws", "clear"].contains(handler) else {
        throw YamlTestFailure(
            "setActionHandler: unknown handler \"\(handler)\"", expected: "record, throws or clear",
            line: world.step.line)
    }
    switch kind {
    case "customKV":
        switch handler {
        case "record":
            Digia.setCustomKVHandler { [weak world] payload in
                world?.customKVReceived.append(payload.mapValues { $0 as Any })
            }
        case "throws": Digia.setCustomKVHandler { _ in throw YamlHostHandlerThrew() }
        default: Digia.setCustomKVHandler(nil)
        }
    case "deepLink", "openURL":
        if world.hostLinks[kind] == nil { world.hostLinks[kind] = world.platform.opened }
        let record: (@MainActor @Sendable (String) throws -> Void)? = switch handler {
        case "record": { [weak world] link in world?.hostLinks[kind, default: []].append(link) }
        case "throws": { _ in throw YamlHostHandlerThrew() }
        default: nil
        }
        if kind == "deepLink" { Digia.setDeepLinkHandler(record) } else { Digia.setOpenURLHandler(record) }
    default:
        throw YamlTestFailure(
            "setActionHandler: unknown kind \"\(kind)\"", expected: "deepLink, openURL or customKV",
            line: world.step.line)
    }
}

/// What the host handler of `kind` received since launchApp, in order: link strings for deepLink and openURL,
/// the payload maps for customKV. Before any swap, deep links and URLs read the SDK's own opener (see above).
@MainActor private func assertHostHandled(_ world: YamlWorld, _ args: [String: Any]) async throws {
    let kind = args["kind"] as? String ?? ""
    guard args["contains"] != nil || args["exactly"] != nil else {
        throw YamlTestFailure("assertHostHandled checks nothing", expected: "contains or exactly", line: world.step.line)
    }
    await world.settle()
    let got: [Any]
    switch kind {
    case "customKV":
        got = world.customKVReceived  // each payload as the handler received it, as assertCustomKV reads them
    case "deepLink", "openURL":
        got = world.hostLinks[kind] ?? world.platform.opened
    default:
        throw YamlTestFailure(
            "assertHostHandled: unknown kind \"\(kind)\"", expected: "deepLink, openURL or customKV",
            line: world.step.line)
    }
    var problems: [String] = []
    for want in args["contains"] as? [Any] ?? [] where !got.contains(where: { YamlMatch.matches($0, want) }) {
        problems.append("contains: nothing matches \(YamlMatch.json(want))")
    }
    if let want = args["exactly"] as? [Any] {
        let same = want.count == got.count && zip(want, got).allSatisfy { YamlMatch.matches($1, $0) }
        if !same { problems.append("exactly: expected \(YamlMatch.json(want))") }
    }
    if problems.isEmpty { return }
    throw YamlTestFailure(problems.joined(separator: "\n           "),
                          expected: "what the \(kind) host handler received to match",
                          actual: "\(got.count) received: \(YamlMatch.json(got))", line: world.step.line)
}

/// The system pasteboard holds the authored text.
@MainActor private func assertClipboard(_ world: YamlWorld, _ args: [String: Any]) async throws {
    guard let want = args["text"] as? String else {
        throw YamlTestFailure("assertClipboard needs text",
                              expected: "text: <string>", line: world.step.line)
    }
    await world.settle()
    let copied = world.platform.copied
    if !copied.contains(want) {
        throw YamlTestFailure("clipboard does not hold \"\(want)\"",
                              expected: "a copyToClipboard of \"\(want)\" before this step",
                              actual: copied.isEmpty ? "nothing copied" : "copied: \(copied)",
                              line: world.step.line)
    }
}

/// `contains` / `notContains` (partial match per item) and `exactly` over the
/// customKV payloads the host handler received, in order.
@MainActor private func assertCustomKV(_ world: YamlWorld, _ args: [String: Any]) async throws {
    if args.isEmpty {
        throw YamlTestFailure("customKV payloads: checks nothing",
                              expected: "contains, notContains or exactly", line: world.step.line)
    }
    await world.settle()
    let got = world.customKVReceived
    var problems: [String] = []
    for want in args["contains"] as? [Any] ?? [] {
        if !got.contains(where: { YamlMatch.matches($0, want) }) {
            problems.append("contains: nothing matches \(YamlMatch.json(want))")
        }
    }
    for want in args["notContains"] as? [Any] ?? [] {
        if let hit = got.first(where: { YamlMatch.matches($0, want) }) {
            problems.append("notContains: \(YamlMatch.json(want)) matched \(YamlMatch.json(hit))")
        }
    }
    if let want = args["exactly"] as? [Any] {
        let same = want.count == got.count && zip(want, got).allSatisfy { YamlMatch.matches($1, $0) }
        if !same { problems.append("exactly: expected \(YamlMatch.json(want))") }
    }
    if problems.isEmpty { return }
    throw YamlTestFailure(problems.joined(separator: "\n           "),
                          expected: "the customKV payloads to match",
                          actual: "\(got.count) payloads: \(YamlMatch.json(got))", line: world.step.line)
}

/// `contains` / `notContains` (whole strings) and `exactly` over the texts
/// the SDK asked the share sheet to share, in order.
@MainActor private func assertShare(_ world: YamlWorld, _ args: [String: Any]) async throws {
    if args.isEmpty {
        throw YamlTestFailure("shares: checks nothing",
                              expected: "contains, notContains or exactly", line: world.step.line)
    }
    await world.settle()
    let got = world.platform.shared
    var problems: [String] = []
    for want in args["contains"] as? [Any] ?? [] where !got.contains("\(want)") {
        problems.append("contains: \(want) not shared")
    }
    for want in args["notContains"] as? [Any] ?? [] where got.contains("\(want)") {
        problems.append("notContains: \(want) shared")
    }
    if let want = args["exactly"] as? [Any], want.map({ "\($0)" }) != got {
        problems.append("exactly: expected \(want.map { "\($0)" })")
    }
    if problems.isEmpty { return }
    throw YamlTestFailure(problems.joined(separator: "\n           "),
                          expected: "the shares to match",
                          actual: "\(got.count) shares: \(got)", line: world.step.line)
}

/// The review prompt was requested `count` times.
@MainActor private func assertReview(_ world: YamlWorld, _ args: [String: Any]) async throws {
    guard let want = args["count"] as? Int else {
        throw YamlTestFailure("assertReview needs count",
                              expected: "count: <int>", line: world.step.line)
    }
    await world.settle()
    let got = world.platform.reviewRequests
    if got != want {
        throw YamlTestFailure("review requested \(got) times",
                              expected: "\(want)", actual: "\(got) requests",
                              line: world.step.line)
    }
}
