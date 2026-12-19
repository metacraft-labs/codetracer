#!/usr/bin/env bash
#
# Contract suite for scripts/check-reprobuild-matches-org-pin.sh.
#
# The check holds this repository's `reprobuild` (flake.lock's node, and the
# `reprobuild` entry of repro.lock and of locks/*.lock) at the organisation's
# pin, `pins/reprobuild.json` of metacraft-github-actions at the revision
# flake.lock records. Each case below asserts the verdict, that the message
# names the pin source it compared with, and, for the failures, which side
# differed. A lock that differs from the pin in rev, in narHash or in
# repro.lock's rev is the negative control: each must fail.
#
# The trust anchor has its own cases: a pin repository other than
# metacraft-labs/metacraft-github-actions is refused; with --require-on-dev
# (CI) a locked revision that is not on the fixture's `dev` is refused and an
# unreachable `dev` is exit 2, while hook mode accepts it; malformed flake.lock
# fields (an owner holding a quote, a rev that is a git option) are exit 3
# before anything uses them; and a reprobuild entry in a lock that this check
# cannot parse is exit 2, never skipped.
#
# The pin repository is a local git fixture (CT_ORG_PIN_GIT_URL), and the Nix
# store route is turned off (CT_ORG_PIN_NO_NIX=1), so this is pure bash, git
# and python3: no network, no nix, under a few seconds.
#
# Run: bash ci/test/reprobuild-org-pin-test.sh

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CHECK="$REPO_ROOT/scripts/check-reprobuild-matches-org-pin.sh"

[ -f "$CHECK" ] || {
	echo "FAIL: the script under test is missing: $CHECK" >&2
	exit 1
}

BASH_ABS="$(command -v bash)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT HUP INT TERM

PASS=0
FAILED=0

ok() {
	PASS=$((PASS + 1))
	echo "  ok   $1"
}

bad() {
	FAILED=$((FAILED + 1))
	echo "  FAIL $1" >&2
	if [ $# -gt 1 ]; then
		printf '       %s\n' "$2" >&2
	fi
}

assert_contains() {
	case "$2" in
	*"$3"*) ok "$1" ;;
	*) bad "$1" "expected to find: $3" ;;
	esac
}

assert_absent() {
	case "$2" in
	*"$3"*) bad "$1" "expected NOT to find, but did: $3" ;;
	*) ok "$1" ;;
	esac
}

assert_rc() {
	if [ "$2" -eq "$3" ]; then
		ok "$1"
	else
		bad "$1" "rc=$2, expected $3"
	fi
}

RB_REV=1111111111111111111111111111111111111111
RB_NAR="sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
RB_REV2=2222222222222222222222222222222222222222
RB_NAR2="sha256-BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB="

# The pin repository: one commit per pin, on `dev`.
PINREPO="$TMP/metacraft-github-actions"
git init -q -b dev "$PINREPO"
git -C "$PINREPO" config user.name 'org pin test'
git -C "$PINREPO" config user.email 'org-pin-test@example.invalid'
mkdir -p "$PINREPO/pins"
commit_pin() {
	cat >"$PINREPO/pins/reprobuild.json" <<EOF
{
  "schema": 1,
  "tool": "reprobuild",
  "owner": "metacraft-labs",
  "repo": "reprobuild",
  "rev": "$1",
  "narHash": "$2",
  "version": "0.0.0",
  "kind": "agents-commit",
  "attrs": { "repro": "default" }
}
EOF
	git -C "$PINREPO" add pins/reprobuild.json
	git -C "$PINREPO" -c commit.gpgsign=false commit -q --allow-empty -m "pin $1"
	git -C "$PINREPO" rev-parse HEAD
}
MGA1="$(commit_pin "$RB_REV" "$RB_NAR")"

# write_flake_lock <path> <reprobuild-rev> <reprobuild-narHash> [<mga-rev>|none]
#                  [<mga-owner>]
# <mga-owner> is spliced into the JSON string verbatim, so a case can hand it
# an escaped quote.
write_flake_lock() {
	local mga_root='"metacraft-github-actions": "metacraft-github-actions",' mga_node
	mga_node='"metacraft-github-actions": {
      "locked": { "type": "github", "owner": "'"${5:-metacraft-labs}"'", "repo": "metacraft-github-actions", "rev": "'"${4:-$MGA1}"'", "narHash": "sha256-fixture" },
      "original": { "type": "github", "owner": "metacraft-labs", "repo": "metacraft-github-actions", "ref": "dev" }
    },'
	if [ "${4:-}" = none ]; then
		mga_root=""
		mga_node=""
	fi
	cat >"$1" <<EOF
{
  "nodes": {
    "root": { "inputs": { $mga_root "reprobuild": "reprobuild_2" } },
    $mga_node
    "reprobuild_2": {
      "locked": { "type": "github", "owner": "metacraft-labs", "repo": "reprobuild", "rev": "$2", "narHash": "$3" },
      "original": { "type": "github", "owner": "metacraft-labs", "repo": "reprobuild", "ref": "agents" }
    }
  },
  "root": "root",
  "version": 7
}
EOF
}

# write_repro_lock <path> <reprobuild-rev>: the shape of the real locks, a
# one-line `packages` selection row and a one-line `deps` entry.
write_repro_lock() {
	cat >"$1" <<EOF
schema = "reprobuild.solved-graph-lock.v3"

[lock]
packages = [{ name = "nim", version = "2.2.0", source = "nim", selection = "selected" }, { name = "reprobuild", version = "0.0.0", source = "reprobuild", selection = "selected" }]
deps = [
  { name = "reprobuild", coord_kind = "vcs", url = "https://github.com/metacraft-labs/reprobuild", revision = "$2", integrity = "git-sha1:$2", version = "", visibility = "public", participation = "", depends = "", tags = "" },
  { name = "reprobuild-packages", coord_kind = "vcs", url = "https://github.com/metacraft-labs/reprobuild-packages", revision = "3333333333333333333333333333333333333333", integrity = "git-sha1:3333333333333333333333333333333333333333", version = "", visibility = "public", participation = "", depends = "", tags = "" },
]
EOF
}

# fixture <name>: a directory holding an aligned flake.lock, repro.lock and
# locks/arm64-macosx.lock; the cases then break one thing each.
fixture() {
	local d="$TMP/$1"
	mkdir -p "$d/locks"
	write_flake_lock "$d/flake.lock" "$RB_REV" "$RB_NAR"
	write_repro_lock "$d/repro.lock" "$RB_REV"
	write_repro_lock "$d/locks/arm64-macosx.lock" "$RB_REV"
	echo "$d"
}

# run_check <dir> [args...]: sets OUT (stdout+stderr) and RC. PIN_GIT_URL, when
# set, replaces the fixture repository's URL.
run_check() {
	local d="$1"
	shift
	OUT="$(FLAKE_LOCK="$d/flake.lock" REPRO_LOCK="$d/repro.lock" LOCKS_DIR="$d/locks" \
		CT_ORG_PIN_GIT_URL="${PIN_GIT_URL:-file://$PINREPO}" CT_ORG_PIN_NO_NIX=1 \
		"$BASH_ABS" "$CHECK" "$@" 2>&1)"
	RC=$?
}

LOCKED_SOURCE="pins/reprobuild.json at metacraft-github-actions $MGA1 (from flake.lock)"

echo "== aligned locks pass, naming the source"
D="$(fixture aligned)"
run_check "$D"
assert_rc "aligned locks exit 0" "$RC" 0
assert_contains "and name the pin source" "$OUT" "$LOCKED_SOURCE"

echo "== --print-rev prints the pin's rev"
run_check "$D" --print-rev
assert_rc "--print-rev exits 0" "$RC" 0
assert_contains "and prints the rev" "$OUT" "$RB_REV"

echo "== negative control: flake.lock reprobuild rev differs from the pin"
D="$(fixture rev)"
write_flake_lock "$D/flake.lock" "$RB_REV2" "$RB_NAR"
run_check "$D"
assert_rc "a different rev exits 1" "$RC" 1
assert_contains "names the pin source" "$OUT" "pin source: $LOCKED_SOURCE"
assert_contains "names the rev mismatch" "$OUT" "flake.lock reprobuild rev:     $RB_REV2, pin: $RB_REV"
assert_absent "does not accuse the narHash" "$OUT" "narHash: $RB_NAR"
assert_contains "prints the remedy" "$OUT" "repro lock update reprobuild --to $RB_REV"

echo "== negative control: flake.lock reprobuild narHash differs from the pin"
D="$(fixture narhash)"
write_flake_lock "$D/flake.lock" "$RB_REV" "$RB_NAR2"
run_check "$D"
assert_rc "a different narHash exits 1" "$RC" 1
assert_contains "names the pin source" "$OUT" "pin source: $LOCKED_SOURCE"
assert_contains "names the narHash mismatch" "$OUT" "flake.lock reprobuild narHash: $RB_NAR2, pin: $RB_NAR"
assert_absent "does not accuse the rev" "$OUT" "reprobuild rev:"

echo "== negative control: repro.lock reprobuild revision differs from the pin"
D="$(fixture reprolock)"
write_repro_lock "$D/repro.lock" "$RB_REV2"
run_check "$D"
assert_rc "a different repro.lock revision exits 1" "$RC" 1
assert_contains "names the pin source" "$OUT" "pin source: $LOCKED_SOURCE"
assert_contains "names repro.lock" "$OUT" "repro.lock reprobuild revision: $RB_REV2, pin: $RB_REV"
assert_absent "does not accuse flake.lock" "$OUT" "flake.lock reprobuild"

echo "== negative control: a platform lock differs from the pin"
D="$(fixture platformlock)"
write_repro_lock "$D/locks/arm64-macosx.lock" "$RB_REV2"
run_check "$D"
assert_rc "a different locks/arm64-macosx.lock revision exits 1" "$RC" 1
assert_contains "names the platform lock" "$OUT" "arm64-macosx.lock reprobuild revision: $RB_REV2, pin: $RB_REV"

echo "== repro.lock without a reprobuild entry fails"
D="$(fixture noentry)"
printf 'schema = "reprobuild.solved-graph-lock.v3"\n' >"$D/repro.lock"
run_check "$D"
assert_rc "a missing entry exits 1" "$RC" 1
assert_contains "and says so" "$OUT" "repro.lock has no 'reprobuild' entry"

echo "== the pin is read at the LOCKED revision, not at dev"
MGA2="$(commit_pin "$RB_REV2" "$RB_NAR2")"
D="$(fixture lockedrev)"
run_check "$D"
assert_rc "dev moving to another pin does not move the verdict" "$RC" 0
assert_contains "and the source is still the locked revision" "$OUT" "$LOCKED_SOURCE"
write_flake_lock "$D/flake.lock" "$RB_REV" "$RB_NAR" "$MGA2"
run_check "$D"
assert_rc "locking metacraft-github-actions at the new pin fails the old reprobuild" "$RC" 1
assert_contains "naming the newly locked revision" "$OUT" "pins/reprobuild.json at metacraft-github-actions $MGA2 (from flake.lock)"

echo "== no metacraft-github-actions in flake.lock: falls back to dev, and says so"
D="$(fixture fallback)"
write_flake_lock "$D/flake.lock" "$RB_REV2" "$RB_NAR2" none
run_check "$D"
assert_rc "flake.lock at dev's pin, repro.lock at the old one: exits 1" "$RC" 1
assert_contains "names the fallback source" "$OUT" "pins/reprobuild.json at metacraft-github-actions dev $MGA2 (fallback: flake.lock records no 'metacraft-github-actions' input)"
write_repro_lock "$D/repro.lock" "$RB_REV2"
write_repro_lock "$D/locks/arm64-macosx.lock" "$RB_REV2"
run_check "$D"
assert_rc "all three at dev's pin exit 0" "$RC" 0

echo "== the pin repository must be metacraft-labs/metacraft-github-actions"
D="$(fixture foreignowner)"
write_flake_lock "$D/flake.lock" "$RB_REV" "$RB_NAR" "$MGA1" someone-else
run_check "$D"
assert_rc "a foreign owner exits 1, although the fixture serves a matching pin" "$RC" 1
assert_contains "names the foreign repository" "$OUT" "github:someone-else/metacraft-github-actions/$MGA1"
assert_contains "and says the pin was not read from it" "$OUT" "the reprobuild pin was not read from it"
run_check "$D" --print-rev
assert_rc "--print-rev refuses it too" "$RC" 1
assert_absent "and prints no rev" "$OUT" "$RB_REV"
write_flake_lock "$D/flake.lock" "$RB_REV" "$RB_NAR" "$MGA1" Metacraft-Labs
run_check "$D"
assert_rc "the owner in another case is the same GitHub owner: exits 0" "$RC" 0

echo "== --require-on-dev: the locked revision must be on dev"
git -C "$PINREPO" checkout -q -b pin-bump-under-review
MGA_SIDE="$(commit_pin "$RB_REV2" "$RB_NAR2")"
git -C "$PINREPO" checkout -q dev
D="$(fixture notondev)"
write_flake_lock "$D/flake.lock" "$RB_REV2" "$RB_NAR2" "$MGA_SIDE"
write_repro_lock "$D/repro.lock" "$RB_REV2"
write_repro_lock "$D/locks/arm64-macosx.lock" "$RB_REV2"
run_check "$D"
assert_rc "hook mode (no flag) accepts a pin that is not on dev" "$RC" 0
assert_contains "and says on-dev was not checked" "$OUT" "on-dev not checked"
run_check "$D" --require-on-dev
assert_rc "CI mode refuses it" "$RC" 1
assert_contains "naming the locked revision and dev's tip" "$OUT" "metacraft-github-actions $MGA_SIDE (locked in flake.lock) is not on metacraft-labs/metacraft-github-actions dev (tip $MGA2)"
assert_contains "and saying it stays a draft until promoted" "$OUT" "stays a draft until it is promoted"
assert_absent "and not telling anyone to relock reprobuild, whose locks agree" "$OUT" "To align them"
run_check "$D" --print-rev --require-on-dev
assert_rc "--print-rev --require-on-dev refuses it too" "$RC" 1
D="$(fixture ondev)"
run_check "$D" --require-on-dev
assert_rc "CI mode accepts a locked revision that is an ancestor of dev" "$RC" 0
assert_contains "and says so" "$OUT" "metacraft-github-actions $MGA1 is on dev"
write_flake_lock "$D/flake.lock" "$RB_REV2" "$RB_NAR2" "$MGA2"
write_repro_lock "$D/repro.lock" "$RB_REV2"
write_repro_lock "$D/locks/arm64-macosx.lock" "$RB_REV2"
run_check "$D" --require-on-dev
assert_rc "and one that is dev's tip" "$RC" 0

echo "== --require-on-dev offline is 'not checked'"
D="$(fixture offline)"
PIN_GIT_URL="file://$TMP/no-such-repository" run_check "$D" --require-on-dev
assert_rc "dev unreachable exits 2" "$RC" 2
assert_contains "says what it could not determine" "$OUT" "could not determine whether metacraft-github-actions $MGA1 is on dev"
assert_absent "and accuses no lock" "$OUT" "FAIL: this repository"

echo "== malformed flake.lock fields are refused before use"
D="$(fixture injectedowner)"
write_flake_lock "$D/flake.lock" "$RB_REV" "$RB_NAR" "$MGA1" 'metacraft-labs\"; x = builtins.abort \"injected'
run_check "$D"
assert_rc "an owner holding a quote exits 3" "$RC" 3
assert_contains "names the malformed field" "$OUT" "malformed locked owner"
assert_absent "and accuses no lock" "$OUT" "FAIL: this repository"
D="$(fixture injectedrev)"
MARK="$TMP/injected-ran"
# One word (no space), so it reaches git whole if nothing stops it.
printf '#!/bin/sh\ntouch "%s"\nexit 1\n' "$MARK" >"$TMP/evil-upload-pack"
chmod +x "$TMP/evil-upload-pack"
write_flake_lock "$D/flake.lock" "$RB_REV" "$RB_NAR" "--upload-pack=$TMP/evil-upload-pack"
run_check "$D"
assert_rc "a rev that is an option exits 3" "$RC" 3
assert_contains "names the malformed field" "$OUT" "malformed locked rev"
if [ -e "$MARK" ]; then bad "and git never ran it"; else ok "and git never ran it"; fi
D="$(fixture badnarhash)"
write_flake_lock "$D/flake.lock" "$RB_REV" 'sha256-AAAA\"; y'
run_check "$D"
assert_rc "a reprobuild narHash holding a quote exits 3" "$RC" 3
assert_contains "names the input and field" "$OUT" "input 'reprobuild' has a malformed locked narHash"

echo "== a reprobuild entry this check cannot read is never skipped"
D="$(fixture multilineplatform)"
printf '%s\n' 'schema = "reprobuild.solved-graph-lock.v4"' '' '[[lock.deps]]' \
	'name = "reprobuild"' "revision = \"$RB_REV2\"" >"$D/locks/arm64-macosx.lock"
run_check "$D"
assert_rc "a platform lock with a multi-line reprobuild entry exits 2" "$RC" 2
assert_contains "naming the file" "$OUT" 'arm64-macosx.lock: mentions name = "reprobuild" 1 time(s), but only 0'
assert_absent "and accuses no lock" "$OUT" "FAIL: this repository"
D="$(fixture platformnoentry)"
printf 'schema = "reprobuild.solved-graph-lock.v3"\n' >"$D/locks/arm64-macosx.lock"
run_check "$D"
assert_rc "a platform lock that never mentions reprobuild is still optional" "$RC" 0
D="$(fixture multilinerepro)"
printf '%s\n' '[[lock.deps]]' 'name = "reprobuild"' "revision = \"$RB_REV2\"" >>"$D/repro.lock"
run_check "$D"
assert_rc "repro.lock with one readable and one unreadable entry exits 2" "$RC" 2
assert_contains "and counts them" "$OUT" 'mentions name = "reprobuild" 3 time(s), but only 2'
D="$(fixture platformselectiononly)"
printf '%s\n' 'schema = "reprobuild.solved-graph-lock.v3"' '[lock]' \
	'packages = [{ name = "reprobuild", version = "0.0.0", source = "reprobuild", selection = "selected" }]' \
	'deps = []' >"$D/locks/arm64-macosx.lock"
run_check "$D"
assert_rc "a platform lock that selects reprobuild but has no deps entry exits 1" "$RC" 1
assert_contains "and says so" "$OUT" "arm64-macosx.lock has no 'reprobuild' entry"

echo "== an unreadable pin is 'not checked', never a mismatch"
D="$(fixture unreadable)"
write_flake_lock "$D/flake.lock" "$RB_REV" "$RB_NAR" 4444444444444444444444444444444444444444
run_check "$D"
assert_rc "a locked revision the pin repository lacks exits 2" "$RC" 2
assert_contains "names what it could not read" "$OUT" "could not read pins/reprobuild.json at metacraft-github-actions 4444444444444444444444444444444444444444 (from flake.lock)"
assert_absent "and accuses no lock" "$OUT" "FAIL: this repository"

echo "== an unparseable flake.lock is 'not checked'"
D="$(fixture badjson)"
printf '{ not json' >"$D/flake.lock"
run_check "$D"
assert_rc "exits 2" "$RC" 2
assert_absent "and accuses no lock" "$OUT" "FAIL: this repository"

echo "== python3 missing is 'not checked'"
NOPY="$TMP/nopy-bin"
mkdir -p "$NOPY"
for tool in git mktemp cat awk head rm cp dirname; do
	p="$(command -v "$tool")" && ln -sf "$p" "$NOPY/$tool"
done
D="$(fixture nopython)"
OUT="$(PATH="$NOPY" FLAKE_LOCK="$D/flake.lock" REPRO_LOCK="$D/repro.lock" LOCKS_DIR="$D/locks" \
	CT_ORG_PIN_GIT_URL="file://$PINREPO" CT_ORG_PIN_NO_NIX=1 "$BASH_ABS" "$CHECK" 2>&1)"
RC=$?
assert_rc "exits 2" "$RC" 2
assert_contains "names python3" "$OUT" "python3 is not on PATH"
assert_absent "and accuses no lock" "$OUT" "FAIL: this repository"

echo
echo "reprobuild org pin check: $PASS passed, $FAILED failed"
[ "$FAILED" -eq 0 ]
