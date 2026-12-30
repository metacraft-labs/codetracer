#!/usr/bin/env bash
# =============================================================================
# backend-manager-check-phase-test.sh — contract suite for the ``checkPhase``
# of the ``backend-manager`` derivation in nix/packages/default.nix.
#
# WHY THIS EXISTS
# ---------------
# That checkPhase excludes four things from the nix build sandbox:
#
#   1. one unit test  — browser_stream_host::tests::a_real_browser_recording_...
#   2. one integration test — meta_dat_real_mcr_recording's
#      a_native_recording_and_each_of_its_slices_name_the_recording
#   3. one whole test TARGET — tests/real_recording_integration.rs
#   4. four tests of tests/mcp_digest_test.rs — the digests of a Python, C,
#      Rust and Nim recording, which need the real recorders
#
# All four are excluded because the sandbox -- or, for (2), the builder's
# hardware -- cannot supply what they need, not because they are unimportant.
# (2) records with a real ct-mcr, which refuses a host without CPUID faulting;
# Nix schedules the derivation on any x86_64-linux builder, so leaving it in
# made the package build pass or fail by machine. The stub below models that
# refusal, which is what makes this suite red against a phase that runs it.
#
# An exclusion like that has one characteristic failure mode: it quietly
# grows, until "the build is green" means "the tests stopped running". The
# checkPhase carries guards against exactly that. Guards that are never
# exercised are decoration, so this suite exercises them.
#
# WHAT IT TESTS AGAINST
# ---------------------
# Not a copy of the checkPhase — the REAL one, read out of the flake with
#
#   nix eval --raw .#packages.<system>.backend-manager.checkPhase
#
# so this suite cannot drift from the string nix actually runs. It is then
# executed against a stub ``cargo`` on PATH which models the real crate's
# targets and test counts (measured from CI run 32995542998, job nix-build).
# No rustc, no 86-crate compile, no network: the whole suite is seconds.
#
# HOW IT TESTS THEM
# -----------------
# Each guard gets a MUTATION: the extracted checkPhase is edited to reintroduce
# the specific defect the guard exists to catch, and the suite asserts the guard
# fails the phase and says why. A guard that survives its mutation is reported
# as a failure here, because it would not have caught the real thing either.
#
# Run: bash ci/test/backend-manager-check-phase-test.sh
# =============================================================================
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$REPO_ROOT" || exit 1

PASS=0
FAIL=0

pass() {
	PASS=$((PASS + 1))
	printf '  ok    %s\n' "$1"
}

fail() {
	FAIL=$((FAIL + 1))
	printf '  FAIL  %s\n' "$1" >&2
	if [ -n "${2:-}" ]; then
		printf '        %s\n' "$2" >&2
	fi
}

# -----------------------------------------------------------------------------
# Skip loudly, never silently -- and never at all in CI.
#
# This suite's one external dependency is `nix`. On a developer machine without
# it, skipping is right: the alternative is a failure that says nothing about
# the change being made. In CI it is the opposite. `lint-bash` runs this file
# through `nix develop .#devShells.x86_64-linux.default`, so nix is present by
# construction; if it is missing or the flake will not evaluate, the lane is
# broken and "skip" would turn that into a green tick on a check that verified
# nothing. That is the same failure mode -- a pass that means the tests stopped
# running -- that the guards below exist to catch, so it is not tolerated here
# either.
# -----------------------------------------------------------------------------
in_ci() { [ -n "${CI:-}" ] || [ -n "${GITHUB_ACTIONS:-}" ]; }

bail_or_skip() { # reason
	if in_ci; then
		cat >&2 <<-EOF
			ERROR: ci/test/backend-manager-check-phase-test.sh cannot run.
			Reason: $1
			This is a hard failure in CI: lint-bash runs this suite inside
			'nix develop', so nix is present by construction. Skipping here
			would report a green tick for a check that verified nothing.
		EOF
		exit 1
	fi
	cat >&2 <<-EOF
		=============================================================
		SKIPPED: ci/test/backend-manager-check-phase-test.sh
		Reason:  $1
		Effect:  The backend-manager checkPhase exclusion guards are
		         NOT verified in this run.
		=============================================================
	EOF
	exit 0
}

if ! command -v nix >/dev/null 2>&1; then
	# Reading nix/packages/default.nix as text instead would assert against a
	# different string than the one nix runs, which is the drift this suite
	# exists to rule out. Better to decline than to test a lookalike.
	bail_or_skip "'nix' is not on PATH, and this suite asserts against the checkPhase as nix evaluates it."
fi

NIX_SYSTEM="$(nix eval --raw --impure --expr 'builtins.currentSystem' 2>/dev/null)"
if [ -z "$NIX_SYSTEM" ]; then
	bail_or_skip "could not determine the nix current system."
fi

echo "backend-manager checkPhase contract suite (system: $NIX_SYSTEM)"

CHECK_PHASE_FILE="$(mktemp)"
if ! nix eval --raw ".#packages.$NIX_SYSTEM.backend-manager.checkPhase" \
	>"$CHECK_PHASE_FILE" 2>"$CHECK_PHASE_FILE.err"; then
	sed 's/^/         /' "$CHECK_PHASE_FILE.err" >&2
	rm -f "$CHECK_PHASE_FILE" "$CHECK_PHASE_FILE.err"
	bail_or_skip "could not evaluate the backend-manager checkPhase (see above)."
fi
rm -f "$CHECK_PHASE_FILE.err"

BROWSER_TEST=browser_stream_host::tests::a_real_browser_recording_is_a_ct_with_a_complete_boundary_log
MCR_TARGET=meta_dat_real_mcr_recording
MCR_TEST=a_native_recording_and_each_of_its_slices_name_the_recording
EXCLUDED_TARGET=real_recording_integration
DIGEST_TARGET=mcp_digest_test
DIGEST_TESTS="digest_and_failure_path_on_a_python_recording digest_and_failure_path_on_a_c_recording digest_and_failure_path_on_a_rust_recording digest_and_failure_path_on_a_nim_recording"
DIGEST_KEPT=tool_allow_list_hides_the_digest_tools
DIGEST_IGNORED=digest_and_failure_path_on_a_ruby_recording

# -----------------------------------------------------------------------------
# The stub crate.  Target names and test counts mirror the real crate as
# observed in CI run 32995542998 (job nix-build):
#
#   unittests src/main.rs            204 passed, 1 filtered out  (= 205 listed)
#   tests/dive_in_url_fetch_test.rs    1 passed
#   tests/mcp_origin_test.rs          12 passed
#   tests/meta_dat_metadata_loading   21 passed
#   tests/real_recording_integration   4 passed; 75 failed; 7 ignored  -> exit 101
#
# plus tests/mcp_digest_test.rs as `nix build .#codetracer` reported it on
# aarch64-darwin (m3, 2026-12-16), with the four recording tests failing for
# want of their recorders, the allow-list test passing and the Ruby one
# ignored in source:
#
#   tests/mcp_digest_test              1 passed; 4 failed; 1 ignored        -> exit 101
#
# plus tests/meta_dat_real_mcr_recording.rs as job 128586976683 (codetracer
# agents 9670eb831, runner high-mem-server-mcl-003) reported it: 39 unit tests
# of src/meta_dat.rs and src/trace_metadata.rs it compiles in through #[path],
# which pass anywhere, and the one recording test, which failed there because
# that host has no CPUID faulting:
#
#   tests/meta_dat_real_mcr_recording 39 passed; 1 failed               -> exit 101
#
# The crate is binary-only (no [lib], no src/lib.rs), which is why the phase
# selects --bins and not --lib.
# -----------------------------------------------------------------------------
make_stub_crate() {
	local dir="$1"
	mkdir -p "$dir/tests" "$dir/src" "$dir/bin"
	: >"$dir/src/main.rs"
	for t in dive_in_url_fetch_test mcp_origin_test meta_dat_metadata_loading "$MCR_TARGET" "$EXCLUDED_TARGET" "$DIGEST_TARGET"; do
		: >"$dir/tests/$t.rs"
	done

	cat >"$dir/bin/cargo" <<STUB
#!/usr/bin/env bash
# Stub cargo. Models target selection and per-target test counts.
set -u

declare -a SELECTED=()
declare -a SKIPS=()
want_bins=0
listing=0
saw_ddash=0
explicit_target_selection=0

while [ \$# -gt 0 ]; do
	case "\$1" in
	--) saw_ddash=1 ;;
	--bins) want_bins=1; explicit_target_selection=1 ;;
	--lib)
		# The real crate has no library target; asserting it here keeps the
		# phase honest about the crate shape it is written against.
		echo "error: no library targets found in package \\\`session-manager\\\`" >&2
		exit 101
		;;
	--test) shift; SELECTED+=("\$1"); explicit_target_selection=1 ;;
	--list) [ "\$saw_ddash" = 1 ] && listing=1 ;;
	--skip) shift; SKIPS+=("\$1") ;;
	esac
	shift
done

# A bare \`cargo test\` (no --bins / --test) selects every target. This is the
# PRE-FIX behaviour, and modelling it is what makes the red test red.
if [ "\$explicit_target_selection" = 0 ]; then
	want_bins=1
	SELECTED=(dive_in_url_fetch_test mcp_origin_test meta_dat_metadata_loading $MCR_TARGET $EXCLUDED_TARGET $DIGEST_TARGET)
fi

# libtest's --skip is a substring filter; one per excluded name.
skipped() { # test name
	local s
	for s in "\${SKIPS[@]:-}"; do
		[ -n "\$s" ] && case "\$1" in *"\$s"*) return 0 ;; esac
	done
	return 1
}

count_for() {
	case "\$1" in
	dive_in_url_fetch_test) echo 1 ;;
	mcp_origin_test) echo 12 ;;
	meta_dat_metadata_loading) echo 21 ;;
	$MCR_TARGET) echo 39 ;;
	$EXCLUDED_TARGET) echo 86 ;;
	*) echo 0 ;;
	esac
}

if [ "\$listing" = 1 ]; then
	if [ "\$want_bins" = 1 ]; then
		echo "$BROWSER_TEST: test"
		for i in \$(seq 1 204); do echo "bin_unit_\$i: test"; done
	fi
	for t in "\${SELECTED[@]:-}"; do
		[ -z "\$t" ] && continue
		[ "\$t" = "$MCR_TARGET" ] && echo "$MCR_TEST: test"
		if [ "\$t" = "$DIGEST_TARGET" ]; then
			for d in $DIGEST_TESTS $DIGEST_KEPT $DIGEST_IGNORED; do echo "\$d: test"; done
			continue
		fi
		n=\$(count_for "\$t")
		for i in \$(seq 1 "\$n"); do echo "\${t}_case_\$i: test"; done
	done
	exit 0
fi

rc=0

emit_ok() { # name, passed, ignored, filtered
	echo "     Running \$1"
	echo "test result: ok. \$2 passed; 0 failed; \$3 ignored; 0 measured; \$4 filtered out; finished in 0.01s"
}

if [ "\$want_bins" = 1 ]; then
	if skipped "$BROWSER_TEST"; then
		emit_ok "unittests src/main.rs" 204 0 1
	else
		emit_ok "unittests src/main.rs" 205 0 0
	fi
fi

for t in "\${SELECTED[@]:-}"; do
	[ -z "\$t" ] && continue
	if [ "\$t" = "$EXCLUDED_TARGET" ]; then
		if [ "\${STUB_EXCLUDED_TARGET_PASSES:-0}" = 1 ]; then
			# Used by one mutation to prove the "did it run?" guard does not
			# depend on the target happening to fail.
			emit_ok "tests/$EXCLUDED_TARGET.rs" 79 7 0
			continue
		fi
		echo "     Running tests/$EXCLUDED_TARGET.rs"
		echo "MISSING PREREQUISITE: CODETRACER_RR_BACKEND_PATH is not set"
		echo "test result: FAILED. 4 passed; 75 failed; 7 ignored; 0 measured; 0 filtered out; finished in 0.05s"
		echo "error: test failed, to rerun pass \\\`--test $EXCLUDED_TARGET\\\`"
		rc=101
		continue
	fi
	if [ "\$t" = "$DIGEST_TARGET" ]; then
		run=0
		for d in $DIGEST_TESTS; do skipped "\$d" || run=\$((run + 1)); done
		echo "     Running tests/$DIGEST_TARGET.rs"
		echo "test $DIGEST_KEPT ... ok"
		if [ "\$run" = 0 ]; then
			echo "test result: ok. 1 passed; 0 failed; 1 ignored; 0 measured; 4 filtered out; finished in 0.10s"
			continue
		fi
		# What the package build printed on m3 (2026-12-16) for each one run.
		echo "missing prerequisite: ct-native-replay (CT_NATIVE_REPLAY_PATH, PATH, or the codetracer-native-backend sibling) (set DIGEST_TESTS_ALLOW_MISSING=1 to skip locally)"
		echo "test result: FAILED. 1 passed; \$run failed; 1 ignored; 0 measured; \$((4 - run)) filtered out; finished in 0.10s"
		echo "error: test failed, to rerun pass \\\`--test $DIGEST_TARGET\\\`"
		rc=101
		continue
	fi
	if [ "\$t" = "$MCR_TARGET" ]; then
		if skipped "$MCR_TEST"; then
			emit_ok "tests/$MCR_TARGET.rs" 39 0 1
			continue
		fi
		# The refusal job 128586976683 logged on a builder without CPUID
		# faulting.
		echo "     Running tests/$MCR_TARGET.rs"
		echo "test $MCR_TEST ... FAILED"
		echo "ct-mcr record failed (exit status: 1); a host without CPUID faulting is refused by design (Multi-Core-Recorder.md §8.3)."
		echo "[ct_interpose] FATAL (cpu input): this host refused CPUID faulting (arch_prctl(ARCH_SET_CPUID, 0)); CPUID answers differ per core and cannot be captured per execution without it"
		echo "test result: FAILED. 39 passed; 1 failed; 0 ignored; 0 measured; 0 filtered out; finished in 0.20s"
		echo "error: test failed, to rerun pass \\\`--test $MCR_TARGET\\\`"
		rc=101
		continue
	fi
	n=\$(count_for "\$t")
	if [ "\${STUB_UNDERREPORT:-}" = "\$t" ]; then
		n=\$((n - 1))
	fi
	emit_ok "tests/\$t.rs" "\$n" 0 0
done

exit \$rc
STUB
	chmod +x "$dir/bin/cargo"
}

# Runs a (possibly mutated) checkPhase inside a fresh stub crate.
# Echoes combined output; returns the phase's exit status.
run_phase() {
	local phase_file="$1"
	shift
	local workdir
	workdir="$(mktemp -d)"
	make_stub_crate "$workdir"
	(
		cd "$workdir" || exit 1
		export PATH="$workdir/bin:$PATH"
		# ``runHook preCheck`` / ``runHook postCheck`` are nixpkgs setup-hook
		# machinery, not part of the contract under test, so they are stubbed
		# out in the same shell that runs the phase.
		env "$@" bash -c "runHook() { :; }; $(cat "$phase_file")" 2>&1
	)
	local rc=$?
	rm -rf "$workdir"
	return $rc
}

expect_pass() { # label, phase_file, [env...]
	local label="$1" phase="$2"
	shift 2
	local out rc
	out="$(run_phase "$phase" "$@")"
	rc=$?
	if [ "$rc" -eq 0 ]; then
		printf '%s' "$out" >/dev/null
		pass "$label"
	else
		fail "$label" "expected exit 0, got $rc. Output:"
		printf '%s\n' "$out" | sed 's/^/        | /' >&2
	fi
}

expect_killed() { # label, phase_file, expected-message-substring, [env...]
	local label="$1" phase="$2" needle="$3"
	shift 3
	local out rc
	out="$(run_phase "$phase" "$@")"
	rc=$?
	if [ "$rc" -eq 0 ]; then
		fail "$label" "MUTATION SURVIVED: the phase passed with the defect present."
		return
	fi
	# HERE-STRING, NOT `printf ... | grep -q`. Under the `set -o pipefail` at
	# the top of this file that pairing reports NO MATCH FOR A NEEDLE THAT IS
	# PRESENT once the haystack reaches 64 KiB: `grep -q` exits on the first
	# match, `printf` is still writing, takes EPIPE, and the pipeline adopts
	# its 141. See ci/test/grep-q-pipefail-gate.sh for the measurement.
	#
	# The stub cargo's output is about 1.3 KB today, so this was latent rather
	# than live and should not be described as a failure that happened. It is
	# rewritten anyway because the stub models a crate whose real log is not
	# small, because this suite runs inside `lint-bash` and so gates every
	# build, and because of what the sibling site at "the unsatisfiable target
	# does not run in this lane" does when it goes: see the note there.
	if ! grep -qF "$needle" <<<"$out"; then
		fail "$label" "died (exit $rc) but not on the expected guard; wanted: $needle"
		printf '%s\n' "$out" | sed 's/^/        | /' >&2
		return
	fi
	pass "$label (killed by: $needle)"
}

mutate() { # sed-expr... -> prints path to mutated phase file
	local f
	f="$(mktemp)"
	cp "$CHECK_PHASE_FILE" "$f"
	local expr
	for expr in "$@"; do
		sed -i "$expr" "$f"
	done
	printf '%s' "$f"
}

# =============================================================================
echo
echo "-- the fix itself ------------------------------------------------------"

# THE RED TEST. Before the target exclusion existed, the checkPhase ran a bare
# `cargo test`, the stub selected every target including the unsatisfiable one,
# it reported `75 failed` and exited 101, and the phase failed. This asserts the
# phase now completes -- and, below, that it completes for the right reason.
expect_pass "checkPhase succeeds against a crate whose rr suite cannot run" \
	"$CHECK_PHASE_FILE"

# THE RED TEST for the CPUID-faulting exclusion. The stub's recording test
# fails as it did on high-mem-server-mcl-003 whenever it is not skipped, so a
# phase that runs it fails here for the reason the package build failed there.
expect_pass "checkPhase succeeds on a builder without CPUID faulting" \
	"$CHECK_PHASE_FILE"

out="$(run_phase "$CHECK_PHASE_FILE")"
# The same here-string rule as in `expect_killed`, and this is the site where
# the direction matters: the condition is INVERTED — a match is the failure —
# so once the cargo log crosses 64 KiB an EPIPE "no match" reports the excluded
# target as absent from the lane whether or not it ran, and reports it as a
# PASS. Nothing downstream notices a check that stopped being able to say no.
#
# That it can say no was demonstrated rather than assumed: with the phase
# mutated so `excludedTarget` names a different real target — putting
# tests/real_recording_integration.rs back into the lane — this line reports
# FAIL and the suite goes 6 passed / 6 failed; restored, 12 passed / 0 failed.
if grep -q "Running tests/$EXCLUDED_TARGET.rs" <<<"$out"; then
	fail "the unsatisfiable target does not run in this lane" \
		"tests/$EXCLUDED_TARGET.rs still ran"
else
	pass "the unsatisfiable target does not run in this lane"
fi

# The whole point of an exclusion that is one target wide: everything else is
# still executed. This is the assertion that would catch "we fixed the build by
# switching the tests off".
missing=""
for t in dive_in_url_fetch_test mcp_origin_test meta_dat_metadata_loading "$MCR_TARGET" "$DIGEST_TARGET"; do
	grep -q "Running tests/$t.rs" <<<"$out" || missing="$missing $t"
done
grep -q "Running unittests src/main.rs" <<<"$out" || missing="$missing bins"
if [ -n "$missing" ]; then
	fail "every OTHER target still runs in this lane" "not run:$missing"
else
	pass "every OTHER target still runs in this lane"
fi

# The digest exclusion is four tests wide, not a target: the suite's test that
# needs no recorder must still run here.
if grep -q "test $DIGEST_KEPT ... ok" <<<"$out"; then
	pass "the digest suite's allow-list test still runs in this lane"
else
	fail "the digest suite's allow-list test still runs in this lane" "test $DIGEST_KEPT did not run"
fi

# =============================================================================
echo
echo "-- mutations: each guard must kill its own defect -----------------------"

# M1 — the excluded target is renamed or deleted, so the exclusion filters
# nothing and silently stops being an exclusion at all.
m1="$(mutate "s/^excludedTarget=.*/excludedTarget=a_target_that_does_not_exist/")"
expect_killed "M1 exclusion names a target that does not exist" \
	"$m1" "does not exist"

# M2 — the exclusion is defeated: the kept-target loop stops skipping the
# excluded one, so the unsatisfiable suite is back in the sandbox.
m2="$(mutate "s/if \[ \"\$testTarget\" = \"\$excludedTarget\" \]; then/if false; then/")"
expect_killed "M2 excluded target is put back into the run" \
	"$m2" "error: test failed"

# M3 — same defect as M2, but with a stub in which the excluded target PASSES.
# Without the dedicated "did it run?" guard, M2 is only caught because the
# target fails; this proves the guard catches the target RUNNING, which is the
# property that actually matters (a suite that self-passes here is the exact
# lie its prerequisite gate was written to prevent).
expect_killed "M3 excluded target runs and passes (the false green)" \
	"$m2" "ran in this lane after all" STUB_EXCLUDED_TARGET_PASSES=1

# M4 — the single-test exclusion goes stale (test renamed upstream), which
# would make --skip a no-op and quietly reintroduce a test that cannot run.
m4="$(mutate "s/^\\(\\s*\\)$BROWSER_TEST\$/\\1browser_stream_host::tests::renamed_upstream/")"
expect_killed "M4 single-test exclusion no longer matches any test" \
	"$m4" "is not in this crate's test list"

# M5 — the accounting guard's reason for existing: a kept target silently stops
# being run (here, by narrowing the discovery glob), so coverage shrinks while
# the build stays green.
#
# NOTE: the accounting guard alone does NOT catch this, and did not when this
# suite was first written. It compares the run against the listing of the SAME
# selection, so narrowing the selection shrinks both sides and they stay
# consistent. That is why the checkPhase also checks the selection against
# tests/*.rs on disk. M5 is the mutation that found that hole. The narrowed
# glob drops dive_in_url_fetch_test and keeps the targets the by-name
# exclusions list from, so it is this guard, not theirs, that has to answer.
m5="$(mutate "s|for testFile in tests/\*.rs; do|for testFile in tests/m*.rs; do|")"
expect_killed "M5 a kept target silently drops out of the run" \
	"$m5" "dropped out of the selection"

# M6 — a target still runs but reports fewer tests than it listed.
expect_killed "M6 a kept target under-reports its test count" \
	"$CHECK_PHASE_FILE" "Coverage in" STUB_UNDERREPORT=mcp_origin_test

# M7 — the accounting guard is neutered outright.
m7="$(mutate "s/if \[ \"\$accounted\" -ne \"\$expected\" \]; then/if false; then/")"
if run_phase "$m7" STUB_UNDERREPORT=mcp_origin_test >/dev/null; then
	pass "M7 control: with the accounting guard removed, M6's defect goes unnoticed"
else
	fail "M7 control" "expected the un-guarded phase to accept the defect"
fi

# M8 — the crate's own unit tests (the 204 in src/main.rs, the bulk of what
# this lane really does cover) drop out of the selection entirely.
#
# Killed by the single-test-exclusion guard rather than the '--bins' guard: with
# --bins gone the browser test is absent from the LISTING too, and that guard
# runs first. Recorded here as the guard that actually kills it, not the one
# that was expected to -- M9 below is the mutation that isolates the '--bins'
# guard on its own.
m8="$(mutate 's/^cargoTestTargets="--bins"/cargoTestTargets=""/')"
expect_killed "M8 the crate's unit tests drop out of listing and run" \
	"$m8" "is not in this crate's test list"

# M9 — subtler than M8, and the reason the '--bins' guard is not redundant: the
# unit tests are still LISTED (so M4's guard is satisfied and sees the browser
# test) but are no longer RUN. 204 of the 238 tests this lane covers vanish
# while every earlier guard is happy.
# shellcheck disable=SC2016 # a sed pattern naming a literal shell variable
m9="$(mutate 's/$cargoTestTargets -- "${skipArgs/--test dive_in_url_fetch_test --test mcp_digest_test --test mcp_origin_test --test meta_dat_metadata_loading --test meta_dat_real_mcr_recording -- "${skipArgs/')"
expect_killed "M9 unit tests are listed but silently not run" \
	"$m9" "unit tests did not run"

# M10 — the CPUID-faulting exclusion goes stale (the recording test is renamed
# upstream), so its --skip filters nothing and the test is back in a lane whose
# builders may lack the hardware it needs.
m10="$(mutate "s/^\\(\\s*\\)$MCR_TEST\$/\\1a_native_recording_renamed_upstream/")"
expect_killed "M10 CPUID-faulting exclusion no longer matches any test" \
	"$m10" "is not in this crate's test list"

# M11 — the CPUID-faulting exclusion is dropped. This is the phase as it stood
# when job 128586976683 failed, and it must fail here for the same reason.
m11="$(mutate "/^\\s*$MCR_TEST\$/d")"
expect_killed "M11 CPUID-faulting test is put back into the run" \
	"$m11" "this host refused CPUID faulting"

# M12 — a digest exclusion goes stale (one recording test renamed upstream),
# so its --skip filters nothing and the test is back without its recorder.
m12="$(mutate "s/^\\(\\s*\\)digest_and_failure_path_on_a_c_recording\$/\\1digest_and_failure_path_renamed_upstream/")"
expect_killed "M12 a digest exclusion no longer matches any test" \
	"$m12" "is not in this crate's test list"

# M13 — a digest exclusion is dropped. This is the phase as it stood on every
# build since the suite landed, and it must fail here for the same reason.
m13="$(mutate "/^\\s*digest_and_failure_path_on_a_rust_recording\$/d")"
expect_killed "M13 a digest test is put back into the run" \
	"$m13" "missing prerequisite: ct-native-replay"

rm -f "$CHECK_PHASE_FILE" "$m1" "$m2" "$m4" "$m5" "$m7" "$m8" "$m9" "$m10" "$m11" "$m12" "$m13"

# =============================================================================
echo
printf 'backend-manager checkPhase contract suite: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
