#!/usr/bin/env bash
#
# third-party-notices-check-test.sh — does `scripts/third-party-notices.py
# check` bite?
#
# The About CodeTracer dialog shows `resources/third-party-notices.json`
# (codetracer-pm GUI/About-Dialog.md §4). The check is what keeps that file
# complete: a shipped component with no disclosure must fail it by name. A
# check that has only ever been watched printing a count is not evidence, so
# this drives it three ways and asserts each verdict:
#
#   GREEN     the committed notices against the tree: exit 0, no FAIL line.
#   RED (1)   the same notices with ONE entry removed: exit 1, and the FAIL
#             line names exactly that component — as a dependency added to a
#             lock file without regenerating the notices would be named.
#   RED (2)   an entry whose license has no text and which carries no notice:
#             exit 1, named as unreadable.
#
# The real tree is never edited: the altered notices are written to a scratch
# file and handed to the check with `--notices`.
#
# Run:  bash ci/test/third-party-notices-check-test.sh
# Exit: 0 every arm gave its verdict, 1 otherwise.

set -uo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
check=("python3" "${root}/scripts/third-party-notices.py" "check")
scratch="$(mktemp -d "${TMPDIR:-/tmp}/third-party-notices-test.XXXXXX")"
trap 'rm -rf "${scratch:?}"' EXIT

failures=0
pass() { echo "PASS $1"; }
fail() {
	echo "FAIL $1"
	failures=$((failures + 1))
}

# GREEN
"${check[@]}" >"${scratch}/green.out" 2>&1
rc=$?
if [ "${rc}" -eq 0 ] && ! grep -q '^FAIL ' "${scratch}/green.out"; then
	pass "the committed notices are complete ($(tail -1 "${scratch}/green.out"))"
else
	cat "${scratch}/green.out"
	fail "the committed notices: expected exit 0 and no FAIL line, got ${rc}"
fi

# RED (1): one entry removed. The npm package `jquery` is in the desktop's
# production dependencies, so it is always part of the inventory.
python3 - "${root}/resources/third-party-notices.json" "${scratch}/missing.json" <<'EOF'
import json, sys
doc = json.load(open(sys.argv[1]))
before = len(doc["entries"])
doc["entries"] = [e for e in doc["entries"]
                  if not (e["ecosystem"] == "npm" and e["name"] == "jquery")]
assert len(doc["entries"]) == before - 1, "jquery is not in the notices"
json.dump(doc, open(sys.argv[2], "w"))
EOF
"${check[@]}" --notices "${scratch}/missing.json" >"${scratch}/missing.out" 2>&1
rc=$?
named="$(grep -c '^FAIL npm jquery .* has no disclosure entry$' "${scratch}/missing.out")"
others="$(grep -c '^FAIL ' "${scratch}/missing.out")"
if [ "${rc}" -eq 1 ] && [ "${named}" -eq 1 ] && [ "${others}" -eq 1 ]; then
	pass "a shipped component with no entry fails by name: $(grep '^FAIL ' "${scratch}/missing.out")"
else
	cat "${scratch}/missing.out"
	fail "one entry removed: expected exit 1 and exactly one FAIL naming jquery, got rc=${rc}, ${named} named, ${others} FAIL lines"
fi

# RED (2): an entry whose license cannot be read.
python3 - "${root}/resources/third-party-notices.json" "${scratch}/unreadable.json" <<'EOF'
import json, sys
doc = json.load(open(sys.argv[1]))
for e in doc["entries"]:
    if e["ecosystem"] == "npm" and e["name"] == "jquery":
        e["license"] = "LicenseRef-nothing-like-it"
        e["noticeId"] = ""
json.dump(doc, open(sys.argv[2], "w"))
EOF
"${check[@]}" --notices "${scratch}/unreadable.json" >"${scratch}/unreadable.out" 2>&1
rc=$?
if [ "${rc}" -eq 1 ] && grep -q '^FAIL npm jquery .*: no license text for LicenseRef-nothing-like-it and no verbatim notice$' "${scratch}/unreadable.out"; then
	pass "an entry whose license cannot be read fails by name"
else
	cat "${scratch}/unreadable.out"
	fail "an unreadable license: expected exit 1 naming jquery, got rc=${rc}"
fi

if [ "${failures}" -ne 0 ]; then
	echo "third-party-notices-check-test: ${failures} arm(s) did not give their verdict"
	exit 1
fi
echo "third-party-notices-check-test: every arm gave its verdict"
