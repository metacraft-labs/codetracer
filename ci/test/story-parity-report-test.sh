#!/usr/bin/env bash
#
# story-parity-report-test.sh — contract suite for the story-parity floor gate
# (tools/story-parity/report.mjs).
#
# The floors file is a ratchet: a floor only falls, and the one way it rises
# is --rebaseline-reference <sha>, when a commit changed what the DOM arm
# draws. That raise must be refused unless the arm's capture is byte-identical
# to the one that set the floor, because otherwise it would hide a real
# regression of the arm. Every arm below feeds report.mjs synthetic results and
# floors and checks the file it leaves.
#
# Needs node. Nothing outside a scratch directory is written.

set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
report="${here}/../../tools/story-parity/report.mjs"
work="$(mktemp -d "${TMPDIR:-/tmp}/ct-story-parity-report.XXXXXX")"
trap 'rm -rf "${work}"' EXIT

pass=0
fail=0
ok() {
	pass=$((pass + 1))
	printf '  [OK]     %s\n' "$1"
}
bad() {
	fail=$((fail + 1))
	printf '  [FAILED] %s\n' "$1"
}

K='zgui panel/x/populated 1600x1000'
L='zgui panel/y/populated 1600x1000'
HASH_A=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
HASH_B=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb

result() { # story differing sha
	printf '{"arm":"zgui","story":"panel/%s/populated","size":"1600x1000","armSha256":"%s","comparable":true,"differing":%s,"differingFraction":0.1,"flipMean":0.1,"regions":[],"outsideRegions":0}\n' "$1" "$3" "$2"
}
floors() { # json body for floors and captures
	printf '{"//":"","floors":{%s},"captures":{%s}}\n' "$1" "$2" >"${work}/floors.json"
}
run() { # extra args...
	mkdir -p "${work}/out"
	node "${report}" --results "${work}/results.jsonl" --out "${work}/out" --floors "${work}/floors.json" "$@" \
		>"${work}/log" 2>&1
}
floor_of() { node -e 'const d=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"));console.log(d.floors[process.argv[2]] ?? "none")' "${work}/floors.json" "$1"; }
capture_of() { node -e 'const d=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"));console.log((d.captures||{})[process.argv[2]] ?? "none")' "${work}/floors.json" "$1"; }
rebaselines() { node -e 'const d=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"));console.log(JSON.stringify(d.rebaselines||[]))' "${work}/floors.json"; }

echo "story-parity floor gate:"

# 1. --update lowers a floor and records the capture that set it.
result x 90 "${HASH_A}" >"${work}/results.jsonl"
floors "\"${K}\":100" ""
run --update
if [ "$(floor_of "${K}")" = 90 ] && [ "$(capture_of "${K}")" = "${HASH_A}" ]; then
	ok "--update lowers a floor and records its capture"
else bad "--update lowers a floor and records its capture"; fi

# 1b. --update refreshes the recorded capture of a comparison at its floor.
result x 100 "${HASH_B}" >"${work}/results.jsonl"
floors "\"${K}\":100" "\"${K}\":\"${HASH_A}\""
run --update
if [ "$(floor_of "${K}")" = 100 ] && [ "$(capture_of "${K}")" = "${HASH_B}" ]; then
	ok "--update records the latest capture of a comparison at its floor"
else bad "--update records the latest capture of a comparison at its floor"; fi

# 2. --update never raises a floor.
result x 120 "${HASH_A}" >"${work}/results.jsonl"
floors "\"${K}\":100" "\"${K}\":\"${HASH_A}\""
run --update || true
if [ "$(floor_of "${K}")" = 100 ] && grep -q "above its floor" "${work}/log"; then
	ok "--update refuses to raise a floor"
else bad "--update refuses to raise a floor"; fi

# 3. --rebaseline-reference raises a floor whose arm capture is unchanged, and records the sha.
result x 120 "${HASH_A}" >"${work}/results.jsonl"
floors "\"${K}\":100" "\"${K}\":\"${HASH_A}\""
# `rebaselines` is captured, not piped into `grep -q`: under pipefail a grep
# that exits on its first match can SIGPIPE it, and the case would fail falsely.
if run --update --rebaseline-reference 0123abc && [ "$(floor_of "${K}")" = 120 ] &&
	rb="$(rebaselines)" && grep -q '"reference":"0123abc"' <<<"${rb}"; then
	ok "a re-baseline raises a floor when the arm's capture is byte-identical, and records the sha"
else bad "a re-baseline raises a floor when the arm's capture is byte-identical, and records the sha"; fi

# 4. --rebaseline-reference refuses when the arm's capture changed, and writes nothing.
result x 120 "${HASH_B}" >"${work}/results.jsonl"
floors "\"${K}\":100" "\"${K}\":\"${HASH_A}\""
cp "${work}/floors.json" "${work}/before.json"
if ! run --update --rebaseline-reference 0123abc && cmp -s "${work}/floors.json" "${work}/before.json" &&
	grep -q "capture changed" "${work}/log"; then
	ok "a re-baseline is refused when the arm's capture differs, and the file is unchanged"
else bad "a re-baseline is refused when the arm's capture differs, and the file is unchanged"; fi

# 5. --rebaseline-reference refuses a floor with no recorded capture.
result x 120 "${HASH_A}" >"${work}/results.jsonl"
floors "\"${K}\":100" ""
cp "${work}/floors.json" "${work}/before.json"
if ! run --update --rebaseline-reference 0123abc && cmp -s "${work}/floors.json" "${work}/before.json" &&
	grep -q "no recorded hash" "${work}/log"; then
	ok "a re-baseline is refused when the floor recorded no capture"
else bad "a re-baseline is refused when the floor recorded no capture"; fi

# 6. All or nothing: one allowed raise and one refused leave the file as it was.
{
	result x 120 "${HASH_A}"
	result y 220 "${HASH_B}"
} >"${work}/results.jsonl"
floors "\"${K}\":100,\"${L}\":200" "\"${K}\":\"${HASH_A}\",\"${L}\":\"${HASH_A}\""
cp "${work}/floors.json" "${work}/before.json"
if ! run --update --rebaseline-reference 0123abc && cmp -s "${work}/floors.json" "${work}/before.json"; then
	ok "a re-baseline with one refused comparison writes nothing"
else bad "a re-baseline with one refused comparison writes nothing"; fi

# 7. The flag needs --update and a commit sha.
result x 120 "${HASH_A}" >"${work}/results.jsonl"
floors "\"${K}\":100" "\"${K}\":\"${HASH_A}\""
if ! run --rebaseline-reference 0123abc && ! run --update --rebaseline-reference "not a sha"; then
	ok "--rebaseline-reference needs --update and a commit sha"
else bad "--rebaseline-reference needs --update and a commit sha"; fi

printf 'story-parity floor gate: %d passed, %d failed\n' "${pass}" "${fail}"
[ "${fail}" -eq 0 ]
