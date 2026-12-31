import Foundation

private let attributesKey = "attributes"
private let sentKey = "attributes_sent_hash"
private let changesKey = "attribute_changes"

/// One attribute the app set or removed. A nil `value` means removed.
final class AttributeChange {
    let value: Any?
    init(_ value: Any?) { self.value = value }
}

/// The changes that go to the server in one request: as JSON, and as the objects they were built from.
struct AttributeSyncRequest {
    let fields: [String: Any]
    let changes: [String: AttributeChange]
}

/// The current user's attributes on this phone, such as `plan = gold`.
///
/// It keeps two lists, both saved to disk:
/// - ``setByApp``: every attribute the app has set.
/// - `unconfirmedChanges`: what the app set or removed and the server has not saved yet. These are sent
///   again until the server confirms them, so a change made offline is not lost.
@MainActor
final class UserAttributes {
    private let storage: LocalStorage

    /// A new call adds to these and never replaces them all: a cart screen that sets `cartValue` must not lose `plan`.
    private(set) var setByApp: [String: Any] = [:]

    /// By attribute name.
    private var unconfirmedChanges: [String: AttributeChange] = [:]

    init(storage: LocalStorage) { self.storage = storage }

    func loadFromDisk() {
        setByApp = typedAttributes(storage.json(forKey: attributesKey))
        // Older versions kept a copy of what they sent. Anything else may still be offline.
        if !setByApp.isEmpty, storage.data(forKey: changesKey) == nil {
            unconfirmedChanges = storage.string(forKey: sentKey) == asLastSent(setByApp) ? [:] : setByApp.mapValues(AttributeChange.init)
            saveToDisk(setByApp)
            storage.remove(forKey: sentKey)
            return
        }
        let savedChanges = storage.json(forKey: changesKey) as? [String: Any] ?? [:]
        unconfirmedChanges = savedChanges.compactMapValues { raw in
            let value = attributeValue(raw)
            return value != nil || raw is NSNull ? AttributeChange(value) : nil
        }
    }

    func clear() {
        unconfirmedChanges = [:]
        setByApp = [:]
        storage.remove(forKey: changesKey)
        storage.remove(forKey: attributesKey)
        storage.remove(forKey: sentKey)
    }

    /// The attributes that campaigns and rules see now: the server's values for a verified user, or what the
    /// app set on this phone for anyone else. Changes the server has not confirmed yet go on top.
    func currentValues(_ serverContext: UserContext?) -> [String: Any] {
        var values = serverContext?.attributes ?? [:]
        if serverContext?.verified != true { values.merge(setByApp) { $1 } }
        for (name, change) in unconfirmedChanges { values[name] = change.value }
        return values
    }

    /// Remembers what the app just set. A nil value in `newValues` removes the attribute.
    ///
    /// A value the server already has is not sent again. We only know that when its last reply is still
    /// recent, so `recentContext` is nil when that reply has expired.
    func recordChanges(_ newValues: [String: Any?], recentContext: UserContext?) {
        let knownByServer = recentContext.map { currentValues($0) } ?? [:]
        var updated = setByApp
        for (name, value) in newValues {
            let isNew = value == nil || !isSameValue(knownByServer[name], value)
            if isNew { unconfirmedChanges[name] = AttributeChange(value) }
            updated[name] = value
        }
        saveToDisk(updated)
    }

    /// The next request to the server, or nil when no change waits and the user's context is not due for a refresh.
    func buildSyncRequest(isRefreshDue: Bool) -> AttributeSyncRequest? {
        guard isRefreshDue || !unconfirmedChanges.isEmpty else { return nil }
        let changes = unconfirmedChanges.sorted { $0.key < $1.key }.map { name, change in
            var item: [String: Any] = ["name": name, "op": change.value == nil ? "remove" : "set"]
            item["value"] = change.value
            return item
        }
        return AttributeSyncRequest(fields: ["attributeChanges": changes], changes: unconfirmedChanges)
    }

    /// Forgets the changes that the server confirmed in its `reply` to `request`.
    func applyServerReply(_ request: AttributeSyncRequest, reply: [String: Any]) {
        // The server could not save them, or is too old to know them. They stay and go with the next request.
        guard !request.changes.isEmpty, ruleIsBool(reply["attributesSaved"]), reply["attributesSaved"] as? Bool == true else { return }
        // If the app changed one again while the request was out, the newer change still has to be sent.
        for (name, sent) in request.changes where unconfirmedChanges[name] === sent { unconfirmedChanges[name] = nil }
        // The server refused these for good, for example because the user has too many attributes.
        let refused = stringList(reply["droppedAttributes"]).filter { unconfirmedChanges[$0] == nil }
        saveToDisk(setByApp.filter { !refused.contains($0.key) })
    }

    private func saveToDisk(_ attributes: [String: Any]) {
        setByApp = attributes
        // Changes first: if the app is killed between the two writes, the change is still sent.
        storage.set(json: unconfirmedChanges.mapValues { $0.value ?? NSNull() }, forKey: changesKey)
        storage.set(json: attributes, forKey: attributesKey)
    }

    private func asLastSent(_ attributes: [String: Any]) -> String {
        attributes.keys.sorted().map { key in
            let data = try? JSONSerialization.data(withJSONObject: attributes[key] as Any, options: .fragmentsAllowed)
            return "\(key)=\(data.flatMap { String(data: $0, encoding: .utf8) } ?? "")"
        }.joined(separator: "|")
    }

    /// 30 and 30.0 are the same: storage and the server return either one.
    private func isSameValue(_ a: Any?, _ b: Any?) -> Bool {
        ruleIsBool(a) == ruleIsBool(b) && (a as AnyObject).isEqual(b)
    }
}
