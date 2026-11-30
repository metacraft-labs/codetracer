#!/usr/bin/env bash
# A mutation grade killed mid-arm leaves the tree at its sources.
#
# Every harness copies a file it mutates to `<file>.<tag>bak` and restores it
# in a `finally:`. Python's default SIGTERM and SIGHUP end the process without
# running `finally:`. On 2026-11-29 a disk guard's SIGTERM left plat59's
# mutant in runtime.nim, and the next grades refused the tree or could not
# build. `ci/lib/harness_guard.py`'s `refuse_undeclared_arms`, which every
# harness calls first, now turns both signals into SystemExit and refuses a
# tree that still holds a backup.
#
# A throwaway repository holds a copy of the guard and a harness shaped like
# the real ones: it backs a file up, writes its mutant, then sleeps inside the
# arm until it is killed. The cases:
#   (A) SIGTERM in mid-arm: the file is at its control bytes and no backup is left;
#   (B) SIGHUP likewise;
#   (C) a backup already present: the harness exits 2 before mutating
#       anything and prints the `mv` that restores the file;
#   (D) control: the same harness WITHOUT the guard call, killed the same way,
#       leaves the mutant and the backup, so (A) and (B) test a real mid-arm kill.
#
# Run: bash ci/test/harness-interrupt-restore-test.sh
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fail=0
ok() { printf '  ok   %s\n' "$1"; }
bad() {
	printf '  FAIL %s\n' "$1"
	fail=1
}

repo="$work/repo"
mkdir -p "$repo/ci/lib" "$repo/src"
cp "$ROOT/ci/lib/harness_guard.py" "$repo/ci/lib/"
printf 'subject = "control"\n' >"$repo/src/subject.nim"
cat >"$repo/src/run-fake-mutations.py" <<'PY'
import os, shutil, sys, time
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "ci" / "lib"))
from harness_guard import refuse_undeclared_arms
ARMS = [("M1", "subject = \"control\"", "subject = \"mutant\"")]
def main():
    if os.environ.get("FAKE_SKIP_GUARD") != "1":
        refused = refuse_undeclared_arms(sys.argv[1:], globals())
        if refused:
            return refused
    path = Path(__file__).with_name("subject.nim")
    for arm_id, find, replace in ARMS:
        bak = path.with_name(path.name + ".fakebak")
        shutil.copy2(path, bak)
        try:
            path.write_text(path.read_text().replace(find, replace, 1))
            Path(os.environ["FAKE_READY"]).write_text("mid-arm\n")
            time.sleep(60)
        finally:
            shutil.move(bak, path)
    return 0
sys.exit(main())
PY
git -C "$repo" init -q
git -C "$repo" -c user.email=t@example.invalid -c user.name=t add -A
git -C "$repo" -c user.email=t@example.invalid -c user.name=t -c commit.gpgsign=false commit -qm control
control="$(git -C "$repo" hash-object src/subject.nim)"

# kill_mid_arm <signal> [env...]: start the harness, wait until its mutant is
# written, send the signal, and wait for it to exit.
kill_mid_arm() {
	local sig=$1
	shift
	rm -f "$work/ready"
	env "$@" FAKE_READY="$work/ready" python3 "$repo/src/run-fake-mutations.py" >"$work/out" 2>&1 &
	local pid=$!
	for _ in $(seq 1 100); do
		[ -s "$work/ready" ] && break
		sleep 0.1
	done
	[ -s "$work/ready" ] || {
		bad "the harness never reached mid-arm"
		kill -KILL $pid
		return
	}
	grep -q mutant "$repo/src/subject.nim" || bad "the harness did not write its mutant"
	kill -"$sig" $pid
	wait $pid 2>/dev/null
	echo $? >"$work/rc"
}
at_control() { [ "$(git -C "$repo" hash-object src/subject.nim)" = "$control" ] && [ ! -e "$repo/src/subject.nim.fakebak" ]; }

printf '\n  scenario: interrupted mid-arm\n'
kill_mid_arm TERM
if at_control; then ok "(A) SIGTERM: the file is at its control bytes, no backup left (rc $(cat "$work/rc"))"; else
	bad "(A) SIGTERM left the tree mutated: $(cat "$repo/src/subject.nim")"
fi
kill_mid_arm HUP
if at_control; then ok "(B) SIGHUP: the file is at its control bytes, no backup left (rc $(cat "$work/rc"))"; else
	bad "(B) SIGHUP left the tree mutated: $(cat "$repo/src/subject.nim")"
fi

printf '\n  scenario: a backup an earlier kill left\n'
cp "$repo/src/subject.nim" "$repo/src/subject.nim.fakebak"
printf 'subject = "mutant"\n' >"$repo/src/subject.nim"
FAKE_READY="$work/ready" python3 "$repo/src/run-fake-mutations.py" >"$work/out" 2>&1
rc=$?
if [ $rc -eq 2 ]; then ok "(C) the harness refuses with exit 2"; else bad "(C) exit $rc, wanted 2"; fi
if grep -qF 'mv src/subject.nim.fakebak src/subject.nim' "$work/out"; then ok "(C) it prints the restore command"; else
	bad "(C) no restore command in: $(cat "$work/out")"
fi
if grep -q mutant "$repo/src/subject.nim" && [ -e "$repo/src/subject.nim.fakebak" ]; then ok "(C) it touched nothing"; else
	bad "(C) the refused run changed the tree"
fi
(cd "$repo" && mv src/subject.nim.fakebak src/subject.nim)

printf '\n  scenario: control, the harness without the guard\n'
kill_mid_arm TERM FAKE_SKIP_GUARD=1
if grep -q mutant "$repo/src/subject.nim" && [ -e "$repo/src/subject.nim.fakebak" ]; then
	ok "(D) without the guard the SIGTERM leaves the mutant and its backup"
else
	bad "(D) the unguarded harness restored anyway, so (A) and (B) prove nothing"
fi

echo
[ $fail -eq 0 ] && echo "harness-interrupt-restore-test: all cases passed" || echo "harness-interrupt-restore-test: FAILED"
exit $fail
