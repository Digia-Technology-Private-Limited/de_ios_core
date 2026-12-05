import Foundation

private let log = DigiaLogger()

/// The context a game's tokens resolve against: each declared variable through the trigger
/// payload's value, else the user attribute of the same name (`user.*` binds from the
/// attributes too), else the variable's design-time fallback, else `""`. A rewards-page
/// play carries no payload variables, so it resolves from the attributes alone.
func gameVariableContext(
    schemas: [VariableSchema], payloadVariables: [String: String]?, userAttributes: [String: String]
) -> VariableContext {
    let bound = bindContextVariables(schemas, userAttributes: userAttributes)
    let runtime = userAttributes
        .merging(bound) { _, new in new }
        .merging(payloadVariables ?? [:]) { _, new in new }
    return buildVariableContext(schemas: schemas, cepVars: runtime)
}

private let tokenPattern = try! NSRegularExpression(
    pattern: #"\{\{\s*([A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)?)\s*\}\}"#)

/// Logs once, per open, the tokens in `values` that name no declared variable: they render empty.
func reportUndeclaredGameTokens(
    _ values: [[String: JSONValue]], context: VariableContext, campaignKey: String
) {
    var unknown: [String] = []
    func scan(_ value: JSONValue) {
        switch value {
        case .string(let text):
            guard text.contains("{{") else { return }
            let range = NSRange(text.startIndex..., in: text)
            for match in tokenPattern.matches(in: text, range: range) {
                guard let r = Range(match.range(at: 1), in: text) else { continue }
                let name = String(text[r])
                if context.values[name] == nil, !unknown.contains(name) { unknown.append(name) }
            }
        case .object(let object): object.values.forEach(scan)
        case .array(let items): items.forEach(scan)
        default: break
        }
    }
    values.forEach { $0.values.forEach(scan) }
    guard !unknown.isEmpty else { return }
    log.w(
        "Game text uses undeclared variables, shown empty: \(unknown.joined(separator: ", "))",
        campaign: campaignKey)
}

/// Resolves `{{ }}` tokens in the marketer's text before `init` is built, so the skin reads
/// finished `values` and `slots[].values` and never a token. Every string leaf is resolved,
/// nested objects and arrays included; other values pass through, and a value without `{{`
/// is unchanged.
func resolveGameValues(
    _ values: [String: JSONValue], context: VariableContext
) -> [String: JSONValue] {
    values.mapValues { resolveGameValue($0, context: context) }
}

/// `resolveGameValues` for each slot's values, keeping the slot's `outcomeKey`.
func resolveGameSlots(
    _ slots: [GamificationSlotConfig], context: VariableContext
) -> [GamificationSlotConfig] {
    slots.map {
        GamificationSlotConfig(
            outcomeKey: $0.outcomeKey, values: resolveGameValues($0.values, context: context))
    }
}

private func resolveGameValue(_ value: JSONValue, context: VariableContext) -> JSONValue {
    switch value {
    case .string(let text): return .string(interpolate(text, context: context))
    case .object(let object): return .object(resolveGameValues(object, context: context))
    case .array(let items): return .array(items.map { resolveGameValue($0, context: context) })
    default: return value
    }
}
