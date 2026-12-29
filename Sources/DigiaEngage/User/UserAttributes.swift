import Foundation

private let log = DigiaLogger("user")

private let attributesKey = "attributes"
/// Attribute changes the server has not confirmed, by user id.
private let changesKey = "attribute_changes"
/// Written by 4.8.0 and older: the fingerprint of the map the server had.
private let sentHashKey = "attributes_sent_hash"

/// What one request says about the attributes.
struct AttributeBatch {
    let fields: [String: Any]
    var hasChanges: Bool { !changes.isEmpty }
    fileprivate let owner: String
    fileprivate let changes: [String: [String: Any]]
}

/// The attributes the host app has set, and which of them the server has not confirmed.
@MainActor
final class UserAttributes {
    private static let maxUsersWithChanges = 20

    private let storage: LocalStorage
    private let nowMs: () -> Int64

    /// The user an attribute set now belongs to. Nil while signed out.
    private(set) var owner: String?
    /// The app's accumulated attributes. Calls merge into this rather than
    /// replacing it: no single call site knows the whole set.
    private(set) var saved: [String: Any] = [:]
    /// What the server has not confirmed, by user id ("" while signed out) and name. An entry holds
    /// `value`, none for a removal; `id` and `at`; and `sent` once a server answered without
    /// confirming it. Kept over a logout.
    private var changes: [String: [String: [String: Any]]] = [:]
    private var pending: [String: [String: Any]] {
        get { changes[owner ?? ""] ?? [:] }
        set { changes[owner ?? ""] = newValue }
    }

    init(storage: LocalStorage, nowMs: @escaping () -> Int64) {
        self.storage = storage
        self.nowMs = nowMs
    }

    /// Reads what earlier runs saved for `userId`.
    func load(_ userId: String?) {
        owner = userId
        saved = typedAttributes(storage.json(forKey: attributesKey))
        if let stored = storage.json(forKey: changesKey) {
            // A malformed entry costs only itself, not every user's unsent changes.
            changes = (stored as? [String: Any] ?? [:]).mapValues { entries in
                (entries as? [String: Any] ?? [:]).compactMapValues { entry in
                    guard let change = entry as? [String: Any] else { return nil }
                    let isValid = change["value"] == nil
                        ? change["id"] is String : attributeValue(change["value"]) != nil
                    return isValid ? change : nil
                }
            }
            return
        }
        // The first run after an update: a map the older version never sent holds unsent changes.
        if fingerprint(saved) != storage.string(forKey: sentHashKey) ?? "" {
            pending = saved.mapValues { ["value": $0] }
        }
        save()
        storage.remove(forKey: sentHashKey)
    }

    /// What was set while signed out goes to the user who signs in; a logout drops it.
    /// The previous user's unconfirmed changes stay, for their return.
    func switchUser(to userId: String?) {
        if userId == nil || (owner != nil && owner != userId) { saved = [:] }
        owner = userId
        if let signedOut = changes.removeValue(forKey: ""), userId != nil {
            pending.merge(signedOut) { _, new in new }
        }
        save()
    }

    /// The values of `context`, with every change the server has not confirmed on top.
    func values(over context: UserContext?) -> [String: Any] {
        var values = context?.attributes ?? [:]
        if context?.hasCompleteAttributes != true { values.merge(saved) { _, local in local } }
        for (name, change) in pending { values[name] = attributeValue(change["value"]) }
        return values
    }

    /// False when nothing was storable.
    func set(_ new: [String: Any]) -> Bool {
        let typed = typedAttributes(new)
        for key in new.keys.sorted() where typed[key] == nil {
            log.w("User attribute \"\(key)\" dropped — \(type(of: new[key] as Any)) is not String, number, Bool or [String]")
        }
        guard !typed.isEmpty else { return false }
        log.i("User attributes set (\(typed.keys.sorted().joined(separator: ", ")))")
        for (name, value) in typed { record(name, value) }
        save()
        return true
    }

    /// False when `names` is empty.
    func remove(_ names: [String]) -> Bool {
        guard !names.isEmpty else { return false }
        for name in names { record(name, nil) }
        save()
        return true
    }

    private func record(_ name: String, _ value: Any?) {
        // The id tells an identical later call from this one, so that a reply confirms only what it was sent.
        var change: [String: Any] = ["id": UUID().uuidString, "at": nowMs()]
        change["value"] = value
        pending[name] = change
        saved[name] = value
    }

    /// What to send now. Nil when the server knows it all and neither `force` nor an expired
    /// context (`isDue`) asks for a request.
    func prepare(force: Bool, isDue: Bool) -> AttributeBatch? {
        let pending = pending
        // A change that a server left unconfirmed goes along with a later request, but does not start one.
        guard force || isDue || pending.values.contains(where: { $0["sent"] == nil }) else { return nil }
        var fields: [String: Any] = ["attributeChangesId": UUID().uuidString]
        fields["attributeChanges"] = pending.sorted { $0.key < $1.key }.map { name, change in
            var item: [String: Any] = ["name": name, "op": change["value"] == nil ? "remove" : "set"]
            item["value"] = change["value"]
            return item
        }
        // For a server that does not know the changes. Never empty: that reads as "remove them all".
        if (force || !pending.isEmpty) && !saved.isEmpty { fields["attributes"] = saved }
        return AttributeBatch(fields: fields, owner: owner ?? "", changes: pending)
    }

    /// Takes the `reply` to `batch`. `isCurrent` is false when its user has left or a newer reply is in use:
    /// then it only confirms changes.
    func settle(_ batch: AttributeBatch, reply: [String: Any], isCurrent: Bool) {
        let dropped = Set((reply["droppedAttributes"] as? [Any] ?? []).compactMap { $0 as? String })
        let confirmed = reply["attributeChangesId"] as? String == batch.fields["attributeChangesId"] as? String
        // A server that does not know the changes stored the map. (A null id: it could not store the changes.)
        let storedMap = reply["attributeChangesId"] == nil ? batch.fields["attributes"] as? [String: Any] : nil
        for (name, change) in batch.changes
        where changes[batch.owner]?[name]?["id"] as? String == change["id"] as? String {
            if confirmed || dropped.contains(name) || storedMap?[name] != nil {
                changes[batch.owner]?[name] = nil
            } else {
                changes[batch.owner]?[name]?["sent"] = true
            }
        }
        if isCurrent {
            if !dropped.isEmpty {
                log.w("User attributes rejected by the server: \(dropped.sorted().joined(separator: ", "))")
            }
            let removed = (reply["removedAttributes"] as? [Any] ?? []).compactMap { $0 as? String }
            for name in dropped.union(removed) where pending[name] == nil { saved[name] = nil }
        }
        save()
    }

    private func save() {
        changes = changes.filter { !$0.value.isEmpty }
        // Users who never come back must not pile up: the one who changed something longest ago goes first.
        let latest = { (user: String) in
            self.changes[user]?.values.compactMap { ($0["at"] as? NSNumber)?.int64Value }.max() ?? 0
        }
        while changes.count > Self.maxUsersWithChanges,
              let oldest = changes.keys.filter({ $0 != owner ?? "" }).min(by: { latest($0) < latest($1) }) {
            changes[oldest] = nil
        }
        storage.set(json: changes, forKey: changesKey)
        storage.set(json: saved, forKey: attributesKey)
    }

    /// As 4.8.0 wrote it.
    private func fingerprint(_ attributes: [String: Any]) -> String {
        attributes.keys.sorted().map { key in
            let data = try? JSONSerialization.data(withJSONObject: attributes[key] as Any, options: .fragmentsAllowed)
            return "\(key)=\(data.flatMap { String(data: $0, encoding: .utf8) } ?? "")"
        }.joined(separator: "|")
    }
}
