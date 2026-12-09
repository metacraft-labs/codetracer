#!/usr/bin/env bash
# The dev-env's Nix can lock this flake with every sibling substituted, as
# reprobuild's develop mode does on a nested `repro exec`.
#
# A sibling build re-enters the dev shell through `repro exec` (src/db-backend's
# build.rs, test lanes, the push hook). That inner `repro` evaluates this flake
# with the Nix the dev-env provisions, which is older than the fleet's (Nix
# 2.28.5 at reprobuild's stdlib pin), and it passes one `--override-input` per
# sibling checkout (`repro flake override-args --all`). A substituted input is
# not covered by flake.lock, so Nix locks its inputs again.
#
# Nix 2.28.5 cannot read an input override two or more inputs deep
# (`a.inputs.b.inputs.c.follows`): it resolves the middle input from the flake
# registry and fails with "cannot find flake 'flake:<name>' in the flake
# registries". Nix 2.34 reads it, so the outer `repro exec` passes and only the
# nested one fails. On 2026-12-09 it failed three times over: in
# codetracer-trace-format-nim's flake, in the devops-modules revision
# nix-codetracer-toolchains locked, and here, in
# `nix-blockchain-development.inputs.nixos-modules.inputs.reprobuild.follows`.
# ci/test/dev-env-flake-metadata-test.sh does not catch it: it substitutes no
# sibling, so nothing is locked again.
#
# Cases:
#   1. No input override in flake.nix is two or more inputs deep. Reads
#      flake.nix only; needs no sibling. A synthetic flake with such an override
#      must be refused by the same test first, so the case cannot pass vacuously.
#   2. The Nix on PATH (the dev-env's) locks this flake with
#      `repro flake override-args --all`, into a scratch lock file: flake.lock
#      is never written. Needs `repro` on PATH and sibling checkouts. When either
#      is missing the case is SKIPPED, loudly;
#      CT_SIBLING_OVERRIDES_LOCK_STRICT=1 makes a skip a failure.
#
# Real Nix, real flake.nix, real sibling checkouts; nothing is mocked.
set -euo pipefail

repo_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
strict=${CT_SIBLING_OVERRIDES_LOCK_STRICT:-0}
features=(--extra-experimental-features 'nix-command flakes')
failed=0 passed=0 skipped=0

scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT

# deep_overrides FLAKE_NIX: print `<input>.inputs.<b>.inputs...` for every
# override two or more inputs deep. It walks the declarations, so every Nix
# spelling of the attribute path is covered.
deep_overrides() {
	# shellcheck disable=SC2016 # `${...}` is Nix interpolation, not the shell's
	nix "${features[@]}" eval --raw --file "$1" --apply '
    flake:
    let
      ins = flake.inputs or { };
      deep = name: spec:
        let sub = if builtins.isAttrs spec then spec.inputs or { } else { }; in
        builtins.concatMap
          (b: let s = sub.${b}; in
            if builtins.isAttrs s && s ? inputs && s.inputs != { }
            then [ "${name}.inputs.${b}.inputs.{${builtins.concatStringsSep "," (builtins.attrNames s.inputs)}}" ]
            else [ ])
          (builtins.attrNames sub);
    in
    builtins.concatStringsSep "\n" (builtins.concatMap (n: deep n ins.${n}) (builtins.attrNames ins))'
}

# --- 1. no override two or more inputs deep ---------------------------------
mkdir -p "$scratch/control"
cat >"$scratch/control/flake.nix" <<'NIX'
{
  inputs.a.url = "github:example/a";
  inputs.a.inputs.b.inputs.c.follows = "";
  outputs = _: { };
}
NIX
if [ -z "$(deep_overrides "$scratch/control/flake.nix")" ]; then
	echo "FAIL: the deep-override walk finds nothing in a flake that has one; case 1 would pass vacuously" >&2
	failed=$((failed + 1))
else
	found=$(deep_overrides "$repo_root/flake.nix")
	if [ -n "$found" ]; then
		echo "FAIL: flake.nix overrides inputs two or more inputs deep, which Nix 2.28.5 cannot read:" >&2
		printf '%s\n' "$found" | sed 's/^/  /' >&2
		failed=$((failed + 1))
	else
		echo "ok   no input override in flake.nix is two or more inputs deep"
		passed=$((passed + 1))
	fi
fi

# --- 2. the dev-env's Nix locks the flake with every sibling substituted -----
skip() {
	echo "SKIP: $1" >&2
	skipped=$((skipped + 1))
	if [ "$strict" = 1 ]; then
		echo "FAIL: CT_SIBLING_OVERRIDES_LOCK_STRICT=1 and the sibling case was skipped" >&2
		failed=$((failed + 1))
	fi
}
if ! command -v repro >/dev/null; then
	skip "no repro on PATH; run this inside the dev-env (repro exec . -- just test-dev-env-sibling-overrides-lock)"
elif ! override_args=$(cd "$repo_root" && repro flake override-args --all 2>"$scratch/override-args.err"); then
	cat "$scratch/override-args.err" >&2
	echo "FAIL: repro flake override-args --all failed" >&2
	failed=$((failed + 1))
else
	args=()
	eval "args=($override_args)"
	if [ "${#args[@]}" -eq 0 ]; then
		skip "no sibling checkout is substituted, so there is nothing to lock again"
	else
		version=$(nix --version)
		if out=$(nix "${features[@]}" flake lock --output-lock-file "$scratch/flake.lock" \
			"${args[@]}" "git+file://$repo_root" 2>&1); then
			echo "ok   $version locks this flake with $((${#args[@]} / 3)) sibling(s) substituted"
			passed=$((passed + 1))
		else
			printf '%s\n' "$out" | grep -E 'while updating|error:' >&2 || printf '%s\n' "$out" >&2
			echo "FAIL: $version cannot lock this flake with the sibling checkouts substituted, so a nested repro exec fails" >&2
			failed=$((failed + 1))
		fi
	fi
fi

echo "TEST-COUNTS: executed=$((passed + failed)) passed=$passed failed=$failed skipped=$skipped"
[ "$failed" -eq 0 ]
