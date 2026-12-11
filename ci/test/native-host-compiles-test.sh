#!/usr/bin/env bash
#
# native-host-compiles-test.sh — the contract suite of
# `ci/test/native-host-compiles.sh`.
#
# A compile check that has only ever been seen printing OK is no evidence that
# it can fail. This drives the real check, with the real compiler, over small
# modules written here, and asserts its verdict and what it prints:
#
#   * a module that compiles passes, exit 0;
#   * the shape of the break the check exists for (a call that leaves out a
#     required `var` parameter, as `storedSourcePaths(traceFolder / "files")`
#     did at native_host.nim:838) fails, exit 1, naming the file, the line
#     and the missing parameter;
#   * the same break one import away still fails the module that imports it,
#     naming the imported file: the native host's breaks sit in its import
#     closure as often as in its own text;
#   * every module named is checked, and the summary names each failing one;
#   * a module that does not exist is exit 2 (the check could not run), not a
#     pass and not a compile failure.
#
# The modules are tiny and import nothing outside the standard library, so the
# suite runs in seconds and needs no sibling checkout, only `nim` on PATH (the
# dev shell's).
#
# Usage: bash ci/test/native-host-compiles-test.sh

set -uo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
check="${root}/ci/test/native-host-compiles.sh"

tmp_root="${TMPDIR:-/tmp}"
work="$(mktemp -d "${tmp_root%/}/ct-native-host-compiles-test.XXXXXX")" || exit 2
trap 'rm -rf "${work}"' EXIT

passed=0
failures=0

pass() {
	passed=$((passed + 1))
	echo "ok: $1"
}

fail() {
	failures=$((failures + 1))
	echo "FAIL: $1" >&2
	[ -z "${2:-}" ] || printf '%s\n' "$2" | sed 's/^/  | /' >&2
}

# run_check <module>… — runs the check; sets `out` and `rc`.
run_check() {
	out="$(bash "${check}" "$@" 2>&1)"
	rc=$?
}

# expect_rc <expected> <what>
expect_rc() {
	if [ "${rc}" -eq "$1" ]; then
		pass "$2 (exit ${rc})"
	else
		fail "$2: expected exit $1, got ${rc}" "${out}"
	fi
}

# expect_output <needle> <what>
expect_output() {
	case "${out}" in
	*"$1"*) pass "$2" ;;
	*) fail "$2: the output does not contain '$1'" "${out}" ;;
	esac
}

mkdir -p "${work}/src"

# The walk that bounds a scan, and a scan that requires it. The call in
# `listAll` passes it: this module compiles.
cat >"${work}/src/scan_good.nim" <<'NIM'
type ScanWalk* = object
  left*: int

proc storedPaths*(store: string; walk: var ScanWalk;
                  firstOnly = false): seq[string] =
  dec walk.left
  @[store]

proc listAll*(folder: string; walk: var ScanWalk): seq[string] =
  storedPaths(folder & "/files", walk)
NIM

# The same module with the walk left out of the call, at line 10.
sed 's|storedPaths(folder & "/files", walk)|storedPaths(folder \& "/files")|' \
	"${work}/src/scan_good.nim" >"${work}/src/scan_bad.nim"
if cmp -s "${work}/src/scan_good.nim" "${work}/src/scan_bad.nim"; then
	fail "the synthetic break was not written (the sed expression matched nothing)"
fi

# A module that compiles on its own and imports the broken one.
cat >"${work}/src/host_importer.nim" <<'NIM'
import ./scan_bad

proc openRecording*(folder: string): int =
  var walk = ScanWalk(left: 8)
  listAll(folder, walk).len
NIM

run_check "${work}/src/scan_good.nim"
expect_rc 0 "a module that compiles passes"
expect_output "OK   ${work}/src/scan_good.nim" "a passing module is listed as OK"

run_check "${work}/src/scan_bad.nim"
expect_rc 1 "a call missing a required var parameter fails"
expect_output "FAIL ${work}/src/scan_bad.nim" "the failing module is named"
expect_output "scan_bad.nim(10, " "the error names the file and line of the call"
expect_output "missing parameter: walk" "the error names the missing parameter"

run_check "${work}/src/host_importer.nim"
expect_rc 1 "a module whose import does not compile fails"
expect_output "scan_bad.nim(10, " "the error names the imported file and line"

run_check "${work}/src/scan_good.nim" "${work}/src/scan_bad.nim"
expect_rc 1 "one failing module of two fails the run"
expect_output "OK   ${work}/src/scan_good.nim" "every named module is checked"
expect_output "1 of 2 module(s) do not compile: ${work}/src/scan_bad.nim" \
	"the summary names the failing module"

run_check "${work}/src/missing.nim"
expect_rc 2 "a module that does not exist means the check could not run"
expect_output "no such module: ${work}/src/missing.nim" "the missing module is named"

echo "native-host-compiles-test: ${passed} passed, ${failures} failed"
[ "${failures}" -eq 0 ]
