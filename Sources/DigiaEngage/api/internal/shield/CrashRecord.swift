import Foundation

/// One persisted SDK crash, JSON v1 — a direct mirror of Android's
/// `CrashShield` record (`exception_type`, `sdk_frames`, `entry_point`,
/// `is_third_party`, `campaign_key`, `attribution`, versions).
///
/// Symbols only: the exception's type name (never its message), the first SDK
/// frames (no addresses, args or reason — those can embed server or host
/// strings), the entry-point token, versions. No host frames, no free text.
/// Written by ``CrashRecordStore/write(_:to:)`` (from ``CrashShield/recordSink``
/// off the main thread, or synchronously from the chained uncaught-exception
/// handler) and uploaded next launch by
/// ``CrashRecordStore/uploadPendingCrashes(from:)``.
struct CrashRecord: Codable, Sendable {
    var v: Int
    var ts: Int64
    var exceptionType: String
    var sdkFrames: [String]
    var entryPoint: String
    var isThirdParty: Bool
    var campaignKey: String?
    var surfaceType: String?
    var attribution: String?
    var sdkVersion: String
    var osVersion: String
    var deviceModel: String

    enum CodingKeys: String, CodingKey {
        case v
        case ts
        case exceptionType = "exception_type"
        case sdkFrames = "sdk_frames"
        case entryPoint = "entry_point"
        case isThirdParty = "is_third_party"
        case campaignKey = "campaign_key"
        case surfaceType = "surface_type"
        case attribution
        case sdkVersion = "sdk_version"
        case osVersion = "os_version"
        case deviceModel = "device_model"
    }

    init(
        v: Int = 1, ts: Int64, exceptionType: String, sdkFrames: [String],
        entryPoint: String, isThirdParty: Bool, campaignKey: String? = nil,
        surfaceType: String? = nil, attribution: String? = nil, sdkVersion: String,
        osVersion: String, deviceModel: String
    ) {
        self.v = v
        self.ts = ts
        self.exceptionType = exceptionType
        self.sdkFrames = sdkFrames
        self.entryPoint = entryPoint
        self.isThirdParty = isThirdParty
        self.campaignKey = campaignKey
        self.surfaceType = surfaceType
        self.attribution = attribution
        self.sdkVersion = sdkVersion
        self.osVersion = osVersion
        self.deviceModel = deviceModel
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        v = try container.decodeIfPresent(Int.self, forKey: .v) ?? 1
        ts = try container.decodeIfPresent(Int64.self, forKey: .ts) ?? 0
        exceptionType = try container.decodeIfPresent(String.self, forKey: .exceptionType) ?? "unknown"
        sdkFrames = try container.decodeIfPresent([String].self, forKey: .sdkFrames) ?? []
        entryPoint = try container.decodeIfPresent(String.self, forKey: .entryPoint) ?? "unknown"
        isThirdParty = try container.decodeIfPresent(Bool.self, forKey: .isThirdParty) ?? false
        campaignKey = try container.decodeIfPresent(String.self, forKey: .campaignKey)
        surfaceType = try container.decodeIfPresent(String.self, forKey: .surfaceType)
        attribution = try container.decodeIfPresent(String.self, forKey: .attribution)
        sdkVersion = try container.decodeIfPresent(String.self, forKey: .sdkVersion) ?? "unknown"
        osVersion = try container.decodeIfPresent(String.self, forKey: .osVersion) ?? "unknown"
        deviceModel = try container.decodeIfPresent(String.self, forKey: .deviceModel) ?? "unknown"
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(v, forKey: .v)
        try container.encode(ts, forKey: .ts)
        try container.encode(exceptionType, forKey: .exceptionType)
        try container.encode(sdkFrames, forKey: .sdkFrames)
        try container.encode(entryPoint, forKey: .entryPoint)
        try container.encode(isThirdParty, forKey: .isThirdParty)
        // Absent, never null — mirrors Android (`null writes no field`), so a
        // record without a campaign stays byte-identical either way.
        try container.encodeIfPresent(campaignKey, forKey: .campaignKey)
        try container.encodeIfPresent(surfaceType, forKey: .surfaceType)
        try container.encodeIfPresent(attribution, forKey: .attribution)
        try container.encode(sdkVersion, forKey: .sdkVersion)
        try container.encode(osVersion, forKey: .osVersion)
        try container.encode(deviceModel, forKey: .deviceModel)
    }
}

/// Contract §6: at most one identical report a minute and five a session.
/// Over either limit a report is dropped: no file, no upload.
final class ShieldRateLimiter: @unchecked Sendable {
    static let maxPerSession = 5
    static let identicalWindow: TimeInterval = 60

    private let lock = NSLock()
    private let now: @Sendable () -> TimeInterval
    private var lastSeen: [String: TimeInterval] = [:]
    private var admitted = 0

    init(now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.now = now
    }

    func admit(_ identity: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let time = now()
        if admitted >= Self.maxPerSession { return false }
        if let last = lastSeen[identity], time - last < Self.identicalWindow { return false }
        lastSeen[identity] = time
        admitted += 1
        return true
    }
}

/// Crash-record persistence, the chained uncaught-exception handler, and upload.
///
/// Deliberately *not* `@MainActor`: the record sink runs off the main thread
/// (disk I/O must never sit behind dismissal) and the uncaught-exception
/// handler runs on the crashing thread in the process's last moments, where
/// it cannot hop to an actor. Everything here is synchronous and total (no
/// `try` out, no force unwrap, no unguarded indexing); every failure is
/// swallowed after at most one log line, so the shield can never become the
/// crash.
enum CrashRecordStore {
    /// At most this many crash records are kept; older ones are trimmed after
    /// each write (mirrors Android's `MAX_RECORDS`).
    static let maxRecords = 5

    /// Every record fits in this, for any input (mirrors Android's 4 KB cap).
    static let maxBytes = 4096

    /// Per-field string caps. Characters, not bytes: a 200-emoji frame is
    /// still 800 bytes, so ``write(_:to:)`` re-checks the encoded size.
    private static let maxErrorNameLength = 100
    private static let maxFrameLength = 200
    private static let maxEntryPointLength = 64
    private static let maxCampaignKeyLength = 100
    private static let maxAttributionLength = 20

    /// The chained `NSSetUncaughtExceptionHandler` slot. The OS owns one
    /// process-wide slot shared with host crash reporters (Crashlytics,
    /// Sentry); we chain — record, then always forward — never replace.
    ///
    /// `nonisolated(unsafe)`: the crashing thread cannot hop to an actor, so
    /// the handler reads these directly. Only ``installExceptionHandler()``
    /// and ``resetExceptionChainForTesting()`` mutate them, and the handler
    /// itself only reads.
    nonisolated(unsafe) static var previousHandler: NSUncaughtExceptionHandler?
    nonisolated(unsafe) static var exceptionHandlerInstalled = false

    /// Re-entrancy guard for the death handler: recording must never recurse
    /// (a failure raised while handling a failure returns at once).
    nonisolated(unsafe) static var handlingUncaught = false

    /// The sink uploads go through. Nil, or not sending yet, keeps the file for later.
    nonisolated(unsafe) static var healthSink: HealthSink?

    nonisolated(unsafe) static var limiter = ShieldRateLimiter()

    /// Files this process wrote, which the limiter has already counted.
    nonisolated(unsafe) private static var counted: Set<String> = []
    private static let countedLock = NSLock()

    // MARK: - Directories

    /// Where records live: `<Application Support>/tech.digia.engage/crash_records/`.
    /// Nil in tests passes an explicit `directory` instead — there is no
    /// global override, so suites running in parallel cannot redirect each
    /// other. Never throws (nil when the directory cannot be resolved).
    static func recordsDirectory() -> URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return nil }
        return base.appendingPathComponent("tech.digia.engage/crash_records", isDirectory: true)
    }

    // MARK: - Writing

    /// Records one failure and, when the pipeline is up, uploads it at once.
    /// Disk I/O: call it off the main thread.
    static func persist(_ failure: ShieldFailure, in directory: URL? = nil) {
        guard let url = write(failure, to: directory) else { return }
        if healthSink?.isSending == true { uploadOneCrash(url) }
    }

    private static func identity(_ record: CrashRecord) -> String {
        [record.exceptionType, stackSummary(record.sdkFrames.first), record.entryPoint,
         record.campaignKey ?? ""].joined(separator: "|")
    }

    private static func markCounted(_ name: String) {
        countedLock.lock()
        defer { countedLock.unlock() }
        counted.insert(name)
    }

    private static func wasCounted(_ name: String) -> Bool {
        countedLock.lock()
        defer { countedLock.unlock() }
        return counted.contains(name)
    }

    /// Persists `failure` as one JSON v1 record, trims to ``maxRecords``, and
    /// returns the file written — or nil when nothing was (no directory, the
    /// encode did not fit, the write failed). Every field, the encode, the
    /// write and the trim are each guarded so one failure never skips the
    /// rest. Never throws.
    static func write(_ failure: ShieldFailure, to directory: URL? = nil) -> URL? {
        guard let dir = directory ?? recordsDirectory() else { return nil }
        var record = CrashRecord(
            ts: Int64(Date().timeIntervalSince1970 * 1000),  // trap-safe: wall clock, far inside the integer range
            exceptionType: String(failure.errorName.prefix(maxErrorNameLength)),
            sdkFrames: failure.sdkFrames.prefix(ShieldFrames.maxFrames).map {
                String($0.prefix(maxFrameLength))
            },
            entryPoint: String(failure.source.rawValue.prefix(maxEntryPointLength)),
            // Plugin code is never wrapped on iOS, so nothing here is third party.
            isThirdParty: false,
            campaignKey: failure.campaignKey.flatMap {
                $0.isEmpty ? nil : String($0.prefix(maxCampaignKeyLength))
            },
            surfaceType: failure.surfaceType,
            attribution: failure.attribution.flatMap {
                $0.isEmpty ? nil : String($0.prefix(maxAttributionLength))
            },
            sdkVersion: DigiaSdkVersion.value,
            osVersion: osVersion(),
            deviceModel: String(deviceModel().prefix(50))
        )
        guard limiter.admit(identity(record)) else { return nil }
        guard let data = encodeFitting(&record) else { return nil }
        guard (try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)) != nil
        else { return nil }
        let url = dir.appendingPathComponent(fileName(), isDirectory: false)
        // Before the file exists, so an upload running now never counts it twice.
        markCounted(url.lastPathComponent)
        guard (try? data.write(to: url, options: .atomic)) != nil else { return nil }
        trim(in: dir)
        return url
    }

    /// Encodes `record`, dropping frames from the end until it fits
    /// ``maxBytes``. The per-field caps above bound characters, not bytes —
    /// multibyte frames can still overflow — so this loop is the actual size
    /// guarantee. Nil when the encode fails or even a frameless record does
    /// not fit. Never throws.
    private static func encodeFitting(_ record: inout CrashRecord) -> Data? {
        let encoder = JSONEncoder()
        guard var data = try? encoder.encode(record) else { return nil }
        while data.count > maxBytes, !record.sdkFrames.isEmpty {
            record.sdkFrames.removeLast()
            guard let shrunk = try? encoder.encode(record) else { return nil }
            data = shrunk
        }
        guard data.count <= maxBytes else { return nil }
        return data
    }

    private static func fileName() -> String {
        let ms = Int64(Date().timeIntervalSince1970 * 1000)  // trap-safe: wall clock, far inside the integer range
        return "\(ms)-\(UUID().uuidString.prefix(8)).json"
    }

    /// Deletes every `*.json` record beyond the newest ``maxRecords``,
    /// newest first by mtime with the file name breaking ties. Each delete is
    /// guarded so one failure never skips the rest. Never throws.
    static func trim(in directory: URL) {
        let files = recordFiles(in: directory)
        guard files.count > maxRecords else { return }
        for entry in files.prefix(files.count - maxRecords) {
            try? FileManager.default.removeItem(at: entry.url)
        }
    }

    // MARK: - Next-launch upload

    /// Uploads every pending record through the `HealthSink` pipeline as
    /// `sdk_crash`, then deletes it — fire-and-forget per the health spec
    /// (the kill switch, the cap or analytics-off may still drop it; that is
    /// accepted). A corrupt, unreadable or oversized file is deleted without
    /// emitting. One file's failure never skips the others. Never throws.
    ///
    /// Synchronous and best-effort; it is disk I/O, so callers run it off
    /// the main thread (see `SDKInstance.initialize`). Must run only after
    /// `HealthSink.beginPending` has registered the sink: before that the
    /// event would be silently dropped while the file is already deleted.
    static func uploadPendingCrashes(from directory: URL? = nil) {
        for file in pendingRecords(in: directory) {
            uploadOneCrash(file)
        }
    }

    /// Records with this directory, oldest first, capped at ``maxRecords``.
    /// Never throws (empty when the directory cannot be read).
    static func pendingRecords(in directory: URL? = nil, limit: Int = maxRecords) -> [URL] {
        guard let dir = directory ?? recordsDirectory() else { return [] }
        return recordFiles(in: dir).prefix(limit).map(\.url)
    }

    /// Reads one record file, emits it as `sdk_crash`, and deletes the file
    /// either way. Never throws.
    static func uploadOneCrash(_ file: URL) {
        defer { try? FileManager.default.removeItem(at: file) }
        guard let data = try? Data(contentsOf: file), data.count <= maxBytes else { return }
        guard let record = try? JSONDecoder().decode(CrashRecord.self, from: data) else { return }
        let exceptionType = record.exceptionType.isEmpty ? "unknown" : record.exceptionType
        let entryPoint = record.entryPoint.isEmpty ? "unknown" : record.entryPoint
        // A previous launch's record counts against this session's limits.
        if !wasCounted(file.lastPathComponent), !limiter.admit(identity(record)) { return }
        var extras = [
            // Each record is its own finding: the limiter already deduplicated.
            "record_id": file.lastPathComponent,
            "exception_type": exceptionType,
            "stack_summary": stackSummary(record.sdkFrames.first),
            "entry_point": entryPoint,
            "is_third_party": record.isThirdParty ? "true" : "false",
        ]
        if let surface = record.surfaceType { extras["surface_type"] = surface }
        if let attribution = record.attribution, !attribution.isEmpty {
            extras["attribution"] = attribution
        }
        let campaignKey = (record.campaignKey ?? "").isEmpty ? nil : record.campaignKey
        crashLog.e(
            "SDK crash reported (entry_point=\(entryPoint))",
            campaign: campaignKey,
            stage: .session,
            reason: TimelineReason.sdkCrash,
            extras: extras
        )
    }

    /// Reduces one stored frame to its last two dot-separated segments —
    /// `"NudgeOrchestrator.reportNudge()"` stays, a mangled
    /// `"$s11DigiaEngage...F"` shortens to its tail. Empty when there is no
    /// frame. Mirrors Android's `stackSummary`. Never throws.
    static func stackSummary(_ frame: String?) -> String {
        guard let frame, !frame.isEmpty else { return "" }
        let parts = frame.split(separator: ".")
        guard parts.count >= 2 else { return frame }
        return parts.suffix(2).joined(separator: ".")
    }

    private static func recordFiles(in directory: URL) -> [(url: URL, mtime: Date, name: String)] {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
            options: .skipsHiddenFiles
        ) else { return [] }
        var files: [(url: URL, mtime: Date, name: String)] = []
        for url in urls {
            guard url.pathExtension.lowercased() == "json" else { continue }
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey])
            guard values?.isRegularFile == true else { continue }
            files.append((url, values?.contentModificationDate ?? .distantPast, url.lastPathComponent))
        }
        files.sort {
            if $0.mtime != $1.mtime { return $0.mtime < $1.mtime }
            return $0.name < $1.name
        }
        return files
    }

    // MARK: - Uncaught-exception handler (record-only, chained)

    /// Installs the chained `NSSetUncaughtExceptionHandler`: on an uncaught
    /// ObjC exception whose stack names SDK frames, a record is written
    /// synchronously (the process's last moments), then the previous handler
    /// is always invoked. Idempotent — never chains to itself, never installs
    /// twice. Never throws.
    ///
    /// Record-only: an uncaught `NSException` cannot be recovered, so unlike
    /// Android's background handler nothing is ever swallowed. And no signal
    /// handlers: host crash reporters own those (see the plan's §3.2 table —
    /// a wrong chain loses the *host's* crash report).
    static func installExceptionHandler() {
        guard !exceptionHandlerInstalled else { return }
        exceptionHandlerInstalled = true
        previousHandler = NSGetUncaughtExceptionHandler()
        NSSetUncaughtExceptionHandler({ exception in CrashRecordStore.handleUncaughtException(exception) })
    }

    /// Restores the previous handler and clears the chain state. Tests only —
    /// production never uninstalls. The slot cannot take back a stored
    /// pointer (`NSSetUncaughtExceptionHandler` accepts only a literal), so a
    /// non-nil previous is restored through a forwarding literal, which is
    /// behaviourally identical (forwards everything, records nothing).
    static func resetForTesting() {
        healthSink = nil
        limiter = ShieldRateLimiter()
        countedLock.lock()
        counted.removeAll()
        countedLock.unlock()
        guard exceptionHandlerInstalled else { return }
        exceptionHandlerInstalled = false
        handlingUncaught = false
        let previous = previousHandler
        previousHandler = nil
        if previous == nil {
            NSSetUncaughtExceptionHandler(nil)
        } else {
            NSSetUncaughtExceptionHandler({ exception in CrashRecordStore.forwardToPreviousHandler(exception) })
        }
    }

    static func forwardToPreviousHandler(_ exception: NSException) {
        previousHandler?(exception)
    }

    /// The handler body: records SDK-framed exceptions, then always forwards
    /// to the previous handler (or returns when there is none). `frames` and
    /// `directory` are test seams: a synthetic `NSException` carries no
    /// controllable stack, so tests pass raw `callStackSymbols`-shaped lines
    /// directly; production passes neither. Never throws.
    static func handleUncaughtException(
        _ exception: NSException, frames lines: [String]? = nil, directory: URL? = nil
    ) {
        if !handlingUncaught {
            handlingUncaught = true
            defer { handlingUncaught = false }
            let lines = lines ?? exception.callStackSymbols
            recordUncaughtException(name: exception.name.rawValue, frames: lines, directory: directory)
        }
        previousHandler?(exception)
    }

    /// Writes the record for an uncaught exception — unless the deciding
    /// frame is not ours, in which case it is the host's crash and nothing is recorded.
    /// `frames` are raw `callStackSymbols` lines, reduced here (never the
    /// exception's reason or `userInfo`). Never throws.
    static func recordUncaughtException(name: String, frames lines: [String], directory: URL? = nil) {
        // The throw site decides: a host exception thrown inside our views has
        // our frames below it and is still the host's.
        guard ShieldFrames.isOurs(lines) else { return }
        _ = write(
            ShieldFailure(
                source: .uncaught, errorName: "NSException.\(name)",
                sdkFrames: ShieldFrames.sdkSymbols(from: lines)),
            to: directory)
    }

    // MARK: - Device facts

    private static func osVersion() -> String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
    }

    /// The hardware identifier (`iPhone17,2`). Mirrors
    /// `URLSessionNetworkClient.deviceModel`, which is private to that file;
    /// kept here so the shield reads no other type's state.
    private static func deviceModel() -> String {
        var sysInfo = utsname()
        uname(&sysInfo)
        return withUnsafePointer(to: &sysInfo.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
        }
    }
}

private let crashLog = DigiaLogger()
