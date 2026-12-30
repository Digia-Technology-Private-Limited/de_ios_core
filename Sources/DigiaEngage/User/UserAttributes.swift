import Foundation

private let attributesKey = "attributes"
private let changesKey = "attribute_changes"

/// A nil `value` removes the attribute.
final class AttributeChange {
    let value: Any?
    init(_ value: Any?) { self.value = value }
}

struct AttributeBatch {
    let fields: [String: Any]
    let changes: [String: AttributeChange]
}

/// The app's attributes of the current user, on this phone: the saved map, and the changes the server
/// has not confirmed.
@MainActor
final class UserAttributes {
    private let storage: LocalStorage

    /// Calls merge into this rather than replacing it: no single call site knows the whole set, so
    /// a cart screen sending cartValue must not wipe the plan that auth set.
    private(set) var saved: [String: Any] = [:]

    /// By attribute name.
    private var changes: [String: AttributeChange] = [:]

    init(storage: LocalStorage) { self.storage = storage }

    func load() {
        // Earlier SDK versions kept a copy of the values here.
        storage.remove(forKey: "attributes_sent_hash")
        saved = typedAttributes(storage.json(forKey: attributesKey))
        changes = (storage.json(forKey: changesKey) as? [String: Any] ?? [:]).compactMapValues { stored in
            let value = attributeValue(stored)
            return value != nil || stored is NSNull ? AttributeChange(value) : nil
        }
    }

    func clear() {
        changes = [:]
        save([:])
    }

    /// What the backend merged, with the unconfirmed changes on top. Where that is not all the server
    /// holds, the app's own attributes go on top as well.
    func values(over context: UserContext?) -> [String: Any] {
        var values = context?.attributes ?? [:]
        if context?.hasCompleteAttributes != true { values.merge(saved) { $1 } }
        for (name, change) in changes { values[name] = change.value }
        return values
    }

    /// A nil in `typed` removes. A value that `fresh`, the server's recent answer, already has is not a change.
    func change(_ typed: [String: Any?], fresh: UserContext?) {
        let known = fresh.map { values(over: $0) } ?? [:]
        var next = saved
        for (name, value) in typed {
            if value == nil || !isSame(known[name], value) { changes[name] = AttributeChange(value) }
            next[name] = value
        }
        save(next)
    }

    /// What to send now, or nil when no change waits and the request `isDue` for no other reason.
    func prepare(isDue: Bool) -> AttributeBatch? {
        guard isDue || !changes.isEmpty else { return nil }
        let list = changes.sorted { $0.key < $1.key }.map { name, change in
            var item: [String: Any] = ["name": name, "op": change.value == nil ? "remove" : "set"]
            item["value"] = change.value
            return item
        }
        return AttributeBatch(
            fields: ["attributeChangesId": UUID().uuidString, "attributeChanges": list], changes: changes)
    }

    /// Takes in the server's `reply` to `batch`.
    func settle(_ batch: AttributeBatch, reply: [String: Any]) {
        // Not stored: the changes go again with the next refresh.
        guard reply["attributeChangesId"] as? String == batch.fields["attributeChangesId"] as? String else { return }
        // One changed again since stays.
        for (name, change) in batch.changes where changes[name] === change { changes[name] = nil }
        // Refused for good, such as over the limit, or removed elsewhere.
        let gone = stringList(reply["droppedAttributes"]) + stringList(reply["removedAttributes"])
        save(saved.filter { !gone.contains($0.key) || changes[$0.key] != nil })
    }

    private func save(_ map: [String: Any]) {
        saved = map
        // First: an app killed between the two writes still sends the change.
        storage.set(json: changes.mapValues { $0.value ?? NSNull() }, forKey: changesKey)
        storage.set(json: map, forKey: attributesKey)
    }

    /// Storage and the server give 30.0 back as 30.
    private func isSame(_ a: Any?, _ b: Any?) -> Bool {
        ruleIsBool(a) == ruleIsBool(b) && (a as AnyObject).isEqual(b)
    }
}
