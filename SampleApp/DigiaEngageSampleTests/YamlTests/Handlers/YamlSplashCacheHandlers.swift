import Foundation
@testable import DigiaEngage

/// The launch splash's cache on disk: what it holds (`assertSplashCache`) and what an earlier session left in it
/// (`seedSplashFiles`, `seedSplashManifest`). The state is read through the SDK's own store (`SplashStore`),
/// never by parsing the manifest here.
let yamlSplashCacheHandlers: [String: YamlHandler] = [
    "assertSplashCache": assertSplashCache,
    "seedSplashFiles": seedSplashFiles,
    "seedSplashManifest": seedSplashManifest,
]

private let isoWithFraction: ISO8601DateFormatter = {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter
}()

private let isoPlain = ISO8601DateFormatter()

private func parseInstant(_ text: String) -> Date? {
    isoWithFraction.date(from: text) ?? isoPlain.date(from: text)
}

/// Two ISO-8601 texts are the same when they name the same instant; any other text must be equal.
private func sameTime(_ stored: String?, _ want: Any?) -> Bool {
    guard let want, !(want is NSNull) else { return stored == nil }
    guard let wantText = want as? String, let stored else { return false }
    if let a = parseInstant(stored), let b = parseInstant(wantText) { return a == b }
    return stored == wantText
}

private func names(_ value: Any?) -> [String] { (value as? [Any] ?? []).compactMap { $0 as? String } }

private func listing(_ folder: URL) -> [String] {
    (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
}

@MainActor private func assertSplashCache(_ world: YamlWorld, _ args: [String: Any]) async throws {
    try requireSplashTest(world, "assertSplashCache")
    guard let slotName = args["slot"] as? String, let slot = SplashStore.Slot(rawValue: slotName) else {
        throw YamlTestFailure(
            "assertSplashCache: unknown slot", expected: "chosen or test", actual: "\(args["slot"] ?? "nil")",
            line: world.step.line)
    }
    guard args.keys.contains(where: { $0 != "slot" }) else {
        throw YamlTestFailure(
            "assertSplashCache: nothing to check", expected: "a key besides slot", line: world.step.line)
    }
    guard let root = SplashStore.defaultRoot else {
        throw YamlTestFailure("assertSplashCache: the splash cache folder is unknown", line: world.step.line)
    }
    // A publish, a selection round and the sweep after a show finish first (a held download is not waited for).
    await world.settle()
    let store = SplashController.shared.store
    let entry = store.entry(slot)
    let assets = root.appendingPathComponent("assets", isDirectory: true)
    let configs = root.appendingPathComponent("configs", isDirectory: true)
    func fail(_ what: String, _ expected: Any?, _ actual: Any?) -> YamlTestFailure {
        YamlTestFailure(
            "splash cache \(slotName) \(what)", expected: "\(expected ?? "nil")", actual: "\(actual ?? "nil")",
            line: world.step.line)
    }
    if let want = args["empty"] as? Bool, (entry == nil) != want {
        throw fail("empty", want, entry.map { "holds \($0.campaignKey)" } ?? "nothing")
    }
    let fields: [(key: String, actual: Any?)] = [
        ("campaign", entry?.campaignKey), ("id", entry?.id), ("audienceGated", entry?.audienceGated),
    ]
    for (key, actual) in fields {
        guard let want = args[key] else { continue }
        guard entry != nil, "\(want)" == "\(actual ?? "nil")" else { throw fail(key, want, actual) }
    }
    if args["updatedAt"] != nil, !sameTime(entry?.updatedAt, args["updatedAt"]) {
        throw fail("updatedAt", args["updatedAt"], entry?.updatedAt)
    }
    if let want = args["owner"] {
        let owner = entry?.ownerUserId
        let matches = (want is NSNull) ? owner == nil : (entry != nil && owner == (want as? String))
        if !matches { throw fail("owner", want, owner) }
    }
    if args["endsAt"] != nil {
        let want = args["endsAt"]
        var ok = false
        if want is NSNull { ok = entry != nil && entry?.endsAt == nil }
        else if let text = want as? String, let at = parseInstant(text), let stored = entry?.endsAt {
            ok = Int((stored.timeIntervalSince1970 * 1000).rounded()) == Int((at.timeIntervalSince1970 * 1000).rounded())
        }
        if !ok { throw fail("endsAt", want, entry?.endsAt.map { isoWithFraction.string(from: $0) }) }
    }
    if let want = args["mediaUrls"] as? [Any] {
        let stored = Set(entry?.assets.keys.map { $0 } ?? [])
        if entry == nil || stored != Set(names(want)) || stored.count != want.count {
            throw fail("mediaUrls", names(want).sorted(), stored.sorted())
        }
    }
    let media = listing(assets)
    if let want = args["files"] as? Int {
        let count = media.filter { !$0.hasSuffix(".tmp") && !$0.hasPrefix(".") }.count
        if count != want { throw fail("files", want, "\(count): \(media.sorted())") }
    }
    if let want = args["tempFiles"] as? Int {
        let count = media.filter { $0.hasSuffix(".tmp") }.count
        if count != want { throw fail("tempFiles", want, "\(count): \(media.sorted())") }
    }
    if let want = args["configs"] as? Int {
        let count = listing(configs).filter { !$0.hasPrefix(".") }.count
        if count != want { throw fail("configs", want, "\(count): \(listing(configs).sorted())") }
    }
    let chosen = store.entry(.chosen).map { Array($0.assets.values) } ?? []
    func expand(_ list: [String]) -> [String] { list.flatMap { $0 == "@chosen" ? chosen : [$0] } }
    for name in expand(names(args["present"])) where !media.contains(name) {
        throw fail("present", name, media.sorted())
    }
    for name in expand(names(args["absent"])) where media.contains(name) {
        throw fail("absent", "no \(name)", media.sorted())
    }
    for case let group as [Any] in args["sameFile"] as? [Any] ?? [] {
        let files = Set(names(group).map(SplashStore.fileName(for:)))
        if files.count != 1 { throw fail("sameFile", names(group), files.sorted()) }
    }
    for case let group as [Any] in args["differentFile"] as? [Any] ?? [] {
        let urls = names(group)
        let files = Set(urls.map(SplashStore.fileName(for:)))
        if files.count != urls.count { throw fail("differentFile", urls, files.sorted()) }
    }
    for case let item as [String: Any] in args["fileExt"] as? [Any] ?? [] {
        guard let url = item["url"] as? String else { continue }
        let name = SplashStore.fileName(for: url)
        let ext = name.contains(".") ? String(name.split(separator: ".").last ?? "") : nil
        let want = item["ext"] as? String
        if ext != want { throw fail("fileExt of \(url)", want ?? "none", ext ?? "none") }
    }
    for case let item as [String: Any] in args["fileBytes"] as? [Any] ?? [] {
        guard let url = item["url"] as? String, let want = item["bytes"] as? Int else { continue }
        let file = assets.appendingPathComponent(SplashStore.fileName(for: url))
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.intValue
        if size != want { throw fail("fileBytes of \(url)", want, size) }
    }
}

/// Where a Test Kit asset (`strawberry.jpg`) sits on disk.
private func testkitAsset(_ name: String) -> URL? {
    FixtureLoader.workspaceURL()?.appendingPathComponent("testkit/mock-server/assets/\(name)")
}

/// Writes media files into the cache folder as earlier splashes left them, before the next launch.
@MainActor private func seedSplashFiles(_ world: YamlWorld, _ args: [String: Any]) async throws {
    try requireSplashTest(world, "seedSplashFiles")
    try requireStopped(world, "seedSplashFiles")
    guard let root = SplashStore.defaultRoot else {
        throw YamlTestFailure("seedSplashFiles: the splash cache folder is unknown", line: world.step.line)
    }
    let assets = root.appendingPathComponent("assets", isDirectory: true)
    try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
    for case let item as [String: Any] in args["files"] as? [Any] ?? [] {
        // A name is a file in the media folder; one leading `../` puts it one level above, outside the folder.
        guard let name = item["name"] as? String, !name.isEmpty,
              !(name.hasPrefix("../") ? String(name.dropFirst(3)) : name).contains("/")
        else {
            throw YamlTestFailure(
                "seedSplashFiles: a file needs a name", expected: "{ name, bytes | asset, idleDays }", line: world.step.line)
        }
        let used = Date().addingTimeInterval(-Double(item["idleDays"] as? Int ?? 0) * 86_400)
        if name == "@chosen" {
            // Ages every file the chosen entry already names.
            for file in SplashController.shared.store.entry(.chosen).map({ Array($0.assets.values) }) ?? [] {
                try FileManager.default.setAttributes(
                    [.modificationDate: used], ofItemAtPath: assets.appendingPathComponent(file).path)
            }
            continue
        }
        let file = assets.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: file)
        if let asset = item["asset"] as? String {
            guard let source = testkitAsset(asset), FileManager.default.fileExists(atPath: source.path) else {
                throw YamlTestFailure(
                    "seedSplashFiles: no such Test Kit asset", expected: asset, line: world.step.line)
            }
            try FileManager.default.copyItem(at: source, to: file)
        } else {
            // Sparse: the length is set, no block is written, so 120 MiB costs nothing.
            guard FileManager.default.createFile(atPath: file.path, contents: nil) else {
                throw YamlTestFailure("seedSplashFiles: could not write \(name)", line: world.step.line)
            }
            let handle = try FileHandle(forWritingTo: file)
            try handle.truncate(atOffset: UInt64(item["bytes"] as? Int ?? 0))
            try handle.close()
        }
        try FileManager.default.setAttributes([.modificationDate: used], ofItemAtPath: file.path)
    }
}

/// Writes a manifest the first release wrote into the chosen slot, with the config and media files it names, in
/// this stack's own layout: the pointer in the splash storage scope, the config in `configs/`, the media in
/// `assets/`. The pointer is the fixture's object as given, never regenerated from the current writer.
@MainActor private func seedSplashManifest(_ world: YamlWorld, _ args: [String: Any]) async throws {
    try requireSplashTest(world, "seedSplashManifest")
    try requireStopped(world, "seedSplashManifest")
    guard let fixture = args["fixture"] as? String, let entryName = args["entry"] as? String else {
        throw YamlTestFailure(
            "seedSplashManifest: needs fixture and entry", expected: "{ fixture: <json>, entry: <name> }",
            line: world.step.line)
    }
    let url = world.yamlDir.appendingPathComponent(fixture)
    guard let data = try? Data(contentsOf: url),
          let all = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    else {
        throw YamlTestFailure("seedSplashManifest: fixture not found", expected: "JSON at \(url.path)", line: world.step.line)
    }
    guard let entry = (all["ios"] as? [String: Any])?[entryName] as? [String: Any],
          let manifest = entry["manifest"] as? [String: Any],
          let configFile = entry["configFile"] as? String,
          let config = entry["config"]
    else {
        throw YamlTestFailure(
            "seedSplashManifest: the ios section has no entry \"\(entryName)\"",
            expected: "{ manifest, configFile, config, assets }", line: world.step.line)
    }
    guard let root = SplashStore.defaultRoot else {
        throw YamlTestFailure("seedSplashManifest: the splash cache folder is unknown", line: world.step.line)
    }
    let store = SplashController.shared.store
    // Replaces what the chosen slot holds.
    store.dropPointer(.chosen)
    let assets = root.appendingPathComponent("assets", isDirectory: true)
    let configs = root.appendingPathComponent("configs", isDirectory: true)
    try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: configs, withIntermediateDirectories: true)
    try JSONSerialization.data(withJSONObject: config).write(to: configs.appendingPathComponent(configFile))
    for (stored, asset) in entry["assets"] as? [String: String] ?? [:] {
        guard let source = testkitAsset(asset), FileManager.default.fileExists(atPath: source.path) else {
            throw YamlTestFailure("seedSplashManifest: no such Test Kit asset", expected: asset, line: world.step.line)
        }
        let target = assets.appendingPathComponent(stored)
        try? FileManager.default.removeItem(at: target)
        try FileManager.default.copyItem(at: source, to: target)
    }
    let pointer = try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys])
    UserDefaultsLocalStorage().scoped("splash").set(String(decoding: pointer, as: UTF8.self), forKey: SplashStore.Slot.chosen.rawValue)
}
