import Foundation

private let log = DigiaLogger()

/// Persists completed survey submissions and sends them until the server takes
/// them (decision D7; contract testkit/contracts/survey-submission.md,
/// "Persistence and retry"). Same rules as the analytics service: a send with
/// no response is never counted and is retried forever; offline waits for the
/// network instead of a timer. Mirrors Flutter `submission_queue.dart`.
///
/// Stored as one JSON array string under `storageKey`. Each record carries
/// `recordVersion`; a record this SDK cannot read is dropped with a log.
@MainActor
final class SubmissionQueue {
    static let storageKey = "submission_queue"
    nonisolated static let recordVersion = 1
    static let maxRecords = 50
    static let maxAttempts = 10
    static let maxAgeMs: Int64 = 7 * 24 * 60 * 60 * 1000
    /// 30 s, 2 min, 10 min, then every 30 min. No jitter.
    static let backoffMs: [Int64] = [30_000, 120_000, 600_000, 1_800_000]

    private let storage: LocalStorage
    private let networkClient: any NetworkClient
    private let networkMonitor: any NetworkMonitor

    /// Keys being sent right now, so no record is sent twice in parallel.
    private var inFlight: Set<String> = []
    private var draining = false
    private var disposed = false
    private var retryTask: Task<Void, Never>?
    /// True while a send is in flight. For the YAML driver, which settles it.
    /// Also true while a backoff timer is armed but not yet waiting.
    var isSendingForTest: Bool { !inFlight.isEmpty || timerStarting }
    private var timerStarting = false
    /// True while a backoff timer is armed. For the YAML driver.
    var retryArmedForTest: Bool { retryTask != nil }
    /// Failed sends in a row (any kind); picks the next backoff delay.
    private var failureStreak = 0

    init(storage: LocalStorage, networkClient: any NetworkClient, networkMonitor: any NetworkMonitor) {
        self.storage = storage
        self.networkClient = networkClient
        self.networkMonitor = networkMonitor
    }

    // trap-safe: wall clock, far inside the integer range
    private static func nowMs() -> Int64 { Int64(SurveyClock.now().timeIntervalSince1970 * 1000) }

    /// Starts following the network and sends what a previous run left.
    func initialize() {
        guard !disposed else { return }
        networkMonitor.start { online in
            guard online else { return }
            Task { @MainActor [weak self] in await self?.drain() }
        }
        Task { await drain() }
    }

    func dispose() {
        disposed = true
        networkMonitor.stop()
        retryTask?.cancel()
        retryTask = nil
    }

    /// Stores `body` and sends it at once, without waiting behind the queue.
    func submit(body: [String: Any], campaignKey: String) {
        guard !disposed else { return }
        // A NaN or infinite answer raises inside `JSONSerialization`, which `try?` cannot catch.
        guard let data = JSONSafe.data(body),
              let json = String(data: data, encoding: .utf8) else {
            log.e("Survey submission could not be encoded", campaign: campaignKey)
            return
        }
        let record = Record(
            key: "\(body["submissionKey"] ?? "")",
            campaignKey: campaignKey,
            body: json,
            createdAt: Self.nowMs(),
            attempts: 0
        )
        var records = load()
        records.append(record)
        while records.count > Self.maxRecords {
            logDropped(records.removeFirst(), reason: "capacity")
        }
        if !save(records) {
            log.w("Survey submission could not be stored; sending it once", campaign: campaignKey)
        }
        // Marked now, so a drain running meanwhile does not send it too.
        inFlight.insert(record.key)
        Task { _ = await sendOne(record) }
    }

    /// Sends pending submissions oldest first, one at a time, until one fails.
    func drain() async {
        guard !draining, !disposed, networkMonitor.isOnline else { return }
        draining = true
        retryTask?.cancel()
        retryTask = nil
        defer { draining = false }
        while !disposed {
            guard let next = load().first(where: { !inFlight.contains($0.key) }) else { break }
            if !(await sendOne(next)) { break }
        }
    }

    /// Sends `record` and applies the outcome. Returns false when the send
    /// failed and the record was kept (the drain stops and waits).
    private func sendOne(_ record: Record) async -> Bool {
        if Self.nowMs() - record.createdAt > Self.maxAgeMs {
            remove(record.key)
            logDropped(record, reason: "age")
            return true
        }
        guard let url = URL(string: DigiaEndpoints.submission) else {
            inFlight.remove(record.key)
            return false
        }
        inFlight.insert(record.key)
        let response: NetworkResponse
        do {
            response = try await networkClient.execute(request: NetworkRequest(
                url: url,
                method: .post,
                headers: ["Content-Type": "application/json"],
                body: Data(record.body.utf8),
                connectTimeout: 10,
                readTimeout: 10
            ))
            inFlight.remove(record.key)
        } catch {
            inFlight.remove(record.key)
            // No response: never counted. Offline waits for the network.
            if disposed { return false }
            log.e("Survey submission post failed (no response)", campaign: record.campaignKey,
                  error: error, stage: .interaction, reason: TimelineReason.surveySubmissionFailed)
            failed()
            return false
        }
        if disposed { return false }
        let code = response.statusCode
        if (200...299).contains(code) {
            log.d("Survey submission posted (status=\(code))")
            remove(record.key)
            failureStreak = 0
            return true
        }
        log.e("Survey submission post failed (status=\(code))", campaign: record.campaignKey,
              stage: .interaction, reason: TimelineReason.surveySubmissionFailed,
              extras: ["http_status": String(code)])
        if !Self.isRetryable(code) {
            remove(record.key)
            logDropped(record, reason: "http_status", httpStatus: code)
            return true
        }
        var records = load()
        if let index = records.firstIndex(where: { $0.key == record.key }) {
            let attempts = records[index].attempts + 1
            if attempts >= Self.maxAttempts {
                logDropped(records.remove(at: index), reason: "attempts")
            } else {
                records[index].attempts = attempts
            }
            _ = save(records)
        }
        failed()
        return false
    }

    private static func isRetryable(_ code: Int) -> Bool {
        code >= 500 || code == 408 || code == 429 || code == 401 || code == 403 || code < 400
    }

    /// Arms the backoff timer, unless offline (the network's return sends).
    private func failed() {
        let delay = Self.backoffMs[min(failureStreak, Self.backoffMs.count - 1)]
        failureStreak += 1
        guard !disposed, networkMonitor.isOnline, retryTask == nil else { return }
        timerStarting = true
        retryTask = Task { @MainActor [weak self] in
            self?.timerStarting = false
            do {
                try await SurveyClock.sleep(nanoseconds: UInt64(delay) * 1_000_000)  // trap-safe: fixed backoff table
            } catch {
                return
            }
            guard let self, !self.disposed else { return }
            self.retryTask = nil
            await self.drain()
        }
    }

    private func logDropped(_ record: Record, reason: String, httpStatus: Int? = nil) {
        var extras = ["reason": reason]
        if let httpStatus { extras["http_status"] = String(httpStatus) }
        log.e("Survey submission dropped (\(reason))", campaign: record.campaignKey,
              stage: .interaction, reason: TimelineReason.surveySubmissionDropped, extras: extras)
    }

    private func remove(_ key: String) {
        var records = load()
        let before = records.count
        records.removeAll { $0.key == key }
        if records.count != before { _ = save(records) }
    }

    /// The stored records, oldest first. Anything unreadable is dropped with a
    /// log, never thrown.
    private func load() -> [Record] {
        guard let raw = storage.string(forKey: Self.storageKey) else { return [] }
        guard let list = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [Any] else {
            log.w("Stored survey submissions unreadable; dropped")
            return []
        }
        var records: [Record] = []
        for item in list {
            if let record = Record(json: item) {
                records.append(record)
            } else {
                log.w("Stored survey submission unreadable; dropped")
            }
        }
        return records
    }

    private func save(_ records: [Record]) -> Bool {
        if records.isEmpty {
            storage.removeObject(forKey: Self.storageKey)
            return true
        }
        guard let data = JSONSafe.data(records.map(\.json)),
              let json = String(data: data, encoding: .utf8) else { return false }
        storage.set(json, forKey: Self.storageKey)
        return true
    }

    /// One stored submission. `body` is the exact request body, re-sent unchanged.
    private struct Record {
        let key: String
        let campaignKey: String
        let body: String
        let createdAt: Int64
        var attempts: Int

        init(key: String, campaignKey: String, body: String, createdAt: Int64, attempts: Int) {
            self.key = key
            self.campaignKey = campaignKey
            self.body = body
            self.createdAt = createdAt
            self.attempts = attempts
        }

        /// Nil for anything this version cannot read. Unknown fields are ignored.
        init?(json: Any) {
            guard let map = json as? [String: Any],
                  let v = map["v"] as? NSNumber, v.intValue == SubmissionQueue.recordVersion,
                  let key = map["key"] as? String,
                  let campaignKey = map["campaignKey"] as? String,
                  let body = map["body"] as? String,
                  let createdAt = map["createdAt"] as? NSNumber,
                  let attempts = map["attempts"] as? NSNumber else { return nil }
            self.init(key: key, campaignKey: campaignKey, body: body,
                      createdAt: createdAt.int64Value, attempts: attempts.intValue)
        }

        var json: [String: Any] {
            ["v": SubmissionQueue.recordVersion, "key": key, "campaignKey": campaignKey,
             "body": body, "createdAt": createdAt, "attempts": attempts]
        }
    }
}
