import Foundation
import SwiftUI
import UIKit
@testable import DigiaEngage

/// The SDK Crash Shield commands (`commands-shield.yaml`, tests/crash-shield/). Contract:
/// `ai_docs/crash-shield/README.md`.
let yamlShieldHandlers: [String: YamlHandler] = [
    "armFault": armFault,
    "assertSlotCollapsed": assertSlotCollapsed,
    "assertCrashReports": assertCrashReports,
]

@MainActor
enum YamlShield {
    static let folder = "crash-shield"

    static func fragment(in sdkTests: URL) -> URL { sdkTests.appendingPathComponent("commands-shield.yaml") }

    /// No fault is left armed from an earlier test. A crash-shield test also starts as a new process would for
    /// the shield: no stored records, fresh report limits on the test's clock, and its slots' heights measured.
    static func begin(_ world: YamlWorld) {
        DigiaFault.arm("")
        guard world.yamlDir.lastPathComponent == folder else { return }
        CrashShield.resetForTesting()
        if let records = CrashRecordStore.recordsDirectory() {
            try? FileManager.default.removeItem(at: records)
        }
        let time = world.time
        CrashRecordStore.limiter = ShieldRateLimiter(now: { TimeInterval(time.monotonicMs) / 1000 })
        world.mounts.probesSlotHeights = true
    }

    static func end() {
        DigiaFault.arm("")
    }
}

private let faultSurfaces = ["nudge", "survey", "guide", "gamification", "reels", "floater", "floater_story",
                             "inline", "story", "carousel"]
private let faultPoints = Set(
    faultSurfaces.flatMap { surface in ["render", "callback", "timer"].map { "\(surface).\($0)" } }
        + ["api.setUserId", "api.setCurrentScreen", "network.campaigns", "storage.read"])

@MainActor private func armFault(_ world: YamlWorld, _ args: [String: Any]) async throws {
    let spec = args["arm"] as? String ?? ""
    for part in spec.split(separator: ",") {
        guard let arm = DigiaFault.parse(String(part)), faultPoints.contains(arm.point) else {
            throw YamlTestFailure("armFault: unknown fault point \"\(part)\"",
                                  expected: "<surface>.<phase>[@<campaignKey>][#<count>]", line: world.step.line)
        }
    }
    DigiaFault.arm(spec)
}

@MainActor private func assertSlotCollapsed(_ world: YamlWorld, _ args: [String: Any]) async throws {
    let key = args["key"] as? String ?? ""
    guard world.mounts.slotMounted(key) else {
        throw YamlTestFailure("no slot \"\(key)\" is mounted", expected: "a mountSlot before this step",
                              line: world.step.line)
    }
    await world.settle()
    // The collapse is posted and animated: give it a moment before reading the height.
    let deadline = Date().addingTimeInterval(3)
    while (world.mounts.slotHeights[key] ?? -1) > 0.5 || world.mounts.slotHeights[key] == nil, Date() < deadline {
        try await Task.sleep(nanoseconds: 20_000_000)
        await world.settle()
    }
    let height = world.mounts.slotHeights[key]
    guard let height, height <= 0.5 else {
        throw YamlTestFailure("slot \"\(key)\" is not collapsed", expected: "height 0",
                              actual: height.map { "height \($0)" } ?? "never laid out", line: world.step.line)
    }
}

/// The `sdk_crash` reports the server received since the first launchApp: `count` exactly, and each item of
/// `contains` a partial match on `{ campaignKey, detail }`.
@MainActor private func assertCrashReports(_ world: YamlWorld, _ args: [String: Any]) async throws {
    let count = args["count"] as? Int
    let wants = args["contains"] as? [Any] ?? []
    if count == nil && wants.isEmpty {
        throw YamlTestFailure("assertCrashReports checks nothing", expected: "count or contains", line: world.step.line)
    }
    func reports() async -> [[String: Any]] {
        await healthRows(world).filter { $0["reason"] as? String == "sdk_crash" }
    }
    func missing(_ rows: [[String: Any]]) -> [Any] {
        wants.filter { want in
            let entry = ((want as? [String: Any])?["detail"] as? [String: Any])?["entry_point"] as? String
            return !rows.contains { row in
                var row = row
                // `entry_point` matches on the part before the dot when the wanted one has no dot.
                if let entry, !entry.contains("."), var detail = row["detail"] as? [String: Any],
                   let got = detail["entry_point"] as? String
                {
                    detail["entry_point"] = String(got.prefix { $0 != "." })
                    row["detail"] = detail
                }
                return YamlMatch.matches(row, want)
            }
        }
    }
    // A record is written off the main thread and then uploaded: wait for what is expected, then a little
    // longer so that a report too many has arrived too.
    let deadline = Date().addingTimeInterval(5)
    var rows = await reports()
    while rows.count < (count ?? 0) || !missing(rows).isEmpty, Date() < deadline {
        try await Task.sleep(nanoseconds: 50_000_000)
        rows = await reports()
    }
    try await Task.sleep(nanoseconds: 300_000_000)
    rows = await reports()
    var problems: [String] = []
    if let count, rows.count != count { problems.append("count: expected \(count), got \(rows.count)") }
    problems += missing(rows).map { "contains: nothing matches \(YamlMatch.json($0))" }
    if problems.isEmpty { return }
    throw YamlTestFailure(problems.joined(separator: "\n           "), expected: "the crash reports to match",
                          actual: "\(rows.count) reports: \(rows.map { YamlMatch.json($0) })", line: world.step.line)
}

/// Records a mounted slot's height for `assertSlotCollapsed`. Only a crash-shield test adds anything to the tree.
struct YamlSlotHeightProbe: ViewModifier {
    let key: String
    let mounts: YamlHostMounts

    @ViewBuilder
    func body(content: Content) -> some View {
        if mounts.probesSlotHeights {
            // The stack stays when the slot draws nothing at all, so its height is still read.
            VStack(spacing: 0) { content }
                .background(GeometryReader { geometry in
                    Color.clear
                        .onAppear { mounts.slotHeights[key] = geometry.size.height }
                        .onChange(of: geometry.size.height) { mounts.slotHeights[key] = $0 }
                })
        } else {
            content
        }
    }
}
