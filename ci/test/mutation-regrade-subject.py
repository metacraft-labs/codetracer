#!/usr/bin/env python3
# NOT-A-CI-GATE: a maintenance tool that re-grades a harness and records one
# subject's digest (it pays a ledger line); it checks nothing in CI. The drift
# gate, ci/test/mutation-control-drift.sh, is what CI runs over the ledger.
"""mutation-regrade-subject.py — pay ONE ledger line: re-grade the arms a
subject owes, and record that subject's digest alone.

    python3 ci/test/mutation-regrade-subject.py <run-...-mutations.py> \
        --subject <path> [--subject <path> ...] [--keep-control-on-failure]

The drift gate (`ci/test/mutation-control-drift.sh`) ledgers a re-grade per
(control, subject). A harness's `--subject` (`ci/lib/harness_guard.py`) runs
exactly the arms whose needles or suites are in that subject. But a harness
refuses to grade at all while ANY digest in its control disagrees with the
tree (§32): it cannot tell an edit made mid-run from one made before it. A
control that owes several lines therefore cannot be paid one line at a time
through the harness alone. Its `--record-control-hashes` writes EVERY
subject's digest, which would clear the lines of subjects whose arms were
never re-run. That is §39a's violation.

This script is the supported path for that case:

  1. it saves the control file;
  2. it runs the harness's `--record-control-hashes`, so the grade may start
     (the needle scan still gates it);
  3. it runs the harness with `--subject …`, grading those arms only;
  4. whatever happened, it puts the saved control back, and then, only if
     the grade exited 0, rewrites the lines of the named subjects (and only
     those) to the digests they were graded at, and deletes their lines
     from the drift ledger.

The digests written are the ones taken BEFORE the grade started, and the
script refuses to write them if a named subject changed while the grade
ran. Every other subject keeps its old digest and its ledger line, so the
gate still shows what is owed.

Exit: the harness's own grade exit code, 2 for a usage error, and 3 when a
subject moved during the grade.
"""

from __future__ import annotations

import argparse
import hashlib
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "ci" / "lib"))
from mutation_views import split_subject, view_digest  # noqa: E402

LEDGER = ROOT / "ci" / "test" / "mutation-control-drift.known-stale.txt"


def digest(subject: str) -> str:
    path, view = split_subject(subject)
    full = ROOT / path
    if view:
        return view_digest(full, view)
    return hashlib.sha256(full.read_bytes()).hexdigest()


def control_of(harness: Path) -> Path:
    name = harness.name
    if not (name.startswith("run-") and name.endswith("-mutations.py")):
        raise SystemExit(f"not a mutation harness: {harness}")
    return harness.parent / (name[len("run-"):-len("-mutations.py")] +
                             "-mutation-control.sha256")


def rewrite_control(text: str, digests: dict) -> tuple[str, list]:
    """`text` with the named subjects' lines at their new digests; the
    subjects it did not find are returned."""
    out, found = [], set()
    for line in text.splitlines(keepends=True):
        body = line.rstrip("\n")
        parts = body.split(None, 1)
        if len(parts) == 2 and not body.startswith("#") and parts[1] in digests:
            out.append(f"{digests[parts[1]]}  {parts[1]}\n")
            found.add(parts[1])
        else:
            out.append(line)
    return "".join(out), [s for s in digests if s not in found]


def pay_ledger(control_rel: str, subjects: list) -> int:
    if not LEDGER.exists():
        return 0
    kept, paid = [], 0
    for line in LEDGER.read_text().splitlines(keepends=True):
        fields = line.rstrip("\n").split("\t")
        if len(fields) >= 2 and fields[0] == control_rel and fields[1] in subjects:
            paid += 1
            continue
        kept.append(line)
    LEDGER.write_text("".join(kept))
    return paid


def main(argv: list) -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("harness")
    ap.add_argument("--subject", action="append", default=[])
    ap.add_argument("--new-subject", action="store_true",
                    help="admit a subject the control does not digest yet (an arm "
                         "re-aimed into a new file), provided the harness's own "
                         "--record-control-hashes digests it; its first digest is "
                         "recorded after a green grade")
    a = ap.parse_args(argv)
    subjects = [s.strip() for raw in a.subject for s in raw.split(",") if s.strip()]
    if not subjects:
        print("mutation-regrade-subject: name at least one --subject")
        return 2
    harness = (ROOT / a.harness).resolve()
    control = control_of(harness)
    control_rel = str(control.relative_to(ROOT))
    saved = control.read_text()
    listed = {ln.split(None, 1)[1] for ln in saved.splitlines()
              if ln and not ln.startswith("#") and len(ln.split(None, 1)) == 2}
    unknown = [s for s in subjects if s not in listed]
    if unknown and not a.new_subject:
        print(f"mutation-regrade-subject: {unknown} not digested by {control_rel}")
        return 2
    before = {s: digest(s) for s in subjects}
    rc = 1
    try:
        rec = subprocess.run([sys.executable, str(harness),
                              "--record-control-hashes"], cwd=ROOT)
        if rec.returncode != 0:
            print("mutation-regrade-subject: --record-control-hashes refused")
            return rec.returncode
        if unknown:
            # A new subject is admitted only when the harness itself digests it.
            recorded = {ln.split(None, 1)[1] for ln in control.read_text().splitlines()
                        if ln and not ln.startswith("#") and len(ln.split(None, 1)) == 2}
            strays = [s for s in unknown if s not in recorded]
            if strays:
                print(f"mutation-regrade-subject: {strays} are not subjects of "
                      f"{a.harness}: its --record-control-hashes does not digest them")
                return 2
        grade = [sys.executable, str(harness)]
        for s in subjects:
            grade += ["--subject", s]
        rc = subprocess.run(grade, cwd=ROOT).returncode
    finally:
        control.write_text(saved)
    if rc != 0:
        print(f"mutation-regrade-subject: the grade exited {rc}; the control "
              "is as it was and nothing is paid")
        return rc
    moved = [s for s in subjects if digest(s) != before[s]]
    if moved:
        print(f"mutation-regrade-subject: {moved} changed while it was graded; "
              "nothing is recorded")
        return 3
    text, missing = rewrite_control(saved, before)
    # A new subject's first digest, after the others (--new-subject only).
    for s in missing:
        if s in unknown:
            text += f"{before[s]}  {s}\n"
    control.write_text(text)
    paid = pay_ledger(control_rel, subjects)
    print(f"mutation-regrade-subject: recorded {len(before)} subject(s) in "
          f"{control_rel}; {paid} ledger line(s) paid")
    return 0


def _self_test() -> int:
    text = ("# prose\n" + "a" * 64 + "  src/one.nim\n" + "b" * 64 +
            "  src/two.nim\n")
    new, missing = rewrite_control(text, {"src/two.nim": "c" * 64})
    ok = (new == "# prose\n" + "a" * 64 + "  src/one.nim\n" + "c" * 64 +
          "  src/two.nim\n") and missing == []
    _, missing = rewrite_control(text, {"src/three.nim": "d" * 64})
    ok = ok and missing == ["src/three.nim"]
    print("mutation-regrade-subject self-test: " + ("ok" if ok else "FAILED"))
    return 0 if ok else 1


if __name__ == "__main__":
    if sys.argv[1:] == ["--self-test"]:
        raise SystemExit(_self_test())
    raise SystemExit(main(sys.argv[1:]))
