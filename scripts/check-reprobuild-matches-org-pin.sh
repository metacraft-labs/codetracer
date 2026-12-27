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
#     mentions `name = "reprobuild"`, name the same `rev` (they record the
#     Reprobuild the recipe is compiled against). A lock that mentions it in a
#     form this script cannot read is "could not check", never skipped.
#
# WHICH PIN. `pins/reprobuild.json` at the metacraft-github-actions revision
# flake.lock records for its root `metacraft-github-actions` input. Only when
# flake.lock records no such input does it fall back to that repository's
# `dev` tip, and it says so. Every failure names the source it compared with.
#
# WHY THAT PIN IS TRUSTED. flake.lock chooses the pin revision, so on its own
# it would also choose what counts as the pin. Two things anchor it:
#
#   * always: the locked input must be metacraft-labs/metacraft-github-actions.
#     GitHub resolves owner and repository names case-insensitively, so they
#     are compared case-insensitively: a different case cannot name a
#     different repository, and `nix flake lock` records whatever case the URL
#     was written in. Any other owner or repository is refused (exit 1).
#   * with --require-on-dev (CI, ci/lint/bash.sh): the locked revision must be
#     on metacraft-github-actions `dev` (an ancestor of its tip, or the tip).
#     A pin bump still under review in that repository is not the
#     organisation's pin yet, so a change that locks one fails here until the
#     bump reaches `dev`. That is the intended gate: such a change stays a
#     draft until the pin is promoted. The pre-commit / pre-push hook runs
#     without the flag and stays offline-capable.
#
#     It is answered with git, not gh: the lint shell (nix/shells/lint.nix)
#     carries git and no gh, and the repository is public. `dev`'s commit
#     history (no trees, no blobs) is fetched into a temporary repository and
#     the locked revision looked up in it. When GH_TOKEN or GITHUB_TOKEN is
#     set and the URL is GitHub's, the fetch authenticates with it through
#     GIT_CONFIG_* environment variables, so the token never reaches argv. If
#     the fetch fails the answer is unknown, and that is exit 2.
#
# INPUT VALIDATION. The locked owner, repo, rev and narHash reach a
# `nix eval --expr` string and `git fetch`. They are checked first
# (owner/repo `[A-Za-z0-9._-]+`, rev 40 lowercase hex, narHash
# `sha256-<base64>`), and a lock that breaks that is refused with exit 3.
#
# HOW THE PIN IS READ. Offline when possible: the locked tree is fetched with
# `builtins.fetchTree` (rev + narHash), which Nix serves from the store when
# the flake's inputs are already there. Otherwise the file is fetched with git
# at the locked revision.
#
# Usage:
#   bash scripts/check-reprobuild-matches-org-pin.sh [--require-on-dev]
#   bash scripts/check-reprobuild-matches-org-pin.sh --print-rev [--require-on-dev]
#       print the pin's rev (for `nix flake lock --override-input` and
#       `repro lock update reprobuild --to`, see flake.nix) and exit
#
# Environment (tests use these; nothing else needs to):
#   FLAKE_LOCK, REPRO_LOCK, LOCKS_DIR  the files to check (default: this repo's)
#   CT_ORG_PIN_GIT_URL   git URL of the pin repository (default:
#                        https://github.com/metacraft-labs/metacraft-github-actions)
#   CT_ORG_PIN_NO_NIX=1  skip the Nix store route and read with git
#
# Exit status: 0 all agree, 1 a mismatch (each one listed; includes a foreign
# pin repository and, with --require-on-dev, a revision not on `dev`), 2 the
# check could not be carried out (missing tool, unreadable lock or pin, an
# unparsable reprobuild entry, `dev` unreachable), 3 flake.lock carries a
# malformed owner, repo, rev or narHash.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FLAKE_LOCK="${FLAKE_LOCK:-$REPO_ROOT/flake.lock}"
REPRO_LOCK="${REPRO_LOCK:-$REPO_ROOT/repro.lock}"
LOCKS_DIR="${LOCKS_DIR:-$REPO_ROOT/locks}"
PIN_INPUT=metacraft-github-actions
PIN_PATH=pins/reprobuild.json
TRUSTED_OWNER=metacraft-labs
TRUSTED_REPO=metacraft-github-actions
TRUSTED_BRANCH=dev

MODE=check
REQUIRE_ON_DEV=0
for arg in "$@"; do
	case "$arg" in
	--print-rev) MODE=print-rev ;;
	--require-on-dev) REQUIRE_ON_DEV=1 ;;
	*)
		echo "usage: $0 [--print-rev] [--require-on-dev]" >&2
		exit 2
		;;
	esac
done

cannot() {
	echo "ERROR: $*" >&2
	echo "       (the reprobuild pin was NOT checked; nothing is known about it)" >&2
	exit 2
}

refuse() {
	echo "FAIL: $*" >&2
	exit 1
}

command -v python3 >/dev/null 2>&1 || cannot "python3 is not on PATH"
command -v git >/dev/null 2>&1 || cannot "git is not on PATH"
[ -f "$FLAKE_LOCK" ] || cannot "no flake.lock at $FLAKE_LOCK"

# The root input's locked GitHub coordinates: "owner repo rev narHash", or
# nothing when flake.lock has no such root input. Exit 3: unreadable or not a
# GitHub lock. Exit 4: a field fails validation.
locked_input() {
	python3 - "$FLAKE_LOCK" "$1" <<'PY'
import json, re, sys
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
patterns = {
    "owner": r"[A-Za-z0-9._-]+",
    "repo": r"[A-Za-z0-9._-]+",
    "rev": r"[0-9a-f]{40}",
    "narHash": r"sha256-[A-Za-z0-9+/]+=*",
}
bad = [k for k, p in patterns.items() if not isinstance(locked[k], str) or not re.fullmatch(p, locked[k])]
if bad:
    for k in bad:
        print(f"input '{name}' has a malformed locked {k}: {locked[k]!r} (must match {patterns[k]})", file=sys.stderr)
    sys.exit(4)
print(locked["owner"], locked["repo"], locked["rev"], locked["narHash"])
PY
}

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# locked_input_or_die <var> <input>: sets <var>, mapping the helper's failures
# to this script's exit codes.
locked_input_or_die() {
	local out rc=0
	out="$(locked_input "$2" 2>"$WORK/input.err")" || rc=$?
	case "$rc" in
	0) printf -v "$1" '%s' "$out" ;;
	4)
		echo "ERROR: $FLAKE_LOCK: refusing to use it:" >&2
		sed 's/^/       /' "$WORK/input.err" >&2
		exit 3
		;;
	*) cannot "$FLAKE_LOCK: $(cat "$WORK/input.err")" ;;
	esac
}

PIN_LOCKED=""
locked_input_or_die PIN_LOCKED "$PIN_INPUT"

DEFAULT_URL="https://github.com/$TRUSTED_OWNER/$TRUSTED_REPO"
PIN_URL="${CT_ORG_PIN_GIT_URL:-$DEFAULT_URL}"

# git_remote <git args...>: git against $PIN_URL, authenticated by GH_TOKEN /
# GITHUB_TOKEN through the environment when the URL is GitHub's default. The
# header is exported by the shell builtin in a subshell, not handed to
# env(1), whose argv would carry it until it execs git.
git_remote() {
	local token="${GH_TOKEN:-${GITHUB_TOKEN:-}}"
	if [ -n "$token" ] && [ "$PIN_URL" = "$DEFAULT_URL" ]; then
		(
			n="${GIT_CONFIG_COUNT:-0}"
			header="$(TOKEN="$token" python3 -c 'import base64, os; print("AUTHORIZATION: basic " + base64.b64encode(("x-access-token:" + os.environ["TOKEN"]).encode()).decode())')"
			export "GIT_CONFIG_KEY_$n=http.https://github.com/.extraheader"
			export "GIT_CONFIG_VALUE_$n=$header"
			export GIT_CONFIG_COUNT=$((n + 1)) GIT_TERMINAL_PROMPT=0
			exec git "$@"
		)
	else
		GIT_TERMINAL_PROMPT=0 git "$@"
	fi
}

if [ -n "$PIN_LOCKED" ]; then
	read -r PIN_OWNER PIN_REPO PIN_REV PIN_NARHASH <<<"$PIN_LOCKED"
	SOURCE="$PIN_PATH at $PIN_INPUT $PIN_REV (from flake.lock)"
	owner_lc="$(printf '%s' "$PIN_OWNER" | tr '[:upper:]' '[:lower:]')"
	repo_lc="$(printf '%s' "$PIN_REPO" | tr '[:upper:]' '[:lower:]')"
	if [ "$owner_lc/$repo_lc" != "$TRUSTED_OWNER/$TRUSTED_REPO" ]; then
		refuse "flake.lock locks '$PIN_INPUT' at github:$PIN_OWNER/$PIN_REPO/$PIN_REV;" \
			"only $TRUSTED_OWNER/$TRUSTED_REPO publishes the organisation's pin, so the reprobuild pin was not read from it." \
			"Relock it: nix flake lock --override-input $PIN_INPUT github:$TRUSTED_OWNER/$TRUSTED_REPO/$TRUSTED_BRANCH"
	fi
else
	PIN_OWNER=$TRUSTED_OWNER
	PIN_REPO=$TRUSTED_REPO
	PIN_NARHASH=""
	PIN_REV="$(git_remote ls-remote "$PIN_URL" "refs/heads/$TRUSTED_BRANCH" 2>/dev/null | awk '{print $1; exit}')" || true
	[ -n "$PIN_REV" ] || cannot "flake.lock records no '$PIN_INPUT' input, and the $TRUSTED_BRANCH tip of $PIN_URL could not be resolved"
	SOURCE="$PIN_PATH at $PIN_INPUT $TRUSTED_BRANCH $PIN_REV (fallback: flake.lock records no '$PIN_INPUT' input)"
fi

# --require-on-dev: the locked revision must be on `dev`. `dev`'s commits
# only (--filter=tree:0), then a membership test over `rev-list`, which walks
# commits and so never triggers a lazy fetch of the revision itself.
NOT_ON_DEV=""
if [ "$REQUIRE_ON_DEV" = 1 ]; then
	git init -q --bare "$WORK/dev.git"
	if ! git_remote -C "$WORK/dev.git" fetch -q --no-tags --filter=tree:0 --end-of-options \
		"$PIN_URL" "+refs/heads/$TRUSTED_BRANCH:refs/remotes/origin/$TRUSTED_BRANCH" 2>"$WORK/dev.err"; then
		cannot "could not determine whether $PIN_INPUT $PIN_REV is on $TRUSTED_BRANCH: fetching $TRUSTED_BRANCH from $PIN_URL failed ($(head -c 300 "$WORK/dev.err"))"
	fi
	DEV_TIP="$(git -C "$WORK/dev.git" rev-parse --verify -q "refs/remotes/origin/$TRUSTED_BRANCH")" ||
		cannot "could not determine whether $PIN_INPUT $PIN_REV is on $TRUSTED_BRANCH: the fetch left no $TRUSTED_BRANCH ref"
	if ! git -C "$WORK/dev.git" rev-list "refs/remotes/origin/$TRUSTED_BRANCH" >"$WORK/dev.revs" 2>"$WORK/dev.err"; then
		cannot "could not determine whether $PIN_INPUT $PIN_REV is on $TRUSTED_BRANCH: $(head -c 300 "$WORK/dev.err")"
	fi
	if ! grep -qxF -- "$PIN_REV" "$WORK/dev.revs"; then
		NOT_ON_DEV="$PIN_INPUT $PIN_REV (locked in flake.lock) is not on $TRUSTED_OWNER/$TRUSTED_REPO $TRUSTED_BRANCH (tip $DEV_TIP). A pin that has not reached $TRUSTED_BRANCH is not the organisation's pin yet; this change stays a draft until it is promoted, then: nix flake update $PIN_INPUT"
	fi
fi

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
	if git_remote -C "$WORK/git" fetch -q --depth 1 --end-of-options "$PIN_URL" "$PIN_REV" 2>"$WORK/git.err" &&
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
patterns = {
    "owner": r"[A-Za-z0-9._-]+",
    "repo": r"[A-Za-z0-9._-]+",
    "rev": r"[0-9a-f]{40}",
    "narHash": r"sha256-[A-Za-z0-9+/]+=*",
}
for k, p in patterns.items():
    if not re.fullmatch(p, str(pin.get(k, ""))):
        print(f"malformed {k}: {pin.get(k)!r}", file=sys.stderr); sys.exit(3)
print(pin["owner"], pin["repo"], pin["rev"], pin["narHash"])
PY
)"; then
	cannot "$SOURCE is not a usable pin"
fi
read -r WANT_OWNER WANT_REPO WANT_REV WANT_NARHASH <<<"$PIN"

if [ "$MODE" = print-rev ]; then
	[ -z "$NOT_ON_DEV" ] || refuse "$NOT_ON_DEV"
	echo "$WANT_REV"
	exit 0
fi

MISMATCHES=()

# flake.lock's reprobuild node.
RB=""
locked_input_or_die RB reprobuild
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
# Prints "<mentions> <rev>...". Every `name = "reprobuild"` in the file must be
# one of two one-line rows this reads: the `deps` entry, which carries
# `revision = "<hex>"`, or the `packages` selection row
# (`{ name = "reprobuild", version = ..., source = ..., selection = ... }`),
# which names no revision. Any other mention (a format change, a multi-line
# table) is exit 4, never skipped.
lock_entry_rev() {
	python3 - "$1" <<'PY'
import re, sys
try:
    text = open(sys.argv[1]).read()
except OSError as e:
    print(f"unreadable: {e}", file=sys.stderr); sys.exit(3)
mentions = len(re.findall(r'\bname\s*=\s*"reprobuild"', text))
revs, selections = [], 0
for row in re.findall(r'\{ name = "reprobuild",[^{}\n]*\}', text):
    rev = re.search(r'\brevision = "([0-9a-f]+)"', row)
    if rev:
        revs.append(rev.group(1))
    elif re.fullmatch(r'\{ name = "reprobuild", version = "[^"]*", source = "[^"]*", selection = "[^"]*" \}', row):
        selections += 1
if len(revs) + selections != mentions:
    print(f'mentions name = "reprobuild" {mentions} time(s), but only {len(revs) + selections} of them '
          'is a row this check can read (a one-line `{ name = "reprobuild", ..., revision = "<hex>", ... }` '
          'deps entry, or the one-line packages selection row)', file=sys.stderr)
    sys.exit(4)
print(mentions, *revs)
PY
}
# check_repro_lock <file> required|optional: an optional lock becomes required
# as soon as it mentions `name = "reprobuild"`.
check_repro_lock() {
	local file="$1" required="$2" out mentions revs rel
	rel="${file#"$REPO_ROOT"/}"
	out="$(lock_entry_rev "$file" 2>"$WORK/lock.err")" || cannot "$rel: $(cat "$WORK/lock.err")"
	read -r mentions revs <<<"$out"
	[ "$mentions" -eq 0 ] || required=required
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
		# A platform lock without any reprobuild entry is fine; one that
		# mentions it is checked, and must parse (lock_entry_rev).
		check_repro_lock "$f" optional
	done
fi

if [ "${#MISMATCHES[@]}" -eq 0 ] && [ -z "$NOT_ON_DEV" ]; then
	if [ "$REQUIRE_ON_DEV" = 1 ]; then
		on_dev=", and $PIN_INPUT $PIN_REV is on $TRUSTED_BRANCH"
	else
		on_dev=" (on-$TRUSTED_BRANCH not checked: no --require-on-dev)"
	fi
	echo "OK: reprobuild is $WANT_REV ($WANT_NARHASH) in flake.lock, repro.lock and locks/*.lock, as $SOURCE says$on_dev"
	exit 0
fi

{
	echo "FAIL: this repository's reprobuild is not the organisation's pin."
	echo "  pin source: $SOURCE"
	[ -z "$NOT_ON_DEV" ] || echo "  - $NOT_ON_DEV"
	if [ "${#MISMATCHES[@]}" -gt 0 ]; then
		for m in "${MISMATCHES[@]}"; do
			echo "  - $m"
		done
		echo "  To align them (see the comment on the 'reprobuild' input in flake.nix):"
		echo "    nix flake lock --override-input reprobuild github:$WANT_OWNER/$WANT_REPO/$WANT_REV"
		echo "    repro lock update reprobuild --to $WANT_REV"
		echo "  or, to move to a newer pin first: nix flake update $PIN_INPUT, then re-run this check."
	else
		echo "  The locks agree with that pin; only its revision is not on $TRUSTED_BRANCH yet."
	fi
} >&2
exit 1
