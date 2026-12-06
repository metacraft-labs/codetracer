#!/usr/bin/env bash
#
# check-reprobuild-matches-org-pin.sh -- fail, naming both sides, when this
# repository's Reprobuild is not the organisation's pinned Reprobuild.
#
# The organisation pins each tool once, in `pins/<tool>.json` of
# metacraft-labs/metacraft-github-actions; CI's setup-reprobuild installs the
# `repro` that `pins/reprobuild.json` names. This repository keeps its own
# `reprobuild` flake input (so develop mode can still replace it with a
# `../reprobuild` sibling), and that input is held at exactly the pin. The
# rule this script enforces:
#
#   * flake.lock's root `reprobuild` node is locked at the pin's `owner`,
#     `repo`, `rev` and `narHash`;
#   * repro.lock's `reprobuild` entry, and the one in every locks/*.lock that
#     has one, name the same `rev` (they record the Reprobuild the recipe is
#     compiled against).
#
# WHICH PIN. `pins/reprobuild.json` at the metacraft-github-actions revision
# flake.lock records for its root `metacraft-github-actions` input. Only when
# flake.lock records no such input does it fall back to that repository's
# `dev` tip, and it says so. Every failure names the source it compared with.
#
# HOW THE PIN IS READ. Offline when possible: the locked tree is fetched with
# `builtins.fetchTree` (rev + narHash), which Nix serves from the store when
# the flake's inputs are already there. Otherwise the file is fetched with git
# at the locked revision.
#
# Usage:
#   bash scripts/check-reprobuild-matches-org-pin.sh           # check
#   bash scripts/check-reprobuild-matches-org-pin.sh --print-rev
#       print the pin's rev (for `nix flake lock --override-input` and
#       `repro lock update reprobuild --to`, see flake.nix) and exit
#
# Environment (tests use these; nothing else needs to):
#   FLAKE_LOCK, REPRO_LOCK, LOCKS_DIR  the files to check (default: this repo's)
#   CT_ORG_PIN_GIT_URL   git URL of the pin repository (default: GitHub, from
#                        flake.lock's owner/repo)
#   CT_ORG_PIN_NO_NIX=1  skip the Nix store route and read with git
#
# Exit status: 0 all agree, 1 a mismatch (each one listed), 2 the check could
# not be carried out (missing tool, unreadable lock, unreadable pin).

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FLAKE_LOCK="${FLAKE_LOCK:-$REPO_ROOT/flake.lock}"
REPRO_LOCK="${REPRO_LOCK:-$REPO_ROOT/repro.lock}"
LOCKS_DIR="${LOCKS_DIR:-$REPO_ROOT/locks}"
PIN_INPUT=metacraft-github-actions
PIN_PATH=pins/reprobuild.json

MODE=check
case "${1:-}" in
"") ;;
--print-rev) MODE=print-rev ;;
*)
	echo "usage: $0 [--print-rev]" >&2
	exit 2
	;;
esac

cannot() {
	echo "ERROR: $*" >&2
	echo "       (the reprobuild pin was NOT checked; nothing is known about it)" >&2
	exit 2
}

command -v python3 >/dev/null 2>&1 || cannot "python3 is not on PATH"
command -v git >/dev/null 2>&1 || cannot "git is not on PATH"
[ -f "$FLAKE_LOCK" ] || cannot "no flake.lock at $FLAKE_LOCK"

# The root input's locked GitHub coordinates: "owner repo rev narHash", or
# nothing when flake.lock has no such root input.
locked_input() {
	python3 - "$FLAKE_LOCK" "$1" <<'PY'
import json, sys
path, name = sys.argv[1], sys.argv[2]
try:
    lock = json.load(open(path))
    nodes = lock["nodes"]
    root = nodes[lock.get("root", "root")]
except (OSError, ValueError, KeyError) as e:
    print(f"unreadable: {e}", file=sys.stderr)
    sys.exit(3)
ref = root.get("inputs", {}).get(name)
if ref is None:
    sys.exit(0)
# A follows path: walk it from the root.
if isinstance(ref, list):
    node = root
    for step in ref:
        key = node.get("inputs", {}).get(step) if isinstance(node, dict) else None
        if isinstance(key, list) or key is None:
            print(f"input '{name}' follows {'/'.join(ref)}, which does not resolve", file=sys.stderr)
            sys.exit(3)
        node = nodes[key]
    ref_node = node
else:
    ref_node = nodes.get(ref)
locked = (ref_node or {}).get("locked", {})
if locked.get("type") != "github" or not all(locked.get(k) for k in ("owner", "repo", "rev", "narHash")):
    print(f"input '{name}' is not locked as a GitHub tree with owner, repo, rev and narHash: {locked}", file=sys.stderr)
    sys.exit(3)
print(locked["owner"], locked["repo"], locked["rev"], locked["narHash"])
PY
}

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

if ! PIN_LOCKED="$(locked_input "$PIN_INPUT" 2>"$WORK/pin-input.err")"; then
	cannot "$FLAKE_LOCK: $(cat "$WORK/pin-input.err")"
fi

if [ -n "$PIN_LOCKED" ]; then
	read -r PIN_OWNER PIN_REPO PIN_REV PIN_NARHASH <<<"$PIN_LOCKED"
	SOURCE="$PIN_PATH at $PIN_INPUT $PIN_REV (from flake.lock)"
else
	PIN_OWNER=metacraft-labs
	PIN_REPO=metacraft-github-actions
	PIN_NARHASH=""
	url="${CT_ORG_PIN_GIT_URL:-https://github.com/$PIN_OWNER/$PIN_REPO}"
	PIN_REV="$(git ls-remote "$url" refs/heads/dev 2>/dev/null | awk '{print $1; exit}')" || true
	[ -n "$PIN_REV" ] || cannot "flake.lock records no '$PIN_INPUT' input, and the dev tip of $url could not be resolved"
	SOURCE="$PIN_PATH at $PIN_INPUT dev $PIN_REV (fallback: flake.lock records no '$PIN_INPUT' input)"
fi
PIN_URL="${CT_ORG_PIN_GIT_URL:-https://github.com/$PIN_OWNER/$PIN_REPO}"

# Read the pin file into $WORK/pin.json.
read_pin() {
	if [ -n "$PIN_NARHASH" ] && [ "${CT_ORG_PIN_NO_NIX:-}" != 1 ] && command -v nix >/dev/null 2>&1; then
		local tree
		if tree="$(nix --extra-experimental-features 'nix-command flakes' eval --raw --expr \
			"(builtins.fetchTree { type = \"github\"; owner = \"$PIN_OWNER\"; repo = \"$PIN_REPO\"; rev = \"$PIN_REV\"; narHash = \"$PIN_NARHASH\"; }).outPath" \
			2>"$WORK/nix.err")" && [ -f "$tree/$PIN_PATH" ]; then
			cp "$tree/$PIN_PATH" "$WORK/pin.json"
			return 0
		fi
	fi
	git init -q "$WORK/git"
	if git -C "$WORK/git" fetch -q --depth 1 "$PIN_URL" "$PIN_REV" 2>"$WORK/git.err" &&
		git -C "$WORK/git" show "$PIN_REV:$PIN_PATH" >"$WORK/pin.json" 2>>"$WORK/git.err"; then
		return 0
	fi
	return 1
}
read_pin || cannot "could not read $SOURCE (Nix: $(head -c 300 "$WORK/nix.err" 2>/dev/null || true); git: $(head -c 300 "$WORK/git.err"))"

# The pin's fields: "owner repo rev narHash".
if ! PIN="$(
	python3 - "$WORK/pin.json" <<'PY'
import json, re, sys
try:
    pin = json.load(open(sys.argv[1]))
except (OSError, ValueError) as e:
    print(f"not JSON: {e}", file=sys.stderr); sys.exit(3)
if pin.get("schema") != 1:
    print(f"schema {pin.get('schema')!r}, this check reads schema 1", file=sys.stderr); sys.exit(3)
if not re.fullmatch(r"[0-9a-f]{40}", str(pin.get("rev", ""))) or not str(pin.get("narHash", "")).startswith("sha256-"):
    print("no 40-hex rev or sha256 narHash", file=sys.stderr); sys.exit(3)
print(pin["owner"], pin["repo"], pin["rev"], pin["narHash"])
PY
)"; then
	cannot "$SOURCE is not a usable pin"
fi
read -r WANT_OWNER WANT_REPO WANT_REV WANT_NARHASH <<<"$PIN"

if [ "$MODE" = print-rev ]; then
	echo "$WANT_REV"
	exit 0
fi

MISMATCHES=()

# flake.lock's reprobuild node.
if ! RB="$(locked_input reprobuild 2>"$WORK/rb.err")"; then
	cannot "$FLAKE_LOCK: $(cat "$WORK/rb.err")"
fi
if [ -z "$RB" ]; then
	MISMATCHES+=("flake.lock has no root 'reprobuild' input")
else
	read -r HAVE_OWNER HAVE_REPO HAVE_REV HAVE_NARHASH <<<"$RB"
	[ "$HAVE_OWNER/$HAVE_REPO" = "$WANT_OWNER/$WANT_REPO" ] ||
		MISMATCHES+=("flake.lock reprobuild repository: $HAVE_OWNER/$HAVE_REPO, pin: $WANT_OWNER/$WANT_REPO")
	[ "$HAVE_REV" = "$WANT_REV" ] ||
		MISMATCHES+=("flake.lock reprobuild rev:     $HAVE_REV, pin: $WANT_REV")
	[ "$HAVE_NARHASH" = "$WANT_NARHASH" ] ||
		MISMATCHES+=("flake.lock reprobuild narHash: $HAVE_NARHASH, pin: $WANT_NARHASH")
fi

# repro.lock and every locks/*.lock: the `reprobuild` entry's revision.
lock_entry_rev() {
	python3 - "$1" <<'PY'
import re, sys
try:
    text = open(sys.argv[1]).read()
except OSError as e:
    print(f"unreadable: {e}", file=sys.stderr); sys.exit(3)
revs = re.findall(r'\{ name = "reprobuild",[^}\n]*?\brevision = "([0-9a-f]+)"', text)
print(" ".join(revs))
PY
}
check_repro_lock() {
	local file="$1" required="$2" revs rel
	rel="${file#"$REPO_ROOT"/}"
	revs="$(lock_entry_rev "$file" 2>"$WORK/lock.err")" || cannot "$file: $(cat "$WORK/lock.err")"
	if [ -z "$revs" ]; then
		[ "$required" = required ] && MISMATCHES+=("$rel has no 'reprobuild' entry")
		return 0
	fi
	local rev
	for rev in $revs; do
		[ "$rev" = "$WANT_REV" ] || MISMATCHES+=("$rel reprobuild revision: $rev, pin: $WANT_REV")
	done
}
[ -f "$REPRO_LOCK" ] || cannot "no repro.lock at $REPRO_LOCK"
check_repro_lock "$REPRO_LOCK" required
if [ -d "$LOCKS_DIR" ]; then
	for f in "$LOCKS_DIR"/*.lock; do
		[ -f "$f" ] || continue
		check_repro_lock "$f" optional
	done
fi

if [ "${#MISMATCHES[@]}" -eq 0 ]; then
	echo "OK: reprobuild is $WANT_REV ($WANT_NARHASH) in flake.lock, repro.lock and locks/*.lock, as $SOURCE says"
	exit 0
fi

{
	echo "FAIL: this repository's reprobuild is not the organisation's pin."
	echo "  pin source: $SOURCE"
	for m in "${MISMATCHES[@]}"; do
		echo "  - $m"
	done
	echo "  To align them (see the comment on the 'reprobuild' input in flake.nix):"
	echo "    nix flake lock --override-input reprobuild github:$WANT_OWNER/$WANT_REPO/$WANT_REV"
	echo "    repro lock update reprobuild --to $WANT_REV"
	echo "  or, to move to a newer pin first: nix flake update $PIN_INPUT, then re-run this check."
} >&2
exit 1
