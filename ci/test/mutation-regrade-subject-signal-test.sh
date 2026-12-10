#!/usr/bin/env bash
# mutation-regrade-subject-signal-test.sh — a re-grade stopped by a signal
# leaves its harness's control file exactly as it found it.
#
# `ci/test/mutation-regrade-subject.py` pays one drift-ledger line. It saves
# the harness's control file, runs the harness's `--record-control-hashes`
# (which rewrites EVERY subject's digest, so that the grade may start), grades
# the named subjects, and writes the saved control back. That write-back was a
# `finally:` and nothing else, and Python's default SIGTERM and SIGHUP end the
# process without running `finally:`. A kill during the grade left every
# digest re-recorded, so the drift gate showed no re-grade owed for subjects
# whose arms never ran.
#
# A throwaway repository holds copies of the tool and the libraries it loads,
# and a harness shaped like the real ones. It installs a SIGTERM handler of
# its own that counts each SIGTERM and exits through `finally:`, then calls
# `harness_guard.refuse_undeclared_arms`. Its `--record-control-hashes`
# rewrites both lines of its control. Its grade backs the subject up, writes a
# mutant, sleeps inside the arm and restores in `finally:`. Each interrupted
# case starts the tool, waits until the harness has reached the step named,
# checks that the control is re-recorded at that moment, sends the signal,
# and checks that:
#   * the tool exits with 128 + the signal's number and says nothing is paid;
#   * the control and the drift ledger are byte-identical to the copies taken
#     before the run;
#   * the harness got exactly one SIGTERM and restored its subject in its own
#     `finally:` (a SIGKILL leaves the mutant and the backup), and it did not
#     outlive the tool.
# The cases:
#   (A) control: the same run, left alone, records the graded subject and pays
#       its ledger line, so the harness is one the tool really drives;
#   (B) SIGTERM, (C) SIGHUP and (D) SIGINT to the tool alone (as `kill <pid>`
#       sends them) in mid-grade: the tool passes SIGTERM on to the harness;
#   (E) SIGTERM to the tool alone during --record-control-hashes;
#   (F) SIGTERM to the tool's whole process group in mid-grade (as `timeout`
#       and a terminal send one): the harness has its own, and the tool does
#       not send it a second.
#
# Run: bash ci/test/mutation-regrade-subject-signal-test.sh
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
work="$(mktemp -d)"
repo="$work/repo"
state="$work/state"
control="$repo/src/stub-mutation-control.sha256"
ledger="$repo/ci/test/mutation-control-drift.known-stale.txt"
export PYTHONDONTWRITEBYTECODE=1 STUB_STATE="$state"
fail=0
tool=""
ok() { printf '  ok   %s\n' "$1"; }
bad() {
	printf '  FAIL %s\n' "$1"
	fail=1
}

# ours <pid>: a harness pid (the stub writes its own to $state/<step>.pid)
# still runs and is one this test started — its command line names the
# throwaway repository — so a recycled pid is never touched. A zombie has an
# empty command line and does not count.
ours() {
	[ -n "$1" ] && kill -0 "$1" 2>/dev/null || return 1
	[ -r "/proc/$1/cmdline" ] || return 0
	tr '\0' '\n' <"/proc/$1/cmdline" 2>/dev/null | grep -qF "$repo"
}

# tool_running: the tool, this shell's background job, has not exited. Asked
# of the job table rather than of the pid: until the job's subshell has
# exec'd python3 its command line is this script's, and once it has exited
# its pid may be reused.
tool_running() { [ -n "$tool" ] && jobs -rp | grep -qx "$tool"; }

# stop_all: kill whatever this test started that still runs (the tool and its
# harnesses), so a harness the tool left behind cannot touch the next case's
# tree.
stop_all() {
	local f pid
	for f in "$state/record.pid" "$state/grade.pid"; do
		[ -s "$f" ] || continue
		pid="$(cat "$f")"
		ours "$pid" && kill -KILL "$pid" 2>/dev/null
	done
	if [ -n "$tool" ]; then
		tool_running && kill -KILL "$tool" 2>/dev/null
		wait "$tool" 2>/dev/null
		tool=""
	fi
}
trap 'stop_all; rm -rf "$work"' EXIT

# THE TOOL'S OWN CONTRACT FIRST: its pure helpers, with no harness involved.
python3 "$ROOT/ci/test/mutation-regrade-subject.py" --self-test || {
	echo "FAIL: mutation-regrade-subject.py --self-test" >&2
	exit 1
}

mkdir -p "$repo/ci/lib" "$repo/ci/test" "$repo/src" "$state"
cp "$ROOT/ci/test/mutation-regrade-subject.py" "$repo/ci/test/"
cp "$ROOT/ci/lib/harness_guard.py" "$ROOT/ci/lib/mutation_views.py" "$repo/ci/lib/"
printf 'alpha = 1\n' >"$repo/src/alpha.txt"
printf 'beta = 2\n' >"$repo/src/beta.txt"
cat >"$repo/src/run-stub-mutations.py" <<'PY'
"""A mutation harness shaped like the real ones. `--record-control-hashes`
rewrites every line of the control, then waits $STUB_RECORD_SLEEP seconds; a
grade backs each selected arm's subject up, writes its mutant, waits
$STUB_GRADE_SLEEP seconds inside the arm and restores in `finally:`. Each step
leaves a note in $STUB_STATE, and so does each SIGTERM."""
import hashlib
import os
import shutil
import signal
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "ci" / "lib"))
from harness_guard import refuse_undeclared_arms  # noqa: E402

CONTROL = Path(__file__).with_name("stub-mutation-control.sha256")
ARMS = [("M1", "src/alpha.txt", "alpha = 1", "alpha = -1"),
        ("M2", "src/beta.txt", "beta = 2", "beta = -2")]
STATE = Path(os.environ["STUB_STATE"])


def note(name, text=""):
    (STATE / name).write_text(text)


def on_sigterm(signum, _frame):
    with open(STATE / "sigterm", "a") as out:
        out.write("TERM\n")
    raise SystemExit(128 + signum)


# A handler of the harness's own, which refuse_undeclared_arms keeps.
signal.signal(signal.SIGTERM, on_sigterm)


def main():
    refused = refuse_undeclared_arms(sys.argv[1:], globals())
    if refused:
        return refused
    if sys.argv[1:] == ["--record-control-hashes"]:
        note("record.pid", str(os.getpid()))
        CONTROL.write_text("".join(
            hashlib.sha256((ROOT / rel).read_bytes()).hexdigest() + "  " + rel + "\n"
            for _, rel, _, _ in ARMS))
        note("recorded")
        time.sleep(float(os.environ.get("STUB_RECORD_SLEEP", "0")))
        return 0
    note("grade.pid", str(os.getpid()))
    only = [a[len("--only="):] for a in sys.argv[1:] if a.startswith("--only=")]
    wanted = only[0].split(",") if only else [arm[0] for arm in ARMS]
    for arm_id, rel, find, replace in ARMS:
        if arm_id not in wanted:
            continue
        path = ROOT / rel
        bak = path.with_name(path.name + ".stubbak")
        shutil.copy2(path, bak)
        try:
            path.write_text(path.read_text().replace(find, replace, 1))
            note("grading", arm_id)
            time.sleep(float(os.environ.get("STUB_GRADE_SLEEP", "30")))
        finally:
            shutil.move(bak, path)
            note("restored", arm_id)
    return 0


sys.exit(main())
PY

sha() { sha256sum | cut -d' ' -f1; }
stale_alpha="$(printf 'alpha = 0\n' | sha)"
stale_beta="$(printf 'beta = 0\n' | sha)"
now_alpha="$(sha <"$repo/src/alpha.txt")"
now_beta="$(sha <"$repo/src/beta.txt")"
# A control as a stale one looks: both subjects recorded at bytes they no
# longer have, so the harness's --record-control-hashes rewrites both lines.
{
	printf '# the bytes the stub arms were last graded at\n'
	printf '%s  src/alpha.txt\n' "$stale_alpha"
	printf '%s  src/beta.txt\n' "$stale_beta"
} >"$control"
# The drift ledger owes both re-grades: control, subject, recorded, current.
{
	printf '# owed re-grades\n'
	printf 'src/stub-mutation-control.sha256\tsrc/alpha.txt\t%s\t%s\n' "$stale_alpha" "$now_alpha"
	printf 'src/stub-mutation-control.sha256\tsrc/beta.txt\t%s\t%s\n' "$stale_beta" "$now_beta"
} >"$ledger"
cp "$control" "$work/control.saved"
cp "$ledger" "$work/ledger.saved"
git -C "$repo" init -q
git -C "$repo" -c user.email=t@example.invalid -c user.name=t add -A
git -C "$repo" -c user.email=t@example.invalid -c user.name=t -c commit.gpgsign=false commit -qm control

# reset: the tree at its committed bytes, no backup left, no notes.
reset() {
	stop_all
	git -C "$repo" checkout -q -- .
	rm -f "$repo"/src/*.stubbak "$state"/*
}

# start_tool: the tool over the stub, in the background, as the leader of a
# process group of its own (which case (F) signals), and with SIGINT at its
# default disposition: a non-interactive shell starts a background job with
# SIGINT ignored, and Python installs no KeyboardInterrupt handler over an
# ignored SIGINT, so without the reset case (D) would test nothing.
start_tool() {
	(
		cd "$repo" || exit 2
		exec python3 -c 'import os, signal, sys
os.setpgid(0, 0)
signal.signal(signal.SIGINT, signal.SIG_DFL)
os.execv(sys.executable, [sys.executable] + sys.argv[1:])' \
			"$repo/ci/test/mutation-regrade-subject.py" \
			src/run-stub-mutations.py --subject src/alpha.txt
	) >"$work/out" 2>&1 &
	tool=$!
}

# wait_for <file> <seconds>: whether <file> appears in time.
wait_for() {
	local n=$(($2 * 10))
	while [ ! -e "$1" ] && [ "$n" -gt 0 ]; do
		sleep 0.1
		n=$((n - 1))
	done
	[ -e "$1" ]
}

# finish <seconds>: wait for the tool to exit and leave its status in $rc;
# one still running after <seconds> is killed and fails the case.
finish() {
	local n=$(($1 * 10))
	while tool_running && [ "$n" -gt 0 ]; do
		sleep 0.1
		n=$((n - 1))
	done
	if tool_running; then
		bad "$label: the tool was still running $1 s after the signal"
		kill -KILL "$tool" 2>/dev/null
	fi
	wait "$tool" 2>/dev/null
	rc=$?
	tool=""
}

# interrupt <label> <signal> <step> <target>: run the tool, and once the
# harness is in <step> (record or grade) send <signal> to <target>: the tool
# alone, or its whole process group.
interrupt() {
	label=$1
	local sig=$2 step=$3 target=$4 want terms f
	want=$((128 + $(kill -l "$sig")))
	reset
	if [ "$step" = record ]; then
		export STUB_RECORD_SLEEP=30 STUB_GRADE_SLEEP=0
		start_tool
		wait_for "$state/recorded" 30
	else
		export STUB_RECORD_SLEEP=0 STUB_GRADE_SLEEP=30
		start_tool
		wait_for "$state/grading" 30
	fi || {
		bad "$label: the harness never reached its $step step: $(cat "$work/out")"
		return
	}
	if grep -qxF "$now_alpha  src/alpha.txt" "$control" &&
		grep -qxF "$now_beta  src/beta.txt" "$control"; then
		ok "$label: both control lines are re-recorded when the signal is sent"
	else
		bad "$label: the control was not re-recorded, so the case proves nothing"
	fi
	if [ "$target" = group ]; then kill -s "$sig" -- "-$tool"; else kill -s "$sig" "$tool"; fi
	finish 60
	if [ "$rc" -eq "$want" ]; then ok "$label: the tool exits $rc"; else
		bad "$label: the tool exits $rc, wanted $want"
	fi
	if grep -qF 'nothing is paid' "$work/out"; then ok "$label: it says nothing is paid"; else
		bad "$label: it does not say that nothing is paid: $(cat "$work/out")"
	fi
	if cmp -s "$control" "$work/control.saved"; then
		ok "$label: the control is byte-identical to the saved copy"
	else
		bad "$label: the control differs from the saved copy:"
		diff "$work/control.saved" "$control" | sed 's/^/         /'
	fi
	if cmp -s "$ledger" "$work/ledger.saved"; then ok "$label: the ledger is untouched"; else
		bad "$label: the ledger changed"
	fi
	terms="$(cat "$state/sigterm" 2>/dev/null | wc -l | tr -d ' ')"
	if [ "$terms" -eq 1 ]; then ok "$label: the harness got SIGTERM once"; else
		bad "$label: the harness got SIGTERM $terms times, wanted once"
	fi
	if [ "$step" = grade ]; then
		if [ -e "$state/restored" ] && [ ! -e "$repo/src/alpha.txt.stubbak" ] &&
			[ "$(sha <"$repo/src/alpha.txt")" = "$now_alpha" ]; then
			ok "$label: the harness restored its subject in its own finally:"
		else
			bad "$label: the harness left its mutant or its backup (killed, or still running)"
		fi
	fi
	for f in "$state/record.pid" "$state/grade.pid"; do
		[ -s "$f" ] || continue
		if ours "$(cat "$f")"; then bad "$label: the harness ($(basename "$f" .pid)) outlived the tool"; else
			ok "$label: the harness ($(basename "$f" .pid)) did not outlive the tool"
		fi
	done
}

printf '\n  scenario: control, a run left alone\n'
label="(A)"
reset
export STUB_RECORD_SLEEP=0 STUB_GRADE_SLEEP=0
start_tool
finish 60
want_control="$work/control.paid"
{
	printf '# the bytes the stub arms were last graded at\n'
	printf '%s  src/alpha.txt\n' "$now_alpha"
	printf '%s  src/beta.txt\n' "$stale_beta"
} >"$want_control"
if [ "$rc" -eq 0 ] && cmp -s "$control" "$want_control" &&
	! grep -qF 'src/alpha.txt' "$ledger" && grep -qF 'src/beta.txt' "$ledger" &&
	[ -e "$state/restored" ] && [ "$(sha <"$repo/src/alpha.txt")" = "$now_alpha" ]; then
	ok "(A) exit 0: alpha alone is recorded and paid, beta still owed, the subject restored"
else
	bad "(A) the uninterrupted run did not pay alpha alone (exit $rc): $(cat "$work/out")"
fi

printf '\n  scenario: the tool alone is signalled in mid-grade\n'
interrupt "(B) SIGTERM" TERM grade tool
interrupt "(C) SIGHUP" HUP grade tool
interrupt "(D) SIGINT" INT grade tool

printf '\n  scenario: the tool alone is signalled during --record-control-hashes\n'
interrupt "(E) SIGTERM" TERM record tool

printf '\n  scenario: the whole process group is signalled in mid-grade\n'
interrupt "(F) SIGTERM" TERM grade group

echo
[ $fail -eq 0 ] && echo "mutation-regrade-subject-signal-test: all cases passed" || echo "mutation-regrade-subject-signal-test: FAILED"
exit $fail
