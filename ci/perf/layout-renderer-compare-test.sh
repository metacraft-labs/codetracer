#!/usr/bin/env bash
# The comparison script's own check: it must pass two equal renderers and fail
# a planted 20% regression (the twin that proves the gate can fail).
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "${tmp:?}"' EXIT
gen() { # <dir> <factor for B>
	python3 - "$1" "$2" <<'PY'
import json, random, sys
d, factor = sys.argv[1], float(sys.argv[2])
rng = random.Random(7)
for k in range(15):
    base = 100 * (1 + 0.3 * rng.random())  # host noise shared by the pair
    for slot, f in (("A", 1.0), ("B", factor)):
        noise = 1 + 0.01 * (rng.random() - 0.5)
        v = base * f * noise
        s = {"renderer": "goldenlayout" if slot == "A" else "native",
             "label": f"pair={k} slot={slot}", "heapUsedBytes": 1e7, "domNodes": 5000,
             "scenarios": {"T1": {"wallMs": v, "interaction": {"n": 10, "p50": v / 10, "p95": v / 5, "max": v / 4},
                                  "frame": {"n": 50, "p50": 16.7, "p95": 17.0, "max": 20},
                                  "droppedFrames": 0, "longTaskCount": 0, "longTaskMs": 0,
                                  "scriptMs": v / 2, "layoutMs": v / 8, "styleMs": v / 8, "paintMs": v / 16},
                           "P1": {"skipped": "not drawn yet"}}}
        open(f"{d}/{k}-{slot}.json", "w").write(json.dumps(s))
PY
}
mkdir -p "$tmp/same" "$tmp/slow"
gen "$tmp/same" 1.0
gen "$tmp/slow" 1.2
if python3 "$here/layout-renderer-compare.py" "$tmp/same" >/dev/null; then
	echo "ok: equal renderers pass"
else
	echo "FAIL: equal renderers did not pass"
	exit 1
fi
if python3 "$here/layout-renderer-compare.py" "$tmp/slow" >/dev/null; then
	echo "FAIL: a 20% regression passed"
	exit 1
fi
echo "ok: a 20% regression fails"
if grep -q '"T1"' "$tmp/slow/compare.json" && grep -q 'P1' "$tmp/slow/compare.json"; then
	echo "ok: skipped scenarios are reported"
else
	echo "FAIL: a skipped scenario is not reported"
	exit 1
fi
