import Foundation

private let log = DigiaLogger("user")

private let attributesKey = "attributes"
/// Attribute changes the server has not confirmed, by user id.
private let changesKey = "attribute_changes"
private let sentHashKey = "attributes_sent_hash"
private let refusedKey = "attributes_refused"

/// The attributes the host app has set, and which of them the server has not confirmed.
@MainActor
final class UserAttributes {
    /// What one request carries. Only ``settle(_:reply:outcome:)`` reads the rest.
    struct Batch {
        let fields: [String: Any]
        fileprivate let owner: String
        fileprivate let changes: [String: [String: Any]]
        fileprivate let hash: String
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
    /// A change no request has carried yet.
    private var changesUntried = false
    /// The app's last call for each name since the launch or the user switch: `value`, none for a removal.
    private var lastCall: [String: [String: Any]] = [:]
    /// Names the server refused the last time they were sent.
    private var refused: [String]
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
        refused = storage.json(forKey: refusedKey) as? [String] ?? []
        if let saved = storage.json(forKey: changesKey) {
            changes = saved as? [String: [String: [String: Any]]] ?? [:]
        } else {
            // The first run after an update: what the older version never sent is a change of unknown age.
            if fingerprint(map) != storage.string(forKey: sentHashKey) ?? "" {
                changes[savedOwner ?? ""] = map.mapValues { ["value": $0] }
            }
            saveChanges()
        }
    }

    /// `reply` with every local change the server has not seen yet on top.
    func values(over reply: UserContext?) -> [String: Any] {
        var values = reply?.attributes ?? [:]
        // With `attributeInfo` a reply has everything; the saved copy may be older than what another phone set.
        if reply?.attributeInfo == nil { values.merge(map) { _, local in local } }
        for (name, change) in changes[owner] ?? [:] { values[name] = attributeValue(change["value"]) }
        return values
    }

    /// False when nothing was storable. `reply` is the last one, for ``isKnown(_:_:_:)``.
    func set(_ new: [String: Any], reply: UserContext?) -> Bool {
        let typed = typedAttributes(new)
        for key in new.keys.sorted() where typed[key] == nil {
            log.w("User attribute \"\(key)\" dropped — \(type(of: new[key] as Any)) is not String, number, Bool or [String]")
        }
        guard !typed.isEmpty else { return false }
        log.i("User attributes set (\(typed.keys.sorted().joined(separator: ", ")))")
        for (name, value) in typed { apply(name, value, reply) }
        saveChanges()
        saveMap()
        return true
    }

    func remove(_ name: String, reply: UserContext?) {
        log.i("User attribute removed (\(name))")
        apply(name, nil, reply)
        saveChanges()
        saveMap()
    }

    private func apply(_ name: String, _ value: Any?, _ reply: UserContext?) {
        let call = value.map { ["value": $0] } ?? [:]
        if !isKnown(name, value, reply) {
            record(name, call)
        } else if isRepeated(name, value), map[name] == nil {
            // Removed elsewhere since: a repeated call does not bring it back.
            return
        }
        lastCall[name] = call
        map[name] = value
    }

    /// Whether the server has this value, or no value for nil, as far as the phone knows. Then
    /// repeating a call at every launch is no change.
    private func isKnown(_ name: String, _ value: Any?, _ reply: UserContext?) -> Bool {
        if let change = changes[owner]?[name] ?? changes[savedOwner ?? ""]?[name] { return same(change["value"], value) }
        // A removal, a refused value, or one the app does not own is sent whatever the last reply said.
        // But many apps repeat a call on every screen, so it is sent once.
        guard value != nil, !refused.contains(name) else { return isRepeated(name, value) }
        if let reply, let info = reply.attributeInfo {
            return (info[name] as? [String: Any])?["source"] as? String == "app"
                ? same(reply.attributes[name], value) : isRepeated(name, value)
        }
        return same(map[name], value)
    }

    private func isRepeated(_ name: String, _ value: Any?) -> Bool {
        lastCall[name].map { same($0["value"], value) } ?? false
    }

    private func record(_ name: String, _ change: [String: Any]) {
        changes[owner, default: [:]][name] = change.merging(["at": nowMs()]) { _, at in at }
        changesUntried = true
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
        lastCall = [:]
        refused = []
        for key in [attributesKey, sentHashKey, refusedKey] { storage.remove(forKey: key) }
    }

    /// What the next request carries, or nil when it has nothing to say. `always` is for a request that
    /// is made in any case; `force` sends the map even if it has not changed.
    func prepare(force: Bool, always: Bool) -> Batch? {
        let hash = fingerprint(map)
        let mapChanged = hash != storage.string(forKey: sentHashKey)
        guard force || always || mapChanged || changesUntried else { return nil }
        let sent = changes[owner] ?? [:]
        changesUntried = false
        // A server that knows `attributeChanges`, also an empty list, ignores the map: it has no times,
        // so a value another phone changed since would come back.
        var fields: [String: Any] = ["attributeChangesId": UUID().uuidString]
        fields["attributeChanges"] = sent.map { name, change in
            var item: [String: Any] = ["name": name, "op": change["value"] == nil ? "remove" : "set"]
            item["value"] = change["value"]
            // Negative when the phone's clock was set back: the server then uses the arrival time.
            if let age = changedAt(change).map({ nowMs() - $0 }), age >= 0 { item["ageMs"] = age }
            return item
        }
        // The whole accumulated map, not a delta: a failed send is corrected by
        // the next one rather than leaving a key permanently missing. An empty map means
        // the app has not set any here, not that the user has none, so it is not sent.
        if mapChanged || force, !map.isEmpty { fields["attributes"] = map }
        return Batch(fields: fields, owner: owner, changes: sent, hash: hash)
    }

    /// Whose reply arrived: the current user's newest, one older than a reply already applied, or one for a
    /// user who has left. When they came back, the phone no longer has what that request carried.
    enum Outcome { case newest, overtaken, left }

    /// The request of `batch` ended. `reply` is nil when the server did not accept it.
    func settle(_ batch: Batch, reply: [String: Any]?, outcome: Outcome) {
        let dropped = (reply?["droppedAttributes"] as? [Any] ?? []).compactMap { $0 as? String }
        let sentMap = batch.fields["attributes"] as? [String: Any]
        if let reply {
            // Confirmed or refused is settled, also when the user has left, unless it was changed again
            // since. A server that does not know the id leaves the field out; it has stored the map as
            // sent. Null means not stored.
            let confirmed = reply["attributeChangesId"] as? String == batch.fields["attributeChangesId"] as? String
            let stored = reply["attributeChangesId"] == nil ? sentMap : nil
            changes[batch.owner] = changes[batch.owner]?.filter { name, change in
                let settled = stored.map { same($0[name], change["value"]) } ?? confirmed
                return !(settled || dropped.contains(name)) || batch.changes[name].map(fingerprint) != fingerprint(change)
            }
            saveChanges()
        }
        if outcome == .overtaken {
            // The server may have received this older request last. What it carried and the phone has
            // changed since counts as changed again now.
            if sentMap != nil, batch.hash != fingerprint(map) { storage.remove(forKey: sentHashKey) }
            for (name, change) in batch.changes {
                // Only the app's own call: not an imported value, nor a removal made elsewhere.
                if let last = lastCall[name], !same(last["value"], change["value"]) { record(name, last) }
            }
            saveChanges()
        } else if outcome == .newest, let reply {
            if !dropped.isEmpty {
                // A warning: a silently missing variable renders as its fallback
                // and looks like nothing is wrong.
                log.w("User attributes rejected by the server: \(dropped.joined(separator: ", "))")
            }
            refused = refused.filter { batch.changes[$0] == nil && !dropped.contains($0) } + dropped
            storage.set(json: refused, forKey: refusedKey)
            // Only a map the request carried is sent; an empty one never is.
            if sentMap != nil || batch.hash.isEmpty { storage.set(batch.hash, forKey: sentHashKey) }
            // Removed elsewhere: gone here too, without a request for it.
            let removed = (reply["removedAttributes"] as? [Any] ?? []).compactMap { $0 as? String }
                .filter { map[$0] != nil && changes[owner]?[$0] == nil }
            guard !removed.isEmpty else { return }
            let wasSent = storage.string(forKey: sentHashKey) == fingerprint(map)
            for name in removed { map[name] = nil }
            saveMap()
            if wasSent { storage.set(fingerprint(map), forKey: sentHashKey) }
        }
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

    private func same(_ a: Any?, _ b: Any?) -> Bool {
        a.map { fingerprint(["": $0]) } == b.map { fingerprint(["": $0]) }
    }

    /// A stable fingerprint of what we last sent. Sorted, so a reordered map
    /// is not mistaken for a change.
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
