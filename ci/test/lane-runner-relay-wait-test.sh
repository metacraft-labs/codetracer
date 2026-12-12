#!/usr/bin/env bash
# lane-runner-relay-wait-test.sh — ci/lib/run-nim-test-lane.sh ends when its
# files do, whatever else its shell started.
#
# The user-state sandbox's RunQuota relay (`_ct_uss_relay_start` in
# ci/lib/codetracer-home.sh) is a background job of the lane runner's own
# shell, and it exits only when that shell does (it polls its parent, and asks
# for PR_SET_PDEATHSIG). The runner used to end its file loop with a bare
# `wait`, which waits for EVERY job of the shell, the relay included: once a
# host had a RunQuota endpoint to relay (the host-wide runquotad, 2026-12-04),
# each lane run hung after its last file, each side waiting for the other
# (codetracer-pm issues/2026-12-04-the-nim-lane-runner-waits-forever-for-its-own-runquota-relay.md).
#
# This runs the real runner, from a scratch copy of ci/lib, on one file (after
# the `tui` lane's prerequisites gate, which every run of the lane runs first;
# a stub stands in for it), with a stub `nim` and with the sandbox replaced by
# a stand-in relay of the same shape: a background job of the runner's shell
# that exits only when its parent does. The run must end well inside the
# timeout, report its file, and leave the stand-in gone with the shell.
set -uo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
fail=0
ok() { echo "  ok   $*"; }
bad() {
	echo "  FAIL $*"
	fail=1
}

work="$(mktemp -d "${TMPDIR:-/tmp}/lane-relay-wait.XXXXXX")"
trap 'rm -rf "${work}"' EXIT
mkdir -p "${work}/ci" "${work}/bin" "${work}/src/frontend/tui/tests"
cp -r "${repo}/ci/lib" "${work}/ci/lib"

# The stand-in relay: started where the real one is, from
# ct_user_state_sandbox_enable, as a job of the runner's shell, and alive
# until that shell is gone. It records its pid so the test can look for it.
cat >>"${work}/ci/lib/codetracer-home.sh" <<'SH'

ct_user_state_sandbox_enable() {
	# Read here, as the real relay's owner is: in a background command's
	# arguments BASHPID would be the forked child's own pid.
	local owner="${BASHPID}"
	python3 -I -S -c 'import os, sys, time
parent = int(sys.argv[1])
while os.getppid() == parent:
    time.sleep(0.2)' "${owner}" </dev/null >/dev/null &
	echo "$!" >"${LANE_RELAY_PIDFILE}"
	return 1
}
SH

# A stub `nim`: `nim c ... -o:<out> <file>` writes an executable that passes.
cat >"${work}/bin/nim" <<'SH'
#!/usr/bin/env bash
out=""
for a in "$@"; do
	case "${a}" in -o:*) out="${a#-o:}" ;; esac
done
[ -n "${out}" ] || exit 0
mkdir -p "$(dirname "${out}")"
printf '#!/bin/sh\necho "[Suite] stub"\necho "  [OK] the stub case"\n' >"${out}"
chmod +x "${out}"
SH
chmod +x "${work}/bin/nim"
file=src/frontend/tui/tests/test_lane_relay_stub.nim
echo 'echo "stub"' >"${work}/${file}"
# The `tui` lane's prerequisites gate, which the runner runs before any other
# file of the lane (`test_lane_prerequisites_gate`) and refuses to do without;
# the stub `nim` makes it pass.
echo 'echo "stub"' >"${work}/src/frontend/tui/tests/test_tui_build_prerequisites.nim"

echo "the lane runner with a relay-shaped job in its shell"
pidfile="${work}/relay.pid"
start=$(date +%s)
out="$(cd "${work}" && LANE_RELAY_PIDFILE="${pidfile}" PATH="${work}/bin:${PATH}" \
	timeout 60 bash ci/lib/run-nim-test-lane.sh tui --file "${file}" 2>&1)"
rc=$?
took=$(($(date +%s) - start))
if [ "${rc}" = 124 ]; then
	bad "the runner was still waiting after 60 s (its relay-shaped job outlived its files)"
else
	ok "the runner ended in ${took} s (exit ${rc})"
fi
# A here-string: piped into `grep -q` under pipefail, a large report can turn
# a match into a miss (ci/test/grep-q-pipefail-gate.sh says how).
if grep -q "test_lane_relay_stub.nim" <<<"${out}"; then
	ok "it reported its file"
else
	bad "it did not report its file:"
	printf '%s\n' "${out}" | tail -15 | sed 's/^/       /'
fi
if [ -s "${pidfile}" ]; then
	relay="$(cat "${pidfile}")"
	for _ in $(seq 1 25); do
		kill -0 "${relay}" 2>/dev/null || break
		sleep 0.2
	done
	if kill -0 "${relay}" 2>/dev/null; then
		bad "the relay-shaped job ${relay} survived the runner"
		kill "${relay}" 2>/dev/null || :
	else
		ok "the relay-shaped job ended with the runner"
	fi
else
	bad "the stand-in relay never started (the runner no longer calls ct_user_state_sandbox_enable?)"
fi

if [ "${fail}" = 0 ]; then echo "lane-runner-relay-wait: ok"; else echo "lane-runner-relay-wait: FAILED"; fi
exit "${fail}"
