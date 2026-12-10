#!/usr/bin/env bash
# =============================================================================
# Contract test for ci/test/cli-record-smoke.sh: when the CLI record smoke
# lane records a language, when it skips one, and when it fails.
#
# WHY THIS EXISTS
# ---------------
# CodeTracer calls a language Supported on a platform only when release CI
# records it end to end there. A release run that cannot record one therefore
# has to go red. The lane went green instead: it skipped any language whose
# recorder was absent, and failed only when a recording failed or when no
# language at all was recorded. With the JavaScript recorder gone from PATH and
# the Python recorder present it printed
#
#     SKIP javascript — recorder not on PATH
#
# and exited 0. The lane now has a strict mode (`--strict`, or
# CT_CLI_RECORD_SMOKE_STRICT=1) for release CI, in which every language of the
# lane that is Supported on the host platform must be recorded, and an absent
# recorder, toolchain or test program is a failure naming the language. A local
# run keeps skipping by default. This test holds the lane to both halves.
#
# HOW
# ---
# The lane's real script runs against a stub `ct` (CODETRACER_E2E_CT_PATH) that
# writes a .ct file where `ct record -o <dir>` would, and against stub recorder
# executables in a PATH this test builds from scratch, so it needs neither a ct
# build nor any recorder, and any one recorder can be taken away. The run gets
# an empty environment (`env -i`), so nothing exported by a dev shell — a real
# recorder on PATH, CT_CLI_RECORD_SMOKE_STRICT, CODETRACER_PHP_RECORDER_EXTENSION
# — reaches it. `uname` is a stub too: the host platform decides which languages
# strict mode requires, and the cases below must not depend on the machine the
# test runs on.
#
# Each case gets its own checkout-shaped root: `ci/` is a symlink to this
# checkout's, so the lane that runs is this checkout's own file, and each test
# program the lane names (read from its LANG_TESTS table) is a symlink to the
# real one. A case can then leave one program out without touching the
# checkout.
#
# Usage: ci/test/cli-record-smoke-test.sh
# Exit status: 0 when every case passes, 1 otherwise.
# =============================================================================

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
LANE="$REPO_ROOT/ci/test/cli-record-smoke.sh"

if [[ ! -f $LANE ]]; then
	echo "error: the lane under test is missing: $LANE" >&2
	exit 1
fi

WORK="$(mktemp -d -t cli-record-smoke-test-XXXXXX)"
trap 'rm -rf "$WORK"' EXIT

PASSED_CASES=0
FAILED_CASES=0
FAILED_NAMES=()

# ---------------------------------------------------------------------------
# The lane's language → test program table, read from the lane itself so that
# a moved program moves here too. The languages the assertions below lean on
# must be in it: a table this test cannot read is a broken test, not a pass.
# ---------------------------------------------------------------------------

declare -A PROGRAM_OF=()
# `[$]ROOT_DIR` is the literal text `$ROOT_DIR` the table is written with.
lang_tests_line='^LANG_TESTS\[([a-z0-9_]+)\]="[$]ROOT_DIR/([^"]+)"$'
while IFS= read -r line; do
	if [[ $line =~ $lang_tests_line ]]; then
		PROGRAM_OF[${BASH_REMATCH[1]}]="${BASH_REMATCH[2]}"
	fi
done <"$LANE"

for lang in python ruby javascript bash; do
	if [[ -z ${PROGRAM_OF[$lang]:-} ]]; then
		echo "error: could not read the test program of '$lang' from $LANE" >&2
		echo "  (expected a line of the form LANG_TESTS[$lang]=\"\$ROOT_DIR/<path>\")" >&2
		exit 1
	fi
	if [[ ! -f $REPO_ROOT/${PROGRAM_OF[$lang]} ]]; then
		echo "error: the lane's test program for '$lang' does not exist: $REPO_ROOT/${PROGRAM_OF[$lang]}" >&2
		exit 1
	fi
done

# ---------------------------------------------------------------------------
# Fixtures
# ---------------------------------------------------------------------------

# The tools the lane (and its stubs) may run, linked from this shell's PATH.
# Deliberately absent: every recorder and toolchain the lane probes for
# (codetracer-*-recorder, nargo, php, elixir) and `uname`, which each case
# supplies as a stub. A tool missing here makes the lane fail with "command not
# found", which fails the control case below — loudly, never as a pass.
#
# Each link is to the LAST match on PATH, not the first: a wrapper that shadows
# a tool (a guard around `rm`, a ccache-style shim) sits earlier on PATH and
# hands over to the next match, which this PATH does not have.
TOOLS="$WORK/tools"
mkdir -p "$TOOLS"
for tool in bash basename cat cut dirname env grep head ls mkdir mktemp rm sed sort tail touch tr wc; do
	tool_path=""
	while IFS= read -r candidate; do
		tool_path="$candidate"
	done < <(type -aP "$tool")
	if [[ -n $tool_path ]]; then
		ln -s "$tool_path" "$TOOLS/$tool"
	fi
done

# make_stub <path> — an executable bash script whose body is read from stdin.
make_stub() {
	local path="$1"
	mkdir -p "$(dirname "$path")"
	{
		printf '#!%s\n' "$BASH"
		cat
	} >"$path"
	chmod +x "$path"
}

# A stub of `ct record -o <dir> [args...] <program>`: it writes the .ct file a
# real recording leaves in <dir> and logs the program it was asked to record.
CT_STUB="$WORK/ct-stub/ct"
make_stub "$CT_STUB" <<'STUB'
set -euo pipefail
if [[ ${1:-} != record ]]; then
	echo "stub ct: expected \"record\", got: $*" >&2
	exit 64
fi
shift
out=""
while [[ $# -gt 1 ]]; do
	case "$1" in
	-o)
		out="$2"
		shift 2
		;;
	*) shift ;;
	esac
done
program="${1:-}"
if [[ -z $out || -z $program ]]; then
	echo "stub ct: missing -o <dir> or <program>" >&2
	exit 64
fi
: >"$out/stub.ct"
printf '%s\n' "$program" >>"$CT_STUB_LOG"
STUB

# The recorder executables the lane probes for, one stub directory per set.
# make_recorders <name> <executable...>
make_recorders() {
	local dir="$WORK/recorders-$1"
	shift
	mkdir -p "$dir"
	local exe
	for exe in "$@"; do
		make_stub "$dir/$exe" <<<'exit 0'
	done
}
make_recorders all codetracer-ruby-recorder codetracer-bash-recorder codetracer-js-recorder
make_recorders no-js codetracer-ruby-recorder codetracer-bash-recorder
make_recorders no-ruby codetracer-bash-recorder codetracer-js-recorder
make_recorders no-bash codetracer-ruby-recorder codetracer-js-recorder

# A `uname` that reports the given kernel name, one directory per name.
for kernel in Linux Darwin SunOS; do
	make_stub "$WORK/uname-$kernel/uname" <<<"echo $kernel"
done

# make_root <name> [lang-to-leave-out...] — a checkout-shaped root whose `ci/`
# is this checkout's and whose test programs are links to the real ones, minus
# the programs of the languages named.
make_root() {
	local root="$WORK/root-$1"
	shift
	mkdir -p "$root"
	ln -s "$REPO_ROOT/ci" "$root/ci"
	local lang omitted skip rel
	for lang in "${!PROGRAM_OF[@]}"; do
		skip=0
		for omitted in "$@"; do
			[[ $lang == "$omitted" ]] && skip=1
		done
		[[ $skip -eq 0 ]] || continue
		rel="${PROGRAM_OF[$lang]}"
		[[ -e $REPO_ROOT/$rel ]] || continue
		mkdir -p "$(dirname "$root/$rel")"
		ln -s "$REPO_ROOT/$rel" "$root/$rel"
	done
}
make_root full
make_root no-python-program python

# ---------------------------------------------------------------------------
# Running the lane and checking what it did
# ---------------------------------------------------------------------------

LANE_OUT=""
LANE_RC=0
CT_CALLS=""
RUN_SEQ=0

# run_lane <root> <recorders> <kernel> <strict-env|-> [lane-arg...]
# Runs the lane under <root> in an empty environment. <strict-env> is the value
# of CT_CLI_RECORD_SMOKE_STRICT, or `-` to leave it unset.
run_lane() {
	local root="$WORK/root-$1" recorders="$WORK/recorders-$2" kernel="$3" strict="$4"
	shift 4
	RUN_SEQ=$((RUN_SEQ + 1))
	local log="$WORK/ct-calls-$RUN_SEQ.log" tmp="$WORK/tmp-$RUN_SEQ"
	: >"$log"
	mkdir -p "$tmp"
	local env_args=(
		"PATH=$WORK/uname-$kernel:$recorders:$TOOLS"
		"CODETRACER_E2E_CT_PATH=$CT_STUB"
		"CT_STUB_LOG=$log"
		"CODETRACER_HOME=$WORK/ct-home"
		"TMPDIR=$tmp"
	)
	if [[ $strict != - ]]; then
		env_args+=("CT_CLI_RECORD_SMOKE_STRICT=$strict")
	fi
	if LANE_OUT="$(env -i "${env_args[@]}" "$BASH" "$root/ci/test/cli-record-smoke.sh" "$@" 2>&1)"; then
		LANE_RC=0
	else
		LANE_RC=$?
	fi
	CT_CALLS="$(cat "$log")"
}

CASE_NAME=""
CASE_OK=1

begin_case() {
	CASE_NAME="$1"
	CASE_OK=1
	echo "CASE $CASE_NAME"
}

case_fail() {
	CASE_OK=0
	echo "  [FAILED] $*"
}

end_case() {
	if [[ $CASE_OK -eq 1 ]]; then
		echo "  [ok]"
		PASSED_CASES=$((PASSED_CASES + 1))
	else
		echo "  --- lane output (exit $LANE_RC) ---"
		printf '%s\n' "$LANE_OUT" | sed 's/^/  | /'
		FAILED_CASES=$((FAILED_CASES + 1))
		FAILED_NAMES+=("$CASE_NAME")
	fi
}

expect_exit() {
	if [[ $LANE_RC -ne $1 ]]; then
		case_fail "expected exit $1, got $LANE_RC"
	fi
}

# expect_line <ERE> <what> — some line of the lane's output matches <ERE>.
expect_line() {
	if ! grep -qE -- "$1" <<<"$LANE_OUT"; then
		case_fail "expected $2 (a line matching /$1/)"
	fi
}

# expect_no_line <ERE> <what> — no line of the lane's output matches <ERE>.
expect_no_line() {
	if grep -qE -- "$1" <<<"$LANE_OUT"; then
		case_fail "expected no $2 (no line matching /$1/)"
	fi
}

# expect_recorded <lang...> — `ct record` was run on each language's program.
expect_recorded() {
	local lang
	for lang in "$@"; do
		if ! grep -qF -- "${PROGRAM_OF[$lang]}" <<<"$CT_CALLS"; then
			case_fail "expected ct record to have been run on $lang's program"
		fi
	done
}

# expect_not_recorded <lang...> — `ct record` was not run on these programs.
expect_not_recorded() {
	local lang
	for lang in "$@"; do
		if grep -qF -- "${PROGRAM_OF[$lang]}" <<<"$CT_CALLS"; then
			case_fail "expected ct record NOT to have been run on $lang's program"
		fi
	done
}

expect_no_recording() {
	if [[ -n $CT_CALLS ]]; then
		case_fail "expected no ct record run at all; ran: $(tr '\n' ' ' <<<"$CT_CALLS")"
	fi
}

# ---------------------------------------------------------------------------
# Cases
# ---------------------------------------------------------------------------

# Control. Every recorder present, strict mode on a Linux host: the three
# languages Supported on Linux are recorded and the run passes. Without this, a
# lane that fails every strict run would pass the cases that expect a failure.
begin_case "strict mode, every recorder present: records python, ruby and javascript, exit 0"
run_lane full all Linux 1
expect_exit 0
expect_recorded python ruby javascript
expect_line '^  TEST javascript .*\.\.\. OK' "javascript recorded OK"
expect_no_line 'FAIL' "FAIL line"
end_case

# The defect. The JavaScript recorder removed from PATH, the Python recorder
# present: a strict run fails and names javascript instead of skipping it.
begin_case "strict mode (CT_CLI_RECORD_SMOKE_STRICT=1), javascript recorder absent: exit 1 naming javascript"
run_lane full no-js Linux 1
expect_exit 1
expect_line '^  FAIL javascript — recorder not on PATH' "a FAIL line naming javascript"
expect_line '^  - javascript: recorder not on PATH' "javascript in the failure list"
expect_no_line 'SKIP javascript' "SKIP of javascript"
expect_recorded python ruby
end_case

# Local runs keep skipping: the same PATH without strict mode skips javascript
# and passes on the languages it did record.
begin_case "default mode, javascript recorder absent: SKIP javascript, exit 0"
run_lane full no-js Linux -
expect_exit 0
expect_line '^  SKIP javascript — recorder not on PATH$' "SKIP javascript"
expect_recorded python ruby
expect_not_recorded javascript
end_case

# CT_CLI_RECORD_SMOKE_STRICT=0 is the default mode too.
begin_case "CT_CLI_RECORD_SMOKE_STRICT=0, javascript recorder absent: SKIP javascript, exit 0"
run_lane full no-js Linux 0
expect_exit 0
expect_line '^  SKIP javascript — recorder not on PATH$' "SKIP javascript"
end_case

# The flag is the same switch as the variable.
begin_case "--strict, ruby recorder absent: exit 1 naming ruby"
run_lane full no-ruby Linux - --strict
expect_exit 1
expect_line '^  FAIL ruby — recorder not on PATH' "a FAIL line naming ruby"
expect_no_line 'SKIP ruby' "SKIP of ruby"
expect_recorded python javascript
end_case

# An absent test program of a Supported language is a failure as well.
begin_case "strict mode, python's test program absent: exit 1 naming python"
run_lane no-python-program all Linux 1
expect_exit 1
expect_line '^  FAIL python — test program not found' "a FAIL line naming python"
expect_not_recorded python
end_case

# ...and a skip without strict mode, as before.
begin_case "default mode, python's test program absent: SKIP python"
run_lane no-python-program all Linux -
expect_exit 0
expect_line '^  SKIP python — test program not found' "SKIP python"
end_case

# Strict mode records every Supported language: a language list that leaves
# one out is refused before anything is recorded, naming what it left out.
begin_case "strict mode with a language list that omits Supported languages: exit 1 naming them, nothing recorded"
run_lane full all Linux 1 python
expect_exit 1
expect_line 'leaves out: javascript ruby$' "the omitted Supported languages named"
expect_no_recording
end_case

# A list that names every Supported language (and more) is fine.
begin_case "strict mode with a language list that covers every Supported language: exit 0"
run_lane full all Linux 1 ruby javascript python bash
expect_exit 0
expect_recorded python ruby javascript bash
end_case

# Strictness covers the languages marked Supported, not every language the
# lane knows: Bash is not marked Supported, so its absent recorder still skips.
begin_case "strict mode, bash recorder absent (bash is not marked Supported): SKIP bash, exit 0"
run_lane full no-bash Linux 1
expect_exit 0
expect_line '^  SKIP bash — recorder not on PATH$' "SKIP bash"
expect_recorded python ruby javascript
end_case

# The Supported set is the host platform's. None of the lane's languages is
# marked Supported on macOS, so a strict run there does not require javascript.
begin_case "strict mode on a macOS host, javascript recorder absent: SKIP javascript, exit 0"
run_lane full no-js Darwin 1
expect_exit 0
expect_line '^  SKIP javascript — recorder not on PATH$' "SKIP javascript"
end_case

# A host whose platform the lane cannot name has no known Supported set; a
# strict run there fails rather than guessing, and records nothing.
begin_case "strict mode on an unrecognised host: exit 1, nothing recorded"
run_lane full all SunOS 1
expect_exit 1
expect_line 'SunOS' "the unrecognised kernel named"
expect_no_recording
end_case

# A value that is neither 0 nor 1 must not quietly mean "not strict".
begin_case "CT_CLI_RECORD_SMOKE_STRICT=yes: refused, exit 1, nothing recorded"
run_lane full all Linux yes
expect_exit 1
expect_line 'CT_CLI_RECORD_SMOKE_STRICT' "the variable named"
expect_no_recording
end_case

# A misspelt flag must not be taken for a language name or ignored.
begin_case "--stirct (a misspelt flag): refused as an unknown option, exit 1"
run_lane full all Linux - --stirct
expect_exit 1
expect_line "unknown option '--stirct'" "the unknown option named"
expect_no_recording
end_case

# ---------------------------------------------------------------------------

echo ""
echo "Results: $PASSED_CASES passed, $FAILED_CASES failed"
if [[ $FAILED_CASES -gt 0 ]]; then
	printf '  - %s\n' "${FAILED_NAMES[@]}"
	exit 1
fi
