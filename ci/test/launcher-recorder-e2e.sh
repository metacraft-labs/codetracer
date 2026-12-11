#!/usr/bin/env bash
# =============================================================================
# Launcher <-> recorder end-to-end compatibility driver.
#
#   ci/test/launcher-recorder-e2e.sh <recorder-repo> <lang> [<sample-file>]
#
# WHAT THIS TESTS
#   The whole real runtime path of `ct record`, across three repositories, with
#   no component of it stubbed:
#
#       ct record sample.py
#         (1) codetracer-launcher   routes `.py` from the codetracer-desktop
#                                   capability file alone, then execv()s the
#                                   component's bin/codetracer
#           (2) codetracer-desktop  (this repo's core `ct`) detects the
#                                   language and dispatches the recorder
#                                   (src/ct/trace/recorder_dispatch.nim)
#             (3) codetracer-<lang>-recorder  runs the program, writes a CTFS
#                                   trace
#               (4) codetracer-trace-format-nim `ct-print` decodes it (oracle)
#
#   Hop (1) is the part nothing else covers: ci/test/ct-providers.sh already
#   drives the core `ct` directly, so it proves (2)+(3) but never exercises the
#   launcher's router.  This driver's entry point is ALWAYS the launcher
#   binary.
#
# DESIGN DOC
#   codetracer-specs/Testing/Launcher-Recorder-Compatibility-Tests.md
#     §5.2 recorder discovery, §5.3 the nine driver steps, §5.4 the trace
#     validation oracle, §5.5 no vacuous passes, §5.6 the per-recorder contract
#     fixture, §5.7 the mocking policy.
#   Milestone LRC-2 in
#   codetracer-specs/Testing/Launcher-Recorder-Compatibility-Tests.milestones.org
#
# THE NINE STEPS (design §5.3), and where each one is below
#   1. build the launcher                  -> step_build_launcher
#   2. resolve the built desktop core      -> step_resolve_core
#   3. build the recorder                  -> step_build_recorder
#   4. stage the codetracer-desktop bundle -> step_stage_component
#   5. export discovery environment        -> step_export_discovery
#   6. run the LAUNCHER: ct record <sample>-> scenario_record
#   7. assert exit 0 + non-empty trace +
#      the trace validates via `ct-print`  -> scenario_record
#   8. negative case: unhandled extension  -> scenario_negative_routing
#   9. zero-test guard                     -> the summary block at the bottom
#
# SCENARIOS AND ASSERTIONS
#   Every scenario, every expected function, every expected stdout line and
#   every expected exit code is READ FROM the recorder repo's own contract
#   fixture, `<recorder-repo>/cross-repo/launcher-compat.yml` (design §5.6).
#   Nothing about a particular recorder is hardcoded here, so the same driver
#   serves every edge.
#
#   The flip side of that is that an OMITTED fixture key would silently switch
#   an assertion off, so `validate_fixture` below rejects an incomplete fixture
#   before anything is built — including a `record` scenario that does not
#   assert ${CODETRACER_COMPONENT_DIR}, which is this gate's only proof of hop
#   1.  The four scenario kinds are:
#
#     record            Route `<command> <sample>.<ext>` through the launcher,
#                       require exit 0, require the declared trace artifact,
#                       decode it with `ct-print` and assert on the DECODED
#                       shape: at least `min-events` events, no zero-count
#                       stream, every declared function present, and every
#                       declared stdout substring present in the recorded
#                       program's captured output.  Each declared recorder flag
#                       is then checked by its observable effect — see
#                       check_recorder_flag() for why not by argv scraping.
#     negative-routing  Route an extension the desktop component does not
#                       declare.  The launcher must exit non-zero and say so;
#                       a silent success here would mean the router matched
#                       something it should not have (design §5.3 step 8).  The
#                       driver also asserts the scenario's declared extension is
#                       well-formed and really is absent from the shipped
#                       capability file, so the negative case cannot quietly
#                       stop being negative.
#     launcher-version  `ct --version` answered by the launcher itself, in the
#                       shape Recorder-CLI-Conventions.md §7 and the packaging
#                       smoke workflows expect.
#     isolation         Re-run the happy-path command with an EMPTY components
#                       root.  It must fail.  This is the driver's own control
#                       against the worst vacuous pass available to it -- some
#                       other `ct` on PATH producing the trace -- because it
#                       proves the recording depended on the bundle we staged.
#
# WHY THE RECORDED PROGRAM PRINTS CODETRACER_COMPONENT_DIR
#   `CODETRACER_COMPONENT_DIR` is exported by the launcher immediately before
#   it execv()s the component (codetracer-launcher/src/launcher.nim), and by
#   nothing else on this path.  The sample program prints it, so finding it in
#   the DECODED trace is positive evidence that this recording travelled
#   launcher -> core -> recorder.  Asserting only "a trace appeared" could not
#   distinguish that from the core having been run directly.
#
# THE RECORDER IS ONLY HALF A TOOLCHAIN
#   `recorder_dispatch.nim` describes each language's recording toolchain as up
#   to two artifacts: the recorder, and the language RUNTIME `ct` spawns.  The
#   python and js recorders are self-contained executables; ruby runs
#   `ruby <recorder-script> …` and the BEAM edges run
#   `codetracer-beam-recorder … -- elixir <program>`.  A fixture declares the
#   runtimes its edge needs in `discovery.runtime`, and the driver takes each
#   one from the RECORDER REPO'S OWN pinned dev shell -- see resolve_runtimes()
#   for why that is the correct source and not merely a convenient one.
#
# MOCKING POLICY
#   (metacraft-dev-guidelines/policies/documentation-conventions.md,
#    "Mocking Policy in Integration Tests"; design §5.7)
#   Nothing behavioural is mocked.  Real launcher binary, real desktop core,
#   real recorder, real CTFS trace, real `ct-print` decode.  The ONE synthesised
#   artifact is the staged component TREE under `CODETRACER_COMPONENTS_ROOT` --
#   a `<name>@<version>/{bin,capabilities}` directory produced by
#   `scripts/build-desktop-component.sh` (LRC-0) from the real core binary and
#   the real, byte-for-byte `resources/codetracer-desktop-capabilities`.  That
#   tree is test SCAFFOLDING standing in for an installed component layout, not
#   a mock of any component's behaviour: every byte the launcher reads out of it
#   is a byte the product ships.  A hand-written capability file would defeat
#   the whole test, and this driver never writes one.
#
# NO SKIPS (design §5.5)
#   Every prerequisite is a hard failure with a remedy, never a skip: a missing
#   recorder sibling, a missing launcher checkout, an unbuilt core, a missing
#   `ct-print`, a missing or unparseable contract fixture.  The only escape
#   hatch is `<PREFIX>_ALLOW_MISSING=1` (below), which exists for local
#   iteration and must never be set in a required gate.
#
# Usage:
#   just test-launcher-recorder-e2e
#   bash ci/test/launcher-recorder-e2e.sh codetracer-python-recorder python
#   bash ci/test/launcher-recorder-e2e.sh codetracer-python-recorder python \
#        cross-repo/samples/launcher_compat_sample.py
#
# Environment:
#   LAUNCHER_RECORDER_E2E_ALLOW_MISSING=1
#       Treat a missing/failed recorder BUILD as a warning instead of a hard
#       error, and downgrade the "recorder sibling not checked out" error.  The
#       contract fixture itself is still required either way -- without it there
#       are no scenarios and the run would be vacuous by construction.
#       LOCAL ITERATION ONLY -- never in a required CI gate (design §5.5).
#   LAUNCHER_RECORDER_E2E_SKIP_BUILDS=1
#       Do not rebuild the launcher or the recorder; use what is already built.
#       The artifacts must still exist, or the run fails.
#   LAUNCHER_RECORDER_E2E_KEEP=1
#       Keep the temporary work directory and print its path.
#   CODETRACER_LAUNCHER_PATH   codetracer-launcher checkout (default: sibling)
#   CODETRACER_LAUNCHER_BIN    prebuilt launcher binary (skips step 1's build)
#   CODETRACER_CORE_BIN        built desktop core (default: probes build dirs)
#   CODETRACER_E2E_CT_PATH     same, shared with the other ci/test scripts
#   CODETRACER_CT_PRINT        `ct-print` binary from codetracer-trace-format-nim
#                              (default: ../codetracer-trace-format-nim/ct-print)
# =============================================================================

set -uo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WS_ROOT="$(cd "$ROOT_DIR/.." && pwd)"
PRODUCER="$ROOT_DIR/scripts/build-desktop-component.sh"
BUILD_SIBLINGS="$ROOT_DIR/scripts/build-siblings.sh"
DETECT_SIBLINGS="$ROOT_DIR/scripts/detect-siblings.sh"
FIXTURE_SCHEMA="launcher-compat/v1"

# Decoded-trace predicates.  They live in ci/lib because they are pure
# functions of a `ct-print` document and are therefore testable on a host that
# cannot run this gate -- see ci/test/launcher-recorder-decode-test.sh, which
# drives exactly these functions against codetracer-trace-format-nim's real
# `ct-print --full` goldens.  Sourced rather than duplicated so the tested code
# and the shipped code are the same bytes.
# shellcheck source=../lib/launcher-recorder-decode.sh
# shellcheck disable=SC1091  # resolved at run time from $ROOT_DIR
source "$ROOT_DIR/ci/lib/launcher-recorder-decode.sh"

# What a failed sibling build prints: the summary rows and the TAIL of each
# failed repo's own build log, which is otherwise a file on the runner that
# nobody can open.  Tested by ci/test/sibling-build-failure-test.sh.
# shellcheck source=../lib/sibling-build-failure.sh
# shellcheck disable=SC1091  # resolved at run time from $ROOT_DIR
source "$ROOT_DIR/ci/lib/sibling-build-failure.sh"

PASSED=0
FAILED=0
SCENARIOS=0
EXECUTED_IDS=""
FAILURES=""

# ---------------------------------------------------------------------------
# Assertion helpers (same shape as ci/test/desktop-component-bundle.sh).
# ---------------------------------------------------------------------------
ok() {
	PASSED=$((PASSED + 1))
	echo "  ok   $1"
}

bad() {
	FAILED=$((FAILED + 1))
	FAILURES="$FAILURES"$'\n'"  - $1"
	echo "  FAIL $1"
}

assert_true() {
	local desc="$1"
	shift
	if "$@"; then ok "$desc"; else bad "$desc"; fi
}

assert_eq() {
	local desc="$1" expected="$2" actual="$3"
	if [[ $expected == "$actual" ]]; then
		ok "$desc"
	else
		bad "$desc (expected '$expected', got '$actual')"
	fi
}

assert_contains() {
	# assert_contains <description> <needle> <file>
	local desc="$1" needle="$2" file="$3"
	if grep -qF -- "$needle" "$file"; then
		ok "$desc"
	else
		bad "$desc (substring not found: '$needle')"
	fi
}

die() {
	echo "error: $*" >&2
	exit 1
}

note() { echo "  ..   $*"; }

# ---------------------------------------------------------------------------
# Minimal YAML reader.
#
# `flatten_fixture` rewrites the strict YAML subset documented in
# launcher-compat.yml into `dotted.path=value` / `dotted.path[]=value` lines,
# which the rest of the script queries with grep.  awk keeps this dependency
# free: NixOS CI runners have no python3 on PATH (see
# codetracer-specs/Testing/Cross-Repo-CI-Integration.md, "NixOS Runner
# Gotchas"), and a YAML library would be a new toolchain requirement on every
# participating repo.
#
# Input outside the subset is a PARSE-ERROR and exit 3, never a partial
# result: a tab, an unrecognised line, and a `- ` sequence item in the column
# of the key just before it.  That last one is legal YAML when the key opens
# the sequence (`runtime:` then `- ruby` at the same indent), but the reader
# below closes a key's block on any line at the key's indent, so it took the
# item for the key's sibling and filed it under the key's PARENT:
# `discovery[]=ruby` instead of `discovery.runtime[]=ruby`.  The runtime list,
# which is optional, then went missing with exit 0 and nothing downstream
# could notice.  `keyind` is the column of the last key read: the line's own
# indent for `key:`, two more for the `key` of `- key:`.
# ---------------------------------------------------------------------------
flatten_fixture() {
	awk '
		function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t\r]+$/, "", s); return s }
		function unq(s) {
			if (s ~ /^".*"$/) return substr(s, 2, length(s) - 2)
			if (s ~ /^'"'"'.*'"'"'$/) return substr(s, 2, length(s) - 2)
			return s
		}
		BEGIN { depth = 0; indents[0] = -1; paths[0] = ""; keyind = -1 }
		{
			line = $0
			sub(/\r$/, "", line)
			if (line ~ /^[ \t]*$/) next
			if (line ~ /^[ \t]*#/) next
			if (line ~ /\t/) { print "PARSE-ERROR: tab in line " NR > "/dev/stderr"; exit 3 }
			match(line, /^ */); ind = RLENGTH
			rest = substr(line, ind + 1)
			while (depth > 0 && indents[depth] >= ind) depth--
			parent = paths[depth]

			if (rest ~ /^- /) {
				if (ind == keyind) {
					print "PARSE-ERROR: sequence item at the same indent as the key before it in line " NR ": " line > "/dev/stderr"
					exit 3
				}
				item = trim(substr(rest, 3))
				if (item ~ /^[A-Za-z0-9_.-]+:( |$)/) {
					keyind = ind + 2
					key = item; sub(/:.*$/, "", key)
					val = item; sub(/^[A-Za-z0-9_.-]+:[ ]?/, "", val); val = trim(val)
					idx = counter[parent]++
					np = (parent == "" ? idx : parent "." idx)
					depth++; indents[depth] = ind; paths[depth] = np
					if (val != "") printf "%s.%s=%s\n", np, key, unq(val)
					else { depth++; indents[depth] = ind + 2; paths[depth] = np "." key }
				} else {
					printf "%s[]=%s\n", parent, unq(item)
				}
				next
			}

			if (rest ~ /^[A-Za-z0-9_.-]+:/) {
				keyind = ind
				key = rest; sub(/:.*$/, "", key)
				val = rest; sub(/^[A-Za-z0-9_.-]+:[ ]?/, "", val); val = trim(val)
				np = (parent == "" ? key : parent "." key)
				if (val != "") printf "%s=%s\n", np, unq(val)
				else { depth++; indents[depth] = ind; paths[depth] = np }
				next
			}

			print "PARSE-ERROR: unrecognised line " NR ": " line > "/dev/stderr"
			exit 3
		}
	' "$1"
}

# Escape a dotted query key for use as a grep BRE anchor.
fx_key_re() { printf '%s' "$1" | sed 's/[][\.^$*+?(){}|]/\\&/g'; }

fx_get() {
	# fx_get <dotted.key> -> the scalar, or "" when absent
	grep -m1 "^$(fx_key_re "$1")=" "$FLAT" 2>/dev/null | sed "s/^[^=]*=//"
}

fx_list() {
	# fx_list <dotted.key> -> one item per line
	grep "^$(fx_key_re "$1")\[\]=" "$FLAT" 2>/dev/null | sed "s/^[^=]*\[\]=//"
}

fx_require() {
	local value
	value="$(fx_get "$1")"
	[[ -n $value ]] || die "contract fixture $FIXTURE has no '$1'
  Every field the driver reads is documented in that file's header.
  A fixture the driver cannot read is a hard failure, never a skip."
	printf '%s' "$value"
}

fx_scenario_indices() {
	grep -o '^scenarios\.[0-9]\+\.id=' "$FLAT" 2>/dev/null |
		sed 's/^scenarios\.//; s/\.id=$//'
}

# ---------------------------------------------------------------------------
# Fixture completeness (design §5.5 "no vacuous passes", §5.6).
#
# Every expectation this driver asserts is READ FROM the fixture, which means a
# fixture that simply omits a key silently switches that assertion off: the run
# still reports PASS, having checked less.  That is the vacuous pass §5.5
# forbids, and it is invisible in the output.  LRC-4 adds four more fixtures on
# this schema, so the guard belongs here rather than in review.
#
# A `record` scenario must therefore declare, at minimum:
#   * a trace glob, and a NUMERIC event floor (a trace can exist, decode
#     cleanly, and describe nothing);
#   * at least one expected function;
#   * at least one expected recorded stdout line, and among them one naming
#     ${CODETRACER_COMPONENT_DIR} -- the only assertion that distinguishes
#     "the LAUNCHER recorded this" from "something recorded this", because the
#     launcher is the only process on this path that exports that variable and
#     the driver expands it to a bundle it staged in a fresh temporary
#     directory.  Without it the gate degrades to what ci/test/ct-providers.sh
#     already covers;
#   * at least one `recorder-flag`, which §5.6 requires the fixture to declare;
#   * `recorder.default-out-dir`, which the `--out-dir` check needs in order to
#     prove the recorder did NOT fall back to its own default location.
# ---------------------------------------------------------------------------
fixture_error() {
	die "contract fixture $FIXTURE: $1
  The driver reads every expectation from this file, so an omitted key would
  silently turn an assertion off and let the gate report PASS having checked
  less (design §5.5).  Declare it rather than relying on the driver."
}

validate_fixture() {
	local idx s id kind floor shape kinds=""

	# `recorder.version-prefix` was OPTIONAL, which made it the one expectation
	# a fixture could switch off by saying nothing: `fx_get` returns empty and
	# the `--version` banner check (Recorder-CLI-Conventions.md §7) simply does
	# not run, with no trace of that in the output.  A recorder that genuinely
	# does not implement `--version` has to SAY SO instead -- and the
	# explanation becomes reviewable text in its own contract rather than an
	# absence nobody can see.  Nothing is weakened: an absent key never
	# asserted anything.
	[[ -n $(fx_get recorder.version-prefix) || -n $(fx_get recorder.version-prefix-absent) ]] ||
		fixture_error "'recorder.version-prefix' is not declared, and neither is 'recorder.version-prefix-absent'.
  The driver checks the recorder's --version banner against that prefix
  (Recorder-CLI-Conventions.md §7).  Omitting the key would silently turn that
  check off.  Declare the prefix, or -- if this recorder really does not
  implement --version -- declare 'recorder.version-prefix-absent' with the
  reason, so the gap is a statement in the contract instead of a silence."
	for idx in "${SCENARIO_IDX[@]}"; do
		s="scenarios.$idx"
		id="$(fx_get "$s.id")"
		kind="$(fx_get "$s.kind")"
		[[ -n $id ]] || fixture_error "scenario $idx declares no 'id'"
		[[ -n $kind ]] || fixture_error "scenario '$id' declares no 'kind'"
		kinds="$kinds $kind"

		# Non-`record` kinds owe their own completeness check.  Without it a
		# scenario passes on its exit code ALONE: `negative-routing` and
		# `isolation` on `rc != 0` (so a core crash, a missing shared library or
		# a segfault would masquerade as the routing refusal they claim to
		# prove), and `launcher-version` on `exit 0` with EMPTY output.  The
		# `record` block below is guarded the same way; this keeps design
		# section 5.5's "an incomplete fixture is rejected before anything is
		# built" true for all four kinds, not just `record`.
		case $kind in
		negative-routing | isolation)
			[[ -n $(fx_list "$s.expect.stderr-contains") ]] ||
				fixture_error "$kind scenario '$id' declares no 'expect.stderr-contains'.
  It would then pass on a non-zero exit ALONE -- a core crash, a missing shared
  library or a segfault all satisfy that, and none of them is the routing
  refusal this scenario exists to prove.  Name the message the launcher/core
  prints when it refuses to route."
			;;
		launcher-version)
			[[ -n $(fx_get "$s.expect.stdout-matches") ]] ||
				fixture_error "launcher-version scenario '$id' declares no 'expect.stdout-matches'.
  It would then pass on 'exit 0' with EMPTY --version output.  Give the regex
  the version line must match (Recorder-CLI-Conventions.md section 7)."
			;;
		esac

		[[ $kind == "record" ]] || continue

		[[ -n $(fx_get "$s.expect.trace-glob") ]] ||
			fixture_error "record scenario '$id' declares no 'expect.trace-glob'"
		floor="$(fx_get "$s.expect.min-events")"
		[[ $floor =~ ^[0-9]+$ ]] ||
			fixture_error "record scenario '$id' declares 'expect.min-events' as '$floor', which is not a plain integer.
  Note this YAML subset does NOT strip inline comments: 'min-events: 20 # floor'
  is the value '20 # floor'."
		[[ $floor -ge 1 ]] ||
			fixture_error "record scenario '$id' declares 'expect.min-events: $floor'.
  A floor of 0 accepts an empty recording -- the exact vacuous pass this gate
  exists to prevent.  The floor must be at least 1."
		# The decoded document's shape decides which named-content key is
		# required, and each shape REJECTS the other one rather than ignoring
		# it: `expect.function` on a native-mcr fixture is unsatisfiable (the
		# bundle has no function table), and a driver that merely skipped it
		# would let a fixture declare an assertion that never runs.
		shape="$(fx_get "$s.expect.trace-shape")"
		[[ -n $shape ]] || shape="v4"
		case $shape in
		v4)
			[[ -z $(fx_list "$s.expect.event-type") ]] ||
				fixture_error "record scenario '$id' declares 'expect.event-type' on a 'v4' trace shape.
  A v4 document's events carry a 'kind', not an 'event_type', so the assertion
  could never hold.  Declare 'expect.function' for this shape, or say
  'expect.trace-shape: native-mcr' if this recorder really writes an MCR bundle."
			[[ -n $(fx_list "$s.expect.function") ]] ||
				fixture_error "record scenario '$id' declares no 'expect.function' -- the decode would be unchecked"
			;;
		native-mcr)
			[[ -z $(fx_list "$s.expect.function") ]] ||
				fixture_error "record scenario '$id' declares 'expect.function' on a 'native-mcr' trace shape.
  A native MCR bundle has no function table -- 'functions' is empty by
  construction, because step/call/function structure for a native recording is
  reconstructed at REPLAY time from the event stream plus DWARF.  The
  assertion could only ever pass by accident, on the name turning up somewhere
  else in the document.  Declare 'expect.event-type' instead."
			[[ -n $(fx_list "$s.expect.event-type") ]] ||
				fixture_error "record scenario '$id' declares no 'expect.event-type' -- the decode would be unchecked.
  It is the native shape's counterpart to 'expect.function': the event kinds
  the recorder must have captured, matched inside the decoded events."
			;;
		*)
			fixture_error "record scenario '$id' declares 'expect.trace-shape: $shape'.
  The driver implements two decoded-document shapes: 'v4' (the default, every
  materialized-trace recorder) and 'native-mcr' (codetracer-native-recorder's
  MCR bundle).  See ci/lib/launcher-recorder-decode.sh."
			;;
		esac
		[[ -n $(fx_list "$s.expect.stdout-contains") ]] ||
			fixture_error "record scenario '$id' declares no 'expect.stdout-contains' -- the recorded program's output would be unchecked"
		# shellcheck disable=SC2016
		# Single quotes are the point: the fixture stores the placeholder
		# `${CODETRACER_COMPONENT_DIR}` literally and the driver expands it
		# later, per scenario, to the bundle it staged.
		grep -qF '${CODETRACER_COMPONENT_DIR}' <<<"$(fx_list "$s.expect.stdout-contains")" ||
			fixture_error "record scenario '$id' has no 'expect.stdout-contains' entry naming \${CODETRACER_COMPONENT_DIR}.
  That entry is this gate's ONLY proof of hop 1: the launcher exports
  CODETRACER_COMPONENT_DIR immediately before execv()ing the component and
  nothing else on the path sets it, so finding the staged bundle's path inside
  the decoded trace is what separates 'recorded through the launcher' from
  'recorded somehow'.  Have the sample program print it."
		[[ -n $(fx_list "$s.recorder-flag") ]] ||
			fixture_error "record scenario '$id' declares no 'recorder-flag'.
  Design §5.6 requires the fixture to declare the expected recorder invocation
  flags; the driver checks each one by its observable effect."
		[[ -n $FX_DEFAULT_OUT_DIR ]] ||
			fixture_error "'recorder.default-out-dir' is required once a record scenario declares a recorder flag.
  The --out-dir check proves the flag was passed by showing the recorder did
  NOT write to its own default location, so it has to know that location."
	done

	# Every edge owes the same four scenarios: design §7's (a) happy path,
	# (b) `ct --version` shape and (c) negative routing, plus the `isolation`
	# control that proves the recording depended on the bundle we staged.  A
	# fixture could otherwise declare only the happy path and still satisfy the
	# "all declared scenarios ran" guard while dropping every hop-1 control.
	local want
	for want in record negative-routing launcher-version isolation; do
		[[ " $kinds " == *" $want "* ]] ||
			fixture_error "no scenario of kind '$want' is declared.
  Every edge needs all four (design §7 (a)/(b)/(c) plus the isolation control);
  a fixture that omits one drops a hop-1 check while still reporting PASS."
	done
}

# ---------------------------------------------------------------------------
# `nix build --print-out-paths` writes its result to a stream that command
# substitution does not always capture on this class of host, so route it
# through a file.  Same "materialise a nixpkgs tool on demand" idiom as
# scripts/detect-siblings.sh uses for lldb / pcre / glibc.
# ---------------------------------------------------------------------------
nix_out_path() {
	local attr="$1" out
	command -v nix >/dev/null 2>&1 || return 1
	out="$WORK_DIR/nix-out.txt"
	nix build --no-link --print-out-paths "$attr" >"$out" 2>/dev/null || return 1
	grep -m1 '^/nix/store/' "$out" 2>/dev/null || return 1
}

# ---------------------------------------------------------------------------
# Arguments.
# ---------------------------------------------------------------------------
if [[ $# -lt 2 || $# -gt 3 ]]; then
	sed -n '/^# Usage:/,/^# ===/p' "${BASH_SOURCE[0]}" | sed 's/^# \?//' >&2
	exit 2
fi
RECORDER_REPO="$1"
LANG_KEY="$2"
SAMPLE_OVERRIDE="${3:-}"

ALLOW_MISSING="${LAUNCHER_RECORDER_E2E_ALLOW_MISSING:-0}"
SKIP_BUILDS="${LAUNCHER_RECORDER_E2E_SKIP_BUILDS:-0}"

WORK_DIR="$(mktemp -d -t ct-launcher-recorder-e2e-XXXXXX)"
cleanup() {
	if [[ ${LAUNCHER_RECORDER_E2E_KEEP:-0} == "1" ]]; then
		echo "work dir kept at: $WORK_DIR"
	else
		rm -rf "$WORK_DIR"
	fi
}
trap cleanup EXIT

echo "launcher <-> recorder end-to-end test"
echo "  repo:     $ROOT_DIR"
echo "  recorder: $RECORDER_REPO  (lang: $LANG_KEY)"
echo "  work dir: $WORK_DIR"
echo

# ---------------------------------------------------------------------------
# Contract fixture (design §5.6).  Read FIRST, because it decides what the
# rest of the run does -- a driver that ignored it would be worthless.
# ---------------------------------------------------------------------------
RECORDER_DIR="$WS_ROOT/$RECORDER_REPO"
if [[ ! -d $RECORDER_DIR ]]; then
	echo "error: the recorder sibling '$RECORDER_REPO' is not checked out at $RECORDER_DIR" >&2
	echo "  Clone it next to this repo.  A missing recorder is a HARD FAILURE:" >&2
	echo "  the recording contract cannot be tested without the recorder, and a" >&2
	echo "  skipped edge is exactly the vacuous pass this gate exists to prevent." >&2
	if [[ $ALLOW_MISSING != "1" ]]; then
		echo "  (set LAUNCHER_RECORDER_E2E_ALLOW_MISSING=1 for LOCAL iteration only)" >&2
		exit 1
	fi
	echo "  continuing because LAUNCHER_RECORDER_E2E_ALLOW_MISSING=1" >&2
fi
RECORDER_DIR="$(cd "$RECORDER_DIR" && pwd)"

FIXTURE="$RECORDER_DIR/cross-repo/launcher-compat.yml"
[[ -f $FIXTURE ]] || die "contract fixture not found: $FIXTURE
  Every recorder that participates in this gate carries one (design §5.6).
  Without it the driver has no scenarios to run and would pass vacuously."

FLAT="$WORK_DIR/fixture.flat"
flatten_fixture "$FIXTURE" >"$FLAT" || die "could not parse $FIXTURE"
[[ -s $FLAT ]] || die "$FIXTURE parsed to nothing"

FX_SCHEMA="$(fx_get schema)"
[[ $FX_SCHEMA == "$FIXTURE_SCHEMA" ]] ||
	die "$FIXTURE declares schema '$FX_SCHEMA'; this driver implements '$FIXTURE_SCHEMA'"

FX_REPO="$(fx_require recorder.repo)"
FX_LANG="$(fx_require recorder.lang)"
FX_BINARY="$(fx_require recorder.binary)"
FX_VERSION_PREFIX="$(fx_get recorder.version-prefix)"
FX_DEFAULT_OUT_DIR="$(fx_get recorder.default-out-dir)"
FX_SIBLING_KEY="$(fx_require build.sibling-key)"
FX_ARTIFACT="$(fx_require build.artifact)"
FX_DISCOVERY="$(fx_require discovery.method)"

[[ $FX_REPO == "$RECORDER_REPO" ]] ||
	die "$FIXTURE declares recorder.repo '$FX_REPO' but the driver was asked for '$RECORDER_REPO'"
[[ $FX_LANG == "$LANG_KEY" ]] ||
	die "$FIXTURE declares recorder.lang '$FX_LANG' but the driver was asked for '$LANG_KEY'"

mapfile -t SCENARIO_IDX < <(fx_scenario_indices)
DECLARED_SCENARIOS=${#SCENARIO_IDX[@]}
[[ $DECLARED_SCENARIOS -gt 0 ]] ||
	die "$FIXTURE declares no scenarios -- there would be nothing to run (design §5.5)"
validate_fixture

echo "contract fixture: $FIXTURE"
echo "  schema:    $FX_SCHEMA"
echo "  binary:    $FX_BINARY"
echo "  scenarios: $DECLARED_SCENARIOS"
echo

# ---------------------------------------------------------------------------
# Step 1 -- build the launcher, with its OWN build.sh.
# ---------------------------------------------------------------------------
step_build_launcher() {
	LAUNCHER_REPO="${CODETRACER_LAUNCHER_PATH:-}"
	if [[ -z $LAUNCHER_REPO ]]; then
		for candidate in "$WS_ROOT/codetracer-launcher" "$WS_ROOT/../codetracer-launcher"; do
			if [[ -f "$candidate/build.sh" ]]; then
				LAUNCHER_REPO="$(cd "$candidate" && pwd)"
				break
			fi
		done
	fi
	[[ -n $LAUNCHER_REPO && -f "$LAUNCHER_REPO/build.sh" ]] ||
		die "the codetracer-launcher sibling checkout is missing (need build.sh).
  Clone it next to this repo, or set CODETRACER_LAUNCHER_PATH.
  Hop 1 of this test IS the launcher; without it there is nothing to test."

	if [[ -n ${CODETRACER_LAUNCHER_BIN:-} ]]; then
		LAUNCHER_BIN="$CODETRACER_LAUNCHER_BIN"
		note "using prebuilt launcher: $LAUNCHER_BIN"
	else
		LAUNCHER_BIN="$LAUNCHER_REPO/out/launcher"
		if [[ $SKIP_BUILDS == "1" ]]; then
			note "LAUNCHER_RECORDER_E2E_SKIP_BUILDS=1: not rebuilding the launcher"
		else
			# The launcher links a fully static musl binary.  Its build.sh probes
			# for musl-gcc, then a /nix/store musl wrapper, then zig; on a dev
			# shell that has none of them it silently falls back to `cc` and the
			# link fails on -ldl/-lc.  Materialise zig on demand -- the same
			# nix-build-a-tool idiom scripts/detect-siblings.sh uses for lldb and
			# pcre -- so the build.sh probe succeeds instead of half-failing.
			if ! command -v zig >/dev/null 2>&1 &&
				! command -v musl-gcc >/dev/null 2>&1 &&
				! command -v x86_64-linux-musl-gcc >/dev/null 2>&1; then
				local zig_out
				zig_out="$(nix_out_path nixpkgs#zig || true)"
				if [[ -n ${zig_out:-} && -x "$zig_out/bin/zig" ]]; then
					export PATH="$zig_out/bin:$PATH"
					note "materialised zig for the launcher's musl link: $zig_out"
				fi
			fi
			echo "step 1: building the launcher ($LAUNCHER_REPO/build.sh)"
			if ! (cd "$LAUNCHER_REPO" && ./build.sh) >"$WORK_DIR/launcher-build.log" 2>&1; then
				sed -n '1,60p' "$WORK_DIR/launcher-build.log" >&2
				die "codetracer-launcher/build.sh failed (log: $WORK_DIR/launcher-build.log).
  It needs a musl toolchain or zig on PATH; neither was found and could not be
  materialised from nixpkgs.  This is a hard failure: a launcher that did not
  build cannot be the entry point of the test."
			fi
			tail -n 3 "$WORK_DIR/launcher-build.log" | sed 's/^/  | /'
		fi
	fi

	[[ -x $LAUNCHER_BIN ]] ||
		die "no launcher binary at $LAUNCHER_BIN (build it with $LAUNCHER_REPO/build.sh)"
	LAUNCHER_BIN="$(cd "$(dirname "$LAUNCHER_BIN")" && pwd)/$(basename "$LAUNCHER_BIN")"
	echo "  launcher: $LAUNCHER_BIN"
}

# ---------------------------------------------------------------------------
# Step 2 -- resolve the built desktop core.
#
# DEVIATION FROM THE DESIGN, recorded deliberately.  Design §5.3 step 2 says
# "build the desktop core".  This driver RESOLVES an already-built core and
# fails loudly (with the build command) when there is none, instead of running
# `just build-once` itself.  Two reasons: a full core build takes tens of
# minutes and would make the gate's failure modes unreadable (a core build
# break would surface as a launcher/recorder incompatibility), and it is the
# same policy ci/test/desktop-component-bundle.sh already established for the
# LRC-0 bundle producer.  CI builds the core in a separate, visible step.
# ---------------------------------------------------------------------------
step_resolve_core() {
	CORE_BIN="${CODETRACER_CORE_BIN:-${CODETRACER_E2E_CT_PATH:-}}"
	if [[ -z $CORE_BIN ]]; then
		for candidate in \
			"${CODETRACER_BUILD_DIR:-$ROOT_DIR/src/build-debug-repro}/bin/ct" \
			"$ROOT_DIR/src/build-debug-repro/bin/ct" \
			"$ROOT_DIR/src/build-release-repro/bin/ct"; do
			if [[ -x $candidate ]]; then
				CORE_BIN="$candidate"
				break
			fi
		done
	fi
	[[ -n $CORE_BIN && -x $CORE_BIN ]] ||
		die "the CodeTracer core binary has not been built.
  Build it with:  just build-once
  Or set CODETRACER_CORE_BIN to a prebuilt binary.
  Deliberately NOT a skip: hop 2 of this test is the real desktop core."
	CORE_BIN="$(cd "$(dirname "$CORE_BIN")" && pwd)/$(basename "$CORE_BIN")"
	echo "step 2: desktop core: $CORE_BIN"
}

# ---------------------------------------------------------------------------
# Step 3 -- build the recorder, through scripts/build-siblings.sh.
#
# build-siblings.sh owns the per-repo build command and runs it under
# `direnv exec <repo>` so the recorder's own flake pins its toolchain
# (codetracer-specs/Working-with-the-CodeTracer-Repos.md, Part 2).  The driver
# does not re-derive that here; it only asserts the declared artifact exists
# afterwards.
# ---------------------------------------------------------------------------
step_build_recorder() {
	echo "step 3: building the recorder ($FX_SIBLING_KEY)"
	local artifact="$RECORDER_DIR/$FX_ARTIFACT"
	if [[ $SKIP_BUILDS == "1" ]]; then
		note "LAUNCHER_RECORDER_E2E_SKIP_BUILDS=1: not rebuilding the recorder"
	elif [[ ! -d $RECORDER_DIR ]]; then
		note "recorder sibling absent; skipped by LAUNCHER_RECORDER_E2E_ALLOW_MISSING=1"
	else
		if ! bash "$BUILD_SIBLINGS" --only "$FX_SIBLING_KEY" >"$WORK_DIR/recorder-build.log" 2>&1; then
			report_sibling_build_failure "$WORK_DIR/recorder-build.log"
			if [[ $ALLOW_MISSING != "1" ]]; then
				die "building the recorder sibling '$FX_SIBLING_KEY' failed
  (log: $WORK_DIR/recorder-build.log).
  A recorder that does not build cannot be tested; this is a hard failure."
			fi
			echo "  WARNING: recorder build failed; continuing because ALLOW_MISSING=1" >&2
		fi
		grep -E '^\s+(PASS|SKIP|FAIL|MISSING)' "$WORK_DIR/recorder-build.log" | sed 's/^/  | /' || true
	fi

	if [[ ! -e $artifact ]]; then
		if [[ $ALLOW_MISSING != "1" ]]; then
			die "the recorder build produced no '$FX_ARTIFACT' under $RECORDER_DIR.
  That path comes from the recorder's own contract fixture (build.artifact).
  Deliberately NOT a skip -- see design §5.5."
		fi
		echo "  WARNING: recorder artifact missing; continuing because ALLOW_MISSING=1" >&2
	fi
	echo "  recorder artifact: $artifact"

	step_build_extra_siblings
}

# ---------------------------------------------------------------------------
# Step 3b -- the OTHER repos a recorder's toolchain needs built, declared as
# `build.also` in the fixture.
#
# WHY THIS EXISTS AT ALL, since four of the five edges do not use it.  A
# recording toolchain is not always one repo.  On the NATIVE path the desktop
# core does not spawn the recorder directly: `db_backend_record.nim`'s
# `recordWithCtRrSupport` spawns `ct-native-replay` (codetracer-native-backend)
# as `record --backend mcr -o <dir>/trace <program>`, and THAT process spawns
# `ct-mcr` (codetracer-native-recorder's `ct_cli`) as
# `record -o <dir>/trace.ct -- <program>`, which is what writes the CTFS
# bundle.  The same binary also answers the `recognize --format=json` call that
# classifies an extension-less argument in the first place
# (src/ct/utilities/target_recognition.nim).  Two repos, both required, and an
# unbuilt one fails deep inside the core with a message about a missing tool
# rather than here with a remedy.
#
# Each entry names its own `sibling-key` (a scripts/build-siblings.sh key) and
# the artifact that key is supposed to produce, exactly as the primary
# `build.sibling-key` / `build.artifact` pair does, so nothing about a
# particular repo is hardcoded in this driver.  A missing checkout, a failed
# build or a missing artifact is a hard failure with the same no-skip rule as
# the recorder's own build.
# ---------------------------------------------------------------------------
step_build_extra_siblings() {
	local idx repo key art dir
	while IFS= read -r idx; do
		[[ -n $idx ]] || continue
		repo="$(fx_get "build.also.$idx.repo")"
		key="$(fx_get "build.also.$idx.sibling-key")"
		art="$(fx_get "build.also.$idx.artifact")"
		[[ -n $repo && -n $key && -n $art ]] ||
			fixture_error "build.also[$idx] must declare 'repo', 'sibling-key' and 'artifact'.
  Without all three the driver could neither build the sibling nor tell
  whether the build produced anything."
		dir="$WS_ROOT/$repo"
		if [[ ! -d $dir ]]; then
			[[ $ALLOW_MISSING == "1" ]] ||
				die "the fixture declares build.also '$repo', which is not checked out at $dir.
  This edge's recording toolchain spans more than one repository (see
  build.also in $FIXTURE); a missing one is a HARD FAILURE, never a skip."
			echo "  WARNING: build.also '$repo' absent; continuing because ALLOW_MISSING=1" >&2
			continue
		fi
		echo "  also building: $key (for $repo)"
		if [[ $SKIP_BUILDS != "1" ]]; then
			if ! bash "$BUILD_SIBLINGS" --only "$key" >"$WORK_DIR/also-$idx-build.log" 2>&1; then
				report_sibling_build_failure "$WORK_DIR/also-$idx-build.log"
				[[ $ALLOW_MISSING == "1" ]] ||
					die "building the declared sibling '$key' failed
  (log: $WORK_DIR/also-$idx-build.log).
  It is part of this edge's recording toolchain, not an optional extra."
				echo "  WARNING: '$key' build failed; continuing because ALLOW_MISSING=1" >&2
			fi
			grep -E '^\s+(PASS|SKIP|FAIL|MISSING)' "$WORK_DIR/also-$idx-build.log" | sed 's/^/  | /' || true
		fi
		if [[ ! -e "$dir/$art" ]]; then
			[[ $ALLOW_MISSING == "1" ]] ||
				die "building '$key' produced no '$art' under $dir.
  That path comes from the contract fixture (build.also[$idx].artifact)."
			echo "  WARNING: '$repo/$art' missing; continuing because ALLOW_MISSING=1" >&2
		fi
		echo "  also artifact: $dir/$art"
	done < <(grep -o '^build\.also\.[0-9]\+\.repo=' "$FLAT" 2>/dev/null |
		sed 's/^build\.also\.//; s/\.repo=$//')
}

# ---------------------------------------------------------------------------
# Step 4 -- stage the codetracer-desktop component bundle (design §5.1 / LRC-0).
#
# `scripts/build-desktop-component.sh --print-path` is the SAME producer users
# get from `just build-desktop-component`; the capability file inside the
# bundle is a byte-for-byte copy of resources/codetracer-desktop-capabilities.
# The driver never writes a capability file of its own (design §5.1
# "Normative"), and asserts the byte-identity below so a future change to the
# producer cannot quietly turn this into a fixture test.
# ---------------------------------------------------------------------------
step_stage_component() {
	echo "step 4: staging the codetracer-desktop component bundle"
	COMPONENTS_ROOT="$WORK_DIR/components"
	BUNDLE="$("$PRODUCER" --out-root "$COMPONENTS_ROOT" --core-bin "$CORE_BIN" --print-path)" ||
		die "scripts/build-desktop-component.sh failed"
	[[ -d $BUNDLE ]] || die "producer reported $BUNDLE but it does not exist"
	echo "  bundle: $BUNDLE"

	local caps_src="$ROOT_DIR/resources/codetracer-desktop-capabilities"
	assert_true "staged capabilities is byte-identical to the shipped resource" \
		cmp -s "$caps_src" "$BUNDLE/capabilities"
	assert_true "staged bundle carries an executable component binary" \
		test -x "$BUNDLE/bin/$(awk '$1=="bin"{print $2; exit}' "$caps_src")"
}

# ---------------------------------------------------------------------------
# Step 5 -- discovery environment (design §5.2).
#
#   * CODETRACER_COMPONENTS_ROOT isolates the launcher onto the staged bundle
#     and suppresses the real user/system/distro levels
#     (codetracer-launcher/src/launcher.nim `collectLevels`).
#   * scripts/detect-siblings.sh is the repo's single source of truth for how a
#     workspace makes recorders and helper libraries visible to the core.  It is
#     SOURCED rather than re-implemented, so the E2E and `ct-providers.sh` can
#     never disagree about the discovery contract.
#   * `discovery.method` from the contract fixture covers the remainder.  The
#     python recorder is resolved by the core through a plain PATH search
#     (`findTool("codetracer-python-recorder")`, src/common/paths.nim), and its
#     built console script lives in the repo's venv, so the fixture asks for
#     that directory to be prepended.  The assertion afterwards is what matters:
#     the resolved binary must live INSIDE the recorder checkout, so the gate
#     cannot silently pass against a packaged recorder from the dev shell.
#   * `discovery.runtime` covers the OTHER half of a recorder's toolchain: the
#     language runtime the desktop core spawns.  See resolve_runtimes() below.
# ---------------------------------------------------------------------------

# ---------------------------------------------------------------------------
# Language runtimes (design §5.2, Recorder-CLI-Conventions.md §3).
#
# `recorder_dispatch.nim` splits a language's recording toolchain in two:
# `raRecorder` (the recorder itself, which `discovery.method` above makes
# visible) and `raRuntime` -- the language runtime `ct` executes.  Three of the
# five v1 edges have one: ruby runs `ruby <recorder-script> …`, and the BEAM
# edges run `codetracer-beam-recorder … -- elixir <program>` / `… -- escript
# <program>`.  `scripts/detect-siblings.sh` does not provide those runtimes and
# neither codetracer dev shell declares elixir/erlang at all, so without this
# block the ruby and beam edges would fail inside `ct` with
# "the Ruby runtime `ruby` was not found".
#
# WHERE THE RUNTIME COMES FROM, and why that is the right answer rather than a
# convenience: the RECORDER REPO'S OWN pinned dev shell.  That is the version
# its recorder was built and tested against -- decisively so for ruby, whose
# native extension is a cdylib bound to one interpreter's ABI, so any other
# `ruby` on PATH would either fail to load it or load a mismatched one.  It is
# also the remedy the product itself prints: `missingRecorderMessage` in
# src/ct/trace/recorder_dispatch.nim tells the user
# "the `<sibling>` repo's dev shell provides a working <lang> toolchain:
#  direnv exec ../<sibling> <command>".  This does exactly that, through the
# same `direnv exec` mechanism scripts/build-siblings.sh already uses to build
# the recorder, so the gate needs no toolchain the workflow does not already
# provision (the reusable workflow `direnv allow`s every sibling with an
# `.envrc` for precisely this reason).
#
# The resolved directory is PREPENDED, not appended: an unrelated `elixir` or
# `ruby` earlier on PATH must not win over the recorder's own pinned one.  Each
# name is then re-resolved and asserted to be exactly the binary we prepended,
# so a failed prepend is a named failure rather than a silently different
# interpreter.  A runtime that cannot be resolved is a HARD failure, never a
# skip (design §5.5).
#
# `direnv exec` AUGMENTS the ambient PATH, it does not replace it, so "resolved
# inside the recorder's dev shell" is NOT by itself the same statement as
# "provided by the recorder's dev shell".  Found in review, on a real host: a
# fixture that declared a runtime its recorder's flake does not ship at all
# (`elixir` added to the ruby fixture) resolved to a WINDOWS `elixir` under
# /mnt/c/…  — whereupon the driver prepended that directory to PATH and
# reported `ok  the 'elixir' runtime on PATH is …'s own pinned one`.  So the
# resolved binary must also be PROVABLY PINNED: produced by a flake (it lives
# in /nix/store) or built inside the recorder checkout.  Anything else is a
# hard failure that names the path it found, because silently recording with
# whatever interpreter the host happens to carry is precisely the class of
# "green but meaningless" this gate exists to prevent — and for ruby, whose
# cdylib is bound to one interpreter's ABI, the two are not interchangeable.
# ---------------------------------------------------------------------------
resolve_runtimes() {
	local rt rt_path rt_dir resolved
	while IFS= read -r rt; do
		[[ -n $rt ]] || continue
		command -v repro >/dev/null 2>&1 ||
			die "the fixture declares discovery.runtime '$rt', which is resolved from
  $RECORDER_REPO's own dev shell, but 'repro' is not on PATH.
  It is the same mechanism scripts/build-siblings.sh uses to build the recorder."
		# shellcheck disable=SC2016
		# Single quotes are the point: `$1` must be expanded by the bash that
		# `direnv exec` spawns INSIDE the recorder's dev shell, not by this one.
		# The name is passed as an argument rather than interpolated so a tool
		# name from the fixture can never be read as shell syntax.
		rt_path="$(repro exec "$RECORDER_DIR" -- bash -c 'command -v -- "$1"' _ "$rt" 2>/dev/null | head -n1)"
		[[ -n $rt_path && -x $rt_path ]] ||
			die "the desktop core needs the '$rt' runtime for the $LANG_KEY edge
  (src/ct/trace/recorder_dispatch.nim, artifact kind raRuntime), and it is not
  provided by '$RECORDER_REPO's dev shell either.
      repro exec $RECORDER_DIR -- bash -c 'command -v $rt'
  found nothing.  Deliberately NOT a skip: without the runtime the recording
  cannot happen and the gate would be testing nothing."
		# See the header: `direnv exec` falls through to the ambient PATH, so
		# "it resolved" does not yet mean "the recorder's flake provides it".
		case "$rt_path" in
		/nix/store/* | "$RECORDER_DIR"/*) ;;
		*)
			die "the '$rt' runtime the $LANG_KEY edge needs resolved to
      $rt_path
  which is neither pinned by $RECORDER_REPO's flake (/nix/store) nor built
  inside its checkout.  'direnv exec' augments the ambient PATH rather than
  replacing it, so that is what this HOST happens to carry, not what the
  recorder was built against -- and for an ABI-bound recorder the two are not
  interchangeable.  Declare '$rt' in $RECORDER_REPO's dev shell.
  Deliberately NOT a skip and NOT a silent fallback (design §5.5)."
			;;
		esac
		rt_dir="$(cd "$(dirname "$rt_path")" && pwd)"
		export PATH="$rt_dir:$PATH"
		hash -r 2>/dev/null || true
		resolved="$(command -v "$rt" 2>/dev/null || true)"
		echo "  runtime $rt: $rt_path"
		# NOT `assert_eq "$rt_path" "$resolved"`: that assertion could never
		# fail. `rt_dir` is `dirname "$rt_path"` and was just prepended to
		# PATH with the hash cache cleared, and `basename "$rt_path" == $rt`
		# because `$rt_path` came from `command -v -- "$rt"` at :733 — so
		# `command -v "$rt"` necessarily reproduced `$rt_path`. It compared a
		# value to itself while its description claimed to be checking
		# flake-pinning, a property it never looked at.
		#
		# Re-assert the property that description names, against the PATH the
		# rest of the gate will actually use. This fails if the effective
		# resolution is ever an ambient host runtime rather than a pinned one
		# — the ABI mismatch the case arm at :743 exists to prevent.
		[[ -n $resolved && -x $resolved ]] ||
			die "the '$rt' runtime disappeared from PATH after pinning $rt_dir.
  command -v $rt found '${resolved:-nothing}'."
		case "$resolved" in
		/nix/store/* | "$RECORDER_DIR"/*) ;;
		*)
			die "after pinning, the '$rt' runtime on PATH resolves to
      $resolved
  which is neither pinned by $RECORDER_REPO's flake (/nix/store) nor built
  inside its checkout.  The $LANG_KEY edge would record against an ambient
  host runtime the recorder was not built for."
			;;
		esac
	done < <(fx_list discovery.runtime)
}

step_export_discovery() {
	echo "step 5: exporting discovery environment"
	export CODETRACER_COMPONENTS_ROOT="$COMPONENTS_ROOT"

	# shellcheck source=/dev/null
	DETECT_SIBLINGS_QUIET=1 source "$DETECT_SIBLINGS" "$ROOT_DIR" ||
		die "scripts/detect-siblings.sh failed"

	case "$FX_DISCOVERY" in
	path-prepend)
		local rel dir
		rel="$(fx_require discovery.path-prepend)"
		dir="$RECORDER_DIR/$rel"
		[[ -d $dir ]] || die "discovery.path-prepend '$rel' does not exist under $RECORDER_DIR"
		export PATH="$dir:$PATH"
		;;
	detect-siblings)
		note "discovery handled entirely by scripts/detect-siblings.sh"
		;;
	*)
		die "unknown discovery.method '$FX_DISCOVERY' in $FIXTURE"
		;;
	esac

	# Before the recorder is resolved: a recorder can BE a script run by its
	# runtime (the ruby recorder is `#!/usr/bin/env ruby`), so `--version`
	# below would not even start without it.
	resolve_runtimes

	RESOLVED_RECORDER="$(command -v "$FX_BINARY" 2>/dev/null || true)"
	if [[ -z $RESOLVED_RECORDER ]]; then
		[[ $ALLOW_MISSING == "1" ]] ||
			die "'$FX_BINARY' is not on PATH after discovery setup.
  The desktop core resolves the recorder by name; without it the recording
  cannot happen.  Deliberately NOT a skip."
	else
		echo "  recorder on PATH: $RESOLVED_RECORDER"
		case "$RESOLVED_RECORDER" in
		"$RECORDER_DIR"/*)
			ok "the recorder on PATH is the one built from $RECORDER_REPO"
			;;
		*)
			bad "the recorder on PATH ($RESOLVED_RECORDER) is NOT inside $RECORDER_DIR — the sibling under test is not the one being exercised"
			;;
		esac
		if [[ -n $FX_VERSION_PREFIX ]]; then
			local vout
			vout="$("$RESOLVED_RECORDER" --version 2>&1 | head -n1)"
			echo "  recorder --version: $vout"
			case "$vout" in
			"$FX_VERSION_PREFIX"*)
				ok "recorder --version matches the declared prefix (Recorder-CLI-Conventions.md §7)"
				;;
			*)
				bad "recorder --version '$vout' does not start with '$FX_VERSION_PREFIX'"
				;;
			esac
		else
			# validate_fixture has already required one of the two keys, so
			# reaching here means the fixture DECLARED the gap.  Print the
			# declared reason: an unrun check that announces itself is a
			# recorded debt; one that stays silent is a vacuous pass.
			note "no --version check for '$FX_BINARY': $(fx_get recorder.version-prefix-absent)"
		fi
	fi
}

# ---------------------------------------------------------------------------
# The trace-validation oracle (design §5.4): codetracer-trace-format-nim's
# `ct-print`.  Assertions are made on the DECODED trace, never on raw bytes,
# so the gate survives benign format-internal changes while still catching an
# empty or broken trace.
# ---------------------------------------------------------------------------
resolve_ct_print() {
	CT_PRINT="${CODETRACER_CT_PRINT:-}"
	if [[ -z $CT_PRINT ]]; then
		for candidate in \
			"$WS_ROOT/codetracer-trace-format-nim/ct-print" \
			"$WS_ROOT/../codetracer-trace-format-nim/ct-print"; do
			if [[ -x $candidate ]]; then
				CT_PRINT="$candidate"
				break
			fi
		done
	fi
	if [[ -z $CT_PRINT ]]; then
		CT_PRINT="$(command -v ct-print 2>/dev/null || true)"
	fi
	[[ -n $CT_PRINT && -x $CT_PRINT ]] ||
		die "the trace decoder 'ct-print' was not found.
  It is the validation oracle for this gate (design §5.4) and ships with the
  codetracer-trace-format-nim sibling:
      bash scripts/build-siblings.sh --only codetracer-trace-format-nim/ct-print
      # or, in that repo:  just build-ct-print
  Or set CODETRACER_CT_PRINT.  Deliberately NOT a skip: without a decode this
  test could only assert that some bytes appeared."
	CT_PRINT="$(cd "$(dirname "$CT_PRINT")" && pwd)/$(basename "$CT_PRINT")"
	echo "  trace oracle: $CT_PRINT"
}

# ---------------------------------------------------------------------------
# Scenario runners.
# ---------------------------------------------------------------------------
begin_scenario() {
	SCENARIOS=$((SCENARIOS + 1))
	EXECUTED_IDS="$EXECUTED_IDS $1"
	echo
	echo "scenario $SCENARIOS: $1 ($2)"
}

# The scenario names the extension it is ABOUT (`extension: .py`) separately
# from the sample file, so the two can be checked against each other.  Without
# this, renaming a sample to a different extension would quietly change which
# routing rule the scenario exercises while the fixture still claimed the old
# one.
#
# `noext` is a routing key too, and it is the ABSENCE of an extension rather
# than one.  It is the capability file's reserved token for that case (rule
# NTR-R1, codetracer-specs/Planned-Features/Native-Target-Recognition.md §4;
# `NoextToken` / `classifySuffix` in codetracer-launcher/src/caps.nim), and it
# is what carries `ct record <native binary>` to the desktop component.  The
# `.${sample##*.}` form below is meaningless for such an argument -- for a
# dot-less path it expands to `.` followed by the whole path -- so this arm
# asserts the property the token actually names: the sample the scenario
# records really has no extension.  Without it a native fixture could only ever
# state its routing key by writing something false.
assert_declared_extension() {
	local id="$1" declared="$2" sample="$3" base
	[[ -n $declared ]] || {
		bad "$id: the fixture declares no 'extension' — the routing key under test would be unstated"
		return
	}
	if [[ $declared == "noext" ]]; then
		base="$(basename -- "$sample")"
		assert_true "$id: the sample '$base' carries no extension, which is what the 'noext' routing key names" \
			test "$base" = "${base%%.*}"
		return
	fi
	assert_eq "$id: the sample's extension is the declared routing key" \
		"$declared" ".${sample##*.}"
}

is_well_formed_extension() { [[ $1 =~ ^\.[A-Za-z0-9_]+$ ]]; }

# True when the shipped capability file declares the extension for NO command.
#
# Scoped to the per-command extension LISTS, not to the whole file.  A
# whole-file grep was correct until NTR-1 added the `known-extensions` line
# (codetracer-specs/Planned-Features/Native-Target-Recognition.md §4 rule
# R1d), which names `.rs` precisely BECAUSE no component can dispatch it:
# the line exists to keep `ct record foo.rs` on the registry-suggestion
# path.  A whole-file grep would match it and report the negative scenario
# as no longer negative, even though the launcher's behaviour for `.rs` is
# byte-for-byte what it was before.  Nothing is weakened: the scenario still
# asserts a non-zero exit and the `no component handles` diagnostic, and the
# extension being tested is never special-cased -- only the metadata keywords
# are, and by the same list the rest of the tree uses.
extension_undeclared() {
	local ext="$1"
	! awk -v ext="$ext" '
		{ sub(/\r$/, "") }
		/^[ \t]*#/ { next }
		NF == 0 { next }
		# Capability-file metadata, not command declarations.  Mirrors
		# reservedCapabilityKeywords in src/ct/launch/help_delegate.nim
		# plus `known-extensions`, which by definition names extensions
		# that are declared for NO command.
		$1 == "name" || $1 == "version" || $1 == "bin" ||
			$1 == "description" || $1 == "help-delegate" ||
			$1 == "licensed" || $1 == "project" ||
			$1 == "known-extensions" { next }
		{ for (i = 2; i <= NF; i++) if ($i == ext) { found = 1 } }
		END { exit(found ? 0 : 1) }
	' "$ROOT_DIR/resources/codetracer-desktop-capabilities"
}

scenario_record() {
	local s="$1" id="$2"
	local cmd sample rel_sample trace_dir stdout_f stderr_f rc
	TRACE_FILE=""
	cmd="$(fx_get "$s.command")"
	rel_sample="${SAMPLE_OVERRIDE:-$(fx_get "$s.sample")}"
	sample="$RECORDER_DIR/$rel_sample"
	# Published for check_recorder_flag()'s --source-dir arm: the core derives
	# the recorder's --source-dir from this file's parent directory.
	SOURCE_DIR_SAMPLE="$sample"
	[[ -f $sample ]] || {
		bad "$id: sample program not found: $sample"
		return
	}
	assert_declared_extension "$id" "$(fx_get "$s.extension")" "$sample"

	trace_dir="$WORK_DIR/trace-$id"
	mkdir -p "$trace_dir"
	stdout_f="$WORK_DIR/$id.out"
	stderr_f="$WORK_DIR/$id.err"

	# Run from a scratch cwd, never from the repo.  A recorder that is NOT told
	# where to write falls back to a default directory relative to its cwd
	# (`recorder.default-out-dir` in the fixture; for the python recorder that
	# is `./trace-out` -- see its `resolve_out_dir`), so an isolated cwd is
	# what makes "the core really passed --out-dir" observable: see
	# check_recorder_flag below.
	RUN_CWD="$WORK_DIR/cwd-$id"
	mkdir -p "$RUN_CWD"

	# argv ORDER MATTERS: the launcher takes the routing extension from argv[2]
	# only (codetracer-launcher/src/launcher.nim, "Extract extension from
	# argv[2]"), so the program must be the first argument after the
	# subcommand.  Putting `-o` first would make the launcher see `-o` as the
	# routing token and refuse to route at all.
	echo "  \$ $(basename "$LAUNCHER_BIN") $cmd $rel_sample -o $trace_dir"
	(cd "$RUN_CWD" && "$LAUNCHER_BIN" "$cmd" "$sample" -o "$trace_dir") \
		>"$stdout_f" 2>"$stderr_f"
	rc=$?
	sed 's/^/  | /' "$stdout_f" | tail -n 12
	if [[ -s $stderr_f ]]; then sed 's/^/  ! /' "$stderr_f" | tail -n 12; fi

	local want_rc
	want_rc="$(fx_get "$s.expect.exit-code")"
	assert_eq "$id: launcher exited $want_rc" "$want_rc" "$rc"
	if [[ $rc -ne 0 ]]; then
		bad "$id: recording failed, remaining assertions cannot be evaluated"
		return
	fi

	# --- the declared trace artifact exists -------------------------------
	local glob matches
	glob="$(fx_get "$s.expect.trace-glob")"
	shopt -s nullglob
	# shellcheck disable=SC2206  # deliberate glob expansion of a fixture value
	matches=($trace_dir/$glob)
	shopt -u nullglob
	if [[ ${#matches[@]} -eq 0 ]]; then
		bad "$id: no trace artifact matching '$glob' under $trace_dir"
		echo "       contents: $(find "$trace_dir" -mindepth 1 -maxdepth 1 -exec basename {} \; 2>/dev/null | tr '\n' ' ')"
		return
	fi
	ok "$id: produced $(basename "${matches[0]}") (matching '$glob')"
	TRACE_FILE="${matches[0]}"
	assert_true "$id: the trace artifact is non-empty" test -s "$TRACE_FILE"

	# --- decode with ct-print (design §5.4) -------------------------------
	local events_f full_f meta_f
	events_f="$WORK_DIR/$id.json-events"
	full_f="$WORK_DIR/$id.full"
	meta_f="$WORK_DIR/$id.meta"

	if "$CT_PRINT" --json-events "$TRACE_FILE" >"$events_f" 2>"$WORK_DIR/$id.json-events.err"; then
		ok "$id: ct-print --json-events decoded the trace"
	else
		sed -n '1,20p' "$WORK_DIR/$id.json-events.err" >&2
		bad "$id: ct-print --json-events failed to decode the trace"
		return
	fi
	assert_true "$id: --json-events output is non-empty" test -s "$events_f"

	if "$CT_PRINT" --full "$TRACE_FILE" >"$full_f" 2>"$WORK_DIR/$id.full.err"; then
		ok "$id: ct-print --full decoded the trace"
	else
		sed -n '1,20p' "$WORK_DIR/$id.full.err" >&2
		bad "$id: ct-print --full failed to decode the trace"
		return
	fi
	"$CT_PRINT" --meta-json "$TRACE_FILE" >"$meta_f" 2>/dev/null || true

	# --- no vacuous pass: the decode must contain real events -------------
	local event_count
	event_count="$(grep -c '"kind"' "$full_f")"
	echo "  decoded events: $event_count"
	local min_events
	min_events="$(fx_get "$s.expect.min-events")"
	if [[ -n $min_events ]]; then
		if [[ $event_count -ge $min_events ]]; then
			ok "$id: decoded $event_count events (>= $min_events declared)"
		else
			bad "$id: decoded only $event_count events, fixture requires >= $min_events"
		fi
	fi
	# --- which document shape did we get, and is it the declared one? ------
	#
	# `ct-print --full` emits two different documents, and the emptiness guard
	# and the named-content assertion below both depend on which: a
	# materialized `v4` trace reports steps/calls/values and a `functions`
	# table, while a `native-mcr` bundle reports thread/OS-event counts and has
	# no function table at all (ci/lib/launcher-recorder-decode.sh explains
	# why, and why that is honest rather than a decoder defect).
	#
	# The fixture DECLARES which shape its recorder produces and the driver
	# checks the decode against that declaration, so neither direction can go
	# unnoticed: a v4 recorder that started emitting a native document, or a
	# native fixture pointed at a v4 recorder, fails here by name instead of
	# silently taking the other branch's assertions.  `expect.trace-shape` is
	# optional and defaults to `v4` -- the fail-safe default, because a native
	# bundle read as v4 fails the guard on its hard-zero `steps`.
	local want_shape got_shape
	want_shape="$(fx_get "$s.expect.trace-shape")"
	[[ -n $want_shape ]] || want_shape="v4"
	got_shape="$(lrd_trace_shape "$full_f")"
	assert_eq "$id: the decoded document has the declared '$want_shape' shape" \
		"$want_shape" "$got_shape"

	# The "0 events"/"0 steps" emptiness the design calls out (§5.5): a trace
	# file can exist, decode cleanly, and still describe nothing.
	#
	# v4: ct-print prints an ABSENT stream as -1 (not 0), so a trace missing
	# its step/call/event stream entirely slips past a check written only for 0
	# and yields a falsely reassuring pass (audit "Hole B").  Treat zero OR
	# negative as empty; `expect.min-events` (>= 1, enforced in
	# validate_fixture) is the positive floor that backs this up.
	#
	# native-mcr: the same PROPERTY, asserted over the count keys that carry it
	# for that shape, and positively -- see lrd_native_empty_reason().  This is
	# not a relaxation for the native edge: `steps`/`calls` are hard zeroes in
	# every native bundle because the container has no step or call table to
	# report, so reading them as "empty" would reject every correct recording
	# while saying nothing about whether anything was recorded.
	local empty_reason
	case "$got_shape" in
	v4)
		empty_reason="$(lrd_v4_empty_reason "$full_f" "$meta_f")" && empty_reason=""
		;;
	native-mcr)
		empty_reason="$(lrd_native_empty_reason "$full_f")" && empty_reason=""
		;;
	*)
		empty_reason="the decoded document matches neither the v4 nor the native-mcr shape, so no emptiness check applies to it"
		;;
	esac
	if [[ -n $empty_reason ]]; then
		bad "$id: the decoded trace describes an empty recording -- $empty_reason"
	else
		ok "$id: the decoded trace reports no empty stream ($got_shape shape)"
	fi

	# --- the named content the sample is supposed to have produced --------
	#
	# v4 declares `expect.function` and the names are looked up IN THE
	# `functions` ARRAY.  This used to be a grep for the quoted name over the
	# whole document, which `metadata.program`, a `paths[]` entry, a varname, a
	# type name or a printable recorded payload could all satisfy -- so a
	# fixture could go green on a function the trace never recorded.
	#
	# native-mcr declares `expect.event-type` instead, because a native bundle
	# has no function table: its named content is the event kinds the recorder
	# captured (`evOsWrite`, ...), matched as a key/value pair so it is scoped
	# the same way.  validate_fixture requires exactly one of the two, chosen
	# by the declared shape, so neither can be dropped.
	local item found=0
	case "$want_shape" in
	native-mcr)
		while IFS= read -r item; do
			[[ -n $item ]] || continue
			found=1
			assert_true "$id: the decoded trace contains an event of type '$item'" \
				lrd_event_type_present "$full_f" "$item"
		done < <(fx_list "$s.expect.event-type")
		[[ $found -eq 1 ]] ||
			bad "$id: the fixture declares no expected event types -- the decode would be unchecked"
		;;
	*)
		while IFS= read -r item; do
			[[ -n $item ]] || continue
			found=1
			assert_true "$id: the decoded trace's functions table contains '$item'" \
				lrd_functions_contains "$full_f" "$item"
		done < <(fx_list "$s.expect.function")
		[[ $found -eq 1 ]] ||
			bad "$id: the fixture declares no expected functions -- the decode would be unchecked"
		;;
	esac

	# --- the sample program's stdout, AS RECORDED -------------------------
	#
	# Read out of the trace, not off the driver's console: that is what proves
	# the recorder captured the run rather than merely having been started.
	local needle expanded
	while IFS= read -r needle; do
		[[ -n $needle ]] || continue
		expanded="${needle//\$\{CODETRACER_COMPONENT_DIR\}/$BUNDLE}"
		if grep -qF -- "$expanded" "$full_f"; then
			ok "$id: recorded stdout contains '$expanded'"
		else
			# The decoder emits IO payloads base64-encoded as well as decoded
			# text; try the base64 form before failing, so an encoding change
			# does not read as a missing recording.
			local b64
			b64="$(printf '%s' "$expanded" | base64 -w0 2>/dev/null || printf '%s' "$expanded" | base64 | tr -d '\n')"
			if [[ -n $b64 ]] && grep -qF -- "$b64" "$full_f"; then
				ok "$id: recorded stdout contains '$expanded' (base64 payload)"
			elif lrd_payload_contains "$full_f" "$expanded"; then
				# Third and most general form: decode the payload bytes and
				# search THEM.  Required for a native recording and harmless
				# for a v4 one -- see lrd_payload_contains() for the two
				# measured reasons the first two forms miss an `evOsWrite`
				# payload (a 16-byte binary header suppresses ct-print's
				# printable `text` rendering, and base64 is not
				# substring-preserving at a 16-byte offset).
				ok "$id: recorded stdout contains '$expanded' (inside a decoded event payload)"
			else
				bad "$id: recorded stdout is missing '$expanded'"
			fi
		fi
	done < <(fx_list "$s.expect.stdout-contains")

	# --- the recorder invocation flags (Recorder-CLI-Conventions.md §3) ----
	local flag
	while IFS= read -r flag; do
		[[ -n $flag ]] || continue
		check_recorder_flag "$id" "$flag" "$trace_dir"
	done < <(fx_list "$s.recorder-flag")
}

# ---------------------------------------------------------------------------
# Recorder-invocation flags, checked by their OBSERVABLE EFFECT.
#
# CTFS metadata records the recorded PROGRAM's argv, not the recorder's own
# (verified with `ct-print --meta-json`: `args` is the program's, `recorder` is
# empty), and nothing else on this path reports the child argv.  Reading it
# would require wrapping the recorder in a logging shim -- a synthesised
# behavioural stand-in the mocking policy (§5.7) does not allow here, and one
# that would prove only that the shim saw the flag.
#
# So each declared flag is checked by the thing it is FOR.  The table is
# deliberately closed: a flag with no entry is a hard failure, so LRC-4 adding
# a recorder with a different flag has to state what that flag's observable
# effect is instead of getting a free green assertion.
#
# RESIDUAL LIMITATION, stated rather than papered over: an observable-effect
# check proves the OUTCOME the flag exists for, not the literal spelling on the
# child's command line.  It cannot tell `--out-dir` from its documented `-o`
# alias, nor from a recorder's `CODETRACER_<LANG>_RECORDER_OUT_DIR` environment
# fallback.  That is the price of §5.7 (no behavioural stand-ins) and it is why
# the fixture's flag list is a declaration of intent backed by an effect check,
# not an argv assertion.  Closing it would need either a product change (the
# core logging the invocation it spawns) or a shim; both are out of scope here.
# ---------------------------------------------------------------------------
check_recorder_flag() {
	local id="$1" flag="$2" trace_dir="$3"
	case "$flag" in
	--out-dir | --trace-dir | -o)
		# Without it the recorder writes to its own default location relative
		# to the cwd it inherits from `ct` -- `recorder.default-out-dir` in the
		# fixture, because that default is per-recorder (the python recorder
		# uses `./trace-out`; Recorder-CLI-Conventions.md §3 documents
		# `./ct-traces/` as the convention, and the two do not agree today).
		# We ran from an empty scratch cwd, so "the trace is under the
		# directory we asked for AND the recorder's default location stayed
		# empty" is exactly the flag's contract.
		if [[ -n ${TRACE_FILE:-} && $TRACE_FILE == "$trace_dir"/* ]]; then
			ok "$id: '$flag' honoured — the trace landed in the requested directory"
		else
			bad "$id: '$flag' was not honoured — trace at '${TRACE_FILE:-<none>}', expected under $trace_dir"
		fi
		if [[ $FX_DEFAULT_OUT_DIR == "." ]]; then
			# Some recorders default to the INHERITED CWD ITSELF rather than
			# to a subdirectory of it -- codetracer-ruby-recorder's
			# `parse_argv_and_trace_ruby_file` falls back to `Dir.pwd`.  For
			# those, "./." obviously always exists, so the equivalent (and
			# strictly stronger) statement of the same property is that the
			# scratch cwd we ran from is still completely empty: had the flag
			# not been passed, the `.ct` bundle and its `meta_dat/` would be
			# sitting in it.
			assert_true "$id: '$flag' was passed — the recorder's default location (the inherited cwd) stayed empty" \
				test -z "$(find "$RUN_CWD" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)"
		else
			assert_true "$id: '$flag' was passed — the recorder's default location './$FX_DEFAULT_OUT_DIR' stayed empty" \
				test ! -e "$RUN_CWD/$FX_DEFAULT_OUT_DIR"
		fi
		;;
	--source-dir)
		# codetracer-beam-recorder only.  A BEAM program is started by its
		# build tool, so the recorder cannot infer the program's sources from
		# the argv it wraps; `--source-dir` is how the core names them
		# (src/ct/trace/recorder_dispatch.nim passes `program.parentDir`).
		# Its observable effect is that the recorder INSTRUMENTS and BUNDLES
		# those sources: `copy_sources` writes each one into
		# `<out-dir>/files/<relative>` (and the compatibility copy under
		# `<out-dir>/source_map/<relative>`).  Without the flag the recorder
		# falls back to discovering sources under its own cwd -- which this
		# driver deliberately makes an EMPTY scratch directory -- so nothing
		# would be bundled at all.  The check is therefore "the sample's own
		# source file came back out of the trace directory", which is exactly
		# what the flag exists to make happen and is not implied by any other
		# assertion here.
		#
		# The match is on the basename as a SUFFIX, not on the whole filename:
		# `bundle_relative_path` only keeps the path relative when the source
		# lies under the recorder's own working directory, and otherwise
		# rewrites it to `external/<flattened absolute path>` -- so the bundled
		# copy of `sample.ex` is named `_home_…_samples_sample.ex` whenever the
		# recording is driven (as it is here) from a scratch cwd elsewhere.
		local bundled
		if [[ -z ${SOURCE_DIR_SAMPLE:-} ]]; then
			# Belt and braces: an empty name would degenerate to `-name "*"`,
			# which matches the first file under the trace directory and would
			# turn this into the free green assertion the closed table exists
			# to prevent.
			bad "$id: '$flag' cannot be checked — no sample program was recorded for this scenario"
			return
		fi
		bundled="$(find "$trace_dir" -type f -name "*$(basename "$SOURCE_DIR_SAMPLE")" -print -quit 2>/dev/null)"
		if [[ -n $bundled ]]; then
			ok "$id: '$flag' honoured — the recorder bundled ${bundled#"$trace_dir"/} from the source directory it was given"
		else
			bad "$id: '$flag' was not honoured — no copy of '$(basename "$SOURCE_DIR_SAMPLE")' was bundled under $trace_dir, so the recorder never saw the program's sources"
		fi
		;;
	*)
		bad "$id: no observable check is defined for recorder flag '$flag' — add one to check_recorder_flag() rather than asserting nothing"
		;;
	esac
}

scenario_negative_routing() {
	local s="$1" id="$2"
	local cmd rel_sample sample stdout_f stderr_f rc
	cmd="$(fx_get "$s.command")"
	rel_sample="$(fx_get "$s.sample")"
	sample="$RECORDER_DIR/$rel_sample"
	[[ -f $sample ]] || {
		bad "$id: negative sample not found: $sample"
		return
	}
	assert_declared_extension "$id" "$(fx_get "$s.extension")" "$sample"
	# Design §5.3 step 8 is about an extension the desktop component does not
	# DECLARE, not about a dot-less argument (that is a separate, pre-existing
	# routing gap owned by LRC-4, and testing it here would assert a known bug
	# instead of the capability contract).  Assert the scenario really is the
	# former: a well-formed extension that the shipped capability file does not
	# list.
	local neg_ext
	neg_ext="$(fx_get "$s.extension")"
	assert_true "$id: the negative case names a well-formed extension (not a dot-less argument)" \
		is_well_formed_extension "$neg_ext"
	assert_true "$id: '$neg_ext' is genuinely undeclared by the shipped capability file" \
		extension_undeclared "$neg_ext"

	stdout_f="$WORK_DIR/$id.out"
	stderr_f="$WORK_DIR/$id.err"
	local run_cwd="$WORK_DIR/cwd-$id"
	mkdir -p "$run_cwd"
	echo "  \$ $(basename "$LAUNCHER_BIN") $cmd $rel_sample"
	(cd "$run_cwd" && "$LAUNCHER_BIN" "$cmd" "$sample") >"$stdout_f" 2>"$stderr_f"
	rc=$?
	sed 's/^/  ! /' "$stderr_f" | tail -n 6

	assert_true "$id: the launcher refused to route an undeclared extension (exit $rc != 0)" \
		test "$rc" -ne 0
	local needle
	while IFS= read -r needle; do
		[[ -n $needle ]] || continue
		assert_contains "$id: diagnostic mentions '$needle'" "$needle" "$stderr_f"
	done < <(fx_list "$s.expect.stderr-contains")
	assert_true "$id: nothing was recorded as a side effect" \
		test -z "$(find "$run_cwd" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)"
}

scenario_launcher_version() {
	local s="$1" id="$2"
	local stdout_f rc re
	stdout_f="$WORK_DIR/$id.out"
	"$LAUNCHER_BIN" --version >"$stdout_f" 2>&1
	rc=$?
	sed 's/^/  | /' "$stdout_f"
	assert_eq "$id: ct --version exited 0" "0" "$rc"
	re="$(fx_get "$s.expect.stdout-matches")"
	if [[ -n $re ]]; then
		if grep -qE -- "$re" "$stdout_f"; then
			ok "$id: ct --version matches /$re/"
		else
			bad "$id: ct --version does not match /$re/"
		fi
	fi
	# The launcher answers --version itself and never execs the component, so
	# this must NOT be the core's confutils banner.  Asserting the difference
	# is what makes it evidence that $LAUNCHER_BIN really is the launcher.
	if grep -q "CodeTracer version:" "$stdout_f"; then
		bad "$id: --version printed the CORE's banner -- \$LAUNCHER_BIN is not the launcher"
	else
		ok "$id: --version came from the launcher, not from the desktop core"
	fi
}

scenario_isolation() {
	local s="$1" id="$2"
	local cmd rel_sample sample stdout_f stderr_f rc empty_root
	cmd="$(fx_get "$s.command")"
	rel_sample="${SAMPLE_OVERRIDE:-$(fx_get "$s.sample")}"
	sample="$RECORDER_DIR/$rel_sample"
	assert_declared_extension "$id" "$(fx_get "$s.extension")" "$sample"
	empty_root="$WORK_DIR/empty-components"
	mkdir -p "$empty_root"
	stdout_f="$WORK_DIR/$id.out"
	stderr_f="$WORK_DIR/$id.err"

	echo "  \$ CODETRACER_COMPONENTS_ROOT=<empty> $(basename "$LAUNCHER_BIN") $cmd $rel_sample"
	CODETRACER_COMPONENTS_ROOT="$empty_root" \
		"$LAUNCHER_BIN" "$cmd" "$sample" -o "$WORK_DIR/trace-$id" \
		>"$stdout_f" 2>"$stderr_f"
	rc=$?
	sed 's/^/  ! /' "$stderr_f" | tail -n 6
	assert_true "$id: routing fails when the staged bundle is removed (exit $rc != 0)" \
		test "$rc" -ne 0
	local needle
	while IFS= read -r needle; do
		[[ -n $needle ]] || continue
		assert_contains "$id: diagnostic mentions '$needle'" "$needle" "$stderr_f"
	done < <(fx_list "$s.expect.stderr-contains")
	assert_true "$id: no trace directory was produced without a component" \
		test ! -d "$WORK_DIR/trace-$id"
}

# ---------------------------------------------------------------------------
# Run.
# ---------------------------------------------------------------------------
step_build_launcher
step_resolve_core
step_build_recorder
step_stage_component
step_export_discovery
resolve_ct_print

for idx in "${SCENARIO_IDX[@]}"; do
	s="scenarios.$idx"
	id="$(fx_get "$s.id")"
	kind="$(fx_get "$s.kind")"
	begin_scenario "$id" "$kind"
	case "$kind" in
	record) scenario_record "$s" "$id" ;;
	negative-routing) scenario_negative_routing "$s" "$id" ;;
	launcher-version) scenario_launcher_version "$s" "$id" ;;
	isolation) scenario_isolation "$s" "$id" ;;
	*) bad "$id: unknown scenario kind '$kind' in $FIXTURE" ;;
	esac
done

# ---------------------------------------------------------------------------
# Step 9 -- zero-test guard (design §5.5,
# Cross-Repo-CI-Integration.md "Zero-Test Guard").
#
# Three separate ways this run could have proved nothing, each fatal:
#   * no scenario ran at all;
#   * fewer scenarios ran than the fixture declares (one was silently dropped);
#   * scenarios ran but made no assertions.
# ---------------------------------------------------------------------------
echo
if [[ $SCENARIOS -eq 0 ]]; then
	echo "FAIL: no scenario ran -- the gate would have passed vacuously" >&2
	exit 1
fi
if [[ $SCENARIOS -ne $DECLARED_SCENARIOS ]]; then
	echo "FAIL: $FIXTURE declares $DECLARED_SCENARIOS scenarios but $SCENARIOS ran" >&2
	echo "  ran:$EXECUTED_IDS" >&2
	exit 1
fi
if [[ $((PASSED + FAILED)) -eq 0 ]]; then
	echo "FAIL: no assertions ran -- the harness itself is broken" >&2
	exit 1
fi

echo "scenarios: $SCENARIOS   assertions: $((PASSED + FAILED))   passed: $PASSED   failed: $FAILED"
if [[ $FAILED -ne 0 ]]; then
	echo "FAILURES:$FAILURES" >&2
	exit 1
fi
echo "PASS"
