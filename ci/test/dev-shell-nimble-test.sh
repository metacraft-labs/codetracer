#!/usr/bin/env bash
#
# dev-shell-nimble-test.sh -- the dev shells' `nimble` is the one the
# codetracer-toolchains flake provides, and that nimble keeps a leaked
# `GIT_DIR` out of its git calls.
#
# WHY. A git hook or `git bisect run` exports GIT_DIR, GIT_WORK_TREE,
# GIT_INDEX_FILE, GIT_PREFIX and GIT_EXEC_PATH into the command it runs. git
# reads GIT_DIR before it looks at the working directory, so a nimble started
# from such a runner has every git call it makes in a package directory answer
# for the exported repository instead: the installed package records that
# repository's revision as its `vcsRevision` in `nimblemeta.json`, and a second
# install of the same pinned version lands under another checksum, which the
# compiler refuses as a duplicate.
#
# The nimble of metacraft-labs/nix-codetracer-toolchains (`languages/nim`)
# carries `nimble-scrub-git-env.patch` (toolchains a3f782a, 2026-11-09), which
# clears those five variables when nimble starts, before any git call. The
# nixpkgs `nimble` does not. So the shells take nimble from the toolchains, and
# the toolchains revision flake.lock pins has to carry the patch: both were
# wrong at once here. nix/shells/ci-base.nix listed a bare `nimble` inside
# `with pkgs;`, which is nixpkgs' package, and flake.lock pinned toolchains
# e830fd32, whose `nimble` was still `pkgs.nimble`. Either fix alone left the
# shells on an unpatched nimble.
#
# CASES
#   1. No tracked Nix file names the nixpkgs nimble: a `pkgs.nimble`, or a
#      list element that is a bare `nimble` (the nixpkgs package inside
#      `with pkgs;`). It reads the files only, so it also holds
#      nix/shells/armShell.nix, which no flake output imports. Comments are
#      ignored. Case 3 is the authoritative check of the shells that exist.
#   2. The pinned toolchains' `nimble` carries nimble-scrub-git-env.patch.
#   3. Every dev shell of this flake for the current system lists, among its
#      inputs, no nimble other than the toolchains' package (the same store
#      path), and the `ci` and `default` shells, which build the Nim trace
#      writer, list it.
#   4. Every nimble case 3 found, and the toolchains' own, built, passes the
#      toolchains' regression test `tests/check_nimble_git_env.py` from the
#      pinned revision: `nimble install` under an exported GIT_DIR records the
#      package's own revision.
#
# Cases 2-4 evaluate the flake with `builtins.getFlake`, so the shells and the
# toolchains input are exactly what `nix develop` would use. Case 4 builds
# nimble (a minute or two when no cache holds it) and runs it, so it needs
# python3 and git. Nothing here builds a whole shell: case 3 reads the shells'
# package lists, so a package that installed its own bin/nimble ahead of the
# listed one would not be seen.
#
# Exit 0: every case passed. Exit 1: a case failed. Exit 2: the guard could
# not run (nix, python3 or git missing, or the flake did not evaluate) -- not a
# statement about any nimble.
#
#   bash ci/test/dev-shell-nimble-test.sh      (or: just test-dev-shell-nimble)
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRATCH="$(mktemp -d)"
trap 'rm -rf "$SCRATCH"' EXIT HUP INT TERM

readonly PATCH_NAME=nimble-scrub-git-env.patch
readonly CHECK_SCRIPT=tests/check_nimble_git_env.py
features=(--extra-experimental-features 'nix-command flakes')
passed=0 failed=0

ok() {
	passed=$((passed + 1))
	echo "ok   $1"
}

# bad SUMMARY [DETAIL...]: one failed assertion, with its detail lines. A
# DETAIL may hold several lines. (Plain bash 3.2: no mapfile, no associative
# arrays, so the guard also runs under macOS's /bin/bash.)
bad() {
	failed=$((failed + 1))
	echo "FAIL $1" >&2
	shift
	local detail
	for detail in "$@"; do
		printf '%s\n' "$detail" | sed 's/^/     /' >&2
	done
}

cannot_run() {
	echo "dev-shell-nimble-test: cannot run: $1" >&2
	exit 2
}

for tool in nix python3 git; do
	command -v "$tool" >/dev/null || cannot_run "'$tool' is not on PATH"
done

# --- 1. no Nix file names the nixpkgs nimble --------------------------------
# A `#` starts a comment unless it sits in a string; stripping from the first
# `#` can only hide a match later on the same line, never invent one. The
# bracket keeps `pkgs` from matching the tail of a longer identifier (a Nix
# identifier may contain `'` and `-`).
nixpkgs_nimble_awk="$(
	cat <<'AWK'
{ line = $0; sub(/#.*/, "", line) }
line ~ /^[ \t]*nimble[ \t]*$/ ||
line ~ /(^|[^A-Za-z0-9_'-])pkgs\.nimble([^A-Za-z0-9_'-]|$)/ {
	printf "%s:%d: %s\n", FILENAME, FNR, $0
}
AWK
)"
static_hits="$(
	cd "$REPO" &&
		git ls-files -z -- '*.nix' | xargs -0 awk "$nixpkgs_nimble_awk"
)"
if [ -n "$static_hits" ]; then
	bad "a Nix file names the nixpkgs nimble; use the toolchains' (toolchainsPkgs.nimble):" "$static_hits"
else
	ok "no tracked Nix file names the nixpkgs nimble"
fi

# --- evaluate the flake once, for cases 2-4 ----------------------------------
cat >"$SCRATCH/probe.nix" <<'NIX'
let
  flake = builtins.getFlake (builtins.getEnv "DEV_SHELL_NIMBLE_REPO");
  system = builtins.currentSystem;
  toolchains = flake.inputs."codetracer-toolchains";
  nimble = toolchains.packages.${system}.nimble;
  nixpkgsNimble = flake.inputs.nixpkgs.legacyPackages.${system}.nimble;
  isNimble =
    d: builtins.isAttrs d && (d.pname or (builtins.parseDrvName (d.name or "")).name) == "nimble";
  inputLists = [
    "nativeBuildInputs"
    "buildInputs"
    "propagatedNativeBuildInputs"
    "propagatedBuildInputs"
  ];
  describe = d: {
    out = d.outPath;
    drv = d.drvPath;
  };
  nimblesIn =
    shell: map describe (builtins.filter isNimble (builtins.concatMap (a: shell.${a} or [ ]) inputLists));
in
{
  inherit system;
  toolchainsRev = toolchains.rev or "unknown";
  toolchainsSrc = toolchains.outPath;
  nimble = describe nimble;
  nimblePatches = map (p: baseNameOf (toString p)) (nimble.patches or [ ]);
  nixpkgsNimble = nixpkgsNimble.outPath;
  shells = builtins.mapAttrs (_: nimblesIn) flake.devShells.${system};
}
NIX
echo "== evaluating the dev shells and the codetracer-toolchains input of $REPO"
if ! DEV_SHELL_NIMBLE_REPO="$REPO" nix "${features[@]}" eval --impure --json \
	--file "$SCRATCH/probe.nix" >"$SCRATCH/probe.json" 2>"$SCRATCH/probe.err"; then
	tail -n 30 "$SCRATCH/probe.err" >&2
	cannot_run "the flake did not evaluate (nix eval failed; its last lines are above)"
fi

# field NAME...: print one value of the evaluation per line, read with python3
# so that no JSON is taken apart with sed. `shells` prints `<shell> <out> <drv>`.
field() {
	python3 - "$SCRATCH/probe.json" "$@" <<'PY'
import json
import sys

data = json.load(open(sys.argv[1]))
for name in sys.argv[2:]:
    if name == "shells":
        for shell, nimbles in sorted(data["shells"].items()):
            for nimble in nimbles:
                print(shell, nimble["out"], nimble["drv"])
    elif name == "nimblePatches":
        print("\n".join(data["nimblePatches"]))
    elif name in ("nimble.out", "nimble.drv"):
        print(data["nimble"][name.split(".")[1]])
    else:
        print(data[name])
PY
}

toolchains_rev="$(field toolchainsRev)"
toolchains_src="$(field toolchainsSrc)"
nimble_out="$(field nimble.out)"
nimble_drv="$(field nimble.drv)"
nixpkgs_nimble="$(field nixpkgsNimble)"
echo "   codetracer-toolchains $toolchains_rev: nimble $nimble_out"

# --- 2. the pinned toolchains' nimble carries the patch ----------------------
if field nimblePatches | grep -qxF "$PATCH_NAME"; then
	ok "the toolchains' nimble at $toolchains_rev carries $PATCH_NAME"
else
	detail="its nimble is"
	[ "$nimble_out" = "$nixpkgs_nimble" ] && detail="$detail the nixpkgs nimble,"
	bad "the codetracer-toolchains revision flake.lock pins ($toolchains_rev) does not patch nimble" \
		"$detail $nimble_out, with patches: [$(field nimblePatches | paste -sd ' ' -)]" \
		"$PATCH_NAME landed in toolchains a3f782a; pin a revision that contains it"
fi

# --- 3. the shells list the toolchains' nimble, and only it -------------------
system="$(field system)"
shell_nimbles="$(field shells)" # `<shell> <out> <drv>` per listed nimble
while read -r shell out _drv; do
	[ -n "$shell" ] || continue
	if [ "$out" = "$nimble_out" ]; then
		ok "devShells.$system.$shell lists the toolchains' nimble"
	else
		what="another nimble"
		[ "$out" = "$nixpkgs_nimble" ] && what="the nixpkgs nimble"
		bad "devShells.$system.$shell lists $what, not the toolchains' one:" \
			"lists:      $out" \
			"toolchains: $nimble_out" \
			"name the toolchains' package (toolchainsPkgs.nimble), not \`nimble\` from \`with pkgs;\`"
	fi
done <<<"$shell_nimbles"
for shell in ci default; do
	if ! printf '%s\n' "$shell_nimbles" | grep -q "^$shell "; then
		bad "devShells.$system.$shell lists no nimble at all" \
			"nix/shells/ci-base.nix puts one in the ci and default shells for the Nim" \
			"trace writer's build; without it a build takes whatever nimble is ambient"
	fi
done

# --- 4. that nimble keeps an exported GIT_DIR out of its git calls ------------
# Every distinct nimble the shells list, and the toolchains' own.
to_test="$(
	{
		echo "$nimble_out $nimble_drv"
		printf '%s\n' "$shell_nimbles" | awk 'NF == 3 { print $2, $3 }'
	} | sort -u
)"
check="$toolchains_src/$CHECK_SCRIPT"
if [ ! -f "$check" ]; then
	bad "the pinned codetracer-toolchains ($toolchains_rev) has no $CHECK_SCRIPT" \
		"it predates the nimble GIT_DIR fix (a3f782a), so no nimble here was checked"
else
	while read -r out drv; do
		echo "== nix build $out"
		log="$SCRATCH/build.log"
		if ! nix "${features[@]}" build --no-link "$drv^out" >"$log" 2>&1; then
			tail -n 30 "$log" >&2
			cannot_run "nix build of $drv failed (its last lines are above)"
		fi
		if result="$(python3 "$check" "$out/bin/nimble" 2>&1)"; then
			ok "$out/bin/nimble records a package's own revision under an exported GIT_DIR"
		else
			bad "$out/bin/nimble lets an exported GIT_DIR answer its git calls ($CHECK_SCRIPT):" \
				"$result"
		fi
	done <<<"$to_test"
fi

echo "TEST-COUNTS: executed=$((passed + failed)) passed=$passed failed=$failed skipped=0"
[ "$failed" -eq 0 ]
