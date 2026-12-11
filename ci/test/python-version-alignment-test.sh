#!/usr/bin/env bash
#
# Contract suite for scripts/test-python-version-alignment.sh.
#
# The guard it covers asserts that every place a Python version can be OBSERVED
# still agrees with the one place it is DECLARED —
# `codetracer-python-recorder/.python-version`, in the repo that produces the
# ABI-locked artefact. Its header explains why that matters: a CPython
# extension module is ABI-locked to its interpreter's minor version, and when
# `.python-recorder-venv` was 3.13 while
# `codetracer_python_recorder.cpython-312-*.so` was 3.12, `ct record x.py`
# refused to run and the `record-python-happy-path` E2E edge went red.
#
# What THIS suite is for is the failure mode that guard is most exposed to:
# passing vacuously. Its checks are conditional on artifacts existing — a venv,
# a built `.so`, a sibling checkout — so on a bare tree it can find nothing to
# compare and still exit 0. Every case below therefore drives the real guard
# against a synthetic workspace carrying ONE seeded defect and asserts both
# that the right diagnostic appears and that the run actually failed; the
# aligned case asserts the converse. Three cases exist purely to prove the
# guard is not reading literals:
#
#   * `the declaration is the thing being followed` moves the recorder's
#     `.python-version` from 3.12 to 3.13 and asserts the verdicts INVERT — the
#     3.13 venv that failed now passes, and the cpython-312 extension and the
#     Windows YAML literal that passed now fail. A guard with "3.12" written in
#     it would pass both times.
#   * `a comment is not a defect` puts `python3 -m venv` inside a nix comment
#     and asserts the guard stays green — the shape that would otherwise make
#     the guard fire on its own documentation and get deleted.
#   * `...and the same source under a __future__ import does not raise it`
#     gives (G) the identical annotation under PEP 563 and asserts the floor is
#     unconstrained again. A guard that grepped for `|` fails that case.
#
# Two more groups cover the boundary the declaration cannot cross. The first is
# the Windows origin-DAP lanes' interpreter request (`uv venv --python 3.N` in
# their own workflows, or the older setup-python `python-version:` key). It is
# compared because it runs before the recorder is checked out. That group also
# copies the shipped workflows and drifts their request, because the lanes once
# moved where the guard did not look and it reported n/a over them. The second
# is `codetracer/env.ps1`, which provisions no Python today and must not start
# choosing a version of its own.
#
# The interpreters are stubs: two-line scripts that answer the guard's
# `sys.version_info` probe with a version this suite chooses, and its import
# probe with an exit code this suite chooses. That keeps the suite hermetic
# (no python3.13 needed to test the 3.13 case) and lets it seed versions that
# do not exist on the host.
#
# One more covers the vacuous pass that lies in the shell rather than the tree:
# `a dev shell that lost its exports is not a run outside the dev shell` runs
# the guard with CT_DEV_SHELL set and the CODETRACER_PYTHON_* exports gone, and
# asserts the failure that a run outside the shell, also covered, does not get.
#
# Pure bash. No network, no nix, no dev shell, no real Python, about a second.
#
# Run: bash ci/test/python-version-alignment-test.sh

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
GUARD="$REPO_ROOT/scripts/test-python-version-alignment.sh"

[ -f "$GUARD" ] || {
	echo "FAIL: the script under test is missing: $GUARD" >&2
	exit 1
}

# The guard's (G) leg parses the pure recorder's AST, so it needs a real
# interpreter -- the one thing here that cannot be stubbed. Say so up front
# rather than letting four assertions fail with a confusing diagnostic, and
# say it as a FAILURE: a suite that quietly stops exercising a leg of the
# guard is the exact shape of rot this whole file exists to prevent.
command -v python3 >/dev/null 2>&1 || {
	echo "FAIL: no python3 on PATH; the (G) cases cannot be exercised." >&2
	echo "      Run this from the dev shell (ci/lint/bash.sh does)." >&2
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
		printf '%s\n' "$2" | sed 's/^/       /' >&2
	fi
}

assert_contains() { # <label> <haystack> <needle>
	case "$2" in
	*"$3"*) ok "$1" ;;
	*) bad "$1" "expected to find: $3
--- actual output ---
$2" ;;
	esac
}

assert_absent() { # <label> <haystack> <needle>
	case "$2" in
	*"$3"*) bad "$1" "expected NOT to find: $3
--- actual output ---
$2" ;;
	*) ok "$1" ;;
	esac
}

assert_rc() { # <label> <actual> <expected>
	if [ "$2" = "$3" ]; then
		ok "$1"
	else
		bad "$1" "expected exit $3, got $2"
	fi
}

# ---------------------------------------------------------------------------
# Synthetic tree construction
# ---------------------------------------------------------------------------

# uv_venv <interpreter request>
#
# The shipped lanes' venv command, with the request this case chooses: what
# `.github/workflows/origin-dap-windows.yml` runs, `--python 3.12` included.
uv_venv() {
	# shellcheck disable=SC2016 # PowerShell variables, written into a workflow
	printf '& $uv venv --seed %s --python-preference only-managed $venv' "$1"
}

# write_windows_lane <dir> <job id> <venv command line> <version in prose>
#
# One Windows origin-DAP lane as a reusable workflow of its own. Besides the
# command, the step SAYS a version three times, as the shipped one does: in its
# name, in an error message, and in a comment that spells the whole command.
# Those are prose and the guard must not read them; `prose about a version is
# not a version request` gives them a version the command does not have.
write_windows_lane() {
	local ws="$1" job="$2" command="$3" prose="$4"
	cat >"$ws/repo/.github/workflows/$job.yml" <<EOF
on:
  workflow_call:
jobs:
  $job:
    runs-on: [self-hosted, windows, x64]
    env:
      CT_TEST_LANGS: python
    steps:
      - name: Install Python $prose
        # From uv, not setup-python. By hand: & \$uv venv --seed --python $prose \$venv
        shell: powershell
        run: |
          \$uv = (Get-Command uv.exe -ErrorAction Stop).Source
          \$venv = Join-Path \$env:RUNNER_TEMP "origin-dap-python"
          $command
          if (\$LASTEXITCODE -ne 0) { throw "uv could not create a Python $prose venv (exit \$LASTEXITCODE)" }
      - name: Check out the locked Python recorder
        run: ./ci/checkout-locked-python-recorder.ps1
EOF
}

# make_tree <dir> <declared-nodot>
#
# A minimal workspace the guard can inspect: a recorder sibling that DECLARES
# the version in `.python-version` and carries honest pyprojects, and a
# codetracer repo whose nix/python.nix forwards that declaration and states
# nothing. Individual cases mutate exactly one thing afterwards.
make_tree() {
	local ws="$1" nodot="$2"
	mkdir -p "$ws/repo/nix/shells" "$ws/repo/.github/workflows" \
		"$ws/recorder/codetracer-python-recorder" \
		"$ws/recorder/codetracer-pure-python-recorder"

	# THE declaration, in the repo that owns the ABI.
	printf '3.%s\n' "$nodot" >"$ws/recorder/.python-version"

	# The consumer: a forwarder with no version of its own.
	cat >"$ws/repo/nix/python.nix" <<'EOF'
{ pkgs, inputs }:
let
  declared = inputs."codetracer-python-recorder".lib.python;
in
{
  inherit (declared) version abiTag nodot;
  package = declared.packageFor pkgs;
}
EOF

	cat >"$ws/repo/nix/shells/main.nix" <<'EOF'
{ pkgs }:
{
  shellHook = ''
    "$CODETRACER_PYTHON_CMD" -m venv --system-site-packages "$RECORDER_VENV"
  '';
}
EOF

	# The Windows origin-DAP lanes, shaped as the shipped ones are:
	# codetracer.yml keeps a stub per job id and calls a reusable workflow of
	# the same name, and the two Python lanes take their interpreter from uv in
	# a step that runs before the recorder is checked out, so it cannot read
	# .python-version. The toolchain lane uses no Python.
	cat >"$ws/repo/.github/workflows/codetracer.yml" <<'EOF'
jobs:
  origin-dap-windows:
    uses: ./.github/workflows/origin-dap-windows.yml
    secrets: inherit
  origin-dap-windows-toolchain:
    uses: ./.github/workflows/origin-dap-windows-toolchain.yml
    secrets: inherit
  origin-dap-windows-nightly:
    needs: [origin-dap-windows-toolchain]
    uses: ./.github/workflows/origin-dap-windows-nightly.yml
    secrets: inherit
EOF
	write_windows_lane "$ws" origin-dap-windows "$(uv_venv "--python 3.$nodot")" "3.$nodot"
	write_windows_lane "$ws" origin-dap-windows-nightly "$(uv_venv "--python 3.$nodot")" "3.$nodot"
	cat >"$ws/repo/.github/workflows/origin-dap-windows-toolchain.yml" <<'EOF'
on:
  workflow_call:
jobs:
  origin-dap-windows-toolchain:
    runs-on: [self-hosted, windows, x64]
    steps:
      # Caches the compilers the Python, Ruby and JavaScript lanes build with.
      - run: ./ci/ensure-origin-dap-windows-toolchain.ps1
EOF

	# The native-Windows DIY environment, which provisions no Python.
	printf '# codetracer Windows dev environment\nWrite-Host "nim ready"\n' >"$ws/repo/env.ps1"

	# The recorder's multi-version support matrix.
	cat >"$ws/recorder/Justfile" <<'EOF'
PY_VERSIONS := "3.12 3.13"
EOF

	cat >"$ws/recorder/pyproject.toml" <<'EOF'
[project]
name = "codetracer-python-recorders"
requires-python = ">=3.12,<3.14"
EOF

	cat >"$ws/recorder/codetracer-python-recorder/pyproject.toml" <<'EOF'
[project]
name = "codetracer-python-recorder"
requires-python = ">=3.12,<3.14"
EOF

	# The pure recorder: no compiled part, so (F)'s closed-window rule does not
	# apply to it and (G) derives its floor from its own source instead.
	cat >"$ws/recorder/codetracer-pure-python-recorder/pyproject.toml" <<'EOF'
[project]
name = "codetracer-pure-python-recorder"
requires-python = ">=3.10"
EOF
	mkdir -p "$ws/recorder/codetracer-pure-python-recorder/src"
	cat >"$ws/recorder/codetracer-pure-python-recorder/src/trace.py" <<'EOF'
from typing import List


def main(argv: List[str] | None = None) -> None:
    pass
EOF
}

# make_extension <dir> <abi-nodot>   e.g. 312
make_extension() {
	local ws="$1" nodot="$2"
	mkdir -p "$ws/recorder/codetracer-python-recorder/codetracer_python_recorder"
	: >"$ws/recorder/codetracer-python-recorder/codetracer_python_recorder/codetracer_python_recorder.cpython-$nodot-x86_64-linux-gnu.so"
}

# make_venv <dir> <version e.g. 3.12> <can-import-recorder: yes|no>
#
# A stub interpreter, not a real venv. It answers the two probes the guard
# makes -- `-c 'import sys; print("%d.%d" % sys.version_info[:2])'` and
# `-c 'import codetracer_python_recorder'` -- and nothing else, which is
# exactly the interface the guard depends on.
make_venv() {
	local ws="$1" version="$2" importable="$3"
	local nodot="${version#3.}"
	mkdir -p "$ws/repo/.python-recorder-venv/bin"
	# The %d%d arm MUST come first: the guard's ABI probe and its version probe
	# both mention sys.version_info, and they are told apart only by the format
	# string. Getting this order wrong makes the stub answer "3.12" to a
	# question that expects "312", and every ABI assertion below would then be
	# testing the stub rather than the guard.
	cat >"$ws/repo/.python-recorder-venv/bin/python" <<EOF
#!/usr/bin/env bash
case "\$*" in
*%d%d*)                       echo "3$nodot" ;;
*version_info*)               echo "$version" ;;
*codetracer_python_recorder*) [ "$importable" = yes ] || exit 1 ;;
esac
exit 0
EOF
	chmod +x "$ws/repo/.python-recorder-venv/bin/python"
}

# run_guard <dir> [env assignments...]
run_guard() {
	local ws="$1"
	shift
	env CT_PYALIGN_ROOT="$ws/repo" \
		CT_PYALIGN_RECORDER="$ws/recorder" \
		CT_PYALIGN_NO_ENV=1 \
		"$@" bash "$GUARD" 2>&1
}

# ---------------------------------------------------------------------------

echo "an aligned tree passes, and says what it checked"

WS="$TMP/aligned"
make_tree "$WS" 12
make_extension "$WS" 312
make_venv "$WS" 3.12 yes
OUT="$(run_guard "$WS")"
RC=$?
assert_rc "aligned tree exits 0" "$RC" 0
assert_contains "it read the declaration from the recorder's .python-version" "$OUT" ".python-version: 3.12"
assert_contains "it confirmed this repo states no version of its own" "$OUT" "(A3) nix/python.nix forwards the recorder's declaration and states no version of its own"
assert_contains "it checked the venv interpreter" "$OUT" "(D1) .python-recorder-venv is Python 3.12"
assert_contains "it checked the extension ABI tag" "$OUT" "(E1) every built codetracer_python_recorder extension carries the declared ABI tag (cpython-312)"
assert_contains "it checked the venv/extension edge" "$OUT" "(E2) the venv interpreter and the compiled extension agree"
assert_contains "it compared the Windows lanes' requests it cannot make derive" "$OUT" "(H1) all 2 Python version choice(s) in the Windows origin-DAP workflows equal the declared 3.12"
assert_contains "and named the pull-request lane's" "$OUT" ".github/workflows/origin-dap-windows.yml:"
assert_contains "and the nightly lane's" "$OUT" ".github/workflows/origin-dap-windows-nightly.yml:"
assert_contains "it checked the native-Windows DIY gap" "$OUT" "(H2) env.ps1 still provisions no Python"
assert_absent "nothing failed" "$OUT" "FAIL"

echo
echo "a venv at the wrong minor version is caught, and both versions are named"

WS="$TMP/venvdrift"
make_tree "$WS" 12
make_extension "$WS" 312
make_venv "$WS" 3.13 no
OUT="$(run_guard "$WS")"
RC=$?
assert_rc "venv drift fails" "$RC" 1
assert_contains "the venv check accuses the venv" "$OUT" "FAIL (D1) .python-recorder-venv is the declared interpreter"
assert_contains "and names what it found and what was expected" "$OUT" "venv is Python 3.13, .python-version declares 3.12"
assert_contains "the ABI edge is reported in its own right" "$OUT" "FAIL (E2) the venv interpreter and the compiled extension agree"
assert_contains "and the diagnostic says why wiring cannot fix it" "$OUT" "no PATH or environment wiring can bridge it"
assert_absent "it does not blame the extension, which is correct" "$OUT" "FAIL (E1)"

echo
echo "a venv that cannot import the recorder is caught even when its version is right"

WS="$TMP/noimport"
make_tree "$WS" 12
make_extension "$WS" 312
make_venv "$WS" 3.12 no
OUT="$(run_guard "$WS")"
RC=$?
assert_rc "an unimportable recorder fails" "$RC" 1
assert_contains "the import check accuses the import" "$OUT" "FAIL (D2) .python-recorder-venv can import codetracer_python_recorder"
assert_contains "and points at the code that demands it" "$OUT" "ct record"
assert_absent "the version check still passes" "$OUT" "FAIL (D1)"

echo
echo "an extension built for another interpreter is caught"

WS="$TMP/abidrift"
make_tree "$WS" 12
make_extension "$WS" 313
make_venv "$WS" 3.12 yes
OUT="$(run_guard "$WS")"
RC=$?
assert_rc "ABI drift fails" "$RC" 1
assert_contains "the ABI check names the tag it found" "$OUT" "cpython-313"
assert_contains "the ABI check names the tag it wanted" "$OUT" "(cpython-312)"

echo
echo "the declaration is the thing being followed -- move it and the verdicts invert"

# Same two artifacts as the 'venvdrift' case above (venv 3.13, extension
# cpython-312), but the recorder's .python-version now says 3.13. If any figure
# in the guard were a literal rather than a derivation, this case and
# 'venvdrift' could not disagree.
WS="$TMP/pinmoved"
make_tree "$WS" 13
make_extension "$WS" 312
make_venv "$WS" 3.13 yes
# Leave the Windows lanes' request where it was. It is the one figure the
# declaration cannot reach, so it is also the clearest demonstration that the
# guard's EXPECTATION moved: it passed at 3.12 in every case above and must now
# be accused, without the guard having been edited.
write_windows_lane "$WS" origin-dap-windows "$(uv_venv "--python 3.12")" 3.12
write_windows_lane "$WS" origin-dap-windows-nightly "$(uv_venv "--python 3.12")" 3.12
OUT="$(run_guard "$WS")"
RC=$?
assert_rc "moving the declaration does not make the guard green by itself" "$RC" 1
assert_contains "the guard followed the file" "$OUT" ".python-version: 3.13"
assert_absent "the 3.13 venv is now correct and is not accused" "$OUT" "FAIL (D1)"
assert_contains "the cpython-312 extension is now the defect" "$OUT" "FAIL (E1)"
assert_contains "and the expected tag moved with the declaration" "$OUT" "(cpython-313)"
assert_contains "and the Windows lanes' request moved with it too" "$OUT" "FAIL (H1) the Windows lanes' Python version literals equal the declared 3.13"
assert_contains "both lanes are accused" "$OUT" ".github/workflows/origin-dap-windows-nightly.yml:"

echo
echo "the flake input and the sibling checkout are cross-checked against each other"

# The way the mismatch comes back once the declaration is centralised:
# flake.lock pins a recorder revision declaring one interpreter while the
# sibling you are developing against declares another. Neither file is
# individually wrong; only the pair is.
WS="$TMP/lockdrift"
make_tree "$WS" 12
make_extension "$WS" 312
make_venv "$WS" 3.12 yes
OUT="$(env CT_PYALIGN_ROOT="$WS/repo" CT_PYALIGN_RECORDER="$WS/recorder" \
	CODETRACER_PYTHON_VERSION=3.13 CODETRACER_PYTHON_ABI_TAG=cpython-313 \
	CODETRACER_PYTHON_CMD="$WS/repo/.python-recorder-venv/bin/python" \
	bash "$GUARD" 2>&1)"
RC=$?
assert_rc "a lock/sibling disagreement fails" "$RC" 1
assert_contains "(A1) names both sides" "$OUT" "says 3.13"
assert_contains "(A1) says which file said what" "$OUT" ".python-version says 3.12"
assert_contains "(A1) explains what the disagreement means" "$OUT" "flake.lock pins a recorder revision that declares a different interpreter"

echo
echo "this repo may not state a version of its own"

WS="$TMP/ownopinion"
make_tree "$WS" 12
make_extension "$WS" 312
make_venv "$WS" 3.12 yes
cat >"$WS/repo/nix/python.nix" <<'EOF'
{ pkgs, inputs }:
{
  package = pkgs.python312;
}
EOF
OUT="$(run_guard "$WS")"
RC=$?
assert_rc "a version literal in nix/python.nix fails even when it agrees" "$RC" 1
assert_contains "(A3) accuses the forwarder" "$OUT" "FAIL (A3) nix/python.nix forwards the recorder's declaration and states no version of its own"
assert_contains "(A3) quotes the line" "$OUT" "pkgs.python312"

echo
echo "...and a forwarder that forwards nothing is caught too"

WS="$TMP/notforwarding"
make_tree "$WS" 12
make_extension "$WS" 312
make_venv "$WS" 3.12 yes
printf '{ pkgs, inputs }:\n{\n  package = pkgs.python3;\n}\n' >"$WS/repo/nix/python.nix"
OUT="$(run_guard "$WS")"
RC=$?
assert_rc "a python.nix that reads no input fails" "$RC" 1
assert_contains "(A3) says what is missing" "$OUT" "does not read inputs."

echo
echo "a second opinion about the version, anywhere else, is caught"

WS="$TMP/second"
make_tree "$WS" 12
make_extension "$WS" 312
make_venv "$WS" 3.12 yes
printf '{ pkgs }: { p = pkgs.python311; }\n' >"$WS/repo/nix/other.nix"
OUT="$(run_guard "$WS")"
RC=$?
assert_rc "a second version pin fails" "$RC" 1
assert_contains "(B1) accuses the file that carries it" "$OUT" "nix/other.nix"
assert_contains "(B1) says where the version belongs instead" "$OUT" "codetracer-python-recorder's .python-version"

echo
echo "python3Packages -- the form that follows nixpkgs' default -- is caught too"

WS="$TMP/defaultpy"
make_tree "$WS" 12
make_extension "$WS" 312
make_venv "$WS" 3.12 yes
printf '{ pkgs }: { p = pkgs.python3Packages.flake8; }\n' >"$WS/repo/nix/lint.nix"
OUT="$(run_guard "$WS")"
RC=$?
assert_rc "python3Packages fails" "$RC" 1
assert_contains "and the diagnostic explains why it is a version choice" "$OUT" "default interpreter"

echo
echo "a bare 'python3 -m venv' in main.nix is caught -- the line the split entered through"

WS="$TMP/barevenv"
make_tree "$WS" 12
make_extension "$WS" 312
make_venv "$WS" 3.12 yes
cat >"$WS/repo/nix/shells/main.nix" <<'EOF'
{ pkgs }:
{
  shellHook = ''
    python3 -m venv "$RECORDER_VENV"
  '';
}
EOF
OUT="$(run_guard "$WS")"
RC=$?
assert_rc "a bare python3 -m venv fails" "$RC" 1
assert_contains "(B2) accuses the venv construction" "$OUT" "FAIL (B2) main.nix builds the venv from the declared interpreter"
assert_contains "and quotes the offending line" "$OUT" "python3 -m venv"

echo
echo "main.nix is not the only place a venv gets built -- shell scripts are checked too"

WS="$TMP/barevenvsh"
make_tree "$WS" 12
make_extension "$WS" 312
make_venv "$WS" 3.12 yes
mkdir -p "$WS/repo/ci/test" "$WS/repo/scripts"
cat >"$WS/repo/ci/test/some-smoke.sh" <<'EOF'
#!/usr/bin/env bash
python3 -m venv "$D"
EOF
OUT="$(run_guard "$WS")"
RC=$?
assert_rc "a bare python3 -m venv in a ci script fails" "$RC" 1
assert_contains "(B3) names the script" "$OUT" "ci/test/some-smoke.sh"
assert_contains "(B3) names the variable to use instead" "$OUT" "CODETRACER_PYTHON_CMD"

echo
echo "...and an absolute or variable interpreter in the same position does not"

# The three forms that are correct, and that a looser pattern would flag:
# the exported pin, a store path, and a venv-relative interpreter.
WS="$TMP/goodvenvsh"
make_tree "$WS" 12
make_extension "$WS" 312
make_venv "$WS" 3.12 yes
mkdir -p "$WS/repo/ci/test"
cat >"$WS/repo/ci/test/some-smoke.sh" <<'EOF'
#!/usr/bin/env bash
"${CODETRACER_PYTHON_CMD}" -m venv "$D"
/nix/store/aaaa-python3-3.12.13-env/bin/python3 -m venv "$E"
"$VENV/bin/python3" -m venv "$F"
EOF
OUT="$(run_guard "$WS")"
RC=$?
assert_rc "correct interpreter forms do not trip (B3)" "$RC" 0
assert_absent "(B3) stays green" "$OUT" "FAIL (B3)"

echo
echo "a comment is not a defect"

WS="$TMP/comment"
make_tree "$WS" 12
make_extension "$WS" 312
make_venv "$WS" 3.12 yes
cat >"$WS/repo/nix/shells/main.nix" <<'EOF'
{ pkgs }:
{
  # This used to read `python3 -m venv`, which resolved from PATH.
  shellHook = ''
    "$CODETRACER_PYTHON_CMD" -m venv "$RECORDER_VENV"
  '';
}
EOF
OUT="$(run_guard "$WS")"
RC=$?
assert_rc "prose about the bug does not trip the guard" "$RC" 0
assert_absent "(B2) stays green" "$OUT" "FAIL (B2)"

echo
echo "a requires-python window that excludes the pin is caught"

WS="$TMP/reqnarrow"
make_tree "$WS" 12
make_extension "$WS" 312
make_venv "$WS" 3.12 yes
cat >"$WS/recorder/codetracer-python-recorder/pyproject.toml" <<'EOF'
[project]
requires-python = ">=3.13,<3.14"
EOF
OUT="$(run_guard "$WS")"
RC=$?
assert_rc "a window that excludes the pin fails" "$RC" 1
assert_contains "and says which bound is violated" "$OUT" "below the declared lower bound"

echo
echo "an open-ended requires-python on an ABI-locked distribution is caught"

WS="$TMP/reqopen"
make_tree "$WS" 12
make_extension "$WS" 312
make_venv "$WS" 3.12 yes
cat >"$WS/recorder/pyproject.toml" <<'EOF'
[project]
requires-python = ">=3.8"
EOF
OUT="$(run_guard "$WS")"
RC=$?
assert_rc "'>=3.8' on the workspace root fails" "$RC" 1
assert_contains "the diagnostic explains what is untrue about it" "$OUT" "an ABI-locked compiled extension supports a closed range"
assert_absent "the admits-the-pin check still passes, because 3.12 >= 3.8" "$OUT" "FAIL (F) codetracer-python-recorder workspace root: requires-python '>=3.8' admits"

echo
echo "the pure recorder's floor is derived from its own source, not from its claim"

# This is the shape that was actually wrong in the tree: a pure-Python
# distribution claiming ">=3.8" while using a PEP 604 union in an evaluated
# annotation, which raises TypeError on import under 3.9.
WS="$TMP/purefloor"
make_tree "$WS" 12
make_extension "$WS" 312
make_venv "$WS" 3.12 yes
cat >"$WS/recorder/codetracer-pure-python-recorder/pyproject.toml" <<'EOF'
[project]
requires-python = ">=3.8"
EOF
OUT="$(run_guard "$WS")"
RC=$?
assert_rc "a floor below the source's real requirement fails" "$RC" 1
assert_contains "(G) names the construct that raises the floor" "$OUT" "PEP 604 unions in annotations are evaluated at def time"
assert_contains "(G) points at the file and line" "$OUT" "trace.py:4"
assert_absent "(F)'s closed-window rule is NOT applied to the pure package" "$OUT" "pure recorder: requires-python is bounded on both sides"

echo
echo "...and the same source under a __future__ import does not raise it"

# PEP 563 makes annotations strings, so the union is never evaluated and 3.8
# is a truthful claim again. A guard that grepped for '|' would fail here.
WS="$TMP/purefuture"
make_tree "$WS" 12
make_extension "$WS" 312
make_venv "$WS" 3.12 yes
cat >"$WS/recorder/codetracer-pure-python-recorder/pyproject.toml" <<'EOF'
[project]
requires-python = ">=3.8"
EOF
cat >"$WS/recorder/codetracer-pure-python-recorder/src/trace.py" <<'EOF'
from __future__ import annotations

from typing import List


def main(argv: List[str] | None = None) -> None:
    pass
EOF
OUT="$(run_guard "$WS")"
RC=$?
assert_rc "an unevaluated annotation does not constrain the floor" "$RC" 0
assert_contains "(G) says why the floor is unconstrained" "$OUT" "no evaluated PEP 604 annotation"

echo
echo "the dev shell's own report of a broken venv is a test failure, not scrollback"

WS="$TMP/broken"
make_tree "$WS" 12
make_extension "$WS" 312
make_venv "$WS" 3.12 yes
printf 'codetracer_pure_python_recorder failed to install into /x/.python-recorder-venv\n' \
	>"$WS/repo/.python-recorder-venv/.broken"
OUT="$(run_guard "$WS")"
RC=$?
assert_rc "a .broken marker fails the guard" "$RC" 1
assert_contains "(D0) reports it" "$OUT" "FAIL (D0) the dev shell reported no problem setting up .python-recorder-venv"
assert_contains "and repeats the reason the shell recorded" "$OUT" "failed to install into"

echo
echo "a .python-version that is not a CPython minor version stops the run"

# Everything downstream derives from this string -- the ABI tag, the nixpkgs
# attribute, the comparisons. Carrying on with a value like "3.12.13" or
# "pypy3.10" would produce confident, wrong verdicts, so the guard stops here
# rather than comparing against nonsense.
WS="$TMP/baddecl"
make_tree "$WS" 12
make_extension "$WS" 312
make_venv "$WS" 3.12 yes
printf '3.12.13\n' >"$WS/recorder/.python-version"
OUT="$(run_guard "$WS")"
RC=$?
assert_rc "a malformed declaration fails" "$RC" 1
assert_contains "(A2) quotes what it got and what it wanted" "$OUT" "got '3.12.13', expected something of the form 3.N"
assert_absent "and it does not go on to compare against it" "$OUT" "(D1)"

echo
echo "the Windows YAML literal cannot derive the version, so it is compared"

# The form the lanes had until they took their Python from uv: inline in
# codetracer.yml, from actions/setup-python. It is still read there.
WS="$TMP/wfdrift"
make_tree "$WS" 12
make_extension "$WS" 312
make_venv "$WS" 3.12 yes
cat >"$WS/repo/.github/workflows/codetracer.yml" <<'EOF'
jobs:
  origin-dap-windows:
    steps:
      - uses: actions/setup-python@v5
        with:
          python-version: "3.13"
EOF
OUT="$(run_guard "$WS")"
RC=$?
assert_rc "a workflow literal that disagrees fails" "$RC" 1
assert_contains "(H1) accuses the workflow" "$OUT" "FAIL (H1) the Windows lanes' Python version literals equal the declared 3.12"
assert_contains "(H1) quotes the setup-python key" "$OUT" '.github/workflows/codetracer.yml:6: python-version: "3.13"'
assert_contains "(H1) explains why it is compared rather than derived" "$OUT" "run before the recorder is checked out"
assert_absent "the uv lanes, which agree, are not accused" "$OUT" "origin-dap-windows.yml:"

echo
echo "the Windows lanes' uv request is compared where the lanes live now"

# The lanes moved out of codetracer.yml into reusable workflows of their own,
# and take their Python from `uv venv --python 3.N`, not from setup-python.
# The guard read only codetracer.yml's setup-python literals, so it found
# none, printed n/a and exited 0 over a lane that had drifted. This is that
# drift. The step's prose still says 3.12, so only the command can fail it.
WS="$TMP/uvdrift"
make_tree "$WS" 12
make_extension "$WS" 312
make_venv "$WS" 3.12 yes
write_windows_lane "$WS" origin-dap-windows "$(uv_venv "--python 3.11")" 3.12
OUT="$(run_guard "$WS")"
RC=$?
assert_rc "a uv request that disagrees with the declaration fails" "$RC" 1
assert_contains "(H1) accuses the Windows lanes" "$OUT" "FAIL (H1) the Windows lanes' Python version literals equal the declared 3.12"
assert_contains "(H1) names the workflow and the line" "$OUT" ".github/workflows/origin-dap-windows.yml:15: "
assert_contains "and quotes the request" "$OUT" "--python 3.11"
assert_absent "the drift is not reported as n/a" "$OUT" "n/a  (H1)"
assert_absent "the nightly lane, which agrees, is not accused" "$OUT" "origin-dap-windows-nightly.yml"

echo
echo "...and each lane is compared in its own right"

# One agreeing lane must not stand in for the other.
WS="$TMP/uvdriftnightly"
make_tree "$WS" 12
make_extension "$WS" 312
make_venv "$WS" 3.12 yes
write_windows_lane "$WS" origin-dap-windows-nightly "$(uv_venv "--python 3.13")" 3.12
OUT="$(run_guard "$WS")"
RC=$?
assert_rc "a drifted nightly lane fails beside an agreeing one" "$RC" 1
assert_contains "(H1) names the nightly lane" "$OUT" ".github/workflows/origin-dap-windows-nightly.yml:15: "
assert_absent "and not the lane that agrees" "$OUT" "origin-dap-windows.yml:"

# GitHub reads .yaml as well as .yml; a lane renamed to it stays compared.
mv "$WS/repo/.github/workflows/origin-dap-windows-nightly.yml" \
	"$WS/repo/.github/workflows/origin-dap-windows-nightly.yaml"
OUT="$(run_guard "$WS")"
RC=$?
assert_rc "a drifted lane in a .yaml file fails too" "$RC" 1
assert_contains "(H1) names the .yaml lane" "$OUT" ".github/workflows/origin-dap-windows-nightly.yaml:15: "

echo
echo "every spelling of uv's request is read, and compared by its minor version"

WS="$TMP/uvspellings"
make_tree "$WS" 12
make_extension "$WS" 312
make_venv "$WS" 3.12 yes
write_windows_lane "$WS" origin-dap-windows "$(uv_venv "--python=3.11")" 3.12
write_windows_lane "$WS" origin-dap-windows-nightly "$(uv_venv "-p '3.11'")" 3.12
OUT="$(run_guard "$WS")"
RC=$?
assert_rc "both spellings are read, so both drifts fail" "$RC" 1
assert_contains "--python=3.N is read" "$OUT" "--python=3.11"
assert_contains "-p '3.N' is read" "$OUT" "-p '3.11'"

# The same spellings at the declared minor version. A patch release pins
# more than the declaration does, and the ABI follows the minor version. The
# `-p` of a command ahead of uv's on the same line is not uv's request.
# shellcheck disable=SC2016 # a shell variable, written into a workflow
write_windows_lane "$WS" origin-dap-windows 'mkdir -p "$d" && uv venv --python=3.12 "$d"' 3.12
write_windows_lane "$WS" origin-dap-windows-nightly "$(uv_venv '-p "3.12.7"')" 3.12
OUT="$(run_guard "$WS")"
RC=$?
assert_rc "the same spellings at the declared version pass" "$RC" 0
assert_contains "(H1) counts both" "$OUT" "(H1) all 2 Python version choice(s)"

echo
echo "a uv venv that requests no version, or one this check cannot read, fails"

# Without --python, uv picks the interpreter itself, a version choice made
# nowhere in this repository. A variable is a value no text comparison can
# see. Either way the lane could drift without the guard noticing.
WS="$TMP/uvunpinned"
make_tree "$WS" 12
make_extension "$WS" 312
make_venv "$WS" 3.12 yes
write_windows_lane "$WS" origin-dap-windows "$(uv_venv "")" 3.12
# shellcheck disable=SC2016 # a PowerShell variable, written into a workflow
write_windows_lane "$WS" origin-dap-windows-nightly "$(uv_venv '--python $pyver')" 3.12
OUT="$(run_guard "$WS")"
RC=$?
assert_rc "requests the guard cannot compare fail" "$RC" 1
assert_contains "(H1) says what it cannot compare" "$OUT" "FAIL (H1) every Python version choice in the Windows lanes is a literal this check can compare"
assert_contains "and names the lane that requests nothing" "$OUT" ".github/workflows/origin-dap-windows.yml:15: "
# shellcheck disable=SC2016 # the literal text the guard quotes
assert_contains "and the lane that requests a variable" "$OUT" '--python $pyver'

echo
echo "a lane that uses Python with no request the guard can read fails"

# The nightly lane here gets its interpreter from the `py` launcher, a form the
# guard does not read. The other lane's literal must not cover for it: one site
# of two found is not the set compared.
WS="$TMP/blindlane"
make_tree "$WS" 12
make_extension "$WS" 312
make_venv "$WS" 3.12 yes
# shellcheck disable=SC2016 # a PowerShell variable, written into a workflow
write_windows_lane "$WS" origin-dap-windows-nightly 'py -3.11 -m venv $venv' 3.12
OUT="$(run_guard "$WS")"
RC=$?
assert_rc "a Python lane with no readable request fails" "$RC" 1
assert_contains "(H1) says what is missing" "$OUT" "FAIL (H1) every Windows origin-DAP workflow that uses Python makes a version choice this check can read"
assert_contains "and names the lane" "$OUT" ".github/workflows/origin-dap-windows-nightly.yml"
assert_absent "the toolchain lane, which uses no Python, is not asked for one" "$OUT" "origin-dap-windows-toolchain.yml"

echo
echo "lanes that exist with no request found fail; they are not n/a"

# The defect's own shape: the lanes are somewhere the guard does not read.
# The caller still declares them, so they exist.
WS="$TMP/lanesmoved"
make_tree "$WS" 12
make_extension "$WS" 312
make_venv "$WS" 3.12 yes
mkdir -p "$WS/elsewhere"
mv "$WS/repo/.github/workflows/origin-dap-windows.yml" \
	"$WS/repo/.github/workflows/origin-dap-windows-nightly.yml" "$WS/elsewhere/"
OUT="$(run_guard "$WS")"
RC=$?
assert_rc "lanes with no request found fail" "$RC" 1
assert_contains "(H1) says nothing was found to compare" "$OUT" "FAIL (H1) the Windows origin-DAP lanes' Python version choice is found and compared"
assert_absent "and does not report n/a" "$OUT" "n/a  (H1)"

# With every lane workflow gone, codetracer.yml's job ids still say the lanes
# exist: renaming the files cannot take them out of the guard's subject.
rm -f "$WS/repo/.github/workflows/origin-dap-windows-toolchain.yml"
OUT="$(run_guard "$WS")"
RC=$?
assert_rc "the caller's job ids alone keep the lanes in the subject" "$RC" 1
assert_contains "(H1) still fails, by the same name" "$OUT" "FAIL (H1) the Windows origin-DAP lanes' Python version choice is found and compared"

echo
echo "...and only a tree with no origin-DAP Windows lane at all is n/a"

WS="$TMP/nolanes"
make_tree "$WS" 12
make_extension "$WS" 312
make_venv "$WS" 3.12 yes
rm -f "$WS/repo/.github/workflows/"origin-dap-windows*.yml
printf 'jobs:\n  lint:\n    runs-on: ubuntu-latest\n' >"$WS/repo/.github/workflows/codetracer.yml"
OUT="$(run_guard "$WS")"
RC=$?
assert_rc "a tree without the lanes exits 0" "$RC" 0
assert_contains "(H1) says why it compared nothing" "$OUT" "n/a  (H1) Windows origin-DAP Python version -- no origin-dap-windows workflow or job in this tree"
assert_absent "and the n/a is not printed as an ok" "$OUT" "ok   (H1)"

echo
echo "prose about a version is not a version request"

# Each lane's step says its version in a name, a comment and an error message.
# Here they say 3.11 and the command requests the declared 3.12, so the guard
# passes. With 'uvdrift' above (prose 3.12, request 3.11, fails) this shows it
# reads the command and not the words around it.
WS="$TMP/prose"
make_tree "$WS" 12
make_extension "$WS" 312
make_venv "$WS" 3.12 yes
write_windows_lane "$WS" origin-dap-windows "$(uv_venv "--python 3.12")" 3.11
write_windows_lane "$WS" origin-dap-windows-nightly "$(uv_venv "--python 3.12")" 3.11
OUT="$(run_guard "$WS")"
RC=$?
assert_rc "prose that disagrees does not fail the guard" "$RC" 0
assert_contains "(H1) still compared both requests" "$OUT" "(H1) all 2 Python version choice(s)"

echo
echo "the shipped Windows workflows: their request is read, and drifting it fails"

# The cases above hand-build the lanes. This one copies the workflows CI runs,
# so the guard is held to the lines it exists for, not only to this file's
# picture of them. The declaration is set to what the pull-request lane
# requests; this case is about reading, not about which version that is.
SHIPPED_WF="$REPO_ROOT/.github/workflows"
SHIPPED_REQ="$(grep -vE '^[[:space:]]*#' "$SHIPPED_WF/origin-dap-windows.yml" |
	sed -nE 's/.*[[:space:]]venv[[:space:]].*--python[[:space:]]+(3\.[0-9]+)[[:space:]].*/\1/p' | head -n 1)"
if [ -z "$SHIPPED_REQ" ]; then
	bad "the shipped origin-dap-windows.yml requests its Python as 'uv venv ... --python 3.N'" \
		"it no longer does; update this case to the lane's current form"
else
	WS="$TMP/shipped"
	make_tree "$WS" "${SHIPPED_REQ#3.}"
	make_extension "$WS" "3${SHIPPED_REQ#3.}"
	make_venv "$WS" "$SHIPPED_REQ" yes
	rm -f "$WS/repo/.github/workflows/"*.yml
	cp "$SHIPPED_WF/codetracer.yml" "$SHIPPED_WF/"origin-dap-windows*.yml "$WS/repo/.github/workflows/"
	OUT="$(run_guard "$WS")"
	RC=$?
	assert_rc "the shipped lanes agree with a declaration of $SHIPPED_REQ" "$RC" 0
	assert_contains "(H1) compared the pull-request lane" "$OUT" ".github/workflows/origin-dap-windows.yml:"
	assert_contains "(H1) compared the nightly lane" "$OUT" ".github/workflows/origin-dap-windows-nightly.yml:"

	# The reproducer: one minor version down, in the pull-request lane only.
	DRIFT="3.$((${SHIPPED_REQ#3.} - 1))"
	sed -i "s/--python $SHIPPED_REQ /--python $DRIFT /" "$WS/repo/.github/workflows/origin-dap-windows.yml"
	if cmp -s "$SHIPPED_WF/origin-dap-windows.yml" "$WS/repo/.github/workflows/origin-dap-windows.yml"; then
		bad "the drift was applied to the copy of origin-dap-windows.yml"
	fi
	OUT="$(run_guard "$WS")"
	RC=$?
	assert_rc "the shipped pull-request lane drifted to $DRIFT fails" "$RC" 1
	assert_contains "(H1) accuses it" "$OUT" "FAIL (H1) the Windows lanes' Python version literals equal the declared $SHIPPED_REQ"
	assert_contains "and quotes the drifted request" "$OUT" "--python $DRIFT "
	assert_absent "it is not n/a" "$OUT" "n/a  (H1)"

	cp "$SHIPPED_WF/origin-dap-windows.yml" "$WS/repo/.github/workflows/"
	sed -i "s/--python $SHIPPED_REQ /--python $DRIFT /" "$WS/repo/.github/workflows/origin-dap-windows-nightly.yml"
	OUT="$(run_guard "$WS")"
	RC=$?
	assert_rc "the shipped nightly lane drifted to $DRIFT fails" "$RC" 1
	assert_contains "(H1) accuses the nightly lane" "$OUT" ".github/workflows/origin-dap-windows-nightly.yml:"
	assert_absent "and not the pull-request lane" "$OUT" "origin-dap-windows.yml:"
fi

echo
echo "the native-Windows DIY gap is a tripwire, not a silent hole"

# Today codetracer/env.ps1 provisions no Python at all, so `ct record x.py`
# there uses the developer's system interpreter. That is a gap, not a drift.
# What must not happen is someone starting to close it by choosing a version
# in env.ps1 -- which would recreate the original defect on the one lane the
# flake cannot reach.
WS="$TMP/ps1choice"
make_tree "$WS" 12
make_extension "$WS" 312
make_venv "$WS" 3.12 yes
cat >"$WS/repo/env.ps1" <<'EOF'
$env:Path = "C:\Python313;$env:Path"
Write-Host "python ready"
EOF
OUT="$(run_guard "$WS")"
RC=$?
assert_rc "env.ps1 acquiring Python without deriving the version fails" "$RC" 1
assert_contains "(H2) accuses env.ps1" "$OUT" "FAIL (H2) env.ps1 provisions Python and derives the version from the declaration"
assert_contains "(H2) names what it should read" "$OUT" "CODETRACER_PYTHON_VERSION"

echo
echo "...and env.ps1 that DOES derive it passes"

WS="$TMP/ps1derived"
make_tree "$WS" 12
make_extension "$WS" 312
make_venv "$WS" 3.12 yes
cat >"$WS/repo/env.ps1" <<'EOF'
$v = Get-Content ..\codetracer-python-recorder\.python-version
Write-Host "python $v"
EOF
OUT="$(run_guard "$WS")"
RC=$?
assert_rc "deriving the version in env.ps1 is accepted" "$RC" 0
assert_contains "(H2) says so" "$OUT" "(H2) env.ps1 provisions Python and derives the version from the declaration"

echo
echo "the version we build against must be one the recorder tests"

WS="$TMP/matrixgap"
make_tree "$WS" 12
make_extension "$WS" 312
make_venv "$WS" 3.12 yes
printf 'PY_VERSIONS := "3.13"\n' >"$WS/recorder/Justfile"
OUT="$(run_guard "$WS")"
RC=$?
assert_rc "a declared version outside the support matrix fails" "$RC" 1
assert_contains "(H3) names the matrix and the declaration" "$OUT" "PY_VERSIONS is '3.13' but .python-version declares 3.12"
assert_contains "(H3) says why that matters" "$OUT" "is one nothing tests"

echo
echo "with no declaration at all the guard fails -- it does not exit 0 having checked nothing"

WS="$TMP/nodecl"
make_tree "$WS" 12
make_extension "$WS" 312
make_venv "$WS" 3.12 yes
rm -f "$WS/recorder/.python-version"
OUT="$(run_guard "$WS")"
RC=$?
assert_rc "an unresolvable declaration is a failure, not an n/a" "$RC" 1
assert_contains "it says both ways to supply one" "$OUT" "run this from the dev shell"
assert_contains "and says what the consequence is" "$OUT" "nothing below can be checked"

echo
echo "what cannot be observed is reported as n/a, and n/a is never a pass"

# The declaration is present (without it the guard hard-fails -- see the case
# above), but nothing has been BUILT: no venv, no compiled extension. Those
# checks have nothing to compare and must say so rather than pass.
WS="$TMP/bare"
make_tree "$WS" 12
OUT="$(run_guard "$WS")"
RC=$?
assert_rc "a tree with nothing built still exits 0" "$RC" 0
assert_contains "the unbuilt extension is called out by name" "$OUT" "n/a  (E) compiled extension -- the recorder sibling has not been built"
assert_contains "the absent venv is called out by name" "$OUT" "n/a  (D1/D2)"
assert_contains "and the summary counts them separately from checks" "$OUT" "n/a,"
assert_absent "an n/a is not printed as an ok" "$OUT" "ok   (E1)"

echo
echo "...and with the sibling gone entirely, that is named too"

WS="$TMP/nosibling"
make_tree "$WS" 12
make_venv "$WS" 3.12 yes
CODETRACER_PYTHON_VERSION_SAVED=3.12
rm -rf "$WS/recorder"
OUT="$(env CT_PYALIGN_ROOT="$WS/repo" CT_PYALIGN_RECORDER="$WS/recorder" \
	CODETRACER_PYTHON_VERSION="$CODETRACER_PYTHON_VERSION_SAVED" \
	CODETRACER_PYTHON_ABI_TAG=cpython-312 \
	CODETRACER_PYTHON_CMD="$WS/repo/.python-recorder-venv/bin/python" \
	bash "$GUARD" 2>&1)"
RC=$?
assert_contains "the absent sibling is named" "$OUT" "n/a  (E) compiled extension -- codetracer-python-recorder sibling absent"
assert_contains "and the declaration falls back to the flake input" "$OUT" "(A1) declared version comes from the flake input: 3.12"

echo
echo "the dev shell's derived exports are checked, not trusted"

# _ABI_TAG and _CMD are computed by ci-base.nix from what the input declares.
# A shell whose exports do not agree with each other is a broken derivation,
# and everything downstream reads those variables.
WS="$TMP/envdrift"
make_tree "$WS" 13
make_extension "$WS" 313
make_venv "$WS" 3.13 yes
OUT="$(env CT_PYALIGN_ROOT="$WS/repo" CT_PYALIGN_RECORDER="$WS/recorder" \
	CODETRACER_PYTHON_VERSION=3.13 CODETRACER_PYTHON_ABI_TAG=cpython-312 \
	CODETRACER_PYTHON_CMD=/nonexistent \
	bash "$GUARD" 2>&1)"
RC=$?
assert_rc "exports that disagree with each other fail" "$RC" 1
assert_contains "(C2) names both the export and what the version implies" "$OUT" "shell says cpython-312; the declared 3.13 gives cpython-313"
assert_contains "(C3) checks the interpreter the export points at" "$OUT" "FAIL (C3)"
assert_absent "(A1) is happy, because the two declarations do agree" "$OUT" "FAIL (A1)"

echo
echo "the first python3 on PATH is checked -- the mechanism the original bug used"

WS="$TMP/pathdrift"
make_tree "$WS" 12
make_extension "$WS" 312
make_venv "$WS" 3.12 yes
mkdir -p "$WS/fakebin"
cat >"$WS/fakebin/python3" <<'EOF'
#!/usr/bin/env bash
case "$*" in
*version_info*) echo '3.13' ;;
esac
exit 0
EOF
chmod +x "$WS/fakebin/python3"
OUT="$(env CT_PYALIGN_ROOT="$WS/repo" CT_PYALIGN_RECORDER="$WS/recorder" \
	CODETRACER_PYTHON_VERSION=3.12 CODETRACER_PYTHON_ABI_TAG=cpython-312 \
	CODETRACER_PYTHON_CMD="$WS/repo/.python-recorder-venv/bin/python" \
	PATH="$WS/fakebin:$PATH" \
	bash "$GUARD" 2>&1)"
RC=$?
assert_rc "a different python3 ahead on PATH fails" "$RC" 1
assert_contains "(C4) accuses the PATH search" "$OUT" "FAIL (C4) the first python3 on PATH is the declared interpreter"
assert_contains "and explains how that produced the original defect" "$OUT" "propagating a different interpreter"

echo
echo "under the venv, python3 is the interpreter that carries the recorder"

# make_interpreter <dir> <version> <importable>, where <importable> is
#   yes         it carries the recorder
#   no          it does not
#   pythonpath  only through a non-empty PYTHONPATH, as the bare interpreter
#               does in devShells.ci
#   cwd         only from a directory other than /, as `python -c` does when
#               the current directory holds the package
make_interpreter() {
	mkdir -p "$1"
	cat >"$1/python3" <<EOF
#!/usr/bin/env bash
case "\$*" in
*version_info*) echo "$2" ;;
*codetracer_python_recorder*)
	case "$3" in
	yes) ;;
	pythonpath) [ -n "\${PYTHONPATH:-}" ] || exit 1 ;;
	cwd) [ "\$PWD" != / ] || exit 1 ;;
	*) exit 1 ;;
	esac
	;;
esac
exit 0
EOF
	chmod +x "$1/python3"
}

# run_guard_in_shell <dir> <PATH prefix> [PYTHONPATH]: the exports of a real
# shell, with CODETRACER_PYTHON_CMD the pinned env's interpreter. PYTHONPATH is
# always set here, so the dev shell this suite runs in cannot decide a case.
run_guard_in_shell() {
	env CT_PYALIGN_ROOT="$1/repo" CT_PYALIGN_RECORDER="$1/recorder" \
		CODETRACER_PYTHON_VERSION=3.12 CODETRACER_PYTHON_ABI_TAG=cpython-312 \
		CODETRACER_PYTHON_CMD="$1/env/bin/python3" \
		PYTHONPATH="${3:-}" \
		PATH="$2:$PATH" \
		bash "$GUARD" 2>&1
}

WS="$TMP/recorderfirst"
make_tree "$WS" 12
make_extension "$WS" 312
make_venv "$WS" 3.12 yes
make_interpreter "$WS/repo/.python-recorder-venv/bin" 3.12 yes
make_interpreter "$WS/env/bin" 3.12 yes
make_interpreter "$WS/bare/bin" 3.12 no
VENV_BIN="$WS/repo/.python-recorder-venv/bin"
OUT="$(run_guard_in_shell "$WS" "$VENV_BIN:$WS/env/bin:$WS/bare/bin")"
RC=$?
assert_rc "the env ahead of the bare interpreter passes" "$RC" 0
assert_contains "(I1) confirms which interpreter it found" "$OUT" "ok   (I1) under the venv, the first python3 on PATH is \$CODETRACER_PYTHON_CMD ($WS/env/bin/python3)"
assert_contains "(I2) ran the import" "$OUT" "ok   (I2)"
assert_contains "(I3) ran it without PYTHONPATH" "$OUT" "ok   (I3)"

# The defect as it was measured: the same minor version, so (C4) stays green,
# and hidden by a venv that worked, so only the PATH underneath shows it.
OUT="$(run_guard_in_shell "$WS" "$VENV_BIN:$WS/bare/bin:$WS/env/bin")"
RC=$?
assert_rc "a bare interpreter of the same version ahead of the env fails" "$RC" 1
assert_contains "(I1) names the interpreter that won" "$OUT" "first is $WS/bare/bin/python3, expected $WS/env/bin/python3"
assert_contains "(I2) reports the import that fails" "$OUT" "FAIL (I2)"
assert_contains "(I3) reports it too" "$OUT" "FAIL (I3)"
assert_absent "(C4) cannot see it, which is why (I) exists" "$OUT" "FAIL (C4)"

OUT="$(run_guard_in_shell "$WS" "$VENV_BIN/:$WS/bare/bin:$WS/env/bin")"
RC=$?
assert_rc "a trailing slash does not let the venv hide the bare interpreter" "$RC" 1
assert_contains "and the venv is not what (I1) found" "$OUT" "first is $WS/bare/bin/python3"

WS="$TMP/recorderless"
make_tree "$WS" 12
make_extension "$WS" 312
make_venv "$WS" 3.12 yes
make_interpreter "$WS/env/bin" 3.12 no
OUT="$(run_guard_in_shell "$WS" "$WS/env/bin")"
RC=$?
assert_rc "the pinned interpreter losing the recorder fails" "$RC" 1
assert_contains "(I1) still finds the pinned interpreter" "$OUT" "ok   (I1)"
assert_contains "(I2) is the one that fails" "$OUT" "FAIL (I2)"

assert_contains "(I3) fails with it" "$OUT" "FAIL (I3)"

# devShells.ci as measured: its PYTHONPATH names the env, so the bare
# interpreter ahead of the env imports the recorder and (I2) cannot see it.
WS="$TMP/masked"
make_tree "$WS" 12
make_extension "$WS" 312
make_venv "$WS" 3.12 yes
make_interpreter "$WS/env/bin" 3.12 yes
make_interpreter "$WS/bare/bin" 3.12 pythonpath
OUT="$(run_guard_in_shell "$WS" "$WS/bare/bin:$WS/env/bin" "$WS/env/site-packages")"
RC=$?
assert_rc "a bare interpreter rescued by PYTHONPATH fails" "$RC" 1
assert_contains "(I2) is green, which is why it cannot stand alone" "$OUT" "ok   (I2)"
assert_contains "(I3) sees through PYTHONPATH" "$OUT" "FAIL (I3)"

# The right path, but the recorder only arrives from outside it: nothing but
# (I3) can see this one.
WS="$TMP/borrowed"
make_tree "$WS" 12
make_extension "$WS" 312
make_venv "$WS" 3.12 yes
make_interpreter "$WS/env/bin" 3.12 pythonpath
OUT="$(run_guard_in_shell "$WS" "$WS/env/bin" "$WS/elsewhere")"
RC=$?
assert_rc "the pinned interpreter importing the recorder only through PYTHONPATH fails" "$RC" 1
assert_contains "(I1) cannot see it" "$OUT" "ok   (I1)"
assert_contains "(I2) cannot see it" "$OUT" "ok   (I2)"
assert_contains "(I3) can" "$OUT" "FAIL (I3)"

WS="$TMP/fromcwd"
make_tree "$WS" 12
make_extension "$WS" 312
make_venv "$WS" 3.12 yes
make_interpreter "$WS/env/bin" 3.12 cwd
OUT="$(run_guard_in_shell "$WS" "$WS/env/bin")"
RC=$?
assert_rc "a recorder found only in the current directory fails" "$RC" 1
assert_contains "(I2) does not count the current directory" "$OUT" "FAIL (I2)"
assert_contains "(I3) does not count it either" "$OUT" "FAIL (I3)"

# The two n/a arms. Neither may be how a dev shell gets past (I).
WS="$TMP/recorderless"
OUT="$(run_guard "$WS")"
assert_contains "CT_PYALIGN_NO_ENV turns (I) into n/a rather than a pass" "$OUT" "n/a  (I) python3 under the venv -- suppressed"
assert_absent "and runs none of it" "$OUT" "(I1)"

WS="$TMP/cmdgone"
make_tree "$WS" 12
make_extension "$WS" 312
make_venv "$WS" 3.12 yes
OUT="$(run_guard_in_shell "$WS" "$WS/repo/.python-recorder-venv/bin")"
RC=$?
assert_rc "inside a dev shell, an unusable CODETRACER_PYTHON_CMD fails the run" "$RC" 1
assert_contains "(C3) is the failure" "$OUT" "FAIL (C3)"
assert_contains "and (I) says why it has nothing to check" "$OUT" "n/a  (I) python3 under the venv -- CODETRACER_PYTHON_CMD="

echo
echo "PYTHONPATH names no site-packages of another minor version"

# devShells.default as measured: the 3.13 hook won, so every versioned entry
# was 3.13 and none was the pin.
WS="$TMP/foreignpath"
make_tree "$WS" 12
make_extension "$WS" 312
make_venv "$WS" 3.12 yes
make_interpreter "$WS/env/bin" 3.12 yes
FOREIGN="/nix/store/x-python3.13-pytest-8.4.2/lib/python3.13/site-packages"
OUT="$(run_guard_in_shell "$WS" "$WS/env/bin" "$FOREIGN:/nix/store/y-pre-commit-4.3.0/lib/python3.13/site-packages")"
RC=$?
assert_rc "a PYTHONPATH of another minor version fails" "$RC" 1
assert_contains "(J1) is the failure" "$OUT" "FAIL (J1) PYTHONPATH names no site-packages of another minor version"
assert_contains "and counts both entries against the pin" "$OUT" "2 entries built for another version than the declared 3.12 (0 for 3.12)"
assert_contains "and names them" "$OUT" "$FOREIGN"
assert_contains "and says where the fix goes" "$OUT" "binariesOnly"

# One foreign entry among pinned ones is still the defect: it is searched
# ahead of the interpreter's own site-packages wherever it sits.
OUT="$(run_guard_in_shell "$WS" "$WS/env/bin" "/nix/store/z-python3-3.12.13-env/lib/python3.12/site-packages:$FOREIGN")"
RC=$?
assert_rc "one foreign entry among pinned ones fails" "$RC" 1
assert_contains "(J1) counts it" "$OUT" "1 entry built for another version than the declared 3.12 (1 for 3.12)"

# devShells.ci as measured, plus an unversioned source checkout, which is not
# built for any interpreter.
OUT="$(run_guard_in_shell "$WS" "$WS/env/bin" "/nix/store/z-python3-3.12.13-env/lib/python3.12/site-packages:/nix/store/w-python3.12-flake8-7.3.0/lib/python3.12/site-packages:$WS/recorder/src")"
RC=$?
assert_rc "a PYTHONPATH of the pinned version passes" "$RC" 0
assert_contains "(J1) confirms it and counts the pinned entries" "$OUT" "ok   (J1) PYTHONPATH names no site-packages of another minor version (2 for 3.12)"

# The verdict follows the declaration, not a literal: the same 3.13 path is
# the pin's own once the recorder declares 3.13.
WS="$TMP/foreignpath313"
make_tree "$WS" 13
make_extension "$WS" 313
make_venv "$WS" 3.13 yes
make_interpreter "$WS/env/bin" 3.13 yes
OUT="$(env CT_PYALIGN_ROOT="$WS/repo" CT_PYALIGN_RECORDER="$WS/recorder" \
	CODETRACER_PYTHON_VERSION=3.13 CODETRACER_PYTHON_ABI_TAG=cpython-313 \
	CODETRACER_PYTHON_CMD="$WS/env/bin/python3" PYTHONPATH="$FOREIGN" \
	PATH="$WS/env/bin:$PATH" bash "$GUARD" 2>&1)"
assert_contains "(J1) passes the same entry when 3.13 is declared" "$OUT" "ok   (J1) PYTHONPATH names no site-packages of another minor version (1 for 3.13)"

WS="$TMP/foreignpath"
OUT="$(run_guard "$WS" PYTHONPATH="$FOREIGN")"
assert_contains "CT_PYALIGN_NO_ENV turns (J) into n/a rather than a pass" "$OUT" "n/a  (J) PYTHONPATH -- suppressed"
assert_absent "and runs none of it" "$OUT" "(J1)"

echo
echo "a dev shell that lost its exports is not a run outside the dev shell"

# Every other case above sets CODETRACER_PYTHON_VERSION, or suppresses the
# environment, so none of them can tell these two runs apart: with the exports
# gone, (C) and (I) have nothing to read either way. What separates them is
# CT_DEV_SHELL, which ci-base.nix's hook exports independently of those
# variables.
#
# run_guard_in_marked_shell <dir> <PATH prefix> [assignments...]: starts from no
# CODETRACER_PYTHON_* exports and no marker, whatever shell this suite runs in,
# and applies only what the case names.
run_guard_in_marked_shell() {
	local ws="$1" path_prefix="$2"
	shift 2
	env -u CT_DEV_SHELL -u CT_PYALIGN_NO_ENV \
		-u CODETRACER_PYTHON_VERSION -u CODETRACER_PYTHON_ABI_TAG \
		-u CODETRACER_PYTHON_CMD -u CODETRACER_PYTHON_INTERPRETER \
		CT_PYALIGN_ROOT="$ws/repo" CT_PYALIGN_RECORDER="$ws/recorder" \
		PYTHONPATH="" PATH="$path_prefix:$PATH" \
		"$@" bash "$GUARD" 2>&1
}

WS="$TMP/marked"
make_tree "$WS" 12
make_extension "$WS" 312
make_venv "$WS" 3.12 yes
make_interpreter "$WS/env/bin" 3.12 yes
GOOD_CMD="CODETRACER_PYTHON_CMD=$WS/env/bin/python3"
GOOD_VERSION="CODETRACER_PYTHON_VERSION=3.12"
GOOD_ABI="CODETRACER_PYTHON_ABI_TAG=cpython-312"

# The issue's case: everything below (A) still passes, so without (C1) and (C3)
# this exits 0 exactly as a run outside the shell does.
OUT="$(run_guard_in_marked_shell "$WS" "$WS/env/bin" CT_DEV_SHELL=1)"
RC=$?
assert_rc "a dev shell without its Python exports fails" "$RC" 1
assert_contains "(C1) names the missing version export" "$OUT" "FAIL (C1)"
assert_contains "and says which file exports it" "$OUT" "nix/shells/ci-base.nix"
assert_contains "(C2) reports the missing ABI tag" "$OUT" "FAIL (C2)"
assert_contains "(C3) reports the missing interpreter" "$OUT" "FAIL (C3)"
assert_contains "(A1) falls back to the sibling declaration" "$OUT" "(A1) declared version comes from $WS/recorder/.python-version: 3.12"
assert_absent "and does not claim the run is outside the dev shell" "$OUT" "not in the dev shell"
assert_contains "(I) says why it has nothing to check" "$OUT" "n/a  (I) python3 under the venv -- CODETRACER_PYTHON_CMD=<unset>"

OUT="$(run_guard_in_marked_shell "$WS" "$WS/env/bin" CT_DEV_SHELL=1 "$GOOD_CMD" "$GOOD_ABI")"
RC=$?
assert_rc "a dev shell without CODETRACER_PYTHON_VERSION alone fails" "$RC" 1
assert_contains "(C1) is the failure" "$OUT" "FAIL (C1)"
assert_absent "(C3) is not accused" "$OUT" "FAIL (C3)"
assert_contains "and (I) still ran" "$OUT" "ok   (I3)"

OUT="$(run_guard_in_marked_shell "$WS" "$WS/env/bin" CT_DEV_SHELL=1 "$GOOD_VERSION" "$GOOD_ABI")"
RC=$?
assert_rc "a dev shell without CODETRACER_PYTHON_CMD alone fails" "$RC" 1
assert_contains "(C3) is the failure" "$OUT" "FAIL (C3)"
assert_contains "(C1) is not accused" "$OUT" "ok   (C1)"

OUT="$(run_guard_in_marked_shell "$WS" "$WS/env/bin" CT_DEV_SHELL=1 "$GOOD_VERSION" "$GOOD_ABI" "$GOOD_CMD")"
RC=$?
assert_rc "a dev shell with all of its exports passes" "$RC" 0
assert_contains "(C1) confirms the export" "$OUT" "ok   (C1)"

# The converse. IN_NIX_SHELL is in the environment of every Nix shell, .#lint
# and .#pre-commit among them, and neither exports these variables; that this
# stays green is why the guard does not identify the shell by it.
OUT="$(run_guard_in_marked_shell "$WS" "$WS/env/bin" IN_NIX_SHELL=impure)"
RC=$?
assert_rc "another Nix shell is not mistaken for the dev shell" "$RC" 0
assert_contains "(C) is n/a there" "$OUT" "n/a  (C) dev-shell exports -- not inside the dev shell"
assert_contains "and so is (I)" "$OUT" "n/a  (I) python3 under the venv"
assert_absent "and (C1) does not run" "$OUT" "(C1)"

OUT="$(run_guard_in_marked_shell "$WS" "$WS/env/bin" CT_DEV_SHELL=1 CT_PYALIGN_NO_ENV=1)"
RC=$?
assert_rc "CT_PYALIGN_NO_ENV ignores the marker with the other exports" "$RC" 0
assert_contains "(C) reports the suppression" "$OUT" "n/a  (C) dev-shell exports -- suppressed"

# Everything above takes the marker as given, so this is what ties it to the
# real shell. Without the export the dev shell would read as "outside", and
# every case above would stay green while the guard went back to n/a. Top-level
# indentation is the check that it sits in no conditional of the hook; before
# the Python exports is the order the hook's top guarantees.
CI_BASE_NIX="$REPO_ROOT/nix/shells/ci-base.nix"
hook_line="$(grep -n -m1 -E '^  shellHook = ' "$CI_BASE_NIX" | cut -d: -f1)"
marker_line="$(grep -n -m1 -E '^    export CT_DEV_SHELL=1$' "$CI_BASE_NIX" | cut -d: -f1)"
python_line="$(grep -n -m1 -E '^    export CODETRACER_PYTHON_CMD=' "$CI_BASE_NIX" | cut -d: -f1)"
if [ -n "$hook_line" ] && [ -n "$marker_line" ] && [ -n "$python_line" ] &&
	[ "$hook_line" -lt "$marker_line" ] && [ "$marker_line" -lt "$python_line" ]; then
	ok "ci-base.nix's hook exports CT_DEV_SHELL unconditionally, before the Python exports"
else
	bad "ci-base.nix's hook exports CT_DEV_SHELL unconditionally, before the Python exports" \
		"shellHook line: ${hook_line:-<none>}; marker line: ${marker_line:-<none>}; python line: ${python_line:-<none>}"
fi
LINT_NIX="$REPO_ROOT/nix/shells/lint.nix"
if [ ! -f "$LINT_NIX" ]; then
	bad "the lint shell, which has no Python exports, does not claim to be the dev shell" \
		"$LINT_NIX does not exist, so there is nothing to read"
elif grep -qE '^[[:space:]]*export CT_DEV_SHELL' "$LINT_NIX"; then
	bad "the lint shell, which has no Python exports, does not claim to be the dev shell"
else
	ok "the lint shell, which has no Python exports, does not claim to be the dev shell"
fi

echo
if [ "$FAILED" -ne 0 ]; then
	echo "$PASS assertion(s) passed, $FAILED FAILED" >&2
	exit 1
fi
echo "all $PASS assertions passed"
