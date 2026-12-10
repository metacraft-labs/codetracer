#!/usr/bin/env bash
#
# detect-siblings-explicit-overrides-test.sh -- contract suite: a test-program
# or recorder location the caller already set survives
# scripts/detect-siblings.sh.
#
# WHAT IS BEING PINNED
# --------------------
# Three variables tell the test suites where to find what they record, when it
# is not in the sibling checkout beside this one:
#
#   CODETRACER_NATIVE_TEST_PROGRAMS_PATH   the native test programs
#   CODETRACER_PYTHON_RECORDER_PATH        the Python recorder
#   CODETRACER_RUBY_RECORDER_PATH          the Ruby recorder
#
# A CI workflow or a developer sets one to point the suites somewhere else, and
# when it is set it wins over whatever sibling the detector finds. The detector
# used to export CODETRACER_NATIVE_TEST_PROGRAMS_PATH unconditionally whenever a
# codetracer-native-test-programs sibling existed, so this printed the sibling
# path instead of /tmp/x:
#
#   CODETRACER_NATIVE_TEST_PROGRAMS_PATH=/tmp/x \
#     bash -c 'source scripts/detect-siblings.sh; echo "$CODETRACER_NATIVE_TEST_PROGRAMS_PATH"'
#
# The detector does not assign the two recorder variables at all today; they
# are pinned here so that a block that starts to cannot do it unconditionally.
#
# Every override case has a partner without the override, in the same fixture,
# because a detector that only ever keeps the caller's value would pass a test
# that only checks the override, while never finding the sibling. The Python
# and Ruby cases also check that their sibling blocks really ran, so a fixture
# that no longer matches the detector's layout cannot pass by doing nothing.
#
# The values are read from the environment of a process started by the shell
# that sourced the detector, which is what a test harness launched from the dev
# shell sees: a value that is kept but not exported does not count.
#
# The detector's summary on stderr must name an explicit value as such, and
# must report a value equal to the sibling path exactly like the sibling: the
# dev shell and several `just` recipes source the detector again in a shell
# where an earlier run already exported the sibling path.
#
# Fixtures are built under mktemp with the real directory layout and sourced in
# a subshell. Pure bash; no nix, no recorder, nothing compiled.
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
DETECT="$REPO_ROOT/scripts/detect-siblings.sh"

assertions=0
failures=0

ok() {
	assertions=$((assertions + 1))
	printf '  ok   %s\n' "$1"
}

fail() {
	assertions=$((assertions + 1))
	failures=$((failures + 1))
	printf '  FAIL %s\n' "$1"
	if [ "$#" -gt 1 ]; then
		shift
		printf '         %s\n' "$@"
	fi
}

if [ ! -f "$DETECT" ]; then
	printf 'FAIL: %s is missing\n' "$DETECT"
	exit 1
fi

tmp_root="$(mktemp -d)"
cleanup() { rm -rf "$tmp_root"; }
trap cleanup EXIT

# Two workspaces, each <ws>/codetracer plus sibling checkouts in the layout the
# detector looks for. `ws` has all three siblings; `ws_without_native` lacks
# codetracer-native-test-programs but is still recognised as a workspace (the
# detector needs at least one known sibling beside the checkout).
make_workspace() {
	mkdir -p "$1/codetracer" \
		"$1/codetracer-python-recorder/codetracer-python-recorder" \
		"$1/codetracer-ruby-recorder/gems/codetracer-ruby-recorder"
}
ws="$tmp_root/ws"
make_workspace "$ws"
mkdir -p "$ws/codetracer-native-test-programs"
ws_without_native="$tmp_root/ws-without-native"
make_workspace "$ws_without_native"

native_sibling="$ws/codetracer-native-test-programs"

# Explicit values: none of them exists, on purpose. The detector keeps what it
# is given; it is not the place that validates an override.
native_override="$tmp_root/elsewhere/native-test-programs"
python_override="$tmp_root/elsewhere/codetracer-python-recorder"
ruby_override="$tmp_root/elsewhere/codetracer-ruby-recorder"

# Every variable this suite reads is removed from the outer environment first:
# the dev shell itself may already export some of them.
clean_env=(env
	-u CODETRACER_NATIVE_TEST_PROGRAMS_PATH
	-u CODETRACER_PYTHON_RECORDER_PATH
	-u CODETRACER_RUBY_RECORDER_PATH
	-u CODETRACER_PYTHON_RECORDER_SRC
	-u RUBY_RECORDER_ROOT
	-u CODETRACER_REPO_ROOT_PATH
	-u DETECT_SIBLINGS_QUIET)

# After each run: the environment a process started after the detector sees,
# one NAME=value per line, and what the detector printed on stderr.
detected_env=""
detected_report=""
report_file="$tmp_root/detect.stderr"

# source_detector WORKSPACE UNEXPORTED_NATIVE_VALUE [NAME=value ...]
#   Sources the detector for WORKSPACE/codetracer in a clean shell, with each
#   NAME=value EXPORTED beforehand and, when UNEXPORTED_NATIVE_VALUE is not
#   empty, CODETRACER_NATIVE_TEST_PROGRAMS_PATH set to it as a plain shell
#   variable that is not exported.
source_detector() {
	local workspace="$1" unexported_native="$2"
	shift 2
	# shellcheck disable=SC2016  # $1..$4 belong to the INNER shell.
	detected_env="$("${clean_env[@]}" "$@" bash -c '
		if [ -n "$4" ]; then
			CODETRACER_NATIVE_TEST_PROGRAMS_PATH="$4"
		fi
		source "$1" "$2/codetracer" >/dev/null 2>"$3"
		exec env
	' _ "$DETECT" "$workspace" "$report_file" "$unexported_native")"
	detected_report="$(cat "$report_file")"
}

# run_detect WORKSPACE [NAME=value ...]: the given variables exported.
run_detect() {
	local workspace="$1"
	shift
	source_detector "$workspace" "" "$@"
}

# run_detect_unexported WORKSPACE VALUE: CODETRACER_NATIVE_TEST_PROGRAMS_PATH
# set to VALUE but not exported.
run_detect_unexported() {
	source_detector "$1" "$2"
}

# native_report_line: the summary line about the native test programs.
native_report_line() {
	grep -F 'codetracer-native-test-programs' <<<"$detected_report" || true
}

# value_of NAME: NAME's value in the captured environment, or "<unset>".
value_of() {
	if grep -q "^$1=" <<<"$detected_env"; then
		sed -n "s/^$1=//p" <<<"$detected_env"
	else
		printf '<unset>'
	fi
}

# expect NAME WANT DESCRIPTION
expect() {
	local got
	got="$(value_of "$1")"
	if [ "$got" = "$2" ]; then
		ok "$3"
	else
		fail "$3" "$1='$got'" "expected '$2'"
	fi
}

printf 'explicit locations survive detect-siblings.sh\n'

run_detect "$ws"
expect CODETRACER_NATIVE_TEST_PROGRAMS_PATH "$native_sibling" \
	"with nothing set, CODETRACER_NATIVE_TEST_PROGRAMS_PATH names the sibling checkout"
sibling_report_line="$(native_report_line)"
if [ -n "$sibling_report_line" ]; then
	ok "the summary reports the detected native test programs sibling"
else
	fail "the summary reports the detected native test programs sibling" \
		"stderr was:" "$detected_report"
fi

run_detect "$ws" CODETRACER_NATIVE_TEST_PROGRAMS_PATH="$native_override"
expect CODETRACER_NATIVE_TEST_PROGRAMS_PATH "$native_override" \
	"an explicit CODETRACER_NATIVE_TEST_PROGRAMS_PATH wins over the sibling checkout"
case "$(native_report_line)" in
*"$native_override"*) ok "the summary names the explicit value in effect" ;;
*) fail "the summary names the explicit value in effect" \
	"native test programs line: '$(native_report_line)'" ;;
esac

run_detect "$ws" CODETRACER_NATIVE_TEST_PROGRAMS_PATH=
expect CODETRACER_NATIVE_TEST_PROGRAMS_PATH "$native_sibling" \
	"an empty CODETRACER_NATIVE_TEST_PROGRAMS_PATH counts as unset"

run_detect "$ws" CODETRACER_NATIVE_TEST_PROGRAMS_PATH="$native_sibling"
expect CODETRACER_NATIVE_TEST_PROGRAMS_PATH "$native_sibling" \
	"a CODETRACER_NATIVE_TEST_PROGRAMS_PATH already naming the sibling is kept"
if [ "$(native_report_line)" = "$sibling_report_line" ]; then
	ok "a value equal to the sibling path is reported as the detected sibling"
else
	fail "a value equal to the sibling path is reported as the detected sibling" \
		"native test programs line: '$(native_report_line)'" \
		"expected '$sibling_report_line'"
fi

run_detect_unexported "$ws" "$native_override"
expect CODETRACER_NATIVE_TEST_PROGRAMS_PATH "$native_override" \
	"an unexported CODETRACER_NATIVE_TEST_PROGRAMS_PATH is kept and exported"

run_detect "$ws_without_native"
expect CODETRACER_NATIVE_TEST_PROGRAMS_PATH "<unset>" \
	"without the sibling and without a value, CODETRACER_NATIVE_TEST_PROGRAMS_PATH stays unset"

run_detect "$ws_without_native" CODETRACER_NATIVE_TEST_PROGRAMS_PATH="$native_override"
expect CODETRACER_NATIVE_TEST_PROGRAMS_PATH "$native_override" \
	"without the sibling, an explicit CODETRACER_NATIVE_TEST_PROGRAMS_PATH is kept"

run_detect "$ws"
expect CODETRACER_PYTHON_RECORDER_SRC "$ws/codetracer-python-recorder/codetracer-python-recorder" \
	"the fixture's Python recorder sibling is detected"
expect RUBY_RECORDER_ROOT "$ws/codetracer-ruby-recorder" \
	"the fixture's Ruby recorder sibling is detected"

run_detect "$ws" \
	CODETRACER_PYTHON_RECORDER_PATH="$python_override" \
	CODETRACER_RUBY_RECORDER_PATH="$ruby_override"
expect CODETRACER_PYTHON_RECORDER_SRC "$ws/codetracer-python-recorder/codetracer-python-recorder" \
	"with the recorder variables set, the Python recorder sibling is still detected"
expect CODETRACER_PYTHON_RECORDER_PATH "$python_override" \
	"an explicit CODETRACER_PYTHON_RECORDER_PATH survives a detected Python recorder sibling"
expect RUBY_RECORDER_ROOT "$ws/codetracer-ruby-recorder" \
	"with the recorder variables set, the Ruby recorder sibling is still detected"
expect CODETRACER_RUBY_RECORDER_PATH "$ruby_override" \
	"an explicit CODETRACER_RUBY_RECORDER_PATH survives a detected Ruby recorder sibling"

printf '\n%d of %d assertions failed\n' "$failures" "$assertions"
[ "$failures" -eq 0 ]
