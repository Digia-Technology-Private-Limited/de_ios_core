import Foundation
import Testing

#if canImport(DigiaEngage)
    @testable import DigiaEngage
#endif

private final class MemoryStorage: LocalStorage, @unchecked Sendable {
    private var values: [String: Any] = [:]
    func string(forKey key: String) -> String? { values[key] as? String }
    func set(_ value: String?, forKey key: String) { values[key] = value }
    func bool(forKey key: String) -> Bool { values[key] as? Bool ?? false }
    func set(_ value: Bool, forKey key: String) { values[key] = value }
    func integer(forKey key: String) -> Int { values[key] as? Int ?? 0 }
    func set(_ value: Int, forKey key: String) { values[key] = value }
    func double(forKey key: String) -> Double { values[key] as? Double ?? 0 }
    func set(_ value: Double, forKey key: String) { values[key] = value }
    func data(forKey key: String) -> Data? { values[key] as? Data }
    func set(_ value: Data?, forKey key: String) { values[key] = value }
    func removeObject(forKey key: String) { values[key] = nil }
}

/// Guards the splash cache's promises: a failed download never replaces a complete entry, the pointer
/// is written last, the caps hold, and a broken entry is not served. Only the downloader is faked.
@Suite("Splash store", .serialized, .tags(.unit, .splash))
struct SplashStoreTests {
    private struct DownloadError: Error {}

    private func makeStore() -> (SplashStore, URL, MemoryStorage) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("splash-store-\(UUID().uuidString)", isDirectory: true)
        let storage = MemoryStorage()
        return (SplashStore(storage: storage, root: root), root, storage)
    }

    private func campaign(_ urls: [String]) -> [String: Any] {
        [
            "id": "c1",
            "templateConfig": [
                "canvas": [
                    "children": urls.map { ["type": "image", "props": ["source": ["url": $0]]] }
                ]
            ],
        ]
    }

    private func entry(id: String = "c1", updatedAt: String = "t1") -> SplashEntry {
        SplashEntry(
            id: id, campaignKey: "k", updatedAt: updatedAt, ownerUserId: nil, audienceGated: false,
            configFile: "", themeMode: nil, fontFamily: nil, assets: [:])
    }

    private func json(_ object: [String: Any]) -> Data { (try? JSONSerialization.data(withJSONObject: object)) ?? Data() }

    private func bytes(_ count: Int) -> Data { Data(repeating: 7, count: count) }

    @Test("a published entry reads back with media pointing at local files")
    func roundTrip() async throws {
        let (store, _, _) = makeStore()
        let result = await store.publish(
            slot: .chosen, entry: entry(), campaignJSON: json(campaign(["https://x.test/a.png"])), designTokensJSON: nil
        ) { _ in bytes(10) }
        _ = try result.get()
        let loaded = try #require(store.loadValid(.chosen))
        let urls = SplashMedia.urls(in: loaded.campaign)
        #expect(urls.isEmpty, "remote URLs are all rewritten")
        let text = String(data: try JSONSerialization.data(withJSONObject: loaded.campaign), encoding: .utf8) ?? ""
        #expect(text.contains("file:"))
    }

    @Test("a re-signed URL of the same asset reuses its file and maps the exact URL")
    func resignedUrlReusesFile() async throws {
        let first = "https://x.test/a.png?v=2&X-Amz-Signature=aaa&X-Amz-Expires=60"
        let second = "https://x.test/a.png?v=2&X-Amz-Signature=bbb&X-Amz-Expires=60"
        #expect(SplashStore.fileName(for: first) == SplashStore.fileName(for: second))
        #expect(SplashStore.fileName(for: first) != SplashStore.fileName(for: "https://x.test/a.png?v=3&X-Amz-Signature=aaa"))
        let (store, _, _) = makeStore()
        _ = try await store.publish(
            slot: .chosen, entry: entry(updatedAt: "t1"), campaignJSON: json(campaign([first])), designTokensJSON: nil
        ) { _ in bytes(10) }.get()
        let fetches = Counter()
        let published = try await store.publish(
            slot: .chosen, entry: entry(updatedAt: "t2"), campaignJSON: json(campaign([second])), designTokensJSON: nil
        ) { _ in fetches.bump(); return bytes(10) }.get()
        #expect(fetches.value == 0)
        #expect(published.assets == [second: SplashStore.fileName(for: second)])
        #expect(store.loadValid(.chosen) != nil)
    }

    @Test("a download that fails on the last file leaves the previous entry untouched")
    func failedPublishKeepsPrevious() async throws {
        // Guards the order in publish: the manifest pointer is written after every file arrives.
        let (store, _, _) = makeStore()
        _ = try await store.publish(
            slot: .chosen, entry: entry(updatedAt: "t1"), campaignJSON: json(campaign(["https://x.test/a.png"])), designTokensJSON: nil
        ) { _ in bytes(10) }.get()
        let before = store.entry(.chosen)

        let failed = await store.publish(
            slot: .chosen, entry: entry(updatedAt: "t2"),
            campaignJSON: json(campaign(["https://x.test/b.png", "https://x.test/c.png"])), designTokensJSON: nil
        ) { url in
            if url.hasSuffix("c.png") { throw DownloadError() }
            return bytes(10)
        }
        #expect(failed == .failure(.network))
        #expect(store.entry(.chosen) == before)
        #expect(store.loadValid(.chosen) != nil)
    }

    @Test("a file over 10 MiB publishes nothing")
    func perFileCap() async {
        // Guards perFileMaxBytes: the boundary is 10 MiB exactly.
        let (store, _, _) = makeStore()
        let atCap = await store.publish(
            slot: .chosen, entry: entry(), campaignJSON: json(campaign(["https://x.test/ok.mp4"])), designTokensJSON: nil
        ) { _ in bytes(SplashStore.perFileMaxBytes) }
        #expect((try? atCap.get()) != nil)

        let (other, _, _) = makeStore()
        let over = await other.publish(
            slot: .chosen, entry: entry(), campaignJSON: json(campaign(["https://x.test/big.mp4"])), designTokensJSON: nil
        ) { _ in bytes(SplashStore.perFileMaxBytes + 1) }
        #expect(over == .failure(.tooBig))
        #expect(other.entry(.chosen) == nil)
    }

    @Test("a typed download error comes back from publish as it was thrown")
    func downloadErrorMapping() async {
        // Guards the catch in publish: too big, bad response and network stay three different causes.
        for error in [SplashDownloadError.tooBig, .badResponse, .network] {
            let (store, _, _) = makeStore()
            let result = await store.publish(
                slot: .chosen, entry: entry(), campaignJSON: json(campaign(["https://x.test/a.png"])),
                designTokensJSON: nil
            ) { _ in throw error }
            #expect(result == .failure(error))
            #expect(store.entry(.chosen) == nil)
        }
    }

    @Test("a total over 30 MiB publishes nothing and keeps the previous entry")
    func totalCap() async throws {
        // Guards totalMaxBytes: three 10 MiB files fit, a fourth does not.
        let (store, _, _) = makeStore()
        _ = try await store.publish(
            slot: .chosen, entry: entry(updatedAt: "t1"), campaignJSON: json(campaign(["https://x.test/a.png"])), designTokensJSON: nil
        ) { _ in bytes(10) }.get()
        let before = store.entry(.chosen)
        let four = (1...4).map { "https://x.test/v\($0).mp4" }
        let over = await store.publish(
            slot: .chosen, entry: entry(updatedAt: "t2"), campaignJSON: json(campaign(four)), designTokensJSON: nil
        ) { _ in bytes(SplashStore.perFileMaxBytes) }
        #expect(over == .failure(.tooBig))
        #expect(store.entry(.chosen) == before)

        let three = Array(four.prefix(3))
        let fits = await store.publish(
            slot: .test, entry: entry(updatedAt: "t3"), campaignJSON: json(campaign(three)), designTokensJSON: nil
        ) { _ in bytes(SplashStore.perFileMaxBytes) }
        #expect((try? fits.get()) != nil)
    }

    @Test("an entry with a deleted asset is not served and its pointer is cleared")
    func missingAssetInvalidates() async throws {
        let (store, root, _) = makeStore()
        _ = try await store.publish(
            slot: .chosen, entry: entry(), campaignJSON: json(campaign(["https://x.test/a.png"])), designTokensJSON: nil
        ) { _ in bytes(10) }.get()
        let assets = root.appendingPathComponent("assets")
        for name in try FileManager.default.contentsOfDirectory(atPath: assets.path) {
            try FileManager.default.removeItem(at: assets.appendingPathComponent(name))
        }
        #expect(store.loadValid(.chosen) == nil)
        #expect(store.entry(.chosen) == nil)
    }

    @Test("dropping the pointer keeps the files, so choosing the same splash again downloads nothing")
    func dropPointerKeepsFiles() async throws {
        let (store, _, _) = makeStore()
        let publish = { @Sendable (calls: Counter) in
            await store.publish(
                slot: .chosen, entry: self.entry(), campaignJSON: json(self.campaign(["https://x.test/a.png"])), designTokensJSON: nil
            ) { _ in calls.bump(); return Data(repeating: 1, count: 10) }
        }
        let calls = Counter()
        _ = try await publish(calls).get()
        store.dropPointer(.chosen)
        #expect(store.entry(.chosen) == nil)
        _ = try await publish(calls).get()
        #expect(calls.value == 1, "the file from before the drop was reused")
        #expect(store.loadValid(.chosen) != nil)
    }

    @Test("a sweep drops files unused for 30 days, then the least recently used over 200 MB, never the manifest's")
    func sweepRetention() async throws {
        let (store, root, _) = makeStore()
        let assets = root.appendingPathComponent("assets")
        let now = Date()
        let day: TimeInterval = 24 * 60 * 60
        _ = try await store.publish(
            slot: .chosen, entry: entry(), campaignJSON: json(campaign(["https://x.test/needed.png"])), designTokensJSON: nil
        ) { _ in bytes(10) }.get()
        func put(_ name: String, daysAgo: Double, size: Int) throws {
            let file = assets.appendingPathComponent(name)
            try bytes(size).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-daysAgo * day)], ofItemAtPath: file.path)
        }
        let mb = 1024 * 1024
        try put("old", daysAgo: 31, size: 10)
        try put("recent-a", daysAgo: 1, size: 120 * mb)
        try put("recent-b", daysAgo: 5, size: 120 * mb)
        // Aged past 30 days, but the manifest needs it.
        let needed = SplashStore.fileName(for: "https://x.test/needed.png")
        try FileManager.default.setAttributes(
            [.modificationDate: now.addingTimeInterval(-90 * day)], ofItemAtPath: assets.appendingPathComponent(needed).path)

        store.sweep(now: now)

        let left = Set(try FileManager.default.contentsOfDirectory(atPath: assets.path))
        #expect(left == [needed, "recent-a"], "old by age, recent-b as the least recently used over the cap")
    }

    @Test("dropping the manifest deletes its config and keeps the assets")
    func dropKeepsAssetsOnly() async throws {
        let (store, root, _) = makeStore()
        _ = try await store.publish(
            slot: .chosen, entry: entry(), campaignJSON: json(campaign(["https://x.test/a.png"])), designTokensJSON: nil
        ) { _ in bytes(10) }.get()
        store.dropPointer(.chosen)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("configs").path).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("assets").path).count == 1)
    }
}

private final class Counter: @unchecked Sendable {
    private(set) var value = 0
    func bump() { value += 1 }
}
