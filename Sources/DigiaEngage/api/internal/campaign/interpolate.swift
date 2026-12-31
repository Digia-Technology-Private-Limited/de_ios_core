import Foundation

// MARK: - Identifier grammar
//
// A custom variable (`coupon`) or a context variable (`user.age`). Custom names are
// lowercase with no dot, so the two never collide.

// A custom variable (`coupon`) or a context variable (`user.age`): lowercase
// with no dot, or two such segments joined by one dot. Hand-rolled ASCII check
// — the same grammar the old `^[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_]...)?$`
// regex accepted, but total: no `try!`, and `Character.isLetter`/`isNumber`
// are Unicode-aware so every test is gated on `isASCII` first.
private func isIdentifier(_ s: String) -> Bool {
    let parts = s.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 1 || parts.count == 2 else { return false }
    return parts.allSatisfy(isIdentifierSegment)
}

private func isIdentifierSegment(_ part: Substring) -> Bool {
    guard let first = part.first,
          first == "_" || (first.isASCII && first.isLetter)
    else { return false }
    return part.dropFirst().allSatisfy {
        $0 == "_" || ($0.isASCII && $0.isLetter) || ($0.isASCII && $0.isNumber)
    }
}

// MARK: - Placeholder scan ({{ ... }})

// Linear single pass. The old `\{\{([\s\S]*?)\}\}` regex is quadratic on many
// `{{` with no `}}` (40k chars = 11 s, re-run on every body evaluation —
// audit H-04): lazy matching re-scans from each opener. This finds each `{{`
// once and pairs it with the first `}}` after it — the same pairing the lazy
// quantifier produces, so output on valid (and invalid) input is identical:
// an unclosable `{{` stays literal and scanning resumes after it, exactly as
// the regex engine advancing its start position does.

func interpolate(_ text: String, context: VariableContext?) -> String {
    guard text.contains("{{") else { return text }

    var result = ""
    result.reserveCapacity(text.count)
    var cursor = text.startIndex
    while let open = text.range(of: "{{", range: cursor..<text.endIndex) {
        guard let close = text.range(of: "}}", range: open.upperBound..<text.endIndex) else { break }
        result += text[cursor..<open.lowerBound]
        let inner = String(text[open.upperBound..<close.lowerBound])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if isIdentifier(inner) {
            // Single identifier — plain substitution
            result += context?.values[inner] ?? ""
        } else if let ctx = context {
            // Arithmetic expression
            result += evalArithmetic(inner, context: ctx) ?? ""
        }
        cursor = close.upperBound
    }
    result += text[cursor...]
    return result
}

// MARK: - Backward-compat shim (flat [String: String]? callers)

func interpolate(_ text: String, variables: [String: String]?) -> String {
    guard let variables, !variables.isEmpty else { return text }
    let context = VariableContext(values: variables, types: [:])
    return interpolate(text, context: context)
}
