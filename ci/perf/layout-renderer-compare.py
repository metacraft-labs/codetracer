#!/usr/bin/env python3
"""Paired comparison of the two layout renderers' performance samples.

Reads the JSON samples `layout-renderer-perf.spec.ts` writes (one per run,
labelled `pair=<k> slot=<A|B>` by `layout-renderer-pairs.sh`) and, per
scenario and metric, computes the paired ratio B/A, its median and a 95%
bootstrap confidence interval (10,000 resamples, fixed seed), and a verdict:

  fail       the interval's LOWER bound exceeds 1 + tolerance: B is slower
             than A by more than the tolerance, beyond the noise;
  pass       otherwise;
  noisy      a pass whose interval half-width exceeds tolerance / 2, so the
             run cannot tell a tolerance-sized regression from noise; it
             needs more pairs (never a wider tolerance);
  baseline   only one renderer ran the scenario (the other skipped it).

Slot A is the reference (GoldenLayout), slot B the candidate (native). An
A/A calibration run puts GoldenLayout in both slots; its half-widths are the
noise floor the tolerance is justified from (codetracer-pm PLAT-104).

Usage:
  layout-renderer-compare.py <samples-dir> [--tolerance 0.05] [--out <prefix>]
Writes <prefix>.json and <prefix>.html (default: <samples-dir>/compare).
Exit status: 0 when nothing fails, 1 when a gated metric fails, 2 on bad input.
"""

import argparse
import html
import json
import random
import statistics
import sys
from pathlib import Path

# The metrics the gate holds; the others are reported only. Counts of work
# only (the operator's decision 2a, codetracer-pm PLAT-104): how many layouts
# and style recalculations Blink ran (`Performance.getMetrics`), how many
# paints the trace saw, and the DOM's node count, all read from outside the
# app through the DevTools protocol, so neither renderer carries code for
# them. Times — CPU and wall-clock — are measured and reported, not gated: on
# a loaded host even the main thread's CPU time moved by more than the 5%
# tolerance between two runs of the same renderer. The long-task count is a
# count of tasks over 50 ms, so a time in disguise; the heap is memory, not
# work. Both are reported.
GATED = {
    "layoutCount", "styleCount", "paintCount", "run.domNodes",
}
REPORTED = GATED | {
    "scriptCpuMs", "layoutCpuMs", "styleCpuMs", "paintCpuMs",
    "longTaskCount", "run.heapUsedBytes",
    "wallMs", "interaction.p50", "interaction.p95", "interaction.max",
    "frame.p50", "frame.p95", "frame.max", "droppedFrames", "longTaskMs",
    "scriptMs", "layoutMs", "styleMs", "paintMs",
}
RESAMPLES = 10_000
SEED = 20261202


def parse_label(label):
    out = {}
    for part in (label or "").split():
        if "=" in part:
            k, v = part.split("=", 1)
            out[k] = v
    return out


def flatten(sample):
    """{(scenario, metric): value} for one run; skipped scenarios -> None."""
    flat = {}
    for sid, res in sample.get("scenarios", {}).items():
        if "skipped" in res:
            flat[(sid, None)] = None
            continue
        for k, v in res.items():
            if isinstance(v, dict):
                for kk in ("p50", "p95", "max"):
                    if kk in v and v.get("n", 1) > 0:
                        flat[(sid, f"{k}.{kk}")] = float(v[kk])
            elif isinstance(v, (int, float)):
                flat[(sid, k)] = float(v)
    flat[("run", "run.heapUsedBytes")] = float(sample.get("heapUsedBytes", 0))
    flat[("run", "run.domNodes")] = float(sample.get("domNodes", 0))
    return flat


def bootstrap_ci(ratios, rng):
    n = len(ratios)
    meds = []
    for _ in range(RESAMPLES):
        meds.append(statistics.median(ratios[rng.randrange(n)] for _ in range(n)))
    meds.sort()
    return meds[int(0.025 * RESAMPLES)], meds[int(0.975 * RESAMPLES) - 1]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("samples")
    ap.add_argument("--tolerance", type=float, default=0.05)
    ap.add_argument("--out")
    args = ap.parse_args()
    d = Path(args.samples)
    pairs = {}
    for f in sorted(d.glob("*.json")):
        if f.name.startswith("compare"):
            continue
        s = json.loads(f.read_text())
        lab = parse_label(s.get("label", ""))
        if "pair" not in lab or lab.get("slot") not in ("A", "B"):
            print(f"skipping {f.name}: no pair/slot label", file=sys.stderr)
            continue
        pairs.setdefault(lab["pair"], {})[lab["slot"]] = s
    complete = {k: v for k, v in pairs.items() if "A" in v and "B" in v}
    if not complete:
        print("no complete pairs", file=sys.stderr)
        return 2
    renderers = {
        "A": sorted({v["A"]["renderer"] for v in complete.values()}),
        "B": sorted({v["B"]["renderer"] for v in complete.values()}),
    }
    rng = random.Random(SEED)
    rows = []
    keys = set()
    flats = {k: (flatten(v["A"]), flatten(v["B"])) for k, v in complete.items()}
    for fa, fb in flats.values():
        keys |= {k for k in fa if k[1] is not None} | {k for k in fb if k[1] is not None}
    skipped = {}
    for fa, fb in flats.values():
        for (sid, m), v in list(fa.items()) + list(fb.items()):
            if m is None:
                skipped[sid] = True
    for sid, metric in sorted(keys):
        if metric not in REPORTED:
            continue
        a_vals, b_vals, ratios = [], [], []
        for fa, fb in flats.values():
            a = fa.get((sid, metric))
            b = fb.get((sid, metric))
            if a is not None:
                a_vals.append(a)
            if b is not None:
                b_vals.append(b)
            if a is None or b is None:
                continue
            if a == 0 and b == 0:
                ratios.append(1.0)
            elif a > 0:
                ratios.append(b / a)
        row = {
            "scenario": sid, "metric": metric, "gated": metric in GATED,
            "pairs": len(ratios),
            "medianA": statistics.median(a_vals) if a_vals else None,
            "medianB": statistics.median(b_vals) if b_vals else None,
        }
        if len(ratios) < 3:
            row.update(ratio=None, ciLow=None, ciHigh=None, verdict="baseline")
        else:
            lo, hi = bootstrap_ci(ratios, rng)
            med = statistics.median(ratios)
            verdict = "pass"
            if lo > 1 + args.tolerance:
                verdict = "fail"
            elif (hi - lo) / 2 > args.tolerance / 2:
                verdict = "noisy"
            row.update(ratio=med, ciLow=lo, ciHigh=hi, verdict=verdict)
        rows.append(row)
    result = {
        "tolerance": args.tolerance, "pairs": len(complete), "renderers": renderers,
        "resamples": RESAMPLES, "seed": SEED, "rows": rows,
        "skippedScenarios": sorted(skipped),
    }
    prefix = Path(args.out) if args.out else d / "compare"
    prefix.with_suffix(".json").write_text(json.dumps(result, indent=2))
    fmt = lambda x: "" if x is None else (f"{x:.3f}" if abs(x) < 1000 else f"{x:.0f}")
    trs = "\n".join(
        "<tr class='{v}'><td>{s}</td><td>{m}{g}</td><td>{n}</td><td>{a}</td><td>{b}</td>"
        "<td>{r}</td><td>[{lo}, {hi}]</td><td>{v}</td></tr>".format(
            v=r["verdict"], s=html.escape(r["scenario"]), m=html.escape(r["metric"]),
            g="" if r["gated"] else " (reported)", n=r["pairs"], a=fmt(r["medianA"]),
            b=fmt(r["medianB"]), r=fmt(r["ratio"]), lo=fmt(r["ciLow"]), hi=fmt(r["ciHigh"]))
        for r in rows)
    page = f"""<!doctype html><meta charset="utf-8"><title>Layout renderer performance</title>
<style>body{{font:14px system-ui;margin:16px}}table{{border-collapse:collapse}}
td,th{{border:1px solid #ccc;padding:2px 6px;text-align:right}}td:nth-child(-n+2){{text-align:left}}
tr.fail{{background:#fdd}}tr.noisy{{background:#ffd}}</style>
<h1>Layout renderer performance</h1>
<p>A = {html.escape(", ".join(renderers["A"]))}, B = {html.escape(", ".join(renderers["B"]))};
{len(complete)} pairs; ratio = B/A (median of paired ratios); 95% bootstrap CI
({RESAMPLES} resamples, seed {SEED}); tolerance {args.tolerance:.0%}.
Scenarios skipped by a renderer: {html.escape(", ".join(sorted(skipped))) or "none"}.</p>
<table><tr><th>scenario</th><th>metric</th><th>pairs</th><th>median A</th><th>median B</th>
<th>ratio</th><th>95% CI</th><th>verdict</th></tr>
{trs}
</table>
"""
    prefix.with_suffix(".html").write_text(page)
    return 1 if any(r["verdict"] == "fail" and r["gated"] for r in rows) else 0


if __name__ == "__main__":
    sys.exit(main())
