#!/usr/bin/env bash
# ci/test/frontend-packages-test.sh [<system>] -- the flake installs every
# front-end `ct --ui=<name>` hands off to.
#
# `ct` chooses among four front-ends (src/ct/ui_selection.nim): the Electron
# desktop it is part of, and three component binaries it execs --
# `codetracer-tui`, `codetracer-gpui` and `codetracer-zgui` -- which it finds
# on PATH when a Nix profile installed them (src/ct/launch/ui_dispatch.nim,
# `resolveComponentBinary`). So for an install from this flake to reach every
# front-end, the flake must export a package per front-end for <system>
# (default: aarch64-darwin, the operators' test-drive host), each evaluating,
# each declaring <system> supported, and each naming as its main program
# exactly the binary `ct` looks for. That last name is read from
# ui_selection.nim, not restated here, so a rename on either side fails.
#
# FLAKE_REF overrides the flake reference (default `.?submodules=1`, as the
# package builds use; `.` evaluates a checkout whose submodules are absent).
#
# Evaluation only: building is the cache-push job's and the smoke script's
# (ci/test/packaged-frontends-smoke.sh). Negative control: drop
# `codetracer-zgui` from nix/packages/default.nix and this names it.
set -euo pipefail
cd "$(dirname "$0")/../.."
system="${1:-aarch64-darwin}"

# package|main program
expected=("codetracer|ct")
for bin in codetracer-tui codetracer-gpui codetracer-zgui; do
	if ! grep -q "componentBin: \"${bin}\"" src/ct/ui_selection.nim; then
		echo "FAIL: src/ct/ui_selection.nim hands off to no '${bin}'; update this test with it" >&2
		exit 1
	fi
	expected+=("${bin}|${bin}")
done

names=()
for e in "${expected[@]}"; do names+=("\"${e%%|*}\""); done
# shellcheck disable=SC2016 # Nix, not shell
apply='ps: builtins.listToAttrs (map (n: { name = n; value =
  if !(ps ? ${n}) then { missing = true; } else
  let p = ps.${n}; d = builtins.tryEval p.drvPath; in {
    missing = false;
    evaluates = d.success;
    mainProgram = p.meta.mainProgram or null;
    platforms = p.meta.platforms or null;
  }; }) [ '"${names[*]}"' ])'
report="$(nix eval --json "${FLAKE_REF:-.?submodules=1}#packages.${system}" --apply "${apply}")"

fail=0
for e in "${expected[@]}"; do
	pkg="${e%%|*}" bin="${e##*|}"
	problem="$(
		python3 -I -B - "${report}" "${pkg}" "${bin}" "${system}" <<'PY'
import json, sys
report, pkg, binary, system = sys.argv[1:5]
r = json.loads(report)[pkg]
if r["missing"]:
    print(f"the flake exports no packages.{system}.{pkg}")
elif not r["evaluates"]:
    print(f"packages.{system}.{pkg} does not evaluate")
elif r["mainProgram"] != binary:
    print(f"packages.{system}.{pkg} has mainProgram {r['mainProgram']!r}, but ct looks for {binary!r}")
elif r["platforms"] is not None and system not in r["platforms"]:
    print(f"packages.{system}.{pkg} does not list {system} in meta.platforms")
PY
	)"
	if [ -n "${problem}" ]; then
		echo "FAIL: ${problem}"
		fail=1
	else
		echo "ok: packages.${system}.${pkg} -> bin/${bin}"
	fi
done
exit "${fail}"
