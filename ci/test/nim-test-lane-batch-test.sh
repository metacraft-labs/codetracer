#!/usr/bin/env bash
#
# nim-test-lane-batch-test.sh — contract suite for the BATCHED Nim test lanes
# of ci/lib/run-nim-test-lane.sh (`test_lane_is_batched`).
#
# WHY THIS EXISTS
# ---------------
# Every TUI test file used to be its own program, so Nim's front end analysed
# the same module graph once per file: 1.5 to 6 minutes a file, nearly all of
# it compilation, and a shared nimcache did not help (codetracer-pm
# issues/2026-11-17-tui-nim-test-files-each-recompile-the-whole-module-graph.md).
# A batched lane compiles one program per directory of the shard. That is
# only worth having if it is the SAME lane: every file still scored on its
# own, still given its own roots, still failing by name; a file that cannot
# share a program still gets one; and a batch that cannot compile or dies
# part-way never makes a file disappear from the report. Each case below
# holds one of those, and case 1 holds the point of it all: one compiler
# invocation for a directory, where the per-file runner makes one per file
# (case 9 is that control: the same lane with CT_LANE_BATCH=0).
#
# THE REAL COMPILER, A SCRATCH REPOSITORY
# ---------------------------------------
# The runner, its libraries, `lane_batch.nim` and `state_isolation.nim` are
# copied into a scratch repository whose `ci/lib/test-lane-files.sh` declares
# this suite's own lanes over small std/unittest fixtures. `nim` on PATH is a
# wrapper that records each invocation and runs the real compiler — not a
# stand-in: what is under test is what the real compiler and the real
# program do with the generated batch (module initialisation order, the
# markers, `programResult`, the directory's `config.nims`). It needs `nim`
# (the dev shell); without it the suite fails rather than skipping.
#
# Usage: bash ci/test/nim-test-lane-batch-test.sh

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
real_nim="$(command -v nim || true)"
if [ -z "${real_nim}" ]; then
	echo "nim-test-lane-batch-test: FAIL: no 'nim' on PATH (run it in the dev shell)" >&2
	exit 1
fi
scratch="$(mktemp -d "${TMPDIR:-/tmp}/nim-test-lane-batch.XXXXXX")"
trap 'rm -rf "${scratch}"' EXIT

passes=0
failures=0
t_pass() {
	passes=$((passes + 1))
	echo "  ok   $1"
}
t_fail() {
	failures=$((failures + 1))
	echo "  FAIL $1" >&2
	sed 's/^/       /' "${scratch}/out" >&2
}

# --- the scratch repository -------------------------------------------------
fake="${scratch}/repo"
mkdir -p "${fake}/ci/lib" "${fake}/src/frontend/test_support" \
	"${fake}/src/fx/tests" "${fake}/src/fx/other" "${scratch}/bin" "${scratch}/tmp"
cp "${repo_root}/ci/lib/run-nim-test-lane.sh" \
	"${repo_root}/ci/lib/codetracer-home.sh" \
	"${repo_root}/ci/lib/job-pool.sh" \
	"${repo_root}/ci/lib/test-lane-report.sh" \
	"${repo_root}/ci/lib/spec-checkout.sh" \
	"${repo_root}/ci/lib/known_failures.py" "${fake}/ci/lib/"
cp "${repo_root}/src/frontend/test_support/lane_batch.nim" \
	"${repo_root}/src/frontend/test_support/state_isolation.nim" \
	"${fake}/src/frontend/test_support/"
: >"${fake}/ci/lib/known-test-failures.tsv"
# The real own-process rule, so case 7 tests the shipped detection.
own_rule="$(sed -n '/^test_lane_file_own_process_reason() {/,/^}/p' "${repo_root}/ci/lib/test-lane-files.sh")"
(cd "${fake}" && git init -q . 2>/dev/null)

cat >"${fake}/ci/lib/test-lane-files.sh" <<LANES
test_lane_ids() { printf '%s\n' b-pass b-fail b-result b-abort b-require b-startup b-compile b-own b-twodirs b-leak b-exit b-teardown b-hang b-late b-cfg b-alarm b-plain; }
test_lane_recipe() { echo ""; }
test_lane_file_skip_reason() { :; }
test_lane_backend() { echo "c"; }
test_lane_extra_flags() { echo ""; }
test_lane_run_library_path() { echo ""; }
test_lane_is_compile_only() { echo "0"; }
test_lane_description() { echo "nim-test-lane-batch-test fixture lane \$1"; }
test_lane_is_batched() { case "\$1" in b-plain) echo 0 ;; *) echo 1 ;; esac; }
${own_rule}
test_lane_files() {
	local t=src/fx/tests
	case "\$1" in
	b-pass | b-plain) echo \$t/test_a.nim; echo \$t/test_b.nim; echo \$t/test_c.nim ;;
	b-fail) echo \$t/test_a.nim; echo \$t/test_fails.nim; echo \$t/test_c.nim ;;
	b-result) echo \$t/test_result_only.nim; echo \$t/test_c.nim ;;
	b-abort) echo \$t/test_a.nim; echo \$t/test_aborts.nim; echo \$t/test_b.nim; echo \$t/test_c.nim ;;
	b-require) echo \$t/test_a.nim; echo \$t/test_requires.nim; echo \$t/test_b.nim ;;
	b-startup) echo \$t/test_a.nim; echo \$t/test_b.nim; echo \$t/test_c.nim; echo \$t/test_dynlib.nim ;;
	b-compile) echo \$t/test_a.nim; echo \$t/test_broken.nim; echo \$t/test_c.nim ;;
	b-own) echo \$t/test_a.nim; echo \$t/test_args.nim; echo \$t/test_main.nim; echo \$t/test_c.nim ;;
	b-twodirs) echo \$t/test_a.nim; echo src/fx/other/test_d.nim; echo \$t/test_c.nim; echo src/fx/other/test_e.nim ;;
	b-leak) echo \$t/test_leaks.nim; echo \$t/test_after_leak.nim ;;
	b-exit) echo \$t/test_a.nim; echo \$t/test_exit_hook.nim ;;
	b-teardown) echo \$t/test_teardown_report.nim; echo \$t/test_a.nim ;;
	b-late) echo \$t/test_a.nim; echo \$t/test_late.nim; echo \$t/test_c.nim ;;
	b-alarm) echo \$t/test_arms_alarm.nim; echo \$t/test_after_alarm.nim ;;
	b-cfg) echo \$t/test_a.nim; echo src/fx/cfgdir/test_f.nim; echo src/fx/cfgdir/test_g.nim ;;
	b-hang) echo \$t/test_a.nim; echo \$t/test_hangs.nim; echo \$t/test_c.nim ;;
	esac
}
LANES

cat >"${scratch}/bin/nim" <<NIM
#!/usr/bin/env bash
# Records the main module of every compile, then runs the real compiler.
printf '%s\n' "\${@: -1}" >>"${scratch}/nim-calls"
exec "${real_nim}" "\$@"
NIM
chmod +x "${scratch}/bin/nim"

# The directory's own configuration, which a batch must keep: every fixture
# asserts this define, and the root's.
echo 'switch("define", "fxRootConfig")' >"${fake}/config.nims"
echo 'switch("define", "fxDirConfig")' >"${fake}/src/fx/tests/config.nims"
echo 'switch("define", "fxDirConfig")' >"${fake}/src/fx/other/config.nims"

# A passing file: its configuration, and roots of its own (named after it).
good_fixture() {
	cat <<FIX
import std/[os, strutils, unittest]
suite "$1":
  test "$1 sees its directory's and the root's configuration":
    check defined(fxDirConfig)
    check defined(fxRootConfig)
  test "$1 has roots of its own":
    check getEnv("CODETRACER_HOME").endsWith("/$1")
    check getEnv("XDG_CONFIG_HOME").endsWith("/$1.xdg-config")
    check getEnv("CODETRACER_TUI_LAYOUT_DIR").endsWith("/$1")
    # A file that leaves state behind must not hand it to the next one.
    check not fileExists(getEnv("CODETRACER_HOME") / "left-behind")
    writeFile(getEnv("CODETRACER_HOME") / "left-behind", "$1")
  test "$1 has the per-process private directories of its own":
    # state_isolation gives a process its own AH_HOME and test-certificate
    # directories; in a batch each file gets its own, as a program would.
    # (The batch imports state_isolation itself; this scratch repository's
    # root config does not force-import it, so a program of its own here has
    # neither variable, and nothing to check.)
    for v in ["AH_HOME", "TEST_CERTIFICATES_DIR"]:
      let d = getEnv(v)
      if d.len > 0:
        createDir(d)
        check not fileExists(d / "left-behind")
        writeFile(d / "left-behind", "$1")
FIX
}
for n in test_a test_b test_c; do good_fixture "${n}" >"${fake}/src/fx/tests/${n}.nim"; done
for n in test_d test_e; do good_fixture "${n}" >"${fake}/src/fx/other/${n}.nim"; done
cat >"${fake}/src/fx/tests/test_fails.nim" <<'FIX'
import std/unittest
suite "fails":
  test "passes": check true
  test "this case fails": check 1 == 2
FIX
# The shape several TUI suites guard against: a helper that sets
# programResult while every case still prints [OK].
cat >"${fake}/src/fx/tests/test_result_only.nim" <<'FIX'
import std/[unittest, exitprocs]
suite "result only":
  test "prints OK but the helper failed":
    setProgramResult(1)
FIX
# Ends the process part-way through, in a form the static rule cannot see.
cat >"${fake}/src/fx/tests/test_aborts.nim" <<'FIX'
import std/unittest
suite "aborts":
  test "runs": check true
system.quit(3)
FIX
# std/unittest's `require` quits the process when it fails: the TUI suites'
# usual way to stop at a missing fixture.
cat >"${fake}/src/fx/tests/test_requires.nim" <<'FIX'
import std/unittest
suite "requires":
  test "a prerequisite that is not there":
    require 1 == 2
FIX
# A `{.dynlib.}` import of a library the host lacks: Nim resolves it when the
# PROGRAM starts, so in a batch it stops every file before the first one runs.
cat >"${fake}/src/fx/tests/test_dynlib.nim" <<'FIX'
import std/unittest
proc absentShimEntry(): cint {.importc, dynlib: "libct_lane_batch_absent_shim.so".}
suite "dynlib":
  test "calls a library that is not there":
    check absentShimEntry() == 0
FIX
# Fails only when the process exits, after every case passed: an exit
# procedure that ends it non-zero (a leak check, a teardown that fails). As a
# program of its own the file fails on its exit status; in a batch it runs
# after the last file's END marker, so the batch has to notice it.
cat >"${fake}/src/fx/tests/test_exit_hook.nim" <<'FIX'
import std/[exitprocs, posix, unittest]
addExitProc(proc() {.noconv.} = exitnow(7))
suite "exit hook":
  test "passes, and the process then exits 7": check true
FIX
# Reports a failed case from an exit procedure, after its cases passed, and
# exits 0: as a program of its own the file fails on that line. In a batch the
# line comes after the LAST file's END marker, which is not this file.
cat >"${fake}/src/fx/tests/test_teardown_report.nim" <<'FIX'
import std/[exitprocs, unittest]
addExitProc(proc() {.noconv.} = echo "  [FAILED] teardown leak check")
suite "teardown report":
  test "passes, and the teardown then reports a failure": check true
FIX
# Leaves an alarm pending, as a suite whose watchdog it never disarms does;
# SIGALRM's default action ends the process. The next file outlives it.
cat >"${fake}/src/fx/tests/test_arms_alarm.nim" <<'FIX'
import std/[posix, unittest]
suite "arms alarm":
  test "leaves an alarm pending": check posix.alarm(2) == 0
FIX
cat >"${fake}/src/fx/tests/test_after_alarm.nim" <<'FIX'
import std/[os, unittest]
suite "after alarm":
  test "outlives the previous file's alarm":
    sleep(4000)
    check true
FIX
# A directory whose nim.cfg defines what its files assert: the batch program
# would not read it, so each of its files is a program of its own.
mkdir -p "${fake}/src/fx/cfgdir"
echo 'define:fxNimCfg' >"${fake}/src/fx/cfgdir/nim.cfg"
for n in test_f test_g; do
	cat >"${fake}/src/fx/cfgdir/${n}.nim" <<'FIX'
import std/unittest
suite "nim.cfg":
  test "sees its directory's nim.cfg": check defined(fxNimCfg)
FIX
done
# Never finishes: the lane's per-file bound (CT_LANE_TIMEOUT) must stop it,
# in a batch as on its own, and not the batch's whole budget. It waits on a
# child, as a hung suite usually does, and the child must be stopped with it.
cat >"${fake}/src/fx/tests/test_hangs.nim" <<'FIX'
import std/[os, osproc, unittest]
suite "hangs":
  test "sleeps past the lane's per-file bound, with a child of its own":
    discard startProcess("sleep", args = ["9871"], options = {poUsePath})
    sleep(600_000)
FIX
# Runs past the bound and finishes a little later, inside the watchdog's
# grace before its SIGKILL: as a program of its own it would already be dead.
cat >"${fake}/src/fx/tests/test_late.nim" <<'FIX'
import std/[os, unittest]
suite "late":
  test "finishes two seconds after the lane's per-file bound":
    sleep(62_000)
    check true
FIX
cat >"${fake}/src/fx/tests/test_broken.nim" <<'FIX'
import std/unittest
suite "broken":
  test "never compiles": check undeclaredThing == 1
FIX
# Runs its cases only as the main module: in a batch it is not, so it is
# given a program of its own.
cat >"${fake}/src/fx/tests/test_main.nim" <<'FIX'
import std/unittest
when isMainModule:
  suite "main":
    test "runs as the main module": check true
FIX
cat >"${fake}/src/fx/tests/test_args.nim" <<'FIX'
import std/[os, unittest]
suite "args":
  test "is its own program":
    check paramCount() == 0
    check getAppFilename().extractFilename == "test_args"
FIX

# Leaves the process the way a careless suite does: a variable set, one the
# lane exported removed, the working directory moved. As programs of their
# own, the next file never sees any of it, so in a batch it must not either.
cat >"${fake}/src/fx/tests/test_leaks.nim" <<'FIX'
import std/[os, unittest]
suite "leaks":
  test "changes the process and does not restore it":
    putEnv("CT_FX_LEAKED", "1")
    delEnv("CT_FX_FROM_LANE")
    setCurrentDir(getTempDir())
    check true
FIX
cat >"${fake}/src/fx/tests/test_after_leak.nim" <<'FIX'
import std/[os, unittest]
suite "after leak":
  test "starts with the environment and directory the lane gave it":
    check getEnv("CT_FX_LEAKED") == ""
    check getEnv("CT_FX_FROM_LANE") == "present"
    check fileExists(getCurrentDir() / "ci" / "lib" / "run-nim-test-lane.sh")
FIX

run_lane() {
	rm -f "${scratch}/nim-calls"
	rm -rf "${scratch:?}/home"
	mkdir -p "${scratch}/home"
	(
		cd "${fake}" || exit 2
		env -u CODETRACER_HOME -u CODETRACER_TUI_LAYOUT_DIR -u XDG_STATE_HOME \
			-u XDG_DATA_HOME -u XDG_CONFIG_HOME -u NIM_TEST_LANE_SHARD \
			HOME="${scratch}/home" TMPDIR="${scratch}/tmp" \
			PATH="${scratch}/bin:${PATH}" CT_NIM_CACHE_ROOT="${scratch}/cache" \
			"$@"
	) >"${scratch}/out" 2>&1
	echo $?
}
# `grep -c` prints 0 AND exits 1 on no match, so `|| echo 0` would print it
# twice; read the count instead of the status.
calls() { cat "${scratch}/nim-calls" 2>/dev/null | grep -c . || true; }
calls_of() { cat "${scratch}/nim-calls" 2>/dev/null | grep -c -- "$1" || true; }
lane() { run_lane bash ci/lib/run-nim-test-lane.sh "$1"; }

echo "nim-test-lane-batch-test:"

# 1. The point: three files of one directory, ONE compile, all passing, each
#    with its configuration and roots of its own.
rc="$(lane b-pass)"
if [ "${rc}" = 0 ] && [ "$(calls)" = 1 ] &&
	grep -q 'b-pass: 3 file(s) passed, 0 failed, 9 case(s)' "${scratch}/out"; then
	t_pass "a directory of three files is compiled once and scored as three files"
else
	t_fail "a directory of three files is compiled once (rc=${rc}, compiles=$(calls))"
fi

# 2. A failing file fails by name; its neighbours stay green.
rc="$(lane b-fail)"
if [ "${rc}" != 0 ] && [ "$(calls)" = 1 ] &&
	grep -qE 'test_fails.nim \.\.\. .*FAIL' "${scratch}/out" &&
	grep -qE 'test_a.nim \.\.\. OK' "${scratch}/out" &&
	grep -qE 'test_c.nim \.\.\. OK' "${scratch}/out" &&
	grep -q 'b-fail: 2 file(s) passed, 1 failed' "${scratch}/out"; then
	t_pass "a failing case fails its own file, and only that file"
else
	t_fail "a failing case fails its own file, and only that file (rc=${rc})"
fi

# 3. programResult is per file: set by one, not inherited by the next.
rc="$(lane b-result)"
if [ "${rc}" != 0 ] && grep -q 'b-result: 1 file(s) passed, 1 failed' "${scratch}/out" &&
	grep -qE 'test_c.nim \.\.\. OK' "${scratch}/out" &&
	! grep -qE 'test_result_only.nim \.\.\. OK' "${scratch}/out"; then
	t_pass "a file that only set programResult fails, and the next file does not inherit it"
else
	t_fail "programResult is scored per file (rc=${rc})"
fi

# 4. A batch that ends inside a file: that file is not a pass, and every file
#    the batch never reached still runs, compiled as a new batch (two batch
#    compiles in all, no per-file one).
rc="$(lane b-abort)"
if [ "${rc}" != 0 ] && ! grep -qE 'test_aborts.nim \.\.\. OK' "${scratch}/out" &&
	grep -q 'b-abort: 3 file(s) passed, 1 failed' "${scratch}/out" &&
	grep -qE 'test_b.nim \.\.\. OK' "${scratch}/out" &&
	grep -qE 'test_c.nim \.\.\. OK' "${scratch}/out" &&
	[ "$(calls_of 'ct_lane_batch_main')" = 2 ] && [ "$(calls)" = 2 ]; then
	t_pass "a batch that ends inside a file fails that file and re-batches the files it never reached"
else
	t_fail "a batch that ends inside a file (rc=${rc}, compiles: $(tr '\n' ' ' <"${scratch}/nim-calls" 2>/dev/null))"
fi

# 4a. The same through a failed `require`, with one file left: that one runs
#     as its own program.
rc="$(lane b-require)"
if [ "${rc}" != 0 ] && ! grep -qE 'test_requires.nim \.\.\. OK' "${scratch}/out" &&
	grep -q 'b-require: 2 file(s) passed, 1 failed' "${scratch}/out" &&
	[ "$(calls)" = 2 ] && [ "$(calls_of 'test_b.nim')" = 1 ]; then
	t_pass "a failed require ends the batch in that file; the one file left runs on its own"
else
	t_fail "a failed require ends the batch in that file (rc=${rc}, compiles=$(calls))"
fi

# 4b. A batch that reaches no file (a library one file needs is missing at
#     start-up): split in two until that file stands alone; it fails as it
#     would on its own, and the other three pass, in no more compiles than
#     the first batch plus one per file (here: 4, then [a b] and [c dynlib],
#     then c and dynlib alone — 5).
rc="$(lane b-startup)"
if [ "${rc}" != 0 ] && grep -qE 'test_dynlib.nim \.\.\. (DID NOT RUN|CRASHED|FAILED)' "${scratch}/out" &&
	grep -q 'b-startup: 3 file(s) passed, 1 failed' "${scratch}/out" &&
	[ "$(calls)" -le 5 ] && [ "$(calls_of 'test_dynlib.nim')" = 1 ]; then
	t_pass "a batch that reaches no file is split until the file that stops it stands alone"
else
	t_fail "a batch that reaches no file is split (rc=${rc}, compiles=$(calls))"
fi

# 5. A batch that does not compile: the files are compiled one by one, so the
#    report names the one that does not build.
rc="$(lane b-compile)"
if [ "${rc}" != 0 ] && grep -qE 'test_broken.nim \.\.\. COMPILE ERROR' "${scratch}/out" &&
	grep -q 'b-compile: 2 file(s) passed, 1 failed' "${scratch}/out" &&
	[ "$(calls)" = 4 ]; then
	t_pass "a batch that does not compile falls back to one program per file, naming the broken one"
else
	t_fail "a batch that does not compile falls back per file (rc=${rc}, compiles=$(calls))"
fi

# 5b. A file whose process fails only on exit, after the batch's last END
#     marker: the batch's exit status is not what its files' results imply,
#     so its files are run one by one to name the one that fails, and it
#     fails as it would on its own.
rc="$(lane b-exit)"
if [ "${rc}" = 1 ] && [ "$(calls_of ct_lane_batch_main)" = 1 ] && [ "$(calls)" = 3 ] &&
	grep -qE 'test_exit_hook.nim \.\.\. .*exit 7' "${scratch}/out" &&
	grep -qE 'test_a.nim \.\.\. OK' "${scratch}/out" &&
	grep -q 'b-exit: 1 file(s) passed, 1 failed' "${scratch}/out"; then
	t_pass "a failing exit after the last file is not lost: the files run one by one to name it"
else
	t_fail "a failing exit after the last file (rc=${rc}, compiles=$(calls))"
fi

# 5b'. An exit procedure's failed case, printed after every file ended: it is
#      not the last file's, so the files run one by one, and the one that
#      registered it fails while the last one passes.
rc="$(lane b-teardown)"
if [ "${rc}" = 1 ] && [ "$(calls_of ct_lane_batch_main)" = 1 ] && [ "$(calls)" = 3 ] &&
	grep -qE 'test_teardown_report.nim \.\.\. .*FAILED' "${scratch}/out" &&
	grep -qE 'test_a.nim \.\.\. OK' "${scratch}/out" &&
	grep -q 'b-teardown: 1 file(s) passed, 1 failed' "${scratch}/out"; then
	t_pass "a failed case reported in the teardown fails the file that reports it, not the last file"
else
	t_fail "a failed case in the teardown (rc=${rc}, compiles=$(calls))"
fi

# 5c. A file that hangs is stopped by the lane's per-file bound inside the
#     batch, fails as a timeout (status 124, as on its own; not as a crash),
#     and the files after it still run.
rc="$(run_lane env CT_LANE_TIMEOUT=60 bash ci/lib/run-nim-test-lane.sh b-hang)"
sleep 1
left="$(pgrep -fx 'sleep 9871' | wc -l)"
pkill -fx 'sleep 9871' 2>/dev/null
if [ "${rc}" = 1 ] && [ "${left}" = 0 ] && grep -q 'test_hangs.nim .*' "${scratch}/out" &&
	grep -q 'did not finish within CT_LANE_TIMEOUT=60' "${scratch}/out" &&
	grep -qE 'test_hangs.nim \.\.\. DID NOT RUN \(exit 124' "${scratch}/out" &&
	grep -qE 'test_c.nim \.\.\. OK' "${scratch}/out" &&
	grep -q 'b-hang: 2 file(s) passed, 1 failed' "${scratch}/out"; then
	t_pass "a file that hangs times out on its own bound inside a batch, with its children; the files after it run"
else
	t_fail "a hanging file in a batch (rc=${rc}, compiles=$(calls), children left running: ${left})"
fi

# 5d. A file that finishes after its bound, inside the watchdog's grace, still
#     fails as a timeout, and the file after it runs (it was never reached).
#     The bound is 60 s, here and in 5c: it bounds each compile too, and on a
#     loaded host a fixture's compile took over 10 s, and over 20 s alone.
rc="$(run_lane env CT_LANE_TIMEOUT=60 bash ci/lib/run-nim-test-lane.sh b-late)"
if [ "${rc}" = 1 ] && ! grep -qE 'test_late.nim \.\.\. OK' "${scratch}/out" &&
	grep -q 'did not finish within CT_LANE_TIMEOUT=60' "${scratch}/out" &&
	grep -qE 'test_c.nim \.\.\. OK' "${scratch}/out" &&
	grep -q 'b-late: 2 file(s) passed, 1 failed' "${scratch}/out"; then
	t_pass "a file that finishes after its bound, before the kill, still fails as a timeout"
else
	t_fail "a file that finishes inside the timeout grace (rc=${rc}, compiles=$(calls))"
fi

# 6. Two directories in one lane: one batch each, in lane order of their
#    files, each with its own directory's configuration.
rc="$(lane b-twodirs)"
if [ "${rc}" = 0 ] && [ "$(calls)" = 2 ] &&
	grep -q 'b-twodirs: 4 file(s) passed, 0 failed' "${scratch}/out"; then
	t_pass "files of two directories make two batches"
else
	t_fail "files of two directories make two batches (rc=${rc}, compiles=$(calls))"
fi

# 6b. The same two batches run at the same time (CT_LANE_JOBS=2, the job
#     pool): each is one job, the files keep their verdicts, and the report
#     still reads in lane order (a batch where its directory's first file is).
rc="$(run_lane env CT_LANE_JOBS=2 bash ci/lib/run-nim-test-lane.sh b-twodirs)"
order="$(grep -oE 'test_[a-e]\.nim \.\.\. OK' "${scratch}/out" | cut -c6 | tr -d '\n')"
if [ "${rc}" = 0 ] && [ "$(calls)" = 2 ] && [ "${order}" = acde ] &&
	grep -q '(2 file(s) at a time' "${scratch}/out" &&
	grep -q 'b-twodirs: 4 file(s) passed, 0 failed' "${scratch}/out"; then
	t_pass "two batches in the job pool at once keep per-file verdicts, in lane order"
else
	t_fail "two batches in the job pool (rc=${rc}, compiles=$(calls), order=${order})"
fi

# 6a. What a file does to the process (its environment, its working
#     directory) does not reach the next file of its batch.
rc="$(run_lane env CT_FX_FROM_LANE=present bash ci/lib/run-nim-test-lane.sh b-leak)"
if [ "${rc}" = 0 ] && [ "$(calls)" = 1 ] &&
	grep -q 'b-leak: 2 file(s) passed, 0 failed' "${scratch}/out"; then
	t_pass "a file's environment and working directory do not leak into the next file"
else
	t_fail "a file's environment and working directory do not leak (rc=${rc}, compiles=$(calls))"
fi

# 7. A file that reads its own command line, or runs its cases only as the
#    main module, is its own program, by the rule in ci/lib/test-lane-files.sh,
#    and passes as one.
rc="$(lane b-own)"
if [ "${rc}" = 0 ] && [ "$(calls)" = 3 ] && [ "$(calls_of 'test_args.nim')" = 1 ] &&
	[ "$(calls_of 'test_main.nim')" = 1 ] &&
	grep -qE 'test_main.nim \.\.\. OK \(1 test' "${scratch}/out" &&
	grep -q 'b-own: 4 file(s) passed, 0 failed' "${scratch}/out"; then
	t_pass "a file that reads its own command line, or runs only as main, gets a program of its own"
else
	t_fail "a file that reads its own command line gets a program of its own (rc=${rc}, compiles=$(calls))"
fi

# 6c. An alarm one file left pending does not fire inside the next file.
rc="$(lane b-alarm)"
if [ "${rc}" = 0 ] && [ "$(calls)" = 1 ] &&
	grep -q 'b-alarm: 2 file(s) passed, 0 failed' "${scratch}/out"; then
	t_pass "an alarm a file left pending does not fire in the next file"
else
	t_fail "a pending alarm is cancelled between files (rc=${rc}, compiles=$(calls))"
fi

# 7a. A directory with a nim.cfg: its files are programs of their own, and
#     see it; the file outside it still batches (here: alone, so on its own).
rc="$(lane b-cfg)"
if [ "${rc}" = 0 ] && [ "$(calls_of 'test_f.nim')" = 1 ] && [ "$(calls_of 'test_g.nim')" = 1 ] &&
	[ "$(calls_of ct_lane_batch_main)" = 0 ] &&
	grep -q 'its directory chain has a nim.cfg' "${scratch}/out" &&
	grep -q 'b-cfg: 3 file(s) passed, 0 failed' "${scratch}/out"; then
	t_pass "a file under a directory with a nim.cfg gets a program of its own"
else
	t_fail "a file under a nim.cfg directory (rc=${rc}, compiles=$(calls))"
fi

# 8. The generated batch sources do not outlive the lane.
if [ -z "$(ls -A "${fake}/.nimcache/ct-lane-batch" 2>/dev/null)" ]; then
	t_pass "the generated batch sources are removed when the lane ends"
else
	t_fail "the generated batch sources are removed: $(ls "${fake}/.nimcache/ct-lane-batch")"
fi

# 9. The controls: CT_LANE_BATCH=0, and a lane that does not declare batching,
#    compile one program per file — what every lane did before.
rc="$(run_lane env CT_LANE_BATCH=0 bash ci/lib/run-nim-test-lane.sh b-pass)"
c1="$(calls)"
rc2="$(lane b-plain)"
c2="$(calls)"
if [ "${rc}" = 0 ] && [ "${rc2}" = 0 ] && [ "${c1}" = 3 ] && [ "${c2}" = 3 ]; then
	t_pass "CT_LANE_BATCH=0 and an unbatched lane compile one program per file"
else
	t_fail "the per-file controls (rc=${rc}/${rc2}, compiles=${c1}/${c2})"
fi

echo "nim-test-lane-batch-test: ${passes} passed, ${failures} failed"
[ "${failures}" -eq 0 ]
