import Foundation

/// `value` as a typed attribute: a `String`, finite number, `Bool` or string
/// list. Anything else is nil and is dropped. Integers stay integers.
func attributeValue(_ value: Any?) -> Any? {
    switch value {
    case let string as String:
        return string
    case let number as NSNumber:
        // Bool bridges to NSNumber; keep it a boolean.
        if CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue }
        if CFNumberIsFloatType(number) { return number.doubleValue.isFinite ? number.doubleValue : nil }
        return Int(exactly: number)
    case let double as Double:
        return double.isFinite ? double : nil
    case let float as Float:
        return float.isFinite ? Double(float) : nil
    case let int as Int:
        return int
    case let bool as Bool:
        return bool
    case let list as [Any]:
        let strings = list.compactMap { $0 as? String }
        return strings.count == list.count ? strings : nil
    default:
        return nil
    }
}

func typedAttributes(_ raw: Any?) -> [String: Any] {
    (raw as? [String: Any] ?? [:]).compactMapValues(attributeValue)
}

/// Only the string entries.
func stringList(_ raw: Any?) -> [String] { (raw as? [Any] ?? []).compactMap { $0 as? String } }

/// `value` as text, for a campaign to interpolate.
func attributeText(_ value: Any) -> String {
    switch value {
    case let list as [String]: return "[\(list.joined(separator: ", "))]"
    default: return "\(value)"
    }
}

/// Everything the backend knows about the current user. One request carries
/// both directions: the app's attributes go up, the campaigns this user
/// qualifies for and the attributes to interpolate come back.
struct UserContext {
    var campaigns: [String]
    var attributes: [String: Any]
    /// The user hash this reply was fetched with. With another hash the server may answer differently.
    let userHash: String?
    let expiresAtMs: Int64
    /// True when the server checked the user hash and it is right. Only then are `attributes` the values the
    /// server has for this user; otherwise it sends none.
    var verified: Bool

    func isExpired(nowMs: Int64) -> Bool { nowMs > expiresAtMs }

    var json: [String: Any] {
        var json: [String: Any] = [
            "campaigns": campaigns, "attributes": attributes, "expiresAtMs": expiresAtMs, "verified": verified,
        ]
        json["userHash"] = userHash
        return json
    }

    /// `json` is a `/userContext` reply with `expiresAtMs`, as it is saved.
    init?(json: Any?) {
        guard let map = json as? [String: Any] else { return nil }
        campaigns = stringList(map["campaigns"])
        attributes = typedAttributes(map["attributes"])
        userHash = map["userHash"] as? String
        expiresAtMs = (map["expiresAtMs"] as? NSNumber)?.int64Value ?? 0
        verified = ruleIsBool(map["verified"]) && map["verified"] as? Bool == true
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
