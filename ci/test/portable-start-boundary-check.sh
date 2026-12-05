#!/usr/bin/env bash
# portable-start-boundary-check.sh -- every committed Windows portable
# recording's START boundary is accepted by the ct-mcr this commit builds.
#
# A Windows portable recording (codetracer-example-recordings,
# mcr/windows-*/trace-portable.ct) carries `s0start.bin`: the state the
# export's emulator replay reached at the program's entry point, so a replay
# off Windows starts there instead of executing the recorder's stage-0
# runtime and the Windows loader first. A replay accepts the boundary only
# when its layout digest matches the engine state of the ct-mcr reading it,
# and that digest covers the engine's state TYPES, so any change to them
# invalidates every committed boundary. The replay then says
#
#   stage0 START boundary not used (written by a ct-mcr whose engine state
#   differs from this build's); the replay executes the runtime's bootstrap
#
# and still replays correctly, only 8 to 9 minutes slower to `main`. Nothing
# failed: replay/portable-windows-recording-replays timed out at its 300 s
# budget for the first location instead, and read as load (codetracer-pm
# issues/2026-12-03-five-single-scenario-desktop-reds-...). This check makes
# that drift fail by name: the fix is to regenerate the recordings with the
# pinned recorder (the example-recordings regen workflow).
#
# For each recording it starts the replay the way an export's capture does
# (`replay-worker --emulator --verify`) and reads stderr until the replay
# says whether it applied the boundary, then stops it: the verdict comes
# within the first seconds, long before the replay would finish.
#
# Usage: portable-start-boundary-check.sh <ct-mcr> <example-recordings dir>
# The Windows recordings resolve their system files from CT_CAS_REMOTES
# (the scenario stage sets it from CODETRACER_PRIVATE_RECORDINGS; so does
# this script when CT_CAS_REMOTES is unset).
# Exit 0: every recording's boundary applied. 1: one was not, or none was
# found. 2: usage.
set -uo pipefail

ctmcr="${1:-}"
recordings="${2:-}"
if [ -z "$ctmcr" ] || [ -z "$recordings" ]; then
	echo "usage: portable-start-boundary-check.sh <ct-mcr> <example-recordings dir>" >&2
	exit 2
fi
if [ -z "${CT_CAS_REMOTES:-}" ] && [ -n "${CODETRACER_PRIVATE_RECORDINGS:-}" ]; then
	CT_CAS_REMOTES="file://$CODETRACER_PRIVATE_RECORDINGS"
	export CT_CAS_REMOTES
fi
# How long to wait for the verdict line. The boundary is read before the
# replay executes anything, so this only bounds a replay that never says.
verdict_timeout="${CT_START_BOUNDARY_VERDICT_TIMEOUT:-300}"

checked=0
failed=0
for trace in "$recordings"/mcr/windows-*/trace-portable.ct; do
	[ -f "$trace" ] || continue
	checked=$((checked + 1))
	log="$(mktemp)"
	"$ctmcr" replay-worker --emulator --verify "$trace" >/dev/null 2>"$log" &
	pid=$!
	verdict=""
	for _ in $(seq 1 "$verdict_timeout"); do
		if grep -q '^stage0 START boundary applied' "$log"; then
			verdict=applied
			break
		fi
		if grep -q '^stage0 START boundary not used' "$log"; then
			verdict="$(grep -m1 '^stage0 START boundary not used' "$log")"
			break
		fi
		kill -0 "$pid" 2>/dev/null || break
		sleep 1
	done
	kill "$pid" 2>/dev/null
	wait "$pid" 2>/dev/null
	name="${trace#"$recordings"/}"
	if [ "$verdict" = applied ]; then
		echo "  ok   $name: its START boundary is applied"
	else
		failed=$((failed + 1))
		echo "  FAIL $name: ${verdict:-the replay never said whether it applied the START boundary}"
		tail -n 5 "$log" | sed 's/^/         /'
	fi
	rm -f "$log"
done

if [ "$checked" -eq 0 ]; then
	echo "FAIL: no mcr/windows-*/trace-portable.ct under $recordings; the check would pass on nothing"
	exit 1
fi
if [ "$failed" -ne 0 ]; then
	echo "$failed of $checked portable recording(s) carry a START boundary this ct-mcr refuses;"
	echo "regenerate them with the pinned recorder (codetracer-example-recordings regen-device-recordings.yml)"
	exit 1
fi
echo "all $checked portable recording(s) start from their START boundary"
