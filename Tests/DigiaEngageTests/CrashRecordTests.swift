import Foundation
import Testing
@testable import DigiaEngage

/// Set by the chained-handler tests' previous-handler literal. File scope (not
/// a capture): a `@convention(c)` literal cannot close over locals.
nonisolated(unsafe) private var crashPhase4Forwarded = false

/// Phase 4 ("Record & Upload"): the crash record's size/trim guarantees, the
/// next-launch `sdk_crash` upload, the chained uncaught-exception handler, and
/// the `sdk_crash` HealthSink wiring.
///
/// Storage never touches the real Application Support directory: every test
/// passes an explicit temp directory (`CrashRecordStore` has no global
/// override, so parallel suites cannot redirect each other). The one shared
/// slot — the previous-handler pointer — is saved and restored around the
/// forwarding test; the `DigiaLogger` registry emission test finds its record
/// by a unique marker rather than by being the only arrival.
///
/// Break-once validation is noted on each test; breaking the named production
/// line makes that test fail, restoring it passes again.
@Suite("Crash record & upload", .serialized)
@MainActor
struct CrashRecordTests {
    /// Also starts a fresh rate-limit session: every test that writes calls this first.
    private func tempDir() -> URL {
        CrashRecordStore.resetForTesting()
        return FileManager.default.temporaryDirectory
            .appendingPathComponent("crash-\(UUID().uuidString)", isDirectory: true)
    }

    private func failure(
        errorName: String = "TestCrashError",
        frames: [String] = ["NudgeOrchestrator.show"],
        campaignKey: String? = "summer_sale"
    ) -> ShieldFailure {
        ShieldFailure(source: .render, errorName: errorName, sdkFrames: frames, campaignKey: campaignKey)
    }

    private func record() -> TimelineRecord {
        TimelineRecord(
            timestamp: Date(timeIntervalSince1970: 0),
            severity: .error,
            tag: "DIGIA",
            message: "message",
            stage: .session,
            reason: TimelineReason.sdkCrash,
            campaignKey: "summer_sale",
            extras: [
                "exception_type": "TestCrashError",
                "stack_summary": "NudgeOrchestrator.show",
                "entry_point": "surface",
                "is_third_party": "false",
            ]
        )
    }

    /// Records every `TimelineRecord` handed to the `DigiaLogger` registry, so
    /// the upload test can find its own emission by marker.
    private final class Recorder: DiagnosticSink, @unchecked Sendable {
        private let lock = NSLock()
        private(set) var records: [TimelineRecord] = []

        func accepts(_ record: TimelineRecord) -> Bool { true }

        func emit(_ record: TimelineRecord) {
            lock.lock()
            records.append(record)
            lock.unlock()
        }
    }

    /// Collects `HealthEventPayload`s from a sink's reporter for assertions.
    private final class Payloads: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var items: [HealthEventPayload] = []

        func append(_ payload: HealthEventPayload) {
            lock.lock()
            items.append(payload)
            lock.unlock()
        }
    }

    // Production lines: `CrashRecord`'s `CodingKeys` snake-case mapping and
    // `encodeIfPresent` for the absent-when-nil fields (Android parity: a
    // campaignless record stays byte-identical).
    // Break-once: mapping `campaignKey` to `"campaignKey"` fails the
    // key-name assertions; encoding nils as null fails the omission
    // assertion.
    @Test("a record round-trips with wire field names and omits absent fields")
    func recordRoundTrip() throws {
        let dir = tempDir()
        let url = try #require(CrashRecordStore.write(failure(), to: dir))
        let data = try #require(try? Data(contentsOf: url))
        let raw = try #require(String(data: data, encoding: .utf8))
        #expect(raw.contains("\"exception_type\""))
        #expect(raw.contains("\"sdk_frames\""))
        #expect(!raw.contains("campaignKey"))
        let decoded = try #require(try? JSONDecoder().decode(CrashRecord.self, from: data))
        #expect(decoded.v == 1)
        #expect(decoded.exceptionType == "TestCrashError")
        #expect(decoded.sdkFrames == ["NudgeOrchestrator.show"])
        #expect(decoded.entryPoint == "render")
        #expect(decoded.isThirdParty == false)
        #expect(decoded.campaignKey == "summer_sale")
        #expect(decoded.attribution == nil)
        #expect(!decoded.sdkVersion.isEmpty && !decoded.osVersion.isEmpty && !decoded.deviceModel.isEmpty)
    }

    // Production lines: `encodeFitting`'s drop-frames-until-it-fits loop. The
    // per-field caps bound characters, not bytes — ten 200-emoji frames are
    // 8 KB — so only this loop keeps the 4 KB promise.
    // Break-once: deleting the `while` loop writes an over-size file and the
    // size assertion fails.
    @Test("a record fits 4 KB for any input")
    func recordSizeCap() throws {
        let dir = tempDir()
        let huge = String(repeating: "🧵", count: 200)
        let url = try #require(CrashRecordStore.write(
            failure(errorName: String(repeating: "E", count: 500), frames: Array(repeating: huge, count: 20)),
            to: dir))
        let size = try #require(try? Data(contentsOf: url)).count
        #expect(size <= CrashRecordStore.maxBytes)
        let sizeData = try #require(try? Data(contentsOf: url))
        let decoded = try #require(try? JSONDecoder().decode(CrashRecord.self, from: sizeData))
        #expect(decoded.sdkFrames.count <= ShieldFrames.maxFrames)
        #expect(decoded.sdkFrames.allSatisfy { $0.count <= 200 })
    }

    // Production lines: `trim(in:)` keeping the newest `maxRecords` by mtime
    // (name breaking ties) and deleting the rest.
    // Break-once: keeping 6 (or sorting oldest-first) leaves the wrong files
    // behind and the set assertions fail.
    @Test("trim keeps the newest five records")
    func trimKeepsNewestFive() throws {
        let dir = tempDir()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for index in 0..<7 {
            let url = dir.appendingPathComponent("record-\(index).json", isDirectory: false)
            try "x".write(to: url, atomically: true, encoding: .utf8)
            let mtime = Date(timeIntervalSinceNow: Double(index - 7) * 60)
            try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: url.path)
        }
        CrashRecordStore.trim(in: dir)
        let remaining = CrashRecordStore.pendingRecords(in: dir, limit: 100).map(\.lastPathComponent)
        #expect(remaining.count == 5)
        #expect(!remaining.contains("record-0.json") && !remaining.contains("record-1.json"))
        #expect(remaining.contains("record-6.json"))
    }

    // Production lines: `uploadOneCrash`'s emission (reason wire, `.session`
    // stage, dashboard key, the four detail keys) and its unconditional
    // delete. Break-once: renaming one extras key (or the reason) loses the
    // corresponding assertion; deleting the `defer` leaves the file behind.
    @Test("upload emits one sdk_crash and deletes the record")
    func uploadEmitsAndDeletes() throws {
        let dir = tempDir()
        let marker = "TestCrashShieldPhase4-\(UUID().uuidString)"
        let url = try #require(CrashRecordStore.write(
            failure(errorName: marker, campaignKey: "summer_sale"), to: dir))
        let sink = Recorder()
        DigiaLogger.registerSink(sink)
        defer { DigiaLogger.unregisterSink(sink) }
        CrashRecordStore.uploadPendingCrashes(from: dir)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(CrashRecordStore.pendingRecords(in: dir).isEmpty)
        let mine = sink.records.first {
            $0.reason?.wire == TimelineReason.sdkCrash.wire
                && $0.extras["exception_type"] == marker
        }
        let emitted = try #require(mine)
        #expect(emitted.stage == .session)
        #expect(emitted.campaignKey == "summer_sale")
        #expect(emitted.extras["stack_summary"] == "NudgeOrchestrator.show")
        #expect(emitted.extras["entry_point"] == "render")
        #expect(emitted.extras["is_third_party"] == "false")
    }

    // Production line: `uploadOneCrash`'s decode guard — a corrupt file is
    // deleted without emitting and without throwing.
    // Break-once: removing the `defer` leaves the file behind.
    @Test("upload deletes a corrupt record without throwing")
    func uploadDeletesCorruptFile() throws {
        let dir = tempDir()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("corrupt.json", isDirectory: false)
        try "not json{{{".write(to: url, atomically: true, encoding: .utf8)
        CrashRecordStore.uploadPendingCrashes(from: dir)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    // Production line: `uploadOneCrash`'s `data.count <= maxBytes` guard — an
    // oversized file (never ours: writes are capped) is deleted, not parsed.
    // Break-once: removing the size guard parses it instead (the delete still
    // happens, so this pins the guard only together with the corrupt test —
    // see the report).
    @Test("upload deletes an oversized record without throwing")
    func uploadDeletesOversizedFile() throws {
        let dir = tempDir()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("huge.json", isDirectory: false)
        try Data(count: CrashRecordStore.maxBytes + 100).write(to: url)
        CrashRecordStore.uploadPendingCrashes(from: dir)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    // Production lines: `recordUncaughtException`'s SDK filter (raw
    // `callStackSymbols` lines reduced through `ShieldFrames.sdkSymbols`) and
    // its `guard !frames.isEmpty` — a crash with no SDK frame is the host's,
    // never recorded — plus the record fields (`NSException.<name>`,
    // `uncaught_exception`).
    // Break-once: recording unconditionally writes files for the host-only
    // and empty cases too.
    @Test("the death handler records only SDK-framed exceptions")
    func handlerRecordsOnlySdkFramed() throws {
        let sdkLine = "4   DigiaEngage   0x0000000100abcdef $s11DigiaEngage16NudgeOrchestratorC11reportNudgeyyF + 1234"
        let hostLine = "5   UIKit   0x00000001a2b3c4d5 -[UIView layoutSubviews] + 100"
        let dir = tempDir()
        CrashRecordStore.recordUncaughtException(
            name: "NSInvalidArgumentException",
            frames: [sdkLine, hostLine], directory: dir)
        let files = CrashRecordStore.pendingRecords(in: dir)
        #expect(files.count == 1)
        let fileData = try #require(try? Data(contentsOf: files[0]))
        let decoded = try #require(try? JSONDecoder().decode(CrashRecord.self, from: fileData))
        #expect(decoded.exceptionType == "NSException.NSInvalidArgumentException")
        #expect(decoded.entryPoint == ShieldSource.uncaught.rawValue)
        // The host line never reaches the record.
        #expect(decoded.sdkFrames.count == 1)

        let hostDir = tempDir()
        CrashRecordStore.recordUncaughtException(
            name: "NSInvalidArgumentException",
            frames: [hostLine], directory: hostDir)
        #expect(CrashRecordStore.pendingRecords(in: hostDir).isEmpty)

        let emptyDir = tempDir()
        CrashRecordStore.recordUncaughtException(
            name: "NSInvalidArgumentException", frames: [], directory: emptyDir)
        #expect(CrashRecordStore.pendingRecords(in: emptyDir).isEmpty)
    }

    // Production lines: `handleUncaughtException` records SDK-framed crashes
    // and *always* calls the previous handler — including for host crashes,
    // which are forwarded untouched.
    // Break-once: deleting the `previousHandler?(exception)` call leaves the
    // flag down in both cases; writing before the forward check would record
    // the host crash too.
    @Test("the chained handler forwards every exception and records ours")
    func handlerForwardsToPrevious() throws {
        let saved = CrashRecordStore.previousHandler
        defer {
            CrashRecordStore.previousHandler = saved
            crashPhase4Forwarded = false
        }
        let dir = tempDir()
        let exception = NSException(
            name: NSExceptionName("TestRaise"), reason: "synthetic", userInfo: nil)
        CrashRecordStore.previousHandler = { _ in crashPhase4Forwarded = true }
        CrashRecordStore.handleUncaughtException(exception, frames: [], directory: dir)
        #expect(crashPhase4Forwarded)
        #expect(CrashRecordStore.pendingRecords(in: dir).isEmpty)

        crashPhase4Forwarded = false
        CrashRecordStore.handleUncaughtException(
            exception,
            frames: ["4   DigiaEngage   0x0000000100abcdef $s11DigiaEngage16NudgeOrchestratorC11reportNudgeyyF + 1234"],
            directory: dir)
        #expect(crashPhase4Forwarded)
        #expect(CrashRecordStore.pendingRecords(in: dir).count == 1)
    }

    // Production lines: the `sdk_crash` entries in `HealthReasons`: the four
    // contract keys plus surface and attribution, deduplicated by record only.
    @Test("sdk_crash carries its detail and each record is its own finding")
    func sdkCrashHealthWiring() throws {
        let sink = HealthSink()
        let box = Payloads()
        sink.activate(box.append)
        defer { sink.resetForTest() }

        func crash(_ id: String) -> TimelineRecord {
            var extras = record().extras
            extras["record_id"] = id
            extras["surface_type"] = "nudge"
            extras["attribution"] = "hint"
            return TimelineRecord(
                timestamp: Date(timeIntervalSince1970: 0), severity: .error, tag: "DIGIA",
                message: "message", stage: .session, reason: TimelineReason.sdkCrash,
                campaignKey: "summer_sale", extras: extras)
        }
        #expect(sink.accepts(crash("1.json")))
        sink.emit(crash("1.json"))
        #expect(!sink.accepts(crash("1.json")))
        #expect(sink.accepts(crash("2.json")))
        let detail = try #require(box.items.first?.detail)
        #expect(detail.keys.sorted() == [
            "attribution", "entry_point", "exception_type", "is_third_party", "stack_summary", "surface_type",
        ])
    }

    // Production line: `persist`'s `healthSink?.isSending` upload.
    @Test("a record uploads at once when the pipeline is up and waits when it is not")
    func persistUploadsImmediately() {
        let dir = tempDir()
        CrashRecordStore.persist(failure(errorName: "Waits"), in: dir)
        #expect(CrashRecordStore.pendingRecords(in: dir).count == 1)

        let live = tempDir()
        let sink = HealthSink()
        let box = Payloads()
        sink.activate(box.append)
        defer {
            sink.resetForTest()
            CrashRecordStore.resetForTesting()
        }
        CrashRecordStore.healthSink = sink
        CrashRecordStore.persist(failure(errorName: "GoesNow"), in: live)
        #expect(CrashRecordStore.pendingRecords(in: live).isEmpty)
        #expect(box.items.map { $0.detail?["exception_type"] as? String } == ["GoesNow"])
    }

    // Production line: `ShieldRateLimiter.admit`.
    @Test("one identical report a minute, five a session")
    func rateLimits() {
        nonisolated(unsafe) var time: TimeInterval = 0
        let limiter = ShieldRateLimiter(now: { time })
        #expect(limiter.admit("a"))
        time = 59
        #expect(!limiter.admit("a"))
        time = 60
        #expect(limiter.admit("a"))
        #expect(limiter.admit("b") && limiter.admit("c") && limiter.admit("d"))
        #expect(!limiter.admit("e"))
    }

    // Production line: `uploadOneCrash`'s limiter check for files this process
    // did not write: the previous launch counts against this session's five.
    @Test("records left by an earlier launch count against the session")
    func previousLaunchCounts() throws {
        let dir = tempDir()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let marker = "Earlier-\(UUID().uuidString)"
        for slot in ["a", "b", "c", "d"] { _ = CrashRecordStore.limiter.admit(slot) }
        for index in 0..<3 {
            let record = CrashRecord(
                ts: 0, exceptionType: "\(marker)-\(index)", sdkFrames: [], entryPoint: "render",
                isThirdParty: false, sdkVersion: "1", osVersion: "1", deviceModel: "x")
            try JSONEncoder().encode(record).write(to: dir.appendingPathComponent("\(index).json"))
        }
        let sink = Recorder()
        DigiaLogger.registerSink(sink)
        defer { DigiaLogger.unregisterSink(sink) }
        CrashRecordStore.uploadPendingCrashes(from: dir)
        #expect(sink.records.filter { $0.extras["exception_type"]?.hasPrefix(marker) == true }.count == 1)
        #expect(CrashRecordStore.pendingRecords(in: dir).isEmpty)
    }
}
