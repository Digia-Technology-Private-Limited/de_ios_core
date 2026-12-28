import Foundation

private let log = DigiaLogger("user")

private let attributesKey = "attributes"
/// Attribute changes the server has not confirmed, by user id.
private let changesKey = "attribute_changes"
private let sentHashKey = "attributes_sent_hash"

/// The attributes the host app has set, and which of them the server has not confirmed.
@MainActor
final class UserAttributes {
    /// What one request carries. Only ``settle(_:reply:outcome:)`` reads the rest.
    struct Batch {
        let fields: [String: Any]
        var hasChanges: Bool { !changes.isEmpty }
        fileprivate let owner: String
        fileprivate let changes: [String: [String: Any]]
    }

    private static let maxUsersWithChanges = 20

    private let storage: LocalStorage
    private let nowMs: () -> Int64

    /// The app's accumulated attributes. Calls merge into this rather than
    /// replacing it: no single call site knows the whole set.
    private(set) var map: [String: Any] = [:]
    /// What the server has not confirmed, by user id ("" before a login) and name: `value`, none for
    /// a removal, and `at`, none when an older version saved it. Kept over a logout.
    private var changes: [String: [String: [String: Any]]] = [:]
    /// The user an attribute set now belongs to.
    private var owner = ""
    /// The user of the last run, until the first ``resume(_:)`` or ``switchUser(from:to:)``.
    private var savedOwner: String?

    /// Read before the campaign download: a call that sets one attribute before its end would
    /// otherwise store it as the whole set.
    init(storage: LocalStorage, nowMs: @escaping () -> Int64, savedOwner: String?) {
        self.storage = storage
        self.nowMs = nowMs
        self.savedOwner = savedOwner
        map = typedAttributes(storage.json(forKey: attributesKey))
        if let saved = storage.json(forKey: changesKey) {
            changes = saved as? [String: [String: [String: Any]]] ?? [:]
        } else {
            // The first run after an update: only replay a map the older version never sent.
            if fingerprint(map) != storage.string(forKey: sentHashKey) ?? "" {
                changes[savedOwner ?? ""] = map.mapValues { ["value": $0] }
            }
            saveChanges()
        }
    }

    /// `reply` with every local change the server has not seen yet on top.
    func values(over reply: UserContext?) -> [String: Any] {
        var values = reply?.attributes ?? [:]
        if reply?.hasCompleteAttributes != true { values.merge(map) { _, local in local } }
        for (name, change) in changes[owner] ?? [:] { values[name] = attributeValue(change["value"]) }
        return values
    }

    func set(_ new: [String: Any]) -> Bool {
        let typed = typedAttributes(new)
        for key in new.keys.sorted() where typed[key] == nil {
            log.w("User attribute \"\(key)\" dropped — \(type(of: new[key] as Any)) is not String, number, Bool or [String]")
        }
        guard !typed.isEmpty else { return false }
        log.i("User attributes set (\(typed.keys.sorted().joined(separator: ", ")))")
        for (name, value) in typed { record(name, value) }
        saveChanges()
        saveMap()
        return true
    }

    func remove(_ names: [String]) {
        for name in names { record(name, nil) }
        saveChanges()
        saveMap()
    }

    private func record(_ name: String, _ value: Any?) {
        // Even identical calls in the same millisecond must survive an earlier acknowledgement.
        var change: [String: Any] = ["id": UUID().uuidString, "at": nowMs()]
        change["value"] = value
        changes[owner, default: [:]][name] = change
        map[name] = value
    }

    /// The user of the last run goes on, as far as identity knows.
    func resume(_ userId: String?) {
        if let savedOwner, savedOwner != userId { clear() }
        savedOwner = nil
        owner = userId ?? ""
        if userId != nil { adoptEarlyChanges(owner) }
    }

    /// What was set while signed out belongs to the user who signs in; before ``resume(_:)`` it can
    /// also be the restored user's.
    func switchUser(from last: String?, to userId: String?) {
        savedOwner = nil
        owner = userId ?? ""
        if let user = last ?? userId {
            adoptEarlyChanges(user)
        } else {
            changes[""] = nil
            saveChanges()
        }
        if userId == nil || (last != nil && last != userId) { clear() }
    }

    private func adoptEarlyChanges(_ userId: String) {
        guard let early = changes.removeValue(forKey: "") else { return }
        changes[userId, default: [:]].merge(early) { _, early in early }
        saveChanges()
    }

    /// Unconfirmed changes stay: they are kept by user.
    private func clear() {
        map = [:]
        storage.remove(forKey: attributesKey)
        storage.remove(forKey: sentHashKey)
    }

    func prepare(force: Bool, always: Bool) -> Batch? {
        let sent = changes[owner] ?? [:]
        // A legacy server can only store sets. Retry its pending removals at the next
        // scheduled context fetch, or immediately if the host requests them again.
        guard force || always || sent.values.contains(where: { $0["legacy"] == nil }) else { return nil }
        var fields: [String: Any] = ["attributeChangesId": UUID().uuidString]
        fields["attributeChanges"] = sent.sorted { $0.key < $1.key }.map { name, change in
            var item: [String: Any] = ["name": name, "op": change["value"] == nil ? "remove" : "set"]
            item["value"] = change["value"]
            return item
        }
        // Older servers only understand the accumulated map. New servers use the explicit list.
        if (force || !sent.isEmpty) && !map.isEmpty { fields["attributes"] = map }
        return Batch(fields: fields, owner: owner, changes: sent)
    }

    enum Outcome { case newest, overtaken, left }

    func settle(_ batch: Batch, reply: [String: Any]?, outcome: Outcome) {
        guard let reply else { return }
        let dropped = Set(reply["droppedAttributes"] as? [String] ?? [])
        let confirmed = reply["attributeChangesId"] as? String == batch.fields["attributeChangesId"] as? String
        let legacy = reply["attributeChangesId"] == nil
        let sentMap = batch.fields["attributes"] as? [String: Any]
        for (name, change) in batch.changes {
            guard let pending = changes[batch.owner]?[name],
                  pending["id"] as? String == change["id"] as? String else { continue }
            if confirmed || dropped.contains(name) || (legacy && sentMap?[name] != nil) {
                changes[batch.owner]?[name] = nil
            } else if legacy && change["value"] == nil {
                changes[batch.owner]?[name]?["legacy"] = true
            }
        }
        saveChanges()
        guard outcome == .newest else { return }
        if !dropped.isEmpty {
            log.w("User attributes rejected by the server: \(dropped.sorted().joined(separator: ", "))")
        }
        let removed = reply["removedAttributes"] as? [String] ?? []
        for name in dropped.union(removed) where changes[owner]?[name] == nil { map[name] = nil }
        saveMap()
    }

    private func saveMap() { storage.set(json: map, forKey: attributesKey) }

    private func changedAt(_ change: [String: Any]) -> Int64? { (change["at"] as? NSNumber)?.int64Value }

    private func saveChanges() {
        changes = changes.filter { !$0.value.isEmpty }
        // Users who never come back must not pile up: the one who changed something longest ago goes first.
        let latest = { (user: String) in self.changes[user]?.values.compactMap(self.changedAt).max() ?? 0 }
        while changes.count > Self.maxUsersWithChanges,
              let oldest = changes.keys.filter({ $0 != owner }).min(by: { latest($0) < latest($1) }) {
            changes[oldest] = nil
        }
        storage.set(json: changes, forKey: changesKey)
    }

    /// Matches the fingerprint persisted by 4.8.0.
    private func fingerprint(_ attributes: [String: Any]) -> String {
        attributes.keys.sorted().map { key in
            let data = try? JSONSerialization.data(withJSONObject: attributes[key] as Any, options: [.fragmentsAllowed, .sortedKeys])
            return "\(key)=\(data.flatMap { String(data: $0, encoding: .utf8) } ?? "")"
        }.joined(separator: "|")
    }
}

extension LocalStorage {
    func json(forKey key: String) -> Any? {
        data(forKey: key).flatMap { try? JSONSerialization.jsonObject(with: $0) }
    }

    func set(json: Any, forKey key: String) {
        if let data = try? JSONSerialization.data(withJSONObject: json) { set(data, forKey: key) }
    }
}
