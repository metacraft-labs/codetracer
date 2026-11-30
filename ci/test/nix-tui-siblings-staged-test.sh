#!/usr/bin/env bash
# =============================================================================
# Contract: every workspace sibling the terminal front-end imports is staged
# for the Nix `codetracer-tui` package.
#
# # Why this file exists
#
# `src/frontend/headless_app/session_tabs.nim` imports
# `nim_agents_isonim_viewmodels/agent_harbor/progress_pie`. A developer build
# finds it beside the checkout and `repro.lock` pins it, but the
# `codetracer-tui` derivation compiles against the flake inputs that
# `prepareIsonimSiblings` stages (the `isonimSiblings` list in
# nix/packages/default.nix), plus the few it exports by hand as `*_SRC`.
# nim-agents-isonim-viewmodels was in neither, so the package failed with
#
#     session_tabs.nim(21, 49) Error: cannot open file:
#     nim_agents_isonim_viewmodels/agent_harbor/progress_pie
#
# and the Cache push workflow was red on every `agents` push, while
# `just build-tui` stayed green on every machine that has the sibling.
#
# # What is asserted
#
#   1. Every `repro.lock` sibling whose Nim package (the repo name with `-`
#      spelled `_`) is the first component of an import in a tracked,
#      non-test module under src/frontend/tui, src/frontend/headless_app,
#      src/frontend/viewmodel or src/common is either in `isonimSiblings` or
#      referenced as `inputs.<name>` in the `codetracer-tui` derivation.
#   2. The scan found at least five such siblings, so a change to how imports
#      or the lock are spelled cannot turn this into a vacuous pass.
#   3. Positive control: the check fails, naming the sibling, on a copy of the
#      package file with nim-agents-isonim-viewmodels taken out of
#      `isonimSiblings` (the state that broke Cache push).
#
# Static, with no siblings, no Nix and no network.
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

# check <repo-root> <package-file>: print each unstaged sibling, the count of
# imported siblings on the last line, and exit 1 if any is unstaged.
check() {
	python3 -I - "$1" "$2" <<'PY'
import re
import subprocess
import sys
import tomllib

root, pkg_file = sys.argv[1], sys.argv[2]
lock = tomllib.load(open(f"{root}/repro.lock", "rb"))
siblings = {
    d["name"] for d in lock["lock"]["deps"]
    if d.get("coord_kind") == "vcs" and not d.get("self")
}
by_module = {s.replace("-", "_"): s for s in siblings}

files = subprocess.run(
    ["git", "-C", root, "ls-files", "--", "src/frontend/tui/*.nim",
     "src/frontend/headless_app/*.nim", "src/frontend/viewmodel/*.nim",
     "src/common/*.nim"],
    capture_output=True, text=True, check=True).stdout.split()
imported = {}
for f in files:
    if "/tests/" in f or "/benchmarks/" in f:
        continue
    text = open(f"{root}/{f}", errors="replace").read()
    for m in re.finditer(r"^\s*(?:import|from|include)\s+([^\n#]+)", text, re.M):
        for spec in re.split(r"[,\[\]\s]+", m.group(1)):
            sib = by_module.get(spec.split("/")[0])
            if sib:
                imported.setdefault(sib, f)

pkg = open(pkg_file).read()
m = re.search(r"isonimSiblings\s*=\s*\[(.*?)\];", pkg, re.S)
if not m:
    print("FAIL: no isonimSiblings list in " + pkg_file)
    sys.exit(2)
staged = set(re.findall(r'"([^"]+)"', m.group(1)))
start = pkg.find("codetracer-tui = stdenv.mkDerivation")
if start < 0:
    print("FAIL: no codetracer-tui derivation in " + pkg_file)
    sys.exit(2)
end = pkg.find("installPhase", start)
staged |= set(re.findall(r"inputs\.([A-Za-z0-9_-]+)", pkg[start:end]))

bad = 0
for sib, f in sorted(imported.items()):
    if sib not in staged:
        print(f"UNSTAGED {sib} (imported by {f})")
        bad = 1
print(f"IMPORTED {len(imported)}")
sys.exit(bad)
PY
}

pass=0
fail=0
ok() {
	echo "  ok   $1"
	pass=$((pass + 1))
}
bad() {
	echo "  FAIL $1"
	[ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/       /'
	fail=$((fail + 1))
}

PKG="${REPO_ROOT}/nix/packages/default.nix"

if out="$(check "${REPO_ROOT}" "${PKG}")"; then
	ok "every sibling the terminal front-end imports is staged for codetracer-tui"
else
	bad "every sibling the terminal front-end imports is staged for codetracer-tui" "${out}"
fi

n="$(sed -n 's/^IMPORTED //p' <<<"${out}")"
if [ "${n:-0}" -ge 5 ]; then
	ok "the scan found ${n} imported siblings"
else
	bad "the scan found ${n:-0} imported siblings, expected at least 5" "${out}"
fi

tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT
sed '/isonimSiblings = \[/,/\];/{/"nim-agents-isonim-viewmodels"/d}' "${PKG}" >"${tmp}/default.nix"
if cmp -s "${PKG}" "${tmp}/default.nix"; then
	bad "the positive control removed nim-agents-isonim-viewmodels from isonimSiblings" \
		"the package file did not change"
elif out="$(check "${REPO_ROOT}" "${tmp}/default.nix")"; then
	bad "the check fails when nim-agents-isonim-viewmodels is not staged" "${out}"
elif grep -q '^UNSTAGED nim-agents-isonim-viewmodels ' <<<"${out}"; then
	ok "the check fails when nim-agents-isonim-viewmodels is not staged, naming it"
else
	bad "the check fails naming nim-agents-isonim-viewmodels" "${out}"
fi

echo "--- ${pass} passed, ${fail} failed"
[ "${fail}" -eq 0 ]
