#!/usr/bin/env bash
#
# plat18-dev-loop.sh — Uniform-WASM-Core.md §4 metric 7 and §5's fifth
# criterion: "the developer loop does not get materially slower".
#
# ## WHAT A DEVELOPER LOOP IS, HERE — AND WHY THAT IS A PROXY
#
# One edit, one suite, compiled and run. Not the whole lane: a developer
# waiting on `just test-vm-unit` is waiting on seventy-seven suites and would
# be doing that on any backend, and the number that decides whether a backend
# is tolerable to work in is the one paid per edit.
#
# **§4 METRIC 7 DOES NOT SAY THAT.** It reads "time to run the *full ViewModel
# suite* | Developer feedback loop", and §6 step 3 repeats it. This script
# redefines the metric's subject in its own header, which is the thing a
# header is least able to do honestly: the reader who came from §4 believes
# they are reading metric 7. So what this measures is a PROXY for metric 7 and
# is labelled one, and the metric's own quantity — the LANE — was measured
# separately rather than extrapolated. On one host, one afternoon, three lanes
# cold on one fresh `CT_NIM_CACHE_ROOT`:
#
#   | lane                | files | cold  | s/file |
#   |---------------------+-------+-------+--------|
#   | `vm-unit-js`        |    66 |  76 s |   1.15 |
#   | `vm-unit` (native C)|    77 | 279 s |   3.62 |
#   | `vm-unit-wasm`      |    71 | 628 s |   8.85 |
#
# **8.26x by lane and 7.68x per file**, against this script's ~3.1x. The js
# column cross-checks — this script's own per-suite median times 66 lands on
# the measured js lane — so the proxy is sound on the js side and the wasm
# side is about 2.3x worse at lane scale than the small suite it chose. The
# lane figures are the ones §5's fifth criterion is applied to; this script's
# ratio is reported beside them and is not a substitute for them.
#
# Reproduce the lanes with `ci/lib/run-nim-test-lane.sh` directly. Do not go
# through `just test-vm-*`: those depend on `vm-test-prereqs`, which needs a
# `tailwindcss` this workspace's `isonim/node_modules` does not have.
#
# ## INTERLEAVED, AND WHY
#
# The three backends are compiled and run back to back inside one repetition,
# and the repetition is repeated. Verification-Harness-Traps.md §12a: an
# absolute timing on a loaded host is a coin flip — this campaign has measured
# load 60 on 24 CPUs — so the quantity published is the RATIO between arms
# measured under the same scheduler, and every arm's own median, min and max
# are printed beside it so a reader can see the spread rather than a point.
#
# ## THE GATE IS ON CPU TIME, NOT WALL TIME
#
# The regression gate (contract 2) compares the CPU each loop costs — user+sys
# of the arm and every process it waits for, read with bash's `time` on the
# arm's subshell — not its wall clock. Interleaving was not enough: the two
# loops parallelise differently (the wasm arm compiles a hundred C units
# through emcc, the js arm emits one file), so the wall ratio moves with how
# many cores the host has free and how many jobs the compiler may run. On one
# tree (0dd7194d23a), 2026-11-27/28, the wall ratio read 5.14x (Nim
# parallelBuild 1, load ~105), under 5.0 (default parallelism on 6 cores, load
# ~112) and 9.94x (parallelBuild 4 on 6 cores, load ~138): the gate passed and
# failed the same bytes. The CPU ratio on that tree, 2026-11-28:
#
#   | condition                              | load | js cpu | wasm cpu | ratio |
#   |----------------------------------------+------+--------+----------+-------|
#   | parallelBuild 4, 6 cores               |   89 | 3562   | 21073    | 5.92x |
#   | parallelBuild 1, 6 cores               |   73 | 3520   | 20022    | 5.69x |
#   | parallelBuild 4, 2 cores, nice 19      |   68 | 3650   | 23035    | 6.31x |
#   | REGRESSION: wasm link + Asyncify, -O3  |   68 | 3490   | 39884    | 11.43x |
#
# (cpu in ms, one repetition's median of three). The wall ratio of the
# regressed run was 4.33x — inside the range the healthy tree's wall ratio
# wandered over — so a wall-time gate could not have told it from noise; the
# CPU gate does. No idle-host figure exists: this host never fell below load
# 68 in the measurement window, which is why the table spans parallelism and
# core count instead.
#
# THAT WAS AGAINST `nim js`, AND IT WAS NOT LOAD-ROBUST. The limit was 8.0x
# on wasm/js CPU, set from the table above. On a quiet CI runner a healthy
# tree read 8.55x (load 34-41) and 10.19x (load 21). Since 2026-12-03 the gate
# divides by NATIVE's CPU instead, and the js figure is reported beside it:
# contract 2 below has the measurements and the reason. It is a regression
# gate, not §5's criterion; that one stays on wall time below, because it is
# about how an edit feels, and it is reported rather than gated.
#
# ## THE CACHE IS CLEARED PER ARM PER REPETITION
#
# A developer's edit invalidates the module they edited and everything
# downstream of it, so a warm-cache figure measures the wrong thing on the
# first run after an edit and the right thing never. Clearing the whole
# nimcache over-states every arm equally, which is the honest direction for a
# comparison: it is the same work on all three.
#
# ## THE SUBJECT IS NAMED, AND IT IS A CLAIM (trap 6)
#
# `test_async_compat_wasm_arm.nim` — PLAT-17's own new suite, 12 cases / 23
# assertions, identical on all three backends and in every one of the three
# lanes. A suite that ran a different number of cases on one backend would
# make this a comparison of two different amounts of work.
#
# Exit 0 if every arm built, ran and reported its cases; 1 otherwise; 2 if a
# tool is missing — a failure, never a skip.

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${repo_root}" || exit 2

SUITE="${CT_P18_DEV_SUITE:-src/frontend/viewmodel/tests/unit/test_async_compat_wasm_arm.nim}"
REPS="${CT_P18_DEV_REPS:-3}"
out_dir="${CT_P18_DEV_OUT:-${repo_root}/test-logs/plat18-dev-loop}"

failures=0
fail() {
	echo "  FAIL: $*"
	failures=$((failures + 1))
}
ok() { echo "  ok: $*"; }

for tool in nim emcc node; do
	command -v "${tool}" >/dev/null 2>&1 || {
		echo "ERROR: ${tool} is not on PATH; run inside this repo's dev shell." >&2
		exit 2
	}
done
[ -f "${SUITE}" ] || {
	echo "ERROR: the subject suite ${SUITE} does not exist." >&2
	exit 2
}

rm -rf "${out_dir}"
mkdir -p "${out_dir}"

echo "=== PLAT-18: the developer loop, one suite, three backends ==="
echo "    suite=${SUITE} repetitions=${REPS}"
echo "    host: cpus=$(nproc 2>/dev/null || echo '?') load=$(cut -d' ' -f1-3 /proc/loadavg 2>/dev/null || echo '?')"
echo

now_ms() { date +%s%3N; }

declare -A samples cpu cases_of
for arm in native js wasm; do
	samples["${arm}"]=""
	cpu["${arm}"]=""
done

for rep in $(seq 1 "${REPS}"); do
	for arm in native js wasm; do
		cache="${out_dir}/${arm}-${rep}"
		rm -rf "${cache}"
		t0="$(now_ms)"
		# CPU TIME, NOT ONLY WALL TIME: `time` on the subshell reports the
		# user+sys of every process the arm waited for (nim, cc/emcc, the
		# linker, node), so a busy host that stretches the wall clock leaves
		# this figure almost where it was ("THE GATE IS ON CPU TIME", in the header).
		TIMEFORMAT='%3U %3S'
		{ time (
			case "${arm}" in
			native)
				nim c --hints:off --warnings:off --mm:orc \
					--path:src/frontend/viewmodel \
					--nimcache:"${cache}" -o:"${cache}.bin" "${SUITE}" \
					>"${cache}.log" 2>&1 && "${cache}.bin" >>"${cache}.log" 2>&1
				;;
			js)
				nim js -d:nodejs --hints:off --warnings:off \
					--path:src/frontend/viewmodel \
					--nimcache:"${cache}" -o:"${cache}.js" "${SUITE}" \
					>"${cache}.log" 2>&1 && node "${cache}.js" >>"${cache}.log" 2>&1
				;;
			wasm)
				nim c --hints:off --warnings:off \
					--cpu:wasm32 --os:linux -d:emscripten \
					--cc:clang --clang.exe:emcc --clang.linkerexe:emcc \
					--mm:orc --threads:off \
					--passL:-sSTACK_SIZE=8388608 \
					--passL:-sNODERAWFS=1 \
					--passL:-sALLOW_MEMORY_GROWTH=1 \
					--passL:-sEXIT_RUNTIME=1 \
					--path:src/frontend/viewmodel \
					--nimcache:"${cache}" -o:"${cache}.js" "${SUITE}" \
					>"${cache}.log" 2>&1 && node "${cache}.js" >>"${cache}.log" 2>&1
				;;
			esac
		) } 2>"${cache}.cpu"
		rc=$?
		t1="$(now_ms)"
		if [ "${rc}" -ne 0 ]; then
			fail "${arm} rep ${rep}: compile or run exited ${rc}"
			tail -10 "${cache}.log" >&2
			continue
		fi
		samples["${arm}"]="${samples[${arm}]} $((t1 - t0))"
		cpu_ms="$(awk 'END{printf "%d", ($1 + $2) * 1000}' "${cache}.cpu")"
		cpu["${arm}"]="${cpu[${arm}]} ${cpu_ms}"
		# THE CASE COUNT IS READ FROM THE RUN, NOT ASSUMED. A backend that ran
		# fewer cases took less time for a reason that is not about the
		# backend, and this is where that would show.
		cases_of["${arm}"]="$(grep -c '\[OK\]' "${cache}.log")"
	done
done

# The samples arrive as one space-separated string per arm. `tr` rather than an
# unquoted expansion: word splitting would do the same job and shellcheck is
# right that it is the wrong tool — a sample list is data, and data that
# depends on IFS and on globbing is data with two extra ways to be wrong.
_lines() { printf '%s' "$1" | tr ' ' '\n' | grep -v '^$'; }
median() {
	_lines "$1" | sort -n | awk '{a[NR]=$1} END{print (NR ? a[int((NR+1)/2)] : 0)}'
}
minv() { _lines "$1" | sort -n | head -1; }
maxv() { _lines "$1" | sort -n | tail -1; }

echo
printf '  %-10s %-12s %-10s %-10s %-12s %-10s\n' backend "median ms" "min" "max" "median cpu ms" "[OK] cases"
for arm in native js wasm; do
	printf '  %-10s %-12s %-10s %-10s %-12s %-10s\n' "${arm}" \
		"$(median "${samples[${arm}]}")" "$(minv "${samples[${arm}]}")" \
		"$(maxv "${samples[${arm}]}")" "$(median "${cpu[${arm}]}")" \
		"${cases_of[${arm}]:-<none>}"
done
echo

# --- contract 1: the same work on every arm ---------------------------------
#
# FIRST, and the ratio below is gated on it. A backend that ran a different
# number of cases was doing different work, and a ratio between two different
# amounts of work is not a comparison of backends (§10's assertion that cannot
# fail, wearing a stopwatch).
same_work=1
ref="${cases_of[native]:-0}"
for arm in js wasm; do
	if [ "${cases_of[${arm}]:-0}" != "${ref}" ]; then
		fail "${arm} reported ${cases_of[${arm}]:-0} [OK] case(s) against native's ${ref}"
		same_work=0
	fi
done
if [ "${ref}" = "0" ]; then
	fail "native reported 0 [OK] cases — there is no loop here to time"
	same_work=0
fi
if [ "${same_work}" -eq 1 ]; then
	ok "all three backends ran ${ref} case(s) — the same work"
fi

# --- contract 2: the loop is not materially slower under WASM ---------------
if [ "${same_work}" -eq 0 ] || [ "${failures}" -ne 0 ]; then
	echo "  skipped: the wasm/native developer-loop ratio — contract 1 says the three" \
		"arms did not do the same work"
else
	n="$(median "${samples[native]}")"
	j="$(median "${samples[js]}")"
	w="$(median "${samples[wasm]}")"
	jc="$(median "${cpu[js]}")"
	nc="$(median "${cpu[native]}")"
	wc="$(median "${cpu[wasm]}")"
	# THE REGRESSION LIMIT IS LOOSE ON PURPOSE. It is not §5's criterion —
	# that is reported below — it is the value above which something has
	# broken rather than merely got slower, on the CPU each loop costs
	# ("THE GATE IS ON CPU TIME" in the header says how it was derived).
	limit="${CT_P18_DEV_MAX:-2.2}"
	# AGAINST NATIVE'S CPU, NOT `nim js`'s (re-based 2026-12-03). §5 asks
	# whether adopting the wasm core makes the loop worse than `nim js`, and
	# that comparison is still printed below and in the line this contract
	# writes. But it cannot be a gate: the two loops are different kinds of
	# work. The js arm is one single-threaded compile and emits one file; the
	# wasm and native arms each compile about a hundred C units in parallel.
	# Contention inflates a single-threaded process's CPU time and leaves a
	# parallel C build's roughly where it was. So the wasm/js ratio fell as
	# the host got busier and rose as it got quieter, while the wasm loop's
	# own cost did not move:
	#
	#   | where, when                  | load   | js cpu | native cpu | wasm cpu | wasm/js | wasm/native |
	#   |------------------------------+--------+--------+------------+----------+---------+-------------|
	#   | CI 47040486993, 2026-12-03   | 21     | 1988   | 10238      | 20255    | 10.19x  | 1.98x       |
	#   | CI 46568972886, 2026-12-01   | 34-41  | 2667   | 12855      | 22810    | 8.55x   | 1.77x       |
	#   | gpu-server-001, 2026-12-02   | 104    | 3233   | 12157      | 20607    | 6.37x   | 1.70x       |
	#   | gpu-server-001, 2026-11-28   | 68-89  | ~3500  | (not kept) | 20022-23035 | 5.69-6.31x | -      |
	#   | REGRESSION, 2026-11-28       | 68     | 3490   | (not kept) | 39884    | 11.43x  | -           |
	#
	# (cpu in ms; each a median of three repetitions.) The old 8.0x limit was
	# set from the 68-89 rows alone, "no idle-host figure exists", and the
	# first two CI runs on a quiet runner read 8.55x and 10.19x on a healthy
	# tree. Native's loop is the same shape of work as wasm's, so the
	# wasm/native ratio held at 1.70-1.98x from load 21 to load 104. The
	# regression doubled the wasm loop's CPU and would read about 3.3x or more.
	#
	# THE LIMIT IS 2.2x, chosen from these readings, 2026-12-03:
	#
	#   | tree                                   | load    | native cpu | wasm cpu | wasm/native |
	#   |----------------------------------------+---------+------------+----------+-------------|
	#   | healthy, gpu-server-001                | 14-25   | 9849       | 18375    | 1.87x       |
	#   | healthy, the four rows above           | 21-104  | 10238-12855| 20255-22810 | 1.70-1.98x |
	#   | wasm C compiles at -O3 -g (+40% wasm)  | 102     | 12378      | 28912    | 2.34x       |
	#   | wasm loop doubled (synthetic, 11-28's size) | 64-93 | 11795  | 41559    | 3.52x       |
	#
	# The healthy ratio rises as the host gets quieter: 1.70x at load 104 and
	# 1.98x at load 21, the highest healthy reading. 2.2x is about 11% above
	# it. That is enough to pass a quiet host and fails a wasm-only slowdown
	# of 40%, which the -O3 -g run read at 2.34x on a busy host and would read
	# higher on a quiet one. A doubled wasm loop is far past it. A reading
	# between 2.0x and 2.2x on a healthy tree means the band moved: measure
	# the band again before moving the limit.
	verdict="$(awk -v n="${nc}" -v w="${wc}" -v lim="${limit}" 'BEGIN{
		if (n + 0 <= 0) { print "NOBASE 0"; exit }
		r = (w + 0) / (n + 0);
		printf "%s %.2f\n", (r <= lim + 0 ? "OK" : "SLOW"), r
	}')"
	read -r kind ratio <<<"${verdict}"
	vsjs="$(awk -v j="${jc}" -v w="${wc}" 'BEGIN{ if (j + 0 > 0) printf "%.2f", (w + 0) / (j + 0); else print "n/a" }')"
	case "${kind}" in
	OK) ok "one edit-compile-run costs ${ratio}x native's CPU under wasm (regression limit ${limit}x); cpu native ${nc} ms, wasm ${wc} ms, js ${jc} ms (wasm/js ${vsjs}x, reported, not gated); wall native ${n} ms, js ${j} ms, wasm ${w} ms" ;;
	SLOW) fail "one edit-compile-run costs ${ratio}x native's CPU under wasm, above the ${limit}x regression limit (cpu native ${nc} ms, wasm ${wc} ms, js ${jc} ms; wasm/js ${vsjs}x; wall native ${n} ms, wasm ${w} ms)" ;;
	*) fail "the native loop's CPU median was ${nc} ms — too short to divide by" ;;
	esac

	# --- and, SEPARATELY, §5's criterion ---------------------------------
	#
	# TWO THRESHOLDS, AND THEY ARE NOT THE SAME KIND OF THING. The contract
	# above is a REGRESSION GATE: loose, CI-facing, and there to catch a
	# blow-up. The line below is Uniform-WASM-Core.md §5's fifth adopt
	# condition — "the developer loop does not get materially slower" — turned
	# into a number, and it is REPORTED rather than gated.
	#
	# The distinction is the whole reason there are two. A decision criterion
	# wired into CI reddens every day and trains the next person to re-run it
	# (§12a, on exactly this shape); and a criterion whose threshold is chosen
	# AFTER the measurement is the defect this milestone was warned about —
	# a measurement that flatters the option the author has invested in. So
	# the criterion's number is stated as a judgement with its reasoning, the
	# measurement is printed beside it, and a reader who disagrees with the
	# judgement can see the figure it was applied to.
	#
	# 2.0x, because the loop being compared is 1.3 s: at 2x it becomes 2.6 s,
	# which is the region where an edit-run cycle stops feeling immediate.
	# The threshold was stated before the run, the run came out above it, and
	# the criterion is recorded as NOT met rather than re-tuned.
	#
	# NO MEASURED RATIO IS QUOTED IN THIS COMMENT, and that is §12b rather
	# than reticence. The figure this paragraph used to carry (3.01x) was
	# already stale when it was read: the same quantity reads 3.09x in the
	# milestone and 3.29x in an independent re-measurement, so a constant
	# typed here is a third value for one figure with nothing able to notice
	# the disagreement. The run prints `PLAT18-DEV-CRITERION … ratio=` on
	# every invocation; that line is the figure.
	crit="${CT_P18_DEV_CRITERION:-2.0}"
	cv="$(awk -v j="${j}" -v w="${w}" -v c="${crit}" 'BEGIN{
		r = (w + 0) / (j + 0);
		printf "%s %.2f\n", (r <= c + 0 ? "met" : "NOT-MET"), r
	}')"
	read -r cverdict cratio <<<"${cv}"
	echo "  PLAT18-DEV-CRITERION ${cverdict} ratio=${cratio} threshold=${crit}" \
		"js_median_ms=${j} wasm_median_ms=${w} native_median_ms=${n}" \
		'— Uniform-WASM-Core.md §5, "the developer loop does not get' \
		'materially slower"; REPORTED, not gated'
fi

echo
if [ "${failures}" -ne 0 ]; then
	echo "plat18-dev-loop: ${failures} failure(s)"
	exit 1
fi
echo "plat18-dev-loop: all contracts hold"
exit 0
