import Foundation
import Testing

#if canImport(DigiaEngage)
    @testable import DigiaEngage
#endif

/// The retention sweep's `.tmp` rule: a stray temp file goes whatever its age, but a file a slot's
/// manifest names never does, even when its own name ends in `.tmp` (a media URL such as `walker.tmp`).
/// Android and Flutter delete by the suffix alone; here a splash must never lose a file it still needs.
@Suite("Splash store sweep", .tags(.splash))
struct SplashStoreSweepTests {
    @Test("a stray .tmp file is swept, one a slot names is kept")
    func tempFileRule() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("splash-sweep-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let assets = root.appendingPathComponent("assets", isDirectory: true)
        try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)

        let url = "https://cdn.example.com/walker.tmp"
        let named = SplashStore.fileName(for: url)
        #expect(named.hasSuffix(".tmp"))
        let entry = SplashEntry(
            id: "splash-a", campaignKey: "splash_a", updatedAt: nil, ownerUserId: nil, audienceGated: false,
            configFile: "config.json", themeMode: nil, fontFamily: nil, endsAt: nil, assets: [url: named])
        let storage = InMemoryLocalStorage()
        storage.set(String(data: try JSONEncoder().encode(entry), encoding: .utf8), forKey: SplashStore.Slot.chosen.rawValue)
        for name in [named, "stray.tmp"] {
            try Data(count: 16).write(to: assets.appendingPathComponent(name))
        }

        SplashStore(storage: storage, root: root).sweep()

        #expect(FileManager.default.fileExists(atPath: assets.appendingPathComponent(named).path))
        #expect(!FileManager.default.fileExists(atPath: assets.appendingPathComponent("stray.tmp").path))
    }
}
