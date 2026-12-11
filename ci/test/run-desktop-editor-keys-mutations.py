#!/usr/bin/env python3
"""NOT-A-CI-GATE: a mutation-grading instrument its owner runs in
Verification-Harness-Traps §39b's order (needle scan, record, grade), as every
`run-*-mutations.py` beside the suites is; it edits product sources in place,
so no lane may run it as a check. CI does start it — `ci/lint/nim.sh`'s
harness-argument-refusal step, by discovery, with a refused flag.

The mutation harness for the desktop's key route into its SHARED editor
(`src/frontend/ui/key_router.nim`): the user's `keybindings.json` rows reach
a writable editor and a tracepoint editor's field, and the editor's facts are
the document's.

Each arm plants ONE defect in the key router, runs the Chromium suite that
must catch it (`shared_editor_user_keybindings_chromium_test.nim`, through
the `renderer-chromium` lane's own runner), and requires RED — with the
failure the first run recorded (`desktop-editor-keys-mutation-because.json`,
derived with `--derive`). Nothing is compiled into a shipped binary: the
lane compiles the suite, and the router with it, on every run.

The discipline is PLAT-44's harness's (`src/frontend/gpui/tests/
run-plat44-editing-mutations.py`): committed control digests over subjects
AND suites (§16c), a needle scan that gates re-recording (§39a), `because`
derived from a run, rc 124 is a hang (§1), per-arm restore verification, and
`ci/lib/harness_guard.py`'s argument rule before anything is touched.

Usage:
    run-desktop-editor-keys-mutations.py [--only D1,D2] [--derive]
    run-desktop-editor-keys-mutations.py --needle-scan
    run-desktop-editor-keys-mutations.py --record-control-hashes
"""
import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
HERE = Path(__file__).resolve().parent
CONTROL = HERE / "desktop-editor-keys-mutation-control.sha256"
BECAUSE = HERE / "desktop-editor-keys-mutation-because.json"
TIMEOUT = 1800

KEY_ROUTER = "src/frontend/ui/key_router.nim"

SUITE = "src/frontend/tests/shared_editor_user_keybindings_chromium_test.nim"

SUBJECTS = [KEY_ROUTER]
SUITES = [SUITE]

# (id, subject, find, replace, suites, what it breaks)
ARMS = [
    ("D1", KEY_ROUTER,
     "    editor.multiLineSelection = own.multiLineSelection",
     "    discard",
     [SUITE], "Tab over a selection spanning lines replaces it with a tab"),
    ("D2", KEY_ROUTER,
     "    editor.multipleSelections = own.multipleSelections",
     "    discard",
     [SUITE], "Escape with several carets keeps them all"),
    ("D3", KEY_ROUTER,
     "  if not field.isNil and field.embeddedField and '.' notin res.operation:",
     "  if false and not field.isNil and field.embeddedField and "
     "'.' notin res.operation:",
     [SUITE], "an editing operation typed into a tracepoint editor runs in "
              "the source editor and takes the focus"),
    ("D4", KEY_ROUTER,
     "    if runEmbeddedFieldKey(name) == nkHandled:",
     "    if false and runEmbeddedFieldKey(name) == nkHandled:",
     [SUITE], "a key no row binds in a tracepoint editor does nothing"),
    ("D5", KEY_ROUTER,
     "      return nkLeaveToElement\n    discard ed.applyResolved(res)",
     "      return nkLeaveToElement\n    discard",
     [SUITE], "the router's editing answer never reaches the document: no "
              "user row works"),
    ("D6", KEY_ROUTER,
     "      discard ed.applyResolved(res)\n      handled = true",
     "      discard\n      handled = true",
     [SUITE], "a typed character is stopped and never typed"),
    ("D7", KEY_ROUTER,
     "    return runEmbeddedFieldKey(key)",
     "    return nkLeaveToElement",
     [SUITE], "a key the router leaves to a tracepoint editor (Enter) is "
              "dropped"),
]
BACKUP_TAG = ".deskkeysbak"


def sha(rel):
    return hashlib.sha256((REPO / rel).read_bytes()).hexdigest()


def needle_scan():
    ok = True
    for arm_id, rel, find, *_ in ARMS:
        text = (REPO / rel).read_text()
        n = text.count(find)
        if n != 1:
            print(f"  NEEDLE FAIL {arm_id}: {n} occurrence(s) in {rel}")
            ok = False
            continue
        end = text.index(find) + len(find)
        if end < len(text) and text[end] not in "\r\n":
            print(f"  NEEDLE FAIL {arm_id}: does not end at a line end")
            ok = False
    print(f"needle scan: {len(ARMS)} arm(s), "
          f"{'every find occurs exactly once' if ok else 'FAILED'}")
    return ok


def record_controls():
    if not needle_scan():
        print("REFUSED: re-recording now would certify an unaimed arm (§39a).")
        return 1
    with open(CONTROL, "w") as f:
        f.write("# Control digests for run-desktop-editor-keys-mutations.py —\n"
                "# the subjects AND the suites the arms are graded by (§16c).\n"
                "# Refreshed with --record-control-hashes, gated by the needle\n"
                "# scan (§39a).\n")
        for rel in SUBJECTS + SUITES:
            f.write(f"{sha(rel)}  {rel}\n")
    print(f"recorded {len(SUBJECTS) + len(SUITES)} control digests")
    return 0


def controls_match():
    if not CONTROL.exists():
        print("NO CONTROL DIGESTS — run --record-control-hashes first.")
        return False
    ok = True
    for line in CONTROL.read_text().splitlines():
        if not line or line.startswith("#"):
            continue
        digest, rel = line.split("  ", 1)
        if sha(rel) != digest:
            print(f"CONTROL DIGEST MOVED: {rel}")
            ok = False
    return ok


def run_suite(suite):
    """The suite through its lane's runner, with the lane's flags, browser
    and scoring: GREEN, RED (with its failed checks), HUNG, or
    DID-NOT-COMPILE."""
    cmd = ["timeout", str(TIMEOUT), "bash", "ci/lib/run-nim-test-lane.sh",
           "renderer-chromium", "--file", suite]
    p = subprocess.run(cmd, cwd=REPO, capture_output=True, text=True)
    out = (p.stdout or "") + (p.stderr or "")
    if p.returncode == 124:
        return "HUNG", []
    failures = [ln.strip().split("Check failed: ", 1)[1].split("  -- ")[0]
                for ln in out.splitlines() if "Check failed: " in ln]
    if p.returncode == 0:
        return "GREEN", failures
    if not failures and re.search(r"COMPILE ERROR|Error:", out):
        return "DID-NOT-COMPILE", failures
    return "RED", failures


def grade(suites):
    """RED if any suite is red; the first failure line across them."""
    first, verdict = "", "GREEN"
    for s in suites:
        v, f = run_suite(s)
        if v in ("HUNG", "DID-NOT-COMPILE"):
            return v, ""
        if v == "RED":
            verdict = "RED"
            if not first and f:
                first = f[0]
    return verdict, first


sys.path.insert(0, str(REPO / "ci" / "lib"))
from harness_guard import refuse_undeclared_arms  # noqa: E402


def main():
    # AN UNDECLARED ARM ID, OR AN EMPTY `--only=`, IS REFUSED before anything
    # is touched (`ci/lib/harness_guard.py`).
    refused = refuse_undeclared_arms(sys.argv[1:], globals())
    if refused:
        return refused
    ap = argparse.ArgumentParser()
    ap.add_argument("--only", default="")
    ap.add_argument("--needle-scan", action="store_true")
    ap.add_argument("--derive", action="store_true")
    ap.add_argument("--record-control-hashes", action="store_true")
    a = ap.parse_args()
    os.chdir(REPO)
    if a.needle_scan:
        return 0 if needle_scan() else 1
    if a.record_control_hashes:
        return record_controls()
    if not needle_scan() or not controls_match():
        print("the tree is not at the control bytes; nothing was mutated.")
        return 3
    v, _ = grade(SUITES)
    if v != "GREEN":
        print(f"ABORT: the baseline is {v}.")
        return 1
    print("baseline GREEN")
    because = json.loads(BECAUSE.read_text()) if BECAUSE.exists() else {}
    only = set(filter(None, a.only.split(",")))
    digests = {rel: sha(rel) for rel in SUBJECTS}
    derived, bad = {}, []
    for arm_id, rel, find, replace, suites, what in ARMS:
        if only and arm_id not in only:
            continue
        path = REPO / rel
        backup = path.with_name(path.name + BACKUP_TAG)
        shutil.copy2(path, backup)
        try:
            path.write_text(path.read_text().replace(find, replace, 1))
            verdict, first = grade(suites)
        finally:
            shutil.move(backup, path)
            if sha(rel) != digests[rel]:
                print(f"ABORT: restore of {rel} failed after {arm_id}.")
                return 1
        derived[arm_id] = first
        if verdict == "RED":
            want = because.get(arm_id)
            ok = a.derive or want is None or want == first
            mark = "KILLED" if ok else f"KILLED BY THE WRONG CHECK: {first!r}"
        else:
            ok = False
            mark = verdict if verdict != "GREEN" else "SURVIVED — NOT ENFORCED"
        print(f"  {arm_id:<4} {mark:<30} {what}")
        if not ok:
            bad.append(arm_id)
    if a.derive:
        merged = dict(because)
        merged.update(derived)
        BECAUSE.write_text(json.dumps(merged, indent=2, sort_keys=True) + "\n")
        print(f"derived {len(derived)} because line(s)")
    for rel in SUBJECTS:
        if sha(rel) != digests[rel]:
            print(f"FAIL: {rel} does not match its digest at exit.")
            return 1
    print(f"RESULT: {len(bad)} arm(s) not as required: {', '.join(bad) or '-'}")
    return 0 if not bad else 1


if __name__ == "__main__":
    sys.exit(main())
