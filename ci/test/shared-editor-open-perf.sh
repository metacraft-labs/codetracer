#!/usr/bin/env bash
#
# shared-editor-open-perf.sh — the perf lane for the desktop's 1 s open
# budget: the shared editor opens 100,000 lines within 1 s, timed in a real
# page in headless Chromium.
#
# WHY A LANE OF ITS OWN
# ---------------------
# A page has no CPU clock, so the budget is checked in wall-clock time, and
# a loaded host inflates it: the same open has measured 297 ms and 10.9 s
# on one 24-core host at loads of 38 to 115. A suite that a train or a
# pull request gates on cannot carry that check, because it would fail on
# any busy runner. The gating suite (`shared_editor_chromium_test.nim`)
# asserts the open's WORK instead, which load cannot change: no step of the
# idle prepare inside the open, and only the viewport's lines measured and
# drawn. This lane checks the TIME.
#
# CPU-GATED BY WAITING, NOT BY FAILING
# ------------------------------------
# It measures only while the 1-minute load average is at or below the core
# count. Above that it waits and tries again. The page itself re-reads the
# load before and after each open and refuses (exit 3) when it rose. The
# waiting stops at a deadline. Only then is the result NOT MEASURED, and
# NOT MEASURED fails the lane like a miss, never passes it.
#
# Usage:  bash ci/test/shared-editor-open-perf.sh
#   CT_OPEN_PERF_DEADLINE_S  how long to wait for a quiet CPU (default 3600)
#   CT_OPEN_PERF_POLL_S      how often to look (default 30)
# Exit:   0 every open within 1 s; 1 an open over 1 s, or NOT MEASURED at
#         the deadline; 2 could not run.

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && cd .. && pwd)"
# shellcheck source=ci/lib/nim-cache-root.sh
# shellcheck disable=SC1091 # resolved at runtime from the checkout root
source "${repo_root}/ci/lib/nim-cache-root.sh"
cd "${repo_root}" || exit 2

deadline_s="${CT_OPEN_PERF_DEADLINE_S:-3600}"
poll_s="${CT_OPEN_PERF_POLL_S:-30}"
cache="$(ct_nim_cache_root "${repo_root}")/shared-editor-open-perf"
rm -rf "${cache}"
mkdir -p "${cache}"

for tool in node nim; do
	command -v "${tool}" >/dev/null 2>&1 || {
		echo "shared-editor-open-perf.sh: no '${tool}' on PATH." >&2
		echo "  remedy: run inside the dev shell (direnv exec ${repo_root} ...)" >&2
		exit 2
	}
done

# The runner needs a display on Linux; xvfb-run supplies one when present.
run_page=(node src/frontend/tests/chromium-run.mjs)
if [ "$(uname -s)" = Linux ] && [ -z "${DISPLAY:-}" ]; then
	command -v xvfb-run >/dev/null 2>&1 || {
		echo "shared-editor-open-perf.sh: no DISPLAY and no xvfb-run." >&2
		exit 2
	}
	run_page=(xvfb-run -a "${run_page[@]}")
fi

load_per_core() {
	node -e 'const os = require("os"); console.log((os.loadavg()[0] / Math.max(1, os.cpus().length)).toFixed(2))'
}
quiet() { # load per core at or below 1
	node -e 'const os = require("os"); process.exit(os.loadavg()[0] <= Math.max(1, os.cpus().length) ? 0 : 1)'
}

echo "=== the shared editor opens 100,000 lines within 1 s (perf lane) ==="
if ! nim js -d:ctRenderer -d:chronicles_enabled=off \
	--hints:off --warnings:off --path:src --path:src/frontend/viewmodel \
	--nimcache:"${cache}/nimcache" \
	-o:"${cache}/open-perf.js" src/frontend/tests/shared_editor_open_perf_chromium_test.nim \
	>"${cache}/build.log" 2>&1 || [ ! -s "${cache}/open-perf.js" ]; then
	echo "  the page did not build; see ${cache}/build.log" >&2
	tail -20 "${cache}/build.log" >&2
	exit 2
fi

start=$(date +%s)
attempt=0
while :; do
	now=$(date +%s)
	if [ $((now - start)) -ge "${deadline_s}" ]; then
		echo "  [FAILED] NOT MEASURED: the load stayed above one task per core for ${deadline_s} s (now $(load_per_core) per core; ${attempt} attempts)"
		exit 1
	fi
	if ! quiet; then
		echo "  waiting: load $(load_per_core) per core"
		sleep "${poll_s}"
		continue
	fi
	attempt=$((attempt + 1))
	log="${cache}/attempt-${attempt}.log"
	"${run_page[@]}" "${cache}/open-perf.js" >"${log}" 2>&1
	rc=$?
	cat "${log}"
	case "${rc}" in
	0) exit 0 ;;
	3)
		echo "  attempt ${attempt}: the load rose during the measurement; waiting"
		sleep "${poll_s}"
		;;
	*) exit 1 ;;
	esac
done
