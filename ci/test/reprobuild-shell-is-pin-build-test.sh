#!/usr/bin/env bash
#
# Contract suite for scripts/check-reprobuild-shell-is-pin-build.sh.
#
# The check holds the `repro` the dev shells ship equal to the organisation
# pin's own build: the shells' `reprobuild` must have the pin's drvPath and
# outPath, and flake.lock may carry no `follows` from this flake into
# Reprobuild's inputs. Each case below runs it over fixture flakes:
#
#   * a fixture "reprobuild" flake whose package embeds a value from its own
#     `nixpkgs` input (fixture A), and a consumer flake with `default`, `ci`
#     and `bare` (no reprobuild) shells and a `metacraft-github-actions` input
#     carrying pins/reprobuild.json;
#   * aligned: the consumer takes Reprobuild with its own inputs. Exit 0.
#   * NEGATIVE CONTROL: the consumer adds
#     `inputs.reprobuild.inputs.nixpkgs.follows` onto its own fixture B, the
#     shape flake.nix had before it was held at the pin. The derivation
#     changes, and both halves must fail (exit 1).
#   * a follows onto a node with the same content: the derivation is the
#     same, and the static half alone must still fail (exit 1).
#   * the pin's `attrs.repro` naming another package: exit 1.
#   * a shell without reprobuild (exit 1), a shell that does not exist
#     (exit 2), a malformed shell name (exit 2), no nix on PATH (exit 2), and
#     a pins file with a malformed rev (exit 3).
#
# The pin's build is read from the fixture through CT_SHELL_PIN_FLAKE_REF.
# Everything is `path:` flakes with plain `builtins.derivation`s, evaluated
# and never built: nix is required, nixpkgs and the network are not.
#
# Run: bash ci/test/reprobuild-shell-is-pin-build-test.sh

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CHECK="$REPO_ROOT/scripts/check-reprobuild-shell-is-pin-build.sh"

[ -f "$CHECK" ] || {
	echo "FAIL: the script under test is missing: $CHECK" >&2
	exit 1
}
command -v nix >/dev/null 2>&1 || {
	echo "FAIL: nix is not on PATH; this suite evaluates fixture flakes" >&2
	exit 1
}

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

NIX_FLAGS=(--extra-experimental-features "nix-command flakes")
SYSTEM="$(nix "${NIX_FLAGS[@]}" eval --impure --raw --expr builtins.currentSystem)"

# pkgs <dir> <tag>: a fixture "nixpkgs" whose only output is a string.
pkgs() {
	mkdir -p "$1"
	printf '{ outputs = _: { tag = "%s"; }; }\n' "$2" >"$1/flake.nix"
}

pkgs "$TMP/pkgsA" A
pkgs "$TMP/pkgsA2" A # same content as A under another node
pkgs "$TMP/pkgsB" B

mkdir -p "$TMP/rb"
cat >"$TMP/rb/flake.nix" <<EOF
{
  inputs.nixpkgs.url = "path:$TMP/pkgsA";
  outputs = { nixpkgs, ... }: let
    mk = name: body: builtins.derivation {
      inherit name;
      pname = "reprobuild";
      system = "$SYSTEM";
      builder = "/bin/sh";
      args = [ "-c" "echo \${body} > \$out" ];
    };
  in {
    packages."$SYSTEM" = {
      default = mk "reprobuild-0.0.1" nixpkgs.tag;
      other = mk "reprobuild-0.0.1" "other-\${nixpkgs.tag}";
    };
  };
}
EOF
nix "${NIX_FLAGS[@]}" flake lock "path:$TMP/rb" 2>/dev/null

# mga <dir> <rev> <repro attr>: a fixture metacraft-github-actions.
mga() {
	mkdir -p "$1/pins"
	echo '{ outputs = _: { }; }' >"$1/flake.nix"
	cat >"$1/pins/reprobuild.json" <<EOF
{
  "schema": 1, "tool": "reprobuild",
  "owner": "metacraft-labs", "repo": "reprobuild",
  "rev": "$2",
  "narHash": "sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
  "attrs": { "repro": "$3" }
}
EOF
}

GOOD_REV=1111111111111111111111111111111111111111
mga "$TMP/mga" "$GOOD_REV" default
mga "$TMP/mga-other" "$GOOD_REV" other
mga "$TMP/mga-bad" "--upload-pack=x" default

# consumer <dir> <mga dir> <extra reprobuild input lines>
consumer() {
	mkdir -p "$1"
	cat >"$1/flake.nix" <<EOF
{
  inputs = {
    pkgsB.url = "path:$TMP/pkgsB";
    pkgsA2.url = "path:$TMP/pkgsA2";
    metacraft-github-actions.url = "path:$2";
    reprobuild = {
      url = "path:$TMP/rb";
      $3
    };
  };
  outputs = { reprobuild, ... }: let
    shell = name: extra: builtins.derivation {
      inherit name;
      system = "$SYSTEM";
      builder = "/bin/sh";
      args = [ "-c" ": > \$out" ];
      nativeBuildInputs = extra;
    };
    rb = reprobuild.packages."$SYSTEM".default;
  in {
    devShells."$SYSTEM" = {
      default = shell "default" [ rb ];
      ci = shell "ci" [ rb ];
      bare = shell "bare" [ ];
    };
  };
}
EOF
	nix "${NIX_FLAGS[@]}" flake lock "path:$1" 2>/dev/null
}

consumer "$TMP/aligned" "$TMP/mga" ""
consumer "$TMP/follows" "$TMP/mga" 'inputs.nixpkgs.follows = "pkgsB";'
consumer "$TMP/same" "$TMP/mga" 'inputs.nixpkgs.follows = "pkgsA2";'
consumer "$TMP/other-attr" "$TMP/mga-other" ""
consumer "$TMP/bad-pin" "$TMP/mga-bad" ""

# run <flake dir> [args...]: the check against a fixture; sets OUT and RC.
run() {
	local dir="$1"
	shift
	OUT="$(CT_SHELL_PIN_FLAKE_REF="path:$TMP/rb" bash "$CHECK" --flake "path:$dir" "$@" 2>&1)"
	RC=$?
}

echo "aligned: Reprobuild evaluated with its own inputs"
run "$TMP/aligned"
assert_rc "exits 0" "$RC" 0
assert_contains "checks the default shell" "$OUT" "ok   default:"
assert_contains "checks the ci shell" "$OUT" "ok   ci:"
assert_contains "says the pin came from the override" "$OUT" "CT_SHELL_PIN_FLAKE_REF override"
assert_contains "names the pin source" "$OUT" "pins/reprobuild.json at metacraft-github-actions"

echo "negative control: a follows onto this flake's nixpkgs"
run "$TMP/follows"
assert_rc "exits 1" "$RC" 1
assert_contains "the static half names the follows" "$OUT" "input reprobuild/nixpkgs follows pkgsB"
assert_contains "the evaluated half fails the default shell" "$OUT" "devShells.$SYSTEM.default of path:$TMP/follows ships another Reprobuild"
assert_contains "the evaluated half fails the ci shell" "$OUT" "devShells.$SYSTEM.ci of path:$TMP/follows ships another Reprobuild"
assert_absent "does not report OK" "$OUT" "OK:"

echo "a follows that leaves the derivation unchanged"
run "$TMP/same"
assert_rc "exits 1" "$RC" 1
assert_contains "the static half names the follows" "$OUT" "input reprobuild/nixpkgs follows pkgsA2"
assert_absent "the derivations themselves agree" "$OUT" "ships another Reprobuild"

echo "the pin's attrs.repro names another package"
run "$TMP/other-attr"
assert_rc "exits 1" "$RC" 1
assert_contains "names the attribute it built" "$OUT" "#packages.$SYSTEM.other"

echo "a shell that carries no reprobuild"
run "$TMP/aligned" --shell bare
assert_rc "exits 1" "$RC" 1
assert_contains "says so" "$OUT" "carries no reprobuild"

echo "a shell that does not exist"
run "$TMP/aligned" --shell nosuch
assert_rc "exits 2" "$RC" 2
assert_contains "says so" "$OUT" "devShells.$SYSTEM.nosuch of path:$TMP/aligned does not exist"

echo "a malformed shell name"
run "$TMP/aligned" --shell 'a"b'
assert_rc "exits 2" "$RC" 2

echo "a pins file with a malformed rev"
OUT="$(CT_SHELL_PIN_FLAKE_REF='' bash "$CHECK" --flake "path:$TMP/bad-pin" 2>&1)"
RC=$?
assert_rc "exits 3" "$RC" 3
assert_contains "names the bad field" "$OUT" "rev='--upload-pack=x'"

echo "no nix on PATH"
mkdir -p "$TMP/bin"
for tool in bash dirname python3; do
	ln -s "$(command -v "$tool")" "$TMP/bin/$tool"
done
OUT="$(PATH="$TMP/bin" "$TMP/bin/bash" "$CHECK" --flake "path:$TMP/aligned" 2>&1)"
RC=$?
assert_rc "exits 2" "$RC" 2
assert_contains "says why" "$OUT" "nix is not on PATH"

echo
echo "reprobuild shell is pin build check: $PASS passed, $FAILED failed"
[ "$FAILED" -eq 0 ]
