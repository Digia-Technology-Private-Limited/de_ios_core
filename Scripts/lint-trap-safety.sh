#!/usr/bin/env bash
# lint-trap-safety.sh — fail on CPU-trap-producing operators in production code.
#
# A Swift runtime trap (`!` on nil, `as!` on the wrong type, `try!`) is `brk #1`:
# uncatchable by design and fatal inside a host app. SwiftLint's
# force_unwrapping misses `)!` call-result unwraps and IUO declarations, so
# this script is the real enforcement (SwiftLint's `.swiftlint.yml` ban is the
# complement). The throws toolkit (`api/internal/shield/Throws.swift`) is the
# replacement; `// trap-safe: <why>` marks provably-safe sites inline.
#
# Fails on:
#   - `!` force unwrap, `as!`, `try!` in Sources/ (except the ALLOWLIST below)
#   - `fatalError` / `precondition(` outside the allowlist
#   - `JSONSerialization.data(` not routed through `JSONSafe` — i.e. anywhere
#     except `api/internal/utils/JSONSafe.swift`, or a call site whose
#     previous 3 lines hold an `isValidJSONObject` pre-guard
#
# String literals are blanked (interpolation code is kept) and `//` comments
# are stripped only outside strings, so `https://` and `"...!"` neither hide
# nor cause violations. Needs python3 (the repo's other Scripts use it too).
#
# Usage: ./Scripts/lint-trap-safety.sh
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="$ROOT/Sources"

# path-substring | line-substring | reason — every entry is load-bearing; the
# script also fails if an entry matches nothing (stale entry).
ALLOWLIST=(
  'RewardsPageURL.swift|URL(string: "https://rewards|hard-coded literal, always parses'
  'SDKInstance.swift|var floaterOrchestrator: FloaterOrchestrator!|set once in init(), never reassigned'
  'SDKInstance.swift|var floaterStoryOrchestrator: FloaterStoryOrchestrator!|set once in init(), never reassigned'
  'SDKInstance.swift|var events: EngageEventEmitter!|set once in init(), never reassigned'
  'GameWebViewHost.swift|WKNavigation!|Apple WebKit delegate signature, not ours to change'
  'RewardsPageViewController.swift|WKNavigation!|Apple WebKit delegate signature, not ours to change'
  'RewardsPageViewController.swift|fatalError("init(coder:)|standard UIKit unavailable-path (@available(*, unavailable))'
  'DigiaHostViewController.swift|fatalError("init(coder:)|standard UIKit unavailable-path (@available(*, unavailable))'
)

failures=0
matched_tmp="$(mktemp)"
trap 'rm -f "$matched_tmp"' EXIT

# allowlisted <relpath> <rawline> — records the matching full entry.
allowlisted() {
  local rel="$1" raw="$2" entry rest pathpart linepart
  for entry in "${ALLOWLIST[@]}"; do
    rest="${entry#*|}"
    pathpart="${entry%%|*}"
    linepart="${rest%%|*}"
    if [[ "$rel" == *"$pathpart"* && "$raw" == *"$linepart"* ]]; then
      printf '%s\n' "$entry" >> "$matched_tmp"
      return 0
    fi
  done
  return 1
}

# Strip comments / blank strings with python3, keep line numbers and
# interpolation code. Output: "<lineno>\t<code>".
preprocess() {
  python3 - "$1" <<'PYEOF'
import sys
path = sys.argv[1]
out = []
with open(path) as f:
    for lineno, line in enumerate(f, 1):
        line = line.rstrip('\n')
        res, i, n = [], 0, len(line)
        instr, interp = False, 0
        while i < n:
            c = line[i]
            if instr:
                if c == '\\' and i + 1 < n and line[i + 1] == '(':
                    res.append('\\('); i += 2; interp += 1; continue
                if c == '\\':
                    res.append(' '); i += 1
                    if i < n:
                        res.append(' '); i += 1
                    continue
                if c == '"' and interp == 0:
                    instr = False; res.append('"')
                elif c == '(' and interp > 0:
                    interp += 1; res.append(c)
                elif c == ')' and interp > 0:
                    interp -= 1; res.append(c)
                else:
                    res.append(' ' if interp == 0 else c)
            else:
                if c == '"':
                    instr = True; res.append('"')
                elif c == '/' and i + 1 < n and line[i + 1] == '/':
                    break
                else:
                    res.append(c)
            i += 1
        out.append(f"{lineno}\t{''.join(res)}")
print('\n'.join(out))
PYEOF
}

while IFS= read -r -d '' file; do
  rel="${file#"$ROOT"/}"
  bang_eol='[]A-Za-z0-9_)?"]!$'
  bang_mid='[]A-Za-z0-9_)?"]![^=]'
  prev=()
  while IFS=$'\t' read -r lineno code; do
    raw="$(sed -n "${lineno}p" "$file")"
    is_bang=0; is_cast=0; is_trap=0; is_json=0
    if [[ "$code" =~ $bang_eol ]]; then is_bang=1; fi
    if [[ "$code" =~ $bang_mid ]]; then is_bang=1; fi
    if [[ "$code" == *'as!'* || "$code" == *'try!'* ]]; then is_cast=1; fi
    if [[ "$code" == *'fatalError'* || "$code" == *'precondition('* ]]; then is_trap=1; fi
    if [[ "$code" == *'JSONSerialization.data('* ]]; then is_json=1; fi
    if [[ "$is_bang" == 1 || "$is_cast" == 1 || "$is_trap" == 1 ]]; then
      if ! allowlisted "$rel" "$raw"; then
        if [[ "$is_bang" == 1 ]]; then echo "trap-safety[force_unwrap] $rel:$lineno: $raw"; fi
        if [[ "$is_cast" == 1 ]]; then echo "trap-safety[force_cast_try] $rel:$lineno: $raw"; fi
        if [[ "$is_trap" == 1 ]]; then echo "trap-safety[explicit_trap] $rel:$lineno: $raw"; fi
        failures=$((failures + 1))
      fi
    fi
    if [[ "$is_json" == 1 ]]; then
      # Pre-guarded sites name `isValidJSONObject` within the 8 lines above.
      guarded=0
      for p in "${prev[@]}"; do
        if [[ "$p" == *'isValidJSONObject'* ]]; then guarded=1; break; fi
      done
      if [[ "$rel" != *'api/internal/utils/JSONSafe.swift'* && "$guarded" == 0 ]]; then
        echo "trap-safety[json_encode] $rel:$lineno: route through JSONSafe.data (or pre-guard isValidJSONObject): $raw"
        failures=$((failures + 1))
      fi
    fi
    prev+=("$code")
    if [[ "${#prev[@]}" -gt 8 ]]; then prev=("${prev[@]:1}"); fi
  done < <(preprocess "$file")
done < <(find "$SRC" -name '*.swift' -print0)

# Stale-allowlist check: every entry must have matched at least once.
while IFS= read -r entry; do
  if ! grep -qFx "$entry" "$matched_tmp" 2>/dev/null; then
    echo "trap-safety[stale_allowlist] allowlist entry matched nothing (remove it): $entry"
    failures=$((failures + 1))
  fi
done < <(printf '%s\n' "${ALLOWLIST[@]}")

if [[ "$failures" -gt 0 ]]; then
  echo "trap-safety: $failures violation(s)"
  exit 1
fi
echo "trap-safety: clean"
