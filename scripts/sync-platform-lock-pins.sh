#!/usr/bin/env bash
# =============================================================================
# sync-platform-lock-pins.sh -- copy repro.lock's dependency revisions into the
# native lock, so the two committed solve files pin the same source.
#
# `scripts/check-platform-lock-pins.sh` refuses a tree whose `repro.lock`
# (`amd64-linux`) and `locks/arm64-macosx.lock` name different revisions for one
# dependency. Nothing in reprobuild maintains the second file: the commit-time
# re-pin, `repro lock update` and the pre-push gate all rewrite `repro.lock`
# alone (reprobuild-pm
# issues/2026-11-03-codetracers-two-committed-locks-pin-different-source-revisions-because-nothing-maintains-the-second.md).
# So every landing that moves a pin in `repro.lock` reopens the drift. On
# 2026-11-30 four pins drifted within a day of the native lock being re-solved
# at 501e6df750a.
#
# A revision is a source fact, not a platform fact, so any host can make the
# native file agree. That is the part of a foreign-platform lock the
# commit-time re-pin would maintain if it knew the file. This script does that
# re-pin: for every non-`self` `deps` entry both files name, it writes
# `repro.lock`'s `revision` and `integrity` into the native entry. It changes
# nothing else: not the `self` entry, not `packages`, not `depends`, not
# `inputs_digest`, not the layout, not an entry only one file has. What a native
# SOLVE would add or drop (packages, depends) still needs an arm64 darwin host:
#   repro lock refresh . --lock locks/arm64-macosx.lock --platform=arm64-macosx
#
# Usage:  sync-platform-lock-pins.sh [<native-lock>] [<canonical-lock>]
# Both default to this checkout's committed files. Prints each entry it moves;
# exit 0 (whether or not anything moved), 2 for a missing file or a lock with
# no `deps` array.
# =============================================================================
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
native_lock="${1:-$CT_ROOT/locks/arm64-macosx.lock}"
canonical_lock="${2:-$CT_ROOT/repro.lock}"
for f in "$native_lock" "$canonical_lock"; do
	if [ ! -f "$f" ]; then
		echo "sync-platform-lock-pins.sh: no such lock: $f" >&2
		exit 2
	fi
done
python3 - "$native_lock" "$canonical_lock" <<'PY'
import re
import sys

native_path, canonical_path = sys.argv[1], sys.argv[2]
DEPS = re.compile(r'^deps\s*=\s*\[(.*?)\]\s*$', re.M | re.S)
RECORD = re.compile(r'\{[^{}]*\}')
FIELD = re.compile(r'(\w+)\s*=\s*"((?:[^"\\]|\\.)*)"')


def deps_span(path, text):
    # From `deps = [` to the `]` that closes it: one line in a lock written
    # before reprobuild 39e6f6bb0, one record per line after it.
    m = DEPS.search(text)
    if not m:
        sys.stderr.write("sync-platform-lock-pins.sh: %s has no deps array\n"
                         % path)
        sys.exit(2)
    return m.start(1), m.end(1)


canonical = open(canonical_path).read()
start, end = deps_span(canonical_path, canonical)
pins = {}
for rec in RECORD.findall(canonical[start:end]):
    fields = dict(FIELD.findall(rec))
    if fields.get("self") != "true" and "name" in fields:
        pins[fields["name"]] = (fields.get("revision", ""),
                                fields.get("integrity", ""))

native = open(native_path).read()
start, end = deps_span(native_path, native)
moved = []


def repin(m):
    rec = m.group(0)
    fields = dict(FIELD.findall(rec))
    name = fields.get("name")
    if fields.get("self") == "true" or name not in pins:
        return rec
    rev, integ = pins[name]
    if fields.get("revision", "") == rev and fields.get("integrity", "") == integ:
        return rec
    out = re.sub(r'(revision\s*=\s*")[^"]*(")',
                 lambda f: f.group(1) + rev + f.group(2), rec, count=1)
    out = re.sub(r'(integrity\s*=\s*")[^"]*(")',
                 lambda f: f.group(1) + integ + f.group(2), out, count=1)
    moved.append((name, fields.get("revision", ""), rev))
    return out


body = RECORD.sub(repin, native[start:end])
if moved:
    open(native_path, "w").write(native[:start] + body + native[end:])
for name, old, new in moved:
    print("%s: %s -> %s" % (name, old[:12] or "<none>", new[:12]))
print("sync-platform-lock-pins.sh: %d pin(s) moved in %s" % (len(moved),
                                                              native_path))
PY
