"""mutant_schemata.py — every arm of a mutation harness in ONE build.

A harness grades an arm by writing its defect into the tree, rebuilding what
its suite runs (the suite itself, the TUI binary, the desktop), and running it.
Almost all of an arm's cost is that rebuild, and almost all of a rebuild is
Nim's front end, which an unchanged rebuild pays in full (codetracer-pm
issues 2026-11-30-mutation-re-grades-rebuild-the-whole-tui-per-arm.md). So the
arms are compiled TOGETHER, each behind a run-time switch (Untch, Offutt and
Harrold, "Mutation analysis using mutant schemata", ISSTA 1993):

    (if ctMutant("E2"): <replace> else: <find>)      an expression differs
    if ctMutant("B1"):                               whole lines differ
      <replace>
    else:
      <find>

`ctMutant(id)` is true exactly when the environment's `CT_MUTANT` is `id`, so
the schemata build run with no `CT_MUTANT` is the unmutated program, and run
with `CT_MUTANT=E2` it is arm E2. Each file the schemata touch gains one
declaration of `ctMutant` at its top (a C `getenv`, so the C backend only).

An arm one of whose suites quotes its `find` (a check on the source text) is
never switched: the schemata are restored before the suites run, so that check
would pass and a later one would catch the arm instead.

Not every arm can be switched: a `find` inside a type, a `const`, a pragma or
compile-time code does not compile around a run-time `if`. `build()` compiles,
and when the compiler names a line inside an arm's switch, that arm is dropped
from the schemata and compiled again, until the build compiles. The dropped
arms are graded the per-arm way by the harness. A dropped arm is never graded
through the schemata build.

The schemata are written into the tree for the one compile and restored from
an in-memory snapshot straight after, with every touched file's SHA-256
compared to the original (§32): the tree is never left mutated.
"""

from __future__ import annotations

import hashlib
import re
import subprocess
from dataclasses import dataclass, field
from pathlib import Path

ENV = "CT_MUTANT"
MARK = "ctMutant"
DECL = ('proc ctMutantSchemataGetenv(n: cstring): cstring '
        '{.importc: "getenv", header: "<stdlib.h>".}\n'
        'proc ctMutant(id: string): bool =\n'
        '  let v = ctMutantSchemataGetenv("' + ENV + '")\n'
        '  not v.isNil and $v == id\n')


@dataclass
class Arm:
    id: str
    rel: str
    find: str
    replace: str
    suites: tuple = ()   # the suites that grade it, relative to the repo


@dataclass
class Plan:
    switched: list = field(default_factory=list)   # arm ids in the schemata
    dropped: dict = field(default_factory=dict)    # arm id -> why
    texts: dict = field(default_factory=dict)      # rel -> schemata text


def _sha(text: str) -> str:
    return hashlib.sha256(text.encode()).hexdigest()


def _indent_of(line: str) -> str:
    return line[:len(line) - len(line.lstrip(" "))]


def _switch(text: str, arm: Arm):
    """`text` with `arm` switched in, or (None, why)."""
    at = text.find(arm.find)
    if at < 0 or text.count(arm.find) != 1:
        return None, "the needle does not occur exactly once"
    f, r = arm.find, arm.replace
    # The smallest differing middle.
    p = 0
    while p < min(len(f), len(r)) and f[p] == r[p]:
        p += 1
    s = 0
    while s < min(len(f), len(r)) - p and f[-1 - s] == r[-1 - s]:
        s += 1
    # Never split an identifier or a number: widen the difference to whole
    # words on both sides (the same widening for `find` and `replace`).
    word = lambda c: c.isalnum() or c == "_"
    while p > 0 and (word(f[p - 1]) and (p < len(f) - s and word(f[p]) or
                                         p < len(r) - s and word(r[p]))):
        p -= 1
    while s > 0 and (word(f[len(f) - s]) and
                     (len(f) - s - 1 >= p and word(f[len(f) - s - 1]) or
                      len(r) - s - 1 >= p and word(r[len(r) - s - 1]))):
        s -= 1
    fm, rm = f[p:len(f) - s], r[p:len(r) - s]
    start, end = at + p, at + len(f) - s
    one_line = "\n" not in fm and "\n" not in rm
    if one_line and fm.strip() and rm.strip():
        # An expression-shaped difference: wrap it where it stands.
        wrapped = f"(if {MARK}(\"{arm.id}\"): {rm} else: {fm})"
        return text[:start] + wrapped + text[end:], ""
    # Whole lines: widen to the lines the difference touches.
    ls = text.rfind("\n", 0, start) + 1
    if end > ls and text[end - 1] == "\n":
        le = end
    else:
        le = text.find("\n", end)
        le = len(text) if le < 0 else le + 1
    old = text[ls:le]
    new = old[:start - ls] + rm + old[end - ls:]
    lines_old = old.splitlines(keepends=True) or ["\n"]
    ind = _indent_of(lines_old[0])

    def block(src: str) -> str:
        body = src.splitlines(keepends=True)
        if not body or not "".join(body).strip():
            return ind + "  discard\n"
        return "".join(("  " + ln) if ln.strip() else ln for ln in body)

    for ln in lines_old + new.splitlines(keepends=True):
        if ln.strip() and not ln.startswith(ind):
            return None, "the lines it changes are not one statement block"
    sw = (f"{ind}if {MARK}(\"{arm.id}\"):\n" + block(new) +
          f"{ind}else:\n" + block(old))
    if not sw.endswith("\n"):
        sw += "\n"
    return text[:ls] + sw + text[le:], ""


def plan(repo: Path, arms: list) -> Plan:
    """The schemata text for every file, with each arm switched in, in
    declaration order; an arm that cannot be switched textually, or whose
    needle another arm's switch consumed, is dropped with the reason."""
    pl = Plan()
    originals = {}
    for arm in arms:
        quoted = _quoted_by(repo, arm)
        if quoted:
            pl.dropped[arm.id] = (f"{quoted} reads its text from the source, "
                                  "so only a written mutant reproduces its kill")
            continue
        if arm.rel not in pl.texts:
            originals[arm.rel] = (repo / arm.rel).read_text()
            pl.texts[arm.rel] = originals[arm.rel]
        new, why = _switch(pl.texts[arm.rel], arm)
        if new is None:
            pl.dropped[arm.id] = why
            continue
        pl.texts[arm.rel] = new
        pl.switched.append(arm.id)
    for rel in list(pl.texts):
        if pl.texts[rel] == originals[rel]:
            del pl.texts[rel]
        else:
            pl.texts[rel] = _declare(pl.texts[rel])
    return pl


def _quoted_by(repo: Path, arm: Arm) -> str:
    """The first of the arm's suites that quotes a line of its `find`. Such a
    suite checks the source TEXT, which the schemata restore before the suite
    runs: switched, the arm would be caught by a different check than the
    written mutant is (plat42 V1, 2026-12-02), so it stays per-arm."""
    keys = [ln.strip() for ln in arm.find.splitlines() if len(ln.strip()) >= 8]
    for s in arm.suites:
        try:
            text = (repo / s).read_text()
        except OSError:
            continue
        if any(k in text for k in keys):
            return s
    return ""


def _declare(text: str) -> str:
    """`text` with `ctMutant` declared once, after its leading comments."""
    lines = text.splitlines(keepends=True)
    i = 0
    while i < len(lines) and (lines[i].startswith("#") or not lines[i].strip()):
        i += 1
    return "".join(lines[:i]) + DECL + "".join(lines[i:])


def _arm_at(texts: dict, rel: str, line: int):
    """The arm whose switch covers `line` of `rel`'s schemata text."""
    text = texts.get(rel)
    if text is None:
        return None
    lines = text.splitlines()
    for i in range(min(line, len(lines)) - 1, -1, -1):
        m = re.search(MARK + r'\("([^"]+)"\)', lines[i])
        if m:
            return m.group(1)
        if i < line - 40:
            break
    return None


def _guard_signals() -> None:
    """SIGTERM and SIGHUP run the restore (`harness_guard.restore_on_signal`:
    they raise SystemExit, so `finally:` runs), whoever called `build`;
    SIGINT already does (KeyboardInterrupt)."""
    import sys
    here = str(Path(__file__).resolve().parent)
    if here not in sys.path:
        sys.path.insert(0, here)
    from harness_guard import restore_on_signal
    restore_on_signal()


def build(repo: Path, arms: list, compile_cmd, max_rounds: int = 25):
    """Write the schemata, run `compile_cmd()` (it answers (ok, output)),
    restore the tree, and drop the arms the compiler's errors land in, until
    the build compiles. Answers (Plan, ok, output)."""
    keep = list(arms)
    out = ""
    pl = Plan()
    dropped = {}
    for _ in range(max_rounds):
        pl = plan(repo, keep)
        pl.dropped.update(dropped)
        snapshot = {rel: (repo / rel).read_text() for rel in pl.texts}
        digests = {rel: _sha(t) for rel, t in snapshot.items()}
        # THE PLANTED-SCHEMATA MARKER: a `<file>.schematabak` beside every
        # file written, made BEFORE it is written and removed only once the
        # restore is verified. A kill the `finally:` cannot run for (SIGKILL,
        # a host going down) leaves it, and the next grade refuses to start
        # (`harness_guard.refuse_interrupted_grade`) and prints the `mv`.
        backups = {rel: repo / (rel + ".schematabak") for rel in snapshot}
        _guard_signals()
        try:
            for rel, t in snapshot.items():
                backups[rel].write_text(t)
            for rel, t in pl.texts.items():
                (repo / rel).write_text(t)
            ok, out = compile_cmd()
        finally:
            for rel, t in snapshot.items():
                (repo / rel).write_text(t)
            for rel in snapshot:
                if _sha((repo / rel).read_text()) != digests[rel]:
                    raise SystemExit(f"ABORT: schemata restore of {rel} "
                                     f"failed; {backups[rel]} holds it")
                backups[rel].unlink(missing_ok=True)
        if ok:
            return pl, True, out
        culprits = set()
        for m in re.finditer(r"([^\s(]+\.nim)\((\d+), \d+\) Error", out):
            path, line = m.group(1), int(m.group(2))
            rel = next((r for r in pl.texts if path.endswith(r)), None)
            arm = _arm_at(pl.texts, rel, line) if rel else None
            if arm:
                culprits.add(arm)
        if not culprits:
            return pl, False, out
        for c in culprits:
            dropped[c] = "does not compile as a run-time switch"
        keep = [a for a in keep if a.id not in culprits]
    return pl, False, out


def _self_test() -> int:
    import tempfile
    failed = 0
    with tempfile.TemporaryDirectory() as tmp:
        repo = Path(tmp)
        (repo / "a.nim").write_text(
            "## doc\nproc f(x: int): int =\n  if x > 0:\n    return x + 1\n"
            "  result = 0\n  echo abc12\n")
        arms = [Arm("E1", "a.nim", "    return x + 1", "    return x + 2"),
                Arm("W1", "a.nim", "  echo abc12\n", "  echo abc13\n"),
                Arm("S1", "a.nim", "  if x > 0:\n    return x + 1\n",
                    "  if false:\n    return x + 1\n"),
                Arm("D1", "a.nim", "  result = 0\n", "")]
        pl = plan(repo, arms)
        text = pl.texts.get("a.nim", "")
        if '(if ctMutant("E1"): 2 else: 1)' not in text:
            print("mutant_schemata self-test: E1 not switched as an expression")
            failed += 1
        if "S1" not in pl.dropped:
            print("mutant_schemata self-test: S1 should lose its needle to E1")
            failed += 1
        if 'if ctMutant("D1"):\n    discard\n  else:\n    result = 0\n' not in text:
            print("mutant_schemata self-test: D1 not switched as a statement")
            failed += 1
        if '(if ctMutant("W1"): abc13 else: abc12)' not in text:
            print("mutant_schemata self-test: W1 split an identifier")
            failed += 1
        if not text.startswith("## doc\n" + DECL):
            print("mutant_schemata self-test: ctMutant not declared after the doc")
            failed += 1
    print("mutant_schemata self-test: " + ("ok" if not failed else f"{failed} FAILED"))
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(_self_test())
