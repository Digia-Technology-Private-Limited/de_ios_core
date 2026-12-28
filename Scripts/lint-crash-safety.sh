#!/usr/bin/env bash
# lint-crash-safety.sh — fail on CPU-trap-producing operators in production code.
#
# A Swift runtime trap (`!` on nil, `as!` on the wrong type, `try!`, `Int(nan)`)
# is `brk #1`: uncatchable by design and fatal inside a host app. SwiftLint's
# force_unwrapping misses `)!` call-result unwraps and IUO declarations, so
# this script is the real enforcement (SwiftLint's `.swiftlint.yml` ban is the
# complement).
#
# Fails on:
#   - `!` force unwrap, `as!`, `try!` in Sources/ (except the ALLOWLIST below)
#   - `fatalError` / `precondition(` outside the allowlist
#   - `JSONSerialization.data(` not routed through `JSONSafe` — i.e. anywhere
#     except `api/internal/utils/JSONSafe.swift`, or a call site whose
#     previous 8 lines hold an `isValidJSONObject` pre-guard
# and, unless marked `// trap-safe: <why>` or listed in the baseline:
#   - `Int(x)`, `Int64(x)`, `UInt64(x)` and siblings of a non-literal that may
#     be floating point (a line scan over-reports; use `DigiaSafe`)
#   - `Dictionary(uniqueKeysWithValues:)`, `assumeIsolated`, `unowned`
#   - `removeFirst()` / `removeLast()` with no guard in the 8 lines above
#
# `// trap-safe:` counts on the line or in the comment block right above it.
# Scripts/crash-safety-baseline.txt holds older uses nobody has judged yet
# (path|rule|line text): moving such a line is fine, copying it is not.
#
# String literals are blanked (interpolation code is kept) and `//` comments
# are stripped only outside strings, so `https://` and `"...!"` neither hide
# nor cause violations.
#
# Usage: ./Scripts/lint-crash-safety.sh                   check
#        ./Scripts/lint-crash-safety.sh --write-baseline  accept what is there (review the diff)
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
exec python3 - "$@" <<'EOF'
import collections, pathlib, re, sys

SOURCES = pathlib.Path("Sources")
BASELINE = pathlib.Path("Scripts/crash-safety-baseline.txt")

# (path substring, line substring, reason) — every entry is load-bearing; the
# script also fails if an entry matches nothing (stale entry).
ALLOWLIST = [
    ("RewardsPageURL.swift", 'URL(string: "https://rewards', "hard-coded literal, always parses"),
    ("SDKInstance.swift", "var floaterOrchestrator: FloaterOrchestrator!", "set once in init(), never reassigned"),
    ("SDKInstance.swift", "var floaterStoryOrchestrator: FloaterStoryOrchestrator!", "set once in init(), never reassigned"),
    ("SDKInstance.swift", "var events: EngageEventEmitter!", "set once in init(), never reassigned"),
    ("GameWebViewHost.swift", "WKNavigation!", "Apple WebKit delegate signature, not ours to change"),
    ("RewardsPageViewController.swift", "WKNavigation!", "Apple WebKit delegate signature, not ours to change"),
    ("RewardsPageViewController.swift", 'fatalError("init(coder:)', "standard UIKit unavailable-path"),
    ("DigiaHostViewController.swift", 'fatalError("init(coder:)', "standard UIKit unavailable-path"),
]

BANG = re.compile(r'[\]A-Za-z0-9_)?"]!(?:$|[^=])')
INT_CALL = re.compile(r"(?<![\w.])(?:Swift\.)?U?Int(?:8|16|32|64)?\(")
# Arguments that cannot trap or are not floating point: literals, the total
# initialisers, string parsing and `.max` / `.min`.
SAFE_ARGUMENT = re.compile(
    r'\s*(?:-?(?:0[xbo])?[0-9][0-9_a-fA-F.]*\s*$|(?:ascii|exactly|truncatingIfNeeded|clamping|bitPattern):'
    r'|String\(|"|U?Int(?:8|16|32|64)?\.(?:max|min)\s*$)|.*\bradix:')
REMOVE = re.compile(r"([\w.?]*\w)\??\.remove(?:First|Last)\(\)")


def blank(line):
    """The line's code: strings blanked (interpolations kept), comment dropped."""
    res, i, n = [], 0, len(line)
    instr, interp = False, 0
    while i < n:
        c = line[i]
        if instr:
            if c == "\\" and i + 1 < n and line[i + 1] == "(":
                res.append("\\(")
                i += 2
                interp += 1
                continue
            if c == "\\":
                res.append("  " if i + 1 < n else " ")
                i += 2
                continue
            if c == '"' and interp == 0:
                instr = False
                res.append('"')
            elif c == "(" and interp > 0:
                interp += 1
                res.append(c)
            elif c == ")" and interp > 0:
                interp -= 1
                res.append(c)
            else:
                res.append(" " if interp == 0 else c)
        elif c == '"':
            instr = True
            res.append('"')
        elif c == "/" and i + 1 < n and line[i + 1] == "/":
            break
        else:
            res.append(c)
        i += 1
    return "".join(res)


def argument(code, start):
    """The text of the call opened just before `start`; the rest of the line if it goes on."""
    depth = 1
    for i in range(start, len(code)):
        depth += {"(": 1, ")": -1}.get(code[i], 0)
        if depth == 0:
            return code[start:i]
    return code[start:]


def trap_safe(lines, i):
    if "// trap-safe:" in lines[i]:
        return True
    i -= 1
    while i >= 0 and lines[i].lstrip().startswith("//"):
        if "trap-safe:" in lines[i]:
            return True
        i -= 1
    return False


def new_rules(path, code, before):
    if not path.endswith("api/internal/utils/DigiaSafe.swift"):
        if any(not SAFE_ARGUMENT.match(argument(code, m.end())) for m in INT_CALL.finditer(code)):
            yield "int_conversion"
    if "uniqueKeysWithValues" in code:
        yield "unique_keys"
    if "assumeIsolated" in code:
        yield "assume_isolated"
    if re.search(r"\bunowned\b", code):
        yield "unowned"
    for match in REMOVE.finditer(code):
        guard = re.compile(
            r"(?<![\w.])" + re.escape(match.group(1)) + r"\??\.(isEmpty|count|first|last|hasPrefix|hasSuffix)\b")
        if not any(guard.search(line) for line in before + [code]):
            yield "unguarded_remove"
            break


write = "--write-baseline" in sys.argv[1:]
baseline = collections.Counter()
if BASELINE.exists() and not write:
    baseline.update(l for l in BASELINE.read_text().splitlines() if l and not l.startswith("#"))

failures, matched, accepted = 0, set(), []
for file in sorted(SOURCES.rglob("*.swift")):
    path = file.as_posix()
    lines = file.read_text().split("\n")
    codes = []
    for i, raw in enumerate(lines):
        code = blank(raw)
        before = codes[-8:]
        codes.append(code)
        kinds = [name for name, hit in (
            ("force_unwrap", BANG.search(code)),
            ("force_cast_try", "as!" in code or "try!" in code),
            ("explicit_trap", "fatalError" in code or "precondition(" in code),
        ) if hit]
        if kinds:
            entry = next((e for e in ALLOWLIST if e[0] in path and e[1] in raw), None)
            if entry:
                matched.add(entry)
            else:
                failures += 1
                for kind in kinds:
                    print(f"crash-safety[{kind}] {path}:{i + 1}: {raw}")
        if ("JSONSerialization.data(" in code and "api/internal/utils/JSONSafe.swift" not in path
                and not any("isValidJSONObject" in line for line in before)):
            failures += 1
            print(f"crash-safety[json_encode] {path}:{i + 1}: "
                  f"route through JSONSafe.data (or pre-guard isValidJSONObject): {raw}")
        for rule in new_rules(path, code, before):
            if trap_safe(lines, i):
                continue
            key = f"{path}|{rule}|{raw.strip()}"
            accepted.append(key)
            if write:
                continue
            if baseline[key] > 0:
                baseline[key] -= 1
                continue
            failures += 1
            print(f"crash-safety[{rule}] {path}:{i + 1}: {raw}")

for entry in ALLOWLIST:
    if entry not in matched:
        failures += 1
        print(f"crash-safety[stale_allowlist] allowlist entry matched nothing (remove it): {'|'.join(entry)}")

if write:
    BASELINE.write_text(
        "# Older uses nobody has judged yet. Written by lint-crash-safety.sh --write-baseline; do not add by hand.\n"
        + "".join(key + "\n" for key in accepted))
    print(f"crash-safety: baseline written, {len(accepted)} entries")

if failures:
    print(f"crash-safety: {failures} violation(s)")
    sys.exit(1)
print("crash-safety: clean")
EOF
