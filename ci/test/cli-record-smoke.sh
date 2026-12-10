#!/usr/bin/env bash
# =============================================================================
# CLI smoke test: exercises `ct record` for every supported language.
#
# This test uses the SAME code path end users hit (ct record → language
# detection → recorder dispatch → importTrace). It catches:
# - PATH lookup issues (recorder binary not found)
# - Language detection regressions (.sh → LangBash, etc.)
# - Format regressions (a recording is a .ct container or a legacy trace.bin;
#   a trace.json is test-oracle output and fails the check)
# - Missing dispatch in db_backend_record.nim
#
# Usage:
#   ci/test/cli-record-smoke.sh [--strict] [language ...]
#
# When no languages are given, all languages with available recorders and
# test programs are tested. Pass language names to test a subset:
#   ci/test/cli-record-smoke.sh ruby python bash
#
# Default mode and strict mode:
#   By default a language whose recorder, toolchain or test program is absent
#   is skipped (SKIP), so a machine with only some recorders built can still
#   run the lane.
#
#   Strict mode (`--strict`, or CT_CLI_RECORD_SMOKE_STRICT=1) is the mode for
#   release CI. CodeTracer calls a language Supported on a platform only when
#   release CI records it end to end there, so a release run that cannot record
#   such a language must fail, not skip it. In strict mode every language of
#   this lane that SUPPORTED_ON_PLATFORM (below) lists for the host platform
#   must be recorded: an absent recorder, toolchain or test program is a FAIL
#   naming the language, and a language list that leaves one out is refused
#   before anything is recorded. Languages not listed for the host still skip.
#   CT_CLI_RECORD_SMOKE_STRICT takes 1 (strict) or 0 (default); any other
#   value is refused, so a typo cannot quietly switch strictness off.
#
#   ci/test/cli-record-smoke-test.sh holds the lane to both modes, against a
#   stub `ct` and stub recorders.
#
# Where it runs: `just test-record-smoke` (arguments are passed through, so
# `just test-record-smoke --strict` works). The lint-bash stage runs the
# contract test above, which reaches this file without recording anything; no
# workflow runs the lane itself against a built `ct`, release CI included, so
# no CI job records a program through it yet. Not to be confused with
# `just test-cli-record`, the `cli-record` Nim lane, which CI does run.
#
# Prerequisites:
#   - ct binary built (src/build-debug-repro/bin/ct or CODETRACER_E2E_CT_PATH)
#   - Recorder binaries on PATH (via detect-siblings or nix shell)
#   - Test programs in test-programs/ or db-backend/test-programs/
# =============================================================================

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
CT_BIN="${CODETRACER_E2E_CT_PATH:-${CODETRACER_BUILD_DIR:-$ROOT_DIR/src/build-debug-repro}/bin/ct}"

# ---------------------------------------------------------------------------
# Arguments. Options are read before anything is checked or recorded, so a
# misspelt flag or an unreadable CT_CLI_RECORD_SMOKE_STRICT stops the run
# instead of running it in the other mode.
# ---------------------------------------------------------------------------

STRICT=0
case "${CT_CLI_RECORD_SMOKE_STRICT:-0}" in
0) STRICT=0 ;;
1) STRICT=1 ;;
*)
	echo "error: CT_CLI_RECORD_SMOKE_STRICT must be 1 (strict) or 0 (default), not '${CT_CLI_RECORD_SMOKE_STRICT}'"
	exit 1
	;;
esac

SELECTED=()
while [[ $# -gt 0 ]]; do
	case "$1" in
	--strict) STRICT=1 ;;
	--)
		shift
		SELECTED+=("$@")
		break
		;;
	-*)
		# Not passed on as a language: `--stirct` would otherwise be reported
		# as an unknown language, and a flag this lane does not know must not
		# leave a run that was meant to be strict running in the default mode.
		echo "error: unknown option '$1'"
		echo "  Usage: $0 [--strict] [language ...]"
		exit 1
		;;
	*) SELECTED+=("$1") ;;
	esac
	shift
done

if [[ ! -x $CT_BIN ]]; then
	echo "error: ct binary not found at $CT_BIN"
	echo "  Build with: just build-once"
	echo "  Or set CODETRACER_E2E_CT_PATH to a pre-built binary."
	exit 1
fi

TRACE_BASE=$(mktemp -d -t ct-cli-smoke-XXXXXX)
trap 'rm -rf "$TRACE_BASE"' EXIT

PASSED=0
FAILED=0
SKIPPED=0
FAILURES=()
# The languages recorded end to end in this run, which is what strict mode's
# final check reads: a language counts as covered only by being recorded.
declare -A RECORDED=()

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

# is_required <lang> — strict mode is on and <lang> is Supported on this host.
is_required() {
	local required
	for required in ${REQUIRED_LANGS[@]+"${REQUIRED_LANGS[@]}"}; do
		[[ $required == "$1" ]] && return 0
	done
	return 1
}

# missing_prerequisite <lang> <reason> — <lang> cannot be recorded because
# something it needs (its recorder, toolchain or test program) is absent. That
# is a skip, except in strict mode for a language Supported on this host, which
# release CI has to record: then it is a failure naming the language.
missing_prerequisite() {
	local lang="$1" reason="$2"
	if is_required "$lang"; then
		echo "  FAIL $lang — $reason ($lang is Supported on $HOST_PLATFORM; strict mode does not skip it)"
		((FAILED++)) || true
		FAILURES+=("$lang: $reason ($lang is Supported on $HOST_PLATFORM)")
	else
		echo "  SKIP $lang — $reason"
		((SKIPPED++)) || true
	fi
}

# count_pass <lang> <what the recording produced>
count_pass() {
	echo "OK ($2)"
	((PASSED++)) || true
	RECORDED[$1]=1
}

smoke_test() {
	local lang="$1"
	local program="$2"
	shift 2
	local extra_args=("$@")

	if [[ ! -f $program ]]; then
		missing_prerequisite "$lang" "test program not found: $program"
		return
	fi

	local trace_dir="$TRACE_BASE/$lang"
	mkdir -p "$trace_dir"

	echo -n "  TEST $lang ($program) ... "

	local output
	if output=$("$CT_BIN" record -o "$trace_dir" "${extra_args[@]}" "$program" 2>&1); then
		# Verify a recording was produced.  A trace.json is test-oracle output,
		# which CodeTracer refuses to open, so it fails the check.
		if [[ -f "$trace_dir/trace.json" ]]; then
			echo "FAIL (trace.json produced — test-oracle output, not a recording)"
			((FAILED++)) || true
			FAILURES+=("$lang: wrote a trace.json instead of a recording")
		elif [[ -f "$trace_dir/trace.bin" ]]; then
			count_pass "$lang" "trace.bin produced"
		elif ls "$trace_dir"/*.ct 1>/dev/null 2>&1; then
			count_pass "$lang" ".ct container produced"
		# Some recorders treat --out-dir as the PARENT of the recording:
		# codetracer-js-recorder writes `<out-dir>/trace-<n>/` and the PHP
		# extension writes `<out-dir>/worker_<pid>/` in its multi-worker form.
		# importTrace searches one level down for exactly this reason (see
		# findCtFileInFolder in src/ct/trace/storage_and_import.nim), so the
		# smoke check has to look where the container really lands rather
		# than reporting a successful recording as a missing trace.
		elif ls "$trace_dir"/*/*.ct 1>/dev/null 2>&1; then
			count_pass "$lang" ".ct container produced, one level below --out-dir"
		else
			echo "FAIL (no trace file found in $trace_dir)"
			echo "    Files: $(ls "$trace_dir" 2>/dev/null || echo "(empty)")"
			((FAILED++)) || true
			FAILURES+=("$lang: no trace file produced")
		fi
	else
		local exit_code=$?
		echo "FAIL (exit code $exit_code)"
		echo "    Output: $(echo "$output" | tail -5)"
		((FAILED++)) || true
		FAILURES+=("$lang: ct record exited with code $exit_code")
	fi
}

# ---------------------------------------------------------------------------
# Language definitions: (name, program_path, extra_ct_record_args...)
# ---------------------------------------------------------------------------

declare -A LANG_TESTS

# DB-based recorders
LANG_TESTS[ruby]="$ROOT_DIR/test-programs/rb_checklist/variables_and_constants.rb"
LANG_TESTS[python]="$ROOT_DIR/test-programs/py_console_logs/main.py"
LANG_TESTS[bash]="$ROOT_DIR/src/db-backend/test-programs/bash/bash_flow_test.sh"
LANG_TESTS[javascript]="$ROOT_DIR/src/db-backend/test-programs/javascript/javascript_flow_test.js"
LANG_TESTS[noir]="$ROOT_DIR/test-programs/noir_example"

# Languages whose dispatch was added by the recorder-wiring work. Their
# runtimes live in their own recorder siblings' dev shells rather than in
# codetracer's, so they are skipped here unless the runtime is on PATH — the
# Nim lane (`just test-cli-record`) is what covers them without one.
LANG_TESTS[php]="$ROOT_DIR/test-programs/php_hello/hello.php"
LANG_TESTS[elixir]="$ROOT_DIR/test-programs/elixir_hello/hello.exs"

# Blockchain/VM recorders (require dedicated recorder binaries)
LANG_TESTS[masm]="$ROOT_DIR/test-programs/masm_example"
LANG_TESTS[move]="$ROOT_DIR/test-programs/move_example"
LANG_TESTS[solana]="$ROOT_DIR/test-programs/solana_example"
LANG_TESTS[sway]="$ROOT_DIR/test-programs/sway_example"
LANG_TESTS[solidity]="$ROOT_DIR/test-programs/solidity_example"

# ---------------------------------------------------------------------------
# The languages of this lane that CodeTracer's language support matrix marks
# Supported, by platform: what strict mode requires on a host of that
# platform. Keep it in step with the matrix. A language promoted to Supported
# on a platform is added here in the same change, so that release CI starts
# failing when its recorder is missing; listing one this lane has no LANG_TESTS
# entry for is refused below.
#
# Bash has a recorder this lane dispatches to, but the matrix does not mark it
# Supported, so it is not listed. Neither are the native languages the matrix
# marks Supported (C, C++, Rust, Nim and the rest): `ct record` records them
# from a compiled program through ct-native-replay, and this lane has no case
# for them, so strict mode here does not cover them.
# ---------------------------------------------------------------------------

declare -A SUPPORTED_ON_PLATFORM=(
	[linux]="javascript python ruby"
	[macos]=""
	[windows]=""
)

for platform in "${!SUPPORTED_ON_PLATFORM[@]}"; do
	for lang in ${SUPPORTED_ON_PLATFORM[$platform]}; do
		if [[ -z ${LANG_TESTS[$lang]:-} ]]; then
			echo "error: SUPPORTED_ON_PLATFORM[$platform] lists '$lang', which has no LANG_TESTS entry"
			exit 1
		fi
	done
done

# The host platform and the languages strict mode requires on it. A host the
# table has no column for fails a strict run rather than having its Supported
# set guessed.
HOST_PLATFORM=""
REQUIRED_LANGS=()
if [[ $STRICT -eq 1 ]]; then
	HOST_KERNEL="$(uname -s)"
	case "$HOST_KERNEL" in
	Linux) HOST_PLATFORM=linux ;;
	Darwin) HOST_PLATFORM=macos ;;
	MINGW* | MSYS* | CYGWIN* | Windows_NT) HOST_PLATFORM=windows ;;
	esac
	if [[ -z $HOST_PLATFORM || -z ${SUPPORTED_ON_PLATFORM[$HOST_PLATFORM]+set} ]]; then
		echo "error: strict mode cannot tell which languages are Supported on this host (uname -s: $HOST_KERNEL)"
		echo "  Platforms it knows: ${!SUPPORTED_ON_PLATFORM[*]}"
		exit 1
	fi
	read -r -a REQUIRED_LANGS <<<"${SUPPORTED_ON_PLATFORM[$HOST_PLATFORM]}"
fi

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

echo "CLI record smoke tests"
echo "  ct binary: $CT_BIN"
echo "  trace dir: $TRACE_BASE"
if [[ $STRICT -eq 1 ]]; then
	echo "  mode: strict — every language of this lane Supported on $HOST_PLATFORM must be recorded: ${REQUIRED_LANGS[*]:-(none)}"
else
	echo "  mode: default — a language whose recorder, toolchain or test program is absent is skipped"
fi
echo ""

# With no languages named, run every language the lane defines.
if [[ ${#SELECTED[@]} -eq 0 ]]; then
	SELECTED=("${!LANG_TESTS[@]}")
fi

# Strict mode records every Supported language. A list that leaves one out
# would make a release run pass without recording it, so it is refused here,
# before anything is recorded, naming what it leaves out.
if [[ $STRICT -eq 1 ]]; then
	omitted=()
	for lang in ${REQUIRED_LANGS[@]+"${REQUIRED_LANGS[@]}"}; do
		listed=0
		for selected in "${SELECTED[@]}"; do
			[[ $selected == "$lang" ]] && listed=1
		done
		[[ $listed -eq 1 ]] || omitted+=("$lang")
	done
	if [[ ${#omitted[@]} -gt 0 ]]; then
		echo "error: strict mode records every language Supported on $HOST_PLATFORM (${REQUIRED_LANGS[*]})."
		echo "  The language list leaves out: ${omitted[*]}"
		exit 1
	fi
fi

for lang in "${SELECTED[@]}"; do
	program="${LANG_TESTS[$lang]:-}"
	if [[ -z $program ]]; then
		# A language named on the command line that has no definition is a
		# caller error (a typo, or a language removed from LANG_TESTS), not
		# something to skip: skipping it is how `cli-record-smoke.sh ruby`
		# misspelled as `rubby` reports success having recorded nothing.
		# Only the no-argument form enumerates LANG_TESTS itself, and every
		# key it yields is defined by construction, so this can only be hit
		# by an explicit argument.
		echo "error: unknown language '$lang' — no test definition"
		echo "  Known languages: ${!LANG_TESTS[*]}"
		exit 1
	fi

	# Check if the recorder is available on PATH before attempting. An absent
	# one goes through missing_prerequisite: a skip, or in strict mode a
	# failure for a Supported language. Python has no probe here, so an absent
	# Python recorder fails `ct record` itself, which is a FAIL in either mode.
	case "$lang" in
	ruby) command -v codetracer-ruby-recorder &>/dev/null || {
		missing_prerequisite "$lang" "recorder not on PATH"
		continue
	} ;;
	bash) command -v codetracer-bash-recorder &>/dev/null || {
		missing_prerequisite "$lang" "recorder not on PATH"
		continue
	} ;;
	javascript) command -v codetracer-js-recorder &>/dev/null || {
		missing_prerequisite "$lang" "recorder not on PATH"
		continue
	} ;;
	noir) command -v nargo &>/dev/null || {
		missing_prerequisite "$lang" "nargo not on PATH"
		continue
	} ;;
	php)
		# The PHP recorder is a Zend extension, not an executable: both the
		# php binary and the built codetracer.so have to be present.
		command -v php &>/dev/null || {
			missing_prerequisite "$lang" "php not on PATH"
			continue
		}
		[[ -f ${CODETRACER_PHP_RECORDER_EXTENSION:-} ]] || {
			missing_prerequisite "$lang" "CODETRACER_PHP_RECORDER_EXTENSION not set/built"
			continue
		}
		;;
	elixir)
		command -v elixir &>/dev/null || {
			missing_prerequisite "$lang" "elixir not on PATH"
			continue
		}
		[[ -x ${CODETRACER_BEAM_RECORDER_BIN:-} ]] || {
			missing_prerequisite "$lang" "CODETRACER_BEAM_RECORDER_BIN not set/built"
			continue
		}
		;;
	esac

	smoke_test "$lang" "$program"
done

echo ""
echo "Results: $PASSED passed, $FAILED failed, $SKIPPED skipped"

if [[ $FAILED -gt 0 ]]; then
	echo ""
	echo "Failures:"
	printf '  - %s\n' "${FAILURES[@]}"
fi

# Strict mode's own check, made on what was recorded rather than on what was
# reported: whichever way a Supported language went through the loop above, it
# fails the run unless it was recorded end to end. The per-language FAIL lines
# say why; this says which, in one line.
if [[ $STRICT -eq 1 ]]; then
	not_recorded=()
	for lang in ${REQUIRED_LANGS[@]+"${REQUIRED_LANGS[@]}"}; do
		[[ -n ${RECORDED[$lang]:-} ]] || not_recorded+=("$lang")
	done
	if [[ ${#not_recorded[@]} -gt 0 ]]; then
		echo ""
		echo "error: strict mode: Supported on $HOST_PLATFORM but not recorded end to end: ${not_recorded[*]}"
		echo "  Release CI has to record every language it calls Supported. Without"
		echo "  --strict, a language whose recorder is absent is skipped instead."
		exit 1
	fi
fi

if [[ $FAILED -gt 0 ]]; then
	exit 1
fi

# Zero-test guard: an all-skipped run is how a broken dispatch hides. Without
# this, every language skipping its prerequisite check leaves
# "0 passed, 0 failed" and exit 0 — a gate reporting success having recorded
# nothing. Mirrors the guard in
# src/tests/cli/record_dispatch_e2e_test.nim:188-195.
if [[ $PASSED -eq 0 ]]; then
	echo ""
	echo "error: no language was recorded end-to-end ($SKIPPED skipped)."
	echo "  A run in which every language skips is not a passing smoke test."
	echo "  The Ruby and JavaScript recorders are expected to be built in the"
	echo "  CodeTracer dev shell — see scripts/detect-siblings.sh and"
	echo "  codetracer-specs/Testing/Cross-Repo-CI-Integration.md."
	exit 1
fi
