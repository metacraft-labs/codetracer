#!/usr/bin/env bash
# The comparison script's own check, on synthetic samples: it must pass two
# equal renderers, fail a planted 20% regression in the gated measures (counts
# of work), pass a 20% difference in wall-clock or CPU time alone (reported,
# not gated: the operator's decision 2a), and report a skipped scenario.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "${tmp:?}"' EXIT
gen() { # <dir> <wall factor for B> <count factor for B> <cpu factor for B>
	python3 - "$1" "$2" "$3" "$4" <<'PY'
import json, random, sys
d, wall, work, cpu = sys.argv[1], float(sys.argv[2]), float(sys.argv[3]), float(sys.argv[4])
rng = random.Random(7)
for k in range(15):
    base = 100 * (1 + 0.3 * rng.random())  # host noise shared by the pair
    for slot, fw, fc, fu in (("A", 1.0, 1.0, 1.0), ("B", wall, work, cpu)):
        noise = 1 + 0.01 * (rng.random() - 0.5)
        v = base * fw * noise
        c = 100 * fc * noise
        u = 100 * fu * noise
        s = {"renderer": "goldenlayout" if slot == "A" else "native",
             "label": f"pair={k} slot={slot}", "heapUsedBytes": 1e7, "domNodes": 5000,
             "scenarios": {"T1": {"wallMs": v, "interaction": {"n": 10, "p50": v / 10, "p95": v / 5, "max": v / 4},
                                  "frame": {"n": 50, "p50": 16.7, "p95": 17.0, "max": 20},
                                  "droppedFrames": 0, "longTaskCount": 0, "longTaskMs": 0,
                                  "scriptMs": v / 2, "layoutMs": v / 8, "styleMs": v / 8, "paintMs": v / 16,
                                  "scriptCpuMs": u / 3, "layoutCpuMs": u / 9, "styleCpuMs": u / 9,
                                  "paintCpuMs": u / 20, "layoutCount": round(0.4 * c),
                                  "styleCount": round(0.6 * c), "paintCount": round(0.3 * c)},
                           "P1": {"skipped": "not drawn yet"}}}
        open(f"{d}/{k}-{slot}.json", "w").write(json.dumps(s))
PY
}
mkdir -p "$tmp/same" "$tmp/slow" "$tmp/wall" "$tmp/cpu"
gen "$tmp/same" 1.0 1.0 1.0
gen "$tmp/slow" 1.0 1.2 1.0
gen "$tmp/wall" 1.2 1.0 1.0
gen "$tmp/cpu" 1.0 1.0 1.2
if python3 "$here/layout-renderer-compare.py" "$tmp/same" >/dev/null; then
	echo "ok: equal renderers pass"
else
	echo "FAIL: equal renderers did not pass"
	exit 1
fi
if python3 "$here/layout-renderer-compare.py" "$tmp/slow" >/dev/null; then
	echo "FAIL: a 20% regression in counts of work passed"
	exit 1
fi
echo "ok: a 20% regression in counts of work fails"
if python3 "$here/layout-renderer-compare.py" "$tmp/wall" >/dev/null; then
	echo "ok: a difference in wall-clock time alone is reported, not gated"
else
	echo "FAIL: wall-clock time alone failed the gate"
	exit 1
fi
if python3 "$here/layout-renderer-compare.py" "$tmp/cpu" >/dev/null; then
	echo "ok: a difference in CPU time alone is reported, not gated"
else
	echo "FAIL: CPU time alone failed the gate"
	exit 1
fi
if grep -q '"T1"' "$tmp/slow/compare.json" && grep -q 'P1' "$tmp/slow/compare.json"; then
	echo "ok: skipped scenarios are reported"
else
	echo "FAIL: a skipped scenario is not reported"
	exit 1
fi
