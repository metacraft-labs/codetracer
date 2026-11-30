#!/usr/bin/env bash
# Contract for scripts/sync-platform-lock-pins.sh, over copies of this
# checkout's committed locks:
#   (1) positive control: after a sync the pair passes check-platform-lock-pins.sh;
#   (2) a drift planted in repro.lock fails the check, the sync moves exactly that
#       entry's revision and integrity, and the check then passes;
#   (3) nothing else in the native file changes: parsed, every other field and
#       every other entry is equal, and the bytes differ only on that line;
#   (4) a second sync moves nothing;
#   (5) an entry only the native file has is left alone;
#   (6) a native file in the old one-line layout is synced the same way;
#   (7) a missing lock is a usage error (exit 2).
# Run: bash scripts/test-sync-platform-lock-pins.sh
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SYNC="$ROOT/scripts/sync-platform-lock-pins.sh"
CHECK="$ROOT/scripts/check-platform-lock-pins.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
failures=0
ok() { printf '  ok   %s\n' "$1"; }
bad() {
	printf '  FAIL %s\n' "$1"
	failures=$((failures + 1))
}

cp "$ROOT/repro.lock" "$work/canonical.lock"
cp "$ROOT/locks/arm64-macosx.lock" "$work/native.lock"

# (1)
bash "$SYNC" "$work/native.lock" "$work/canonical.lock" >/dev/null
if bash "$CHECK" "$work/native.lock" "$work/canonical.lock" >/dev/null 2>&1; then
	ok "(1) after a sync the two locks pin the same revisions"
else
	bad "(1) the check fails right after a sync"
fi
cp "$work/native.lock" "$work/native.synced"

# (2) Plant a drift: a non-self entry both files name gets a new revision.
target="$(
	python3 - "$work/canonical.lock" "$work/native.lock" <<'PY'
import re, sys
recs = lambda t: {dict(re.findall(r'(\w+) = "([^"]*)"', r)).get("name"): r
                  for r in re.findall(r'\{[^{}]*\}', re.search(r'^deps = \[(.*?)\]$', t, re.M | re.S).group(1))
                  if 'self = "true"' not in r}
a, b = recs(open(sys.argv[1]).read()), recs(open(sys.argv[2]).read())
print(sorted(set(a) & set(b))[0])
PY
)"
python3 - "$work/canonical.lock" "$target" <<'PY'
import re, sys
path, name = sys.argv[1], sys.argv[2]
t = open(path).read()
# Within `deps` only: `packages` records carry the same names.
m = re.search(r'^deps = \[(.*?)\]$', t, re.M | re.S)
body = m.group(1)
rec = re.search(r'\{[^{}]*name = "' + re.escape(name) + r'"[^{}]*\}', body).group(0)
new = re.sub(r'revision = "[^"]*"', 'revision = "' + "a" * 40 + '"', rec)
new = re.sub(r'integrity = "[^"]*"', 'integrity = "git-sha1:' + "a" * 40 + '"', new)
open(path, "w").write(t[:m.start(1)] + body.replace(rec, new, 1) + t[m.end(1):])
PY
out="$(bash "$CHECK" "$work/native.lock" "$work/canonical.lock" 2>&1)"
rc=$?
if [ $rc -eq 1 ] && grep -qF "$target" <<<"$out"; then
	ok "(2) the planted drift in '$target' fails the check"
else
	bad "(2) the planted drift was not refused (rc $rc)"
fi
out="$(bash "$SYNC" "$work/native.lock" "$work/canonical.lock")"
if grep -qF "$target: " <<<"$out" && grep -qF "1 pin(s) moved" <<<"$out"; then
	ok "(2) the sync moves exactly that entry"
else
	bad "(2) the sync did not move exactly '$target': $out"
fi
if bash "$CHECK" "$work/native.lock" "$work/canonical.lock" >/dev/null 2>&1; then
	ok "(2) and the check then passes"
else
	bad "(2) the check still fails after the sync"
fi

# (3)
if python3 - "$work/native.synced" "$work/native.lock" "$target" <<'PY'; then
import sys, tomllib
a = tomllib.loads(open(sys.argv[1]).read()); b = tomllib.loads(open(sys.argv[2]).read()); name = sys.argv[3]
da = {d["name"]: d for d in a["lock"]["deps"]}; db = {d["name"]: d for d in b["lock"]["deps"]}
assert set(da) == set(db)
for k in da:
    changed = {f for f in set(da[k]) | set(db[k]) if da[k].get(f) != db[k].get(f)}
    assert changed == ({"revision", "integrity"} if k == name else set()), (k, changed)
a["lock"].pop("deps"); b["lock"].pop("deps")
assert a == b
PY
	ok "(3) only that entry's revision and integrity changed"
else
	bad "(3) the sync changed something else"
fi
nlines="$(diff "$work/native.synced" "$work/native.lock" | grep -c '^>')"
if [ "$nlines" -eq 1 ]; then ok "(3) and only one line of the file differs"; else bad "(3) $nlines lines differ"; fi

# (4)
if bash "$SYNC" "$work/native.lock" "$work/canonical.lock" | grep -qF "0 pin(s) moved"; then
	ok "(4) a second sync moves nothing"
else
	bad "(4) a second sync moved something"
fi

# (5) An entry only the native file has.
python3 - "$work/native.lock" <<'PY'
import re, sys
p = sys.argv[1]; t = open(p).read()
t = t.replace("\n]\n", ',\n  { name = "native-only", coord_kind = "vcs", url = "https://example.invalid/x", revision = "' + "b" * 40 + '", integrity = "" }\n]\n', 1)
open(p, "w").write(t)
PY
bash "$SYNC" "$work/native.lock" "$work/canonical.lock" >/dev/null
if grep -qF "revision = \"$(printf 'b%.0s' $(seq 40))\"" "$work/native.lock"; then
	ok "(5) an entry only the native file has is left alone"
else
	bad "(5) the native-only entry was changed"
fi

# (6) The old one-line layout.
python3 - "$work/native.synced" "$work/oneline.lock" <<'PY'
import re, sys
t = open(sys.argv[1]).read()
m = re.search(r'^deps = \[(.*?)\]$', t, re.M | re.S)
recs = re.findall(r'\{[^{}]*\}', m.group(1))
open(sys.argv[2], "w").write(t[:m.start()] + "deps = [" + ", ".join(recs) + "]" + t[m.end():])
PY
out="$(bash "$SYNC" "$work/oneline.lock" "$work/canonical.lock")"
if grep -qF "1 pin(s) moved" <<<"$out" && bash "$CHECK" "$work/oneline.lock" "$work/canonical.lock" >/dev/null 2>&1; then
	ok "(6) a one-line native lock is synced the same way"
else
	bad "(6) the one-line layout was not synced: $out"
fi

# (7)
bash "$SYNC" "$work/nope.lock" "$work/canonical.lock" >/dev/null 2>&1
rc=$?
if [ $rc -eq 2 ]; then ok "(7) a missing lock exits 2"; else bad "(7) a missing lock exited $rc"; fi

echo
if [ $failures -ne 0 ]; then
	echo "test-sync-platform-lock-pins.sh: $failures FAILED" >&2
	exit 1
fi
echo "test-sync-platform-lock-pins.sh: all cases passed"
