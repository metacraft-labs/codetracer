#!/usr/bin/env bash
#
# check-reprobuild-shell-is-pin-build.sh -- fail, naming both store paths, when
# the `repro` this repository's dev shells ship is not the organisation pin's
# own build of Reprobuild.
#
# scripts/check-reprobuild-matches-org-pin.sh holds the `reprobuild` input at
# the pin's rev and narHash. That is not enough on its own: the derivation is
# also a function of the inputs Reprobuild is evaluated with. While flake.nix
# made Reprobuild's nixpkgs, nixos-modules, flake-parts and git-hooks
# `follows` this flake's, the shells built another `repro` from the same
# revision. At reprobuild 2075be95 that was
# /nix/store/g6bvh6jv…-reprobuild-0.2.38 (llclkldx….drv), where the pin
# builds /nix/store/hxfrj6bb…-reprobuild-0.2.38 (cb85ms1q….drv): another
# nixpkgs, so another stdenv, bash, just, openssl, sqlite, clingo, zstd and
# nim-fork. CI's setup-reprobuild and the rest of the organisation run the
# pin's build, so a shell carrying the other one is checked against a binary
# nobody else runs.
#
# The rule has two halves.
#
#   * Statically: no input under flake.lock's root `reprobuild` node follows
#     a node outside it, i.e. this flake adds no `follows` to Reprobuild's
#     inputs. A follows can leave the drvPath unchanged today (one onto a
#     node at the same revision) and change it at the next relock of either
#     side, so it is refused even then.
#   * Evaluated: for each dev shell checked (default: `default` and `ci`, for
#     the evaluating system), every input of the shell whose pname is
#     `reprobuild` has the same drvPath and outPath as
#     `packages.<system>.<attrs.repro>` of
#     `github:<owner>/<repo>/<rev>?narHash=<narHash>`, where those fields are
#     `pins/reprobuild.json` of the `metacraft-github-actions` input
#     flake.lock locks. A shell that carries no `reprobuild` at all fails too.
#
# Both sides are evaluated, nothing is built. The shells are read from the
# committed flake configuration (flake.nix and flake.lock): develop mode's
# `--override-input` sibling substitution is not applied, because that is a
# property of a workspace checkout, not of this repository's lock.
#
# Exit status:
#   0  every checked shell's `reprobuild` is the pin's build
#   1  a shell's `reprobuild` differs from the pin's build, or a shell has none
#   2  could not check: no nix, the evaluation failed, or a named shell does
#      not exist for this system
#   3  pins/reprobuild.json carries a malformed owner, repo, rev or narHash
#
# Usage:
#   bash scripts/check-reprobuild-shell-is-pin-build.sh [--shell NAME]... [--flake REF]
#
#   --shell NAME  check devShells.<system>.NAME (repeatable; default: default, ci)
#   --flake REF   the flake to check (default: git+file://<this repo>?submodules=1)
#
# Environment (the contract suite uses this; nothing else needs to):
#   CT_SHELL_PIN_FLAKE_REF  evaluate the pin's build from this flake ref instead
#                           of the github ref pins/reprobuild.json names. The
#                           output says so.
#
# Run by ci/lint/bash.sh and `just check-reprobuild-shell-is-pin-build`.
# Contract suite: ci/test/reprobuild-shell-is-pin-build-test.sh.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FLAKE="git+file://$ROOT?submodules=1"
SHELLS=()

usage() {
	sed -n '/^# Usage:/,/^# Environment/p' "${BASH_SOURCE[0]}" | sed -e '$d' -e 's/^# \{0,1\}//' >&2
}

while [ $# -gt 0 ]; do
	case "$1" in
	--shell)
		[ $# -ge 2 ] || {
			usage
			exit 2
		}
		SHELLS+=("$2")
		shift 2
		;;
	--flake)
		[ $# -ge 2 ] || {
			usage
			exit 2
		}
		FLAKE="$2"
		shift 2
		;;
	-h | --help)
		usage
		exit 0
		;;
	*)
		echo "check-reprobuild-shell-is-pin-build: unknown argument '$1'" >&2
		usage
		exit 2
		;;
	esac
done
[ ${#SHELLS[@]} -gt 0 ] || SHELLS=(default ci)

for s in "${SHELLS[@]}"; do
	case "$s" in
	"" | *[!A-Za-z0-9_-]*)
		echo "check-reprobuild-shell-is-pin-build: shell name '$s' is not [A-Za-z0-9_-]+" >&2
		exit 2
		;;
	esac
done

cannot() {
	echo "CANNOT CHECK: $*" >&2
	exit 2
}

command -v nix >/dev/null 2>&1 || cannot "nix is not on PATH"
command -v python3 >/dev/null 2>&1 || cannot "python3 is not on PATH"

# Every variable reaches the expression through the environment, never by
# interpolation into its text.
# shellcheck disable=SC2016 # the ${...} below are Nix, not shell
EXPR='
let
  env = builtins.getEnv;
  flake = builtins.getFlake (env "CT_SP_FLAKE");
  system = builtins.currentSystem;
  shellNames = builtins.fromJSON (env "CT_SP_SHELLS");
  pinPath = "${flake.inputs.metacraft-github-actions}/pins/reprobuild.json";
  pin = builtins.fromJSON (builtins.readFile pinPath);
  ok = re: v: builtins.isString v && builtins.match re v != null;
  pinValid =
    ok "[A-Za-z0-9._-]+" (pin.owner or null)
    && ok "[A-Za-z0-9._-]+" (pin.repo or null)
    && ok "[0-9a-f]{40}" (pin.rev or null)
    && ok "sha256-[A-Za-z0-9+/]+=*" (pin.narHash or null);
  attr = (pin.attrs or { }).repro or "default";
  enc = builtins.replaceStrings [ "+" "/" "=" ] [ "%2B" "%2F" "%3D" ];
  override = env "CT_SP_PIN_FLAKE_REF";
  pinRef =
    if override != "" then override
    else "github:${pin.owner}/${pin.repo}/${pin.rev}?narHash=${enc pin.narHash}";
  pinPkg = (builtins.getFlake pinRef).packages.${system}.${attr};
  shellsHere = flake.devShells.${system} or { };
  inputsOf = s:
    (s.nativeBuildInputs or [ ]) ++ (s.buildInputs or [ ])
    ++ (s.propagatedNativeBuildInputs or [ ]) ++ (s.propagatedBuildInputs or [ ]);
  isRb = p: builtins.isAttrs p && (p.pname or "") == "reprobuild";
  # Not `outPath`: builtins.toJSON turns an attrset with one into that string.
  describe = p: { name = p.name; drv = p.drvPath; out = p.outPath; };
in
{
  inherit system;
  lock = builtins.readFile "${flake.outPath}/flake.lock";
  pinFile = { owner = pin.owner or null; repo = pin.repo or null; rev = pin.rev or null; narHash = pin.narHash or null; inherit attr; };
  pinValid = pinValid;
  pinRef = if pinValid || override != "" then pinRef else null;
  mgaRev = flake.inputs.metacraft-github-actions.rev or null;
  pin = if pinValid || override != "" then describe pinPkg else null;
  shells = builtins.listToAttrs (map (n: {
    name = n;
    value = if shellsHere ? ${n} then map describe (builtins.filter isRb (inputsOf shellsHere.${n})) else null;
  }) shellNames);
}
'

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT HUP INT TERM

SHELLS_JSON="$(printf '%s\n' "${SHELLS[@]}" | python3 -c 'import json,sys; print(json.dumps([l.rstrip("\n") for l in sys.stdin]))')"

if ! CT_SP_FLAKE="$FLAKE" CT_SP_SHELLS="$SHELLS_JSON" CT_SP_PIN_FLAKE_REF="${CT_SHELL_PIN_FLAKE_REF:-}" \
	nix --extra-experimental-features "nix-command flakes" eval --impure --json --expr "$EXPR" >"$WORK/out.json" 2>"$WORK/err"; then
	cannot "evaluating $FLAKE and the pin's Reprobuild failed: $(grep -v '^warning:\|^evaluation warning:' "$WORK/err" | tail -n 15)"
fi

python3 - "$WORK/out.json" "$FLAKE" "${CT_SHELL_PIN_FLAKE_REF:-}" <<'PY'
import json, sys

data = json.load(open(sys.argv[1]))
flake, override = sys.argv[2], sys.argv[3]
system = data["system"]
pf = data["pinFile"]
src = f"pins/reprobuild.json at metacraft-github-actions {data.get('mgaRev')} (from flake.lock)"

if not data["pinValid"] and not override:
    print(f"MALFORMED PIN: {src} has owner={pf['owner']!r} repo={pf['repo']!r} "
          f"rev={pf['rev']!r} narHash={pf['narHash']!r}", file=sys.stderr)
    sys.exit(3)

pin = data["pin"]
via = f"{data['pinRef']}#packages.{system}.{pf['attr']}"
if override:
    via += " (CT_SHELL_PIN_FLAKE_REF override, not the github ref the pin names)"

failed = missing = False

# Static half: no input anywhere under the root `reprobuild` node may follow
# a node outside it. Such a follows is this flake overriding an input
# Reprobuild locks itself; one that happens to leave the drvPath unchanged
# today changes it at the next relock of either side.
lock = json.loads(data["lock"])
nodes = lock["nodes"]
top = nodes["root"]["inputs"].get("reprobuild")
if top is None:
    print(f"FAIL: flake.lock of {flake} has no root `reprobuild` input", file=sys.stderr)
    sys.exit(1)
if isinstance(top, list):
    print(f"FAIL: flake.lock's root `reprobuild` input follows {'/'.join(top)}", file=sys.stderr)
    sys.exit(1)
seen, stack = set(), [(top, "reprobuild")]
while stack:
    node, path = stack.pop()
    if node in seen:
        continue
    seen.add(node)
    for name, target in sorted((nodes[node].get("inputs") or {}).items()):
        if isinstance(target, list):
            if not target or target[0] != "reprobuild":
                failed = True
                print(f"FAIL: flake.lock: input {path}/{name} follows {'/'.join(target) or '<root>'}, "
                      f"outside reprobuild's own inputs. Reprobuild must be evaluated with the inputs "
                      f"its own flake.lock pins; remove the `follows` from flake.nix and relock.",
                      file=sys.stderr)
        else:
            stack.append((target, f"{path}/{name}"))
for name, found in data["shells"].items():
    where = f"devShells.{system}.{name} of {flake}"
    if found is None:
        print(f"CANNOT CHECK: {where} does not exist", file=sys.stderr)
        missing = True
        continue
    if not found:
        print(f"FAIL: {where} carries no reprobuild; the pin's build is {pin['out']}", file=sys.stderr)
        failed = True
        continue
    for p in found:
        if p["drv"] == pin["drv"] and p["out"] == pin["out"]:
            print(f"ok   {name}: {p['out']} ({p['drv']})")
        else:
            failed = True
            print(f"FAIL: {where} ships another Reprobuild than the organisation pin's build.\n"
                  f"       shell: {p['out']}\n"
                  f"              {p['drv']}\n"
                  f"       pin:   {pin['out']}\n"
                  f"              {pin['drv']}\n"
                  f"       pin source: {src}, built as {via}\n"
                  f"       The same rev with another drvPath means Reprobuild is evaluated with other\n"
                  f"       inputs here: look for `inputs.reprobuild.inputs.<name>.follows` in flake.nix\n"
                  f"       (none may exist), then run scripts/check-reprobuild-matches-org-pin.sh.",
                  file=sys.stderr)

if failed:
    sys.exit(1)
if missing:
    sys.exit(2)
print(f"OK: the dev shells' reprobuild is the organisation pin's build {pin['out']} "
      f"({pin['drv']}), {via}; pin source: {src}")
PY
