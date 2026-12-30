#!/usr/bin/env bash
# NOT-A-CI-GATE: a measurement driver run by hand through heavy.sh on a quiet host; it judges nothing CI could hold (the verdict is compare.py's, checked by layout-renderer-compare-test.sh).
# Run the layout-renderer performance samples as interleaved pairs, then compare.
#
#   ci/perf/layout-renderer-pairs.sh <out-dir> [pairs=15] [A=goldenlayout] [B=native] [layout=default]
#
# Each pair runs `layout-renderer-perf.spec.ts` twice, in fresh Electron
# processes, once per renderer; the order alternates (A B, B A, ...) so a drift
# of the host's load across the run lands on both sides equally. A = B =
# goldenlayout is the A/A calibration that measures the noise floor
# (codetracer-pm PLAT-104). <layout> is `default` (the shared default with its
# real panes) or `stress` (60 fixed-content bench panes); run each into its
# own <out-dir>. The samples, each run's Playwright log and the comparison
# (`compare.json`, `compare.html`) are written to <out-dir>.
#
# Run it through the heavy-job slot on a shared host, with nothing else in the
# slot. CPU frequency is pinned only where the host allows it (needs root); the
# governor in force is recorded in <out-dir>/host.txt either way. The process
# is bound to fixed cores when CT_PERF_CPUS is set (e.g. CT_PERF_CPUS=2-5).
#
# Needs: a built ct (CODETRACER_E2E_CT_PATH or the default build dir), the GUI
# test node_modules (src/tests/gui), and a display (DISPLAY or xvfb-run).
set -uo pipefail

out="${1:?usage: layout-renderer-pairs.sh <out-dir> [pairs] [A] [B] [layout]}"
pairs="${2:-15}"
a="${3:-goldenlayout}"
b="${4:-native}"
layout="${5:-default}"
root="$(cd "$(dirname "$0")/../.." && pwd)"
mkdir -p "$out"
out="$(cd "$out" && pwd)"

{
	echo "date: $(date -Is)"
	echo "commit: $(git -C "$root" rev-parse HEAD 2>/dev/null)"
	echo "A: $a  B: $b  pairs: $pairs  layout: $layout"
	echo "loadavg: $(cat /proc/loadavg 2>/dev/null)"
	echo "governor: $(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null || echo unknown)"
	echo "cpus: ${CT_PERF_CPUS:-unpinned}"
} >"$out/host.txt"

pin=()
if [ -n "${CT_PERF_CPUS:-}" ]; then
	pin=(taskset -c "$CT_PERF_CPUS")
fi

run_one() { # <pair> <slot> <renderer>
	local k="$1" slot="$2" r="$3"
	local json="$out/pair-$k-$slot.json"
	(
		cd "$root/src/tests/gui" || exit 1
		CT_LAYOUT_PERF_RENDERER="$r" CT_LAYOUT_PERF_OUT="$json" \
			CT_LAYOUT_PERF_LAYOUT="$layout" \
			CT_LAYOUT_PERF_LABEL="pair=$k slot=$slot layout=$layout" \
			"${pin[@]}" npx playwright test --workers=1 --retries=0 \
			tests/benchmarks/layout-renderer/layout-renderer-perf.spec.ts
	) >"$out/pair-$k-$slot.log" 2>&1
	local rc=$?
	echo "pair $k slot $slot ($r): rc=$rc"
	[ -f "$json" ] || echo "pair $k slot $slot: no sample written" >&2
}

for k in $(seq 1 "$pairs"); do
	if [ $((k % 2)) -eq 1 ]; then
		run_one "$k" A "$a"
		run_one "$k" B "$b"
	else
		run_one "$k" B "$b"
		run_one "$k" A "$a"
	fi
done

python3 "$root/ci/perf/layout-renderer-compare.py" "$out"
rc=$?
echo "compare rc=$rc ($out/compare.html)"
exit "$rc"
