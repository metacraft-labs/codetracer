#!/usr/bin/env bash
# mutant-schemata-interrupt-test.sh — a schemata build killed mid-compile never
# leaves the tree planted unnoticed.
#
# `ci/lib/mutant_schemata.build` writes every arm's switch into the subjects
# for ONE compile, which under load runs for minutes: exactly where a disk
# guard's SIGTERM, a timeout or a host going down lands. Two contracts:
#
#   * SIGTERM (and SIGHUP; SIGINT is KeyboardInterrupt) mid-compile RESTORES:
#     the subject is back at its own bytes (SHA-256 compared), no marker is
#     left, and the process exits with 128 + the signal.
#   * SIGKILL, which nothing can catch, leaves the PLANTED MARKER
#     (`<file>.schematabak`, holding the original bytes), and the next grade's
#     guard (`harness_guard.refuse_interrupted_grade`) REFUSES to start, with
#     exit 2, and prints the restore.
#
# Run against a synthetic repository, so it touches nothing real.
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
cp "$ROOT/ci/lib/harness_guard.py" "$ROOT/ci/lib/mutant_schemata.py" "$repo/ci/lib/"
printf 'proc f(x: int): int =\n  result = x + 1\n' >"$repo/src/subject.nim"
git -C "$repo" init -q
git -C "$repo" add -A
git -C "$repo" -c user.email=t@t -c user.name=t commit -qm init
want="$(sha256sum "$repo/src/subject.nim" | cut -d' ' -f1)"

cat >"$repo/build.py" <<'PY'
import sys, time
from pathlib import Path
sys.path.insert(0, str(Path(__file__).parent / "ci" / "lib"))
import mutant_schemata as ms
repo = Path(__file__).parent
arms = [ms.Arm("M1", "src/subject.nim", "  result = x + 1", "  result = x + 2")]
def compile_cmd():
    print("compiling", flush=True)
    time.sleep(60)
    return True, ""
ms.build(repo, arms, compile_cmd)
PY

run_and_kill() { # signal
	rm -f "$work/out"
	python3 "$repo/build.py" >"$work/out" 2>&1 &
	local pid=$!
	for _ in $(seq 1 100); do
		grep -q compiling "$work/out" 2>/dev/null && break
		sleep 0.1
	done
	kill "-$1" "$pid"
	wait "$pid"
	echo $?
}

echo "SIGTERM mid-compile restores"
rc="$(run_and_kill TERM)"
got="$(sha256sum "$repo/src/subject.nim" | cut -d' ' -f1)"
if [ "$rc" = 143 ]; then ok "exited 143"; else bad "exited $rc, want 143"; fi
if [ "$got" = "$want" ]; then ok "the subject is at its own bytes"; else bad "the subject was left planted"; fi
if [ ! -e "$repo/src/subject.nim.schematabak" ]; then ok "no marker left"; else bad "a marker was left after a restore"; fi

echo "SIGKILL mid-compile leaves the marker, and the next grade refuses"
rc="$(run_and_kill KILL)"
if [ -e "$repo/src/subject.nim.schematabak" ]; then
	ok "the marker is left"
else
	bad "no marker: a planted tree would pass for a clean one"
fi
if grep -q 'ctMutant("M1")' "$repo/src/subject.nim"; then
	ok "(the subject is planted, as a SIGKILL leaves it)"
fi
refuse="$(cd "$repo" && python3 -c 'import sys; sys.path.insert(0,"ci/lib"); import harness_guard as g; raise SystemExit(g.refuse_interrupted_grade("."))' 2>&1)"
rrc=$?
if [ "$rrc" = 2 ]; then ok "the next grade refuses (exit 2)"; else bad "the next grade started over a planted tree (exit $rrc)"; fi
if printf '%s\n' "$refuse" | grep -q "schematabak"; then ok "it names the marker"; else bad "the refusal does not name the marker"; fi

if [ "$fail" = 0 ]; then echo "mutant-schemata-interrupt: ok"; else echo "mutant-schemata-interrupt: FAILED"; fi
exit "$fail"
