import CryptoKit
internal import DigiaVideoEngine
import Foundation

/// The SDK's one logging style — see ``DigiaLogger``.
private let log = DigiaLogger()

/// Why a download did not give a file. The downloader throws it and `publish` returns it. The raw value
/// is the `why` of the `splash_download_failed` log line.
enum SplashDownloadError: String, Error, Equatable {
    /// Over the per-file cap, known from the response header or reached while streaming.
    case tooBig = "too_big"
    /// A non-2xx status, or a response that is not HTTP.
    case badResponse = "bad_response"
    /// Also a disk failure: the vocabulary has no other cause for a download that did not complete.
    case network
}

/// What the cache remembers about one splash. The canvas config itself sits in a file next to the
/// assets; the manifest holds only this small value.
struct SplashEntry: Codable, Equatable, Sendable {
    var id: String
    var campaignKey: String
    var updatedAt: String?
    var ownerUserId: String?
    var audienceGated: Bool
    /// The file in the splash folder with the raw campaign and design tokens.
    var configFile: String
    /// Render settings read from the live config when the splash was chosen, because the launch
    /// read happens before the host's `DigiaConfig` exists.
    var themeMode: String?
    var fontFamily: String?
    /// When the schedule ends, from the campaign's `endsAt`. Nil means no end. Old manifests have none.
    var endsAt: Date?
    /// Remote URL to file name inside the assets folder.
    var assets: [String: String]
}

/// An entry read back from disk with every file checked and media URLs pointing at local files.
struct SplashLoaded: @unchecked Sendable {
    let entry: SplashEntry
    let campaign: [String: Any]
    let designTokens: [String: Any]?
}

/// The splash cache on disk: two slots, a manifest, asset files, and a retention sweep.
///
/// Rules: the manifest pointer is written last, after every file is in place, so a failed or
/// partial download never replaces a complete entry. The manifest (what to show) and the asset
/// files are separate: dropping the manifest deletes it and its config at once and leaves the
/// assets. Assets are keyed by URL hash, so a URL already on disk is touched, not downloaded, and
/// their modification time is their last-used time. `sweep` removes what has gone unused. Nothing
/// here throws to the caller: a failure means "no entry" and a log line.
final class SplashStore: @unchecked Sendable {
    enum Slot: String, CaseIterable {
        case chosen
        case test
    }

    static let perFileMaxBytes = 10 * 1024 * 1024
    static let totalMaxBytes = 30 * 1024 * 1024
    /// Assets unused for this long are swept.
    static let unusedMaxAge: TimeInterval = 30 * 24 * 60 * 60
    /// Above this many bytes of assets in all, the least recently used are swept.
    static let assetsMaxBytes = 200 * 1024 * 1024

    private let storage: LocalStorage
    private let root: URL
    private let lock = NSLock()

    private var assetsDir: URL { root.appendingPathComponent("assets", isDirectory: true) }
    private var configsDir: URL { root.appendingPathComponent("configs", isDirectory: true) }

    init(storage: LocalStorage, root: URL) {
        self.storage = storage
        self.root = root
    }

    /// Application Support, which the OS does not clear and which stays out of backups.
    static var defaultRoot: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("digia-engage-splash", isDirectory: true)
    }

    /// Whether `url` is a file inside the default splash folder, and nowhere else.
    static func isInStore(_ url: URL) -> Bool {
        guard url.isFileURL, let root = defaultRoot else { return false }
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        return path.hasPrefix(root.resolvingSymlinksInPath().standardizedFileURL.path + "/")
    }

    // MARK: Read

    /// The stored value for a slot, whether or not its files are still there.
    func entry(_ slot: Slot) -> SplashEntry? {
        lock.lock(); defer { lock.unlock() }
        return readEntry(slot)
    }

    /// True once `now` is at or past the end of the schedule.
    func isExpired(_ entry: SplashEntry, now: Date = Date()) -> Bool {
        entry.endsAt.map { now >= $0 } ?? false
    }

    /// The entry with its config, valid only if every mapped file exists and is not empty.
    /// Otherwise nil, and the pointer is cleared so the next launch does not retry it.
    func loadValid(_ slot: Slot) -> SplashLoaded? {
        lock.lock(); defer { lock.unlock() }
        guard let entry = readEntry(slot) else { return nil }
        guard let loaded = read(entry) else {
            log.w("Splash cache entry is not complete — clearing it (slot=\(slot.rawValue), id=\(entry.id))",
                  stage: .parse, reason: TimelineReason.splashCleared, extras: ["why": "invalid"])
            storage.removeObject(forKey: slot.rawValue)
            removeUnusedConfigsLocked()
            return nil
        }
        return loaded
    }

    private func readEntry(_ slot: Slot) -> SplashEntry? {
        guard let text = storage.string(forKey: slot.rawValue), let data = text.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(SplashEntry.self, from: data)
    }

    private func read(_ entry: SplashEntry) -> SplashLoaded? {
        guard let configData = try? Data(contentsOf: configsDir.appendingPathComponent(entry.configFile)),
              let object = (try? JSONSerialization.jsonObject(with: configData)) as? [String: Any],
              let campaign = object["campaign"] as? [String: Any]
        else { return nil }
        var local: [String: String] = [:]
        for (remote, name) in entry.assets {
            let file = assetsDir.appendingPathComponent(name)
            guard Self.isCompleteFile(file) else { return nil }
            local[remote] = file.absoluteString
        }
        let rewritten = SplashMedia.rewrite(campaign) { local[$0] } as? [String: Any] ?? campaign
        return SplashLoaded(
            entry: entry, campaign: rewritten, designTokens: object["designTokens"] as? [String: Any])
    }

    private static func isCompleteFile(_ url: URL) -> Bool { fileSize(url) > 0 }

    private static func fileSize(_ url: URL) -> Int {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue ?? 0
    }

    // MARK: Write

    /// Downloads what is missing, writes the config, then points the slot at the new entry.
    /// On any failure the slot keeps whatever it held.
    func publish(
        slot: Slot,
        entry: SplashEntry,
        campaignJSON: Data,
        designTokensJSON: Data?,
        download: @Sendable (String) async throws -> Data
    ) async -> Result<SplashEntry, SplashDownloadError> {
        var entry = entry
        // Passed as bytes so nothing non-Sendable crosses from the main actor to this off-actor work.
        guard let campaign = (try? JSONSerialization.jsonObject(with: campaignJSON)) as? [String: Any] else {
            return .failure(.network)
        }
        let designTokens = designTokensJSON.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
        let urls = SplashMedia.urls(in: campaign)
        do {
            try FileManager.default.createDirectory(at: assetsDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: configsDir, withIntermediateDirectories: true)
            Self.excludeFromBackup(root)
        } catch { return .failure(.network) }

        var assets: [String: String] = [:]
        var total = 0
        for url in urls {
            let name = Self.fileName(for: url)
            let file = assetsDir.appendingPathComponent(name)
            var size = Self.fileSize(file)
            if size > 0 {
                Self.touch(file)
            } else {
                let data: Data
                do { data = try await download(url) } catch {
                    log.w("Splash asset download failed (url=\(url), cause=\(error))")
                    return .failure(error as? SplashDownloadError ?? .network)
                }
                if data.count > Self.perFileMaxBytes { return .failure(.tooBig) }
                if data.isEmpty { return .failure(.badResponse) }
                do { try data.write(to: file, options: .atomic) } catch { return .failure(.network) }
                size = data.count
            }
            total += size
            if total > Self.totalMaxBytes { return .failure(.tooBig) }
            assets[url] = name
        }
        entry.assets = assets
        entry.configFile = "config-\(UUID().uuidString).json"
        var object: [String: Any] = ["campaign": campaign]
        if let designTokens { object["designTokens"] = designTokens }
        do {
            try commit(slot, entry: entry, config: JSONSerialization.data(withJSONObject: object))
        } catch { return .failure(.network) }
        return .success(entry)
    }

    /// Last step of a publish. The config and the pointer are written under one lock, so a publish to
    /// the other slot cannot delete this config as unused between the two.
    private func commit(_ slot: Slot, entry: SplashEntry, config: Data) throws {
        let manifest = try JSONEncoder().encode(entry)
        lock.lock(); defer { lock.unlock() }
        try config.write(to: configsDir.appendingPathComponent(entry.configFile), options: .atomic)
        storage.set(String(data: manifest, encoding: .utf8), forKey: slot.rawValue)
        removeUnusedConfigsLocked()
    }

    /// Deletes the manifest and its config at once. The assets stay: a splash chosen again, by a
    /// resumed campaign or the same user returning, needs no download.
    func dropPointer(_ slot: Slot) {
        lock.lock(); defer { lock.unlock() }
        storage.removeObject(forKey: slot.rawValue)
        removeUnusedConfigsLocked()
    }

    /// Marks the assets of `urls` used now, for the ones already on disk. Called with the URLs of
    /// the latest synced splash config.
    func touch(urls: [String]) {
        lock.lock(); defer { lock.unlock() }
        for url in urls { Self.touch(assetsDir.appendingPathComponent(Self.fileName(for: url))) }
    }

    /// Removes assets unused for 30 days, then the least recently used while the assets are over
    /// 200 MB. Assets a slot's manifest names are never removed. The assets of `shown` count as used
    /// now. Blocking disk work: call it off the main thread.
    func sweep(shown: SplashEntry? = nil, now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        for name in shown.map({ Array($0.assets.values) }) ?? [] { Self.touch(assetsDir.appendingPathComponent(name), at: now) }
        var needed = Set<String>()
        for slot in Slot.allCases { readEntry(slot)?.assets.values.forEach { needed.insert($0) } }
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        let files = ((try? FileManager.default.contentsOfDirectory(
            at: assetsDir, includingPropertiesForKeys: keys)) ?? [])
            .compactMap { url -> (url: URL, used: Date, size: Int)? in
                let values = try? url.resourceValues(forKeys: Set(keys))
                return (url, values?.contentModificationDate ?? .distantPast, values?.fileSize ?? 0)
            }
        var total = files.reduce(0) { $0 + $1.size }
        var removable: [(url: URL, used: Date, size: Int)] = []
        for file in files {
            if needed.contains(file.url.lastPathComponent) { continue }
            if now.timeIntervalSince(file.used) > Self.unusedMaxAge {
                try? FileManager.default.removeItem(at: file.url)
                total -= file.size
            } else {
                removable.append(file)
            }
        }
        for file in removable.sorted(by: { $0.used < $1.used }) where total > Self.assetsMaxBytes {
            try? FileManager.default.removeItem(at: file.url)
            total -= file.size
        }
    }

    /// Deletes config files no slot refers to. Assets are never deleted here.
    private func removeUnusedConfigsLocked() {
        var keep = Set<String>()
        for slot in Slot.allCases { readEntry(slot).map { keep.insert($0.configFile) } }
        Self.remove(in: configsDir, except: keep)
    }

    private static func touch(_ file: URL, at date: Date = Date()) {
        try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
    }

    private static func remove(in directory: URL, except keep: Set<String>) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where !keep.contains(name) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    private static func excludeFromBackup(_ url: URL) {
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    /// The hash of the URL without its signing/expiry params (`mediaCacheIdentity`), so a re-signed
    /// URL of the same asset is the same file, plus a short, safe extension. The extension matters: the video player and the
    /// image decoders read the type from it.
    static func fileName(for url: String) -> String {
        let identity = mediaCacheIdentity(of: url.trimmingCharacters(in: .whitespacesAndNewlines))
        let digest = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
        if namesSvg(url) { return "\(digest).svg" }
        let ext = URL(string: url)?.pathExtension.lowercased() ?? ""
        let safe = ext.count > 0 && ext.count <= 8 && ext.allSatisfy { $0.isLetter || $0.isNumber }
        return safe ? "\(digest).\(ext)" : digest
    }

    /// The SVG rule of the Flutter core's `isSvgUrl`: a `.svg` path, or an explicit `format=svg` query parameter
    /// (the last one wins). Such a file keeps `.svg` whatever its path ends in, so the image decoder reads it as SVG.
    private static func namesSvg(_ url: String) -> Bool {
        guard let parts = URLComponents(string: url.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
        if parts.path.lowercased().hasSuffix(".svg") { return true }
        return parts.queryItems?.last { $0.name == "format" }?.value?.lowercased() == "svg"
    }
}
