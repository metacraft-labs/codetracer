"""needle_gate.py — the drift gate's step 7: every arm of a harness whose
subjects moved still points at code that exists.

The drift gate compares control digests with the ledger: an edited subject is
either re-graded or ledgered as owed. That says nothing about the ARMS. An edit
that rewrites the line an arm's needle names leaves the arm pointing at
nothing. The harness then refuses to grade at all ("NEEDLE FAIL … 0
occurrence(s)"), so the ledger line it owes can never be paid, and nobody
learns this until somebody tries. On 2026-12-01 three landings that passed the
gate lost needles this way: plat42 E2, plat67 R12 and five more from
ceb66876e, and plat64 V5.

So, for every control with at least one subject whose digest differs from its
recorded value (the same set step 4 reads), this runs that harness's
`--needle-scan`. A needle scan reads files and counts occurrences, with no
build, and the arm ids it reports as lost are compared with a second ledger,
`ci/test/mutation-needle-drift.known-lost.txt` (`<control><TAB><arm id>`).
That comparison fails in both directions, like the digest ledger's:

  LOST NEEDLE    an arm's needle is gone and no line names it. Re-aim the arm in
                 the same change, or add the line printed (an owed re-aim).
  RE-AIMED       a ledgered arm's needle is found again. Delete the line.

A harness that has no `--needle-scan` is reported as not assessed, by name.

Usage: python3 ci/lib/needle_gate.py <root> <stale-controls-file> <ledger>
Exit: the number of failures, capped at 1.
"""

from __future__ import annotations

import re
import subprocess
import sys
from pathlib import Path

LOST = [re.compile(r"^\s*NEEDLE FAIL ([A-Za-z][A-Za-z0-9]*\d+[a-z]?)\b"),
        re.compile(r"^\s*([A-Z][A-Za-z0-9]*\d+[a-z]?)\s+(?:LOST|AMBIGUOUS|MISSING|NOT FOUND)\b")]


# Harnesses whose control file carries a longer name than the script does.
HARNESS_NAMES = {"plat5-interaction": "plat5"}


def harness_of(root: Path, control: str) -> Path:
    c = Path(control)
    name = c.name[:-len("-mutation-control.sha256")]
    name = HARNESS_NAMES.get(name, name)
    return root / c.parent / f"run-{name}-mutations.py"


def scan(root: Path, harness: Path):
    """(assessed, lost arm ids, output)"""
    try:
        p = subprocess.run([sys.executable, str(harness), "--needle-scan"],
                           cwd=root, capture_output=True, text=True, timeout=180)
    except subprocess.TimeoutExpired:
        return False, set(), "the needle scan did not finish in 180 s"
    out = (p.stdout or "") + (p.stderr or "")
    if p.returncode == 2 and re.search(r"unknown argument|unrecognized arguments",
                                       out):
        return False, set(), "the harness has no --needle-scan"
    lost = set()
    for line in out.splitlines():
        for rx in LOST:
            m = rx.match(line)
            if m:
                lost.add(m.group(1))
    if p.returncode != 0 and not lost:
        # It failed without naming an arm: a broken harness, not a lost
        # needle. Reported by name; its re-grade will say what broke.
        tail = out.strip().splitlines()[-1] if out.strip() else ""
        return False, set(), f"the needle scan exited {p.returncode} naming no arm: {tail[:120]}"
    return True, lost, out


def main(argv: list) -> int:
    root, stale_file, ledger_path = Path(argv[1]), Path(argv[2]), Path(argv[3])
    controls = sorted({ln.strip() for ln in stale_file.read_text().splitlines()
                       if ln.strip()})
    ledger = set()
    if ledger_path.exists():
        for ln in ledger_path.read_text().splitlines():
            if ln and not ln.startswith("#"):
                f = ln.split("\t")
                if len(f) == 2:
                    ledger.add((f[0], f[1]))
    failures = lost_total = ledgered = 0
    not_assessed = []
    for control in controls:
        harness = harness_of(root, control)
        if not harness.exists():
            not_assessed.append((control, "no harness beside the control"))
            continue
        assessed, lost, out = scan(root, harness)
        if not assessed:
            not_assessed.append((control, out.strip().splitlines()[-1]
                                 if out.strip() else "not assessed"))
            continue
        for arm in sorted(lost):
            lost_total += 1
            if (control, arm) in ledger:
                ledgered += 1
                continue
            failures += 1
            print(f"  [FAILED] LOST NEEDLE  {control}  arm {arm}")
            print(f"             {harness.relative_to(root)} --needle-scan: the arm "
                  "points at code that no longer exists.")
            print("             Re-aim it in this change, or ledger the owed re-aim "
                  f"in {ledger_path}:")
            print(f"{control}\t{arm}")
        for (c, arm) in sorted(ledger):
            if c == control and arm not in lost:
                failures += 1
                print(f"  [FAILED] RE-AIMED  {control}  arm {arm}: its needle is "
                      f"found again; delete the line from {ledger_path}")
    # A ledgered arm whose control is current is checked too: its line is
    # either still owed (the control is stale) or must go.
    for (c, arm) in sorted(ledger):
        if c not in controls:
            failures += 1
            print(f"  [FAILED] RE-AIMED OR STALE LINE  {c}  arm {arm}: that control "
                  f"has no stale subject, so the line cannot be owed; delete it "
                  f"from {ledger_path}")
    for c, why in not_assessed:
        print(f"  [NOT ASSESSED] {c}: {why}")
    if failures == 0:
        print(f"  [OK]     {len(controls)} stale control(s) scanned; "
              f"{ledgered} lost needle(s), all ledgered; "
              f"{len(not_assessed)} not assessed")
    return 1 if failures else 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
