"""harness_guard.py — the argument rule every mutation harness applies first.

The harnesses under `src/**/run-plat*-mutations.py` edit the product's sources
in place. `ci/test/harness-argument-refusal.sh` already makes each one refuse a
FLAG it does not know. This module covers the other half of the command line:
the ARM IDS a run is narrowed to.

An arm filter that names no declared arm used to be accepted and silently
narrowed the run to nothing, or — for an empty `--only=` in the harnesses that
read "no filter" from an empty value — widened it to EVERY arm: a full,
file-mutating grade nobody asked for. So, before a harness touches anything:

  * every arm id on the command line (`--only=A,B`, `--only A,B`, a bare
    positional id, `--explain ID`) must be one the harness declares, and
  * `--only` must name at least one arm.

Either failure exits 2 with "no such arm(s)", the usage-error code the flag
refusal uses.

The same call also keeps an interrupted grade from leaving a mutant behind.
Each harness copies a file it mutates to `<file>.<tag>bak` and restores it in a
`finally:`. Python's default SIGTERM and SIGHUP handlers end the process
without running `finally:`. On 2026-11-29 a disk guard's SIGTERM in mid-arm
left plat59's mutant in `runtime.nim`, with `runtime.nim.plat59bak` beside
it, and in the builds made from it. The next grade's needle scan refused the
tree, and plat62's grade could not build its desktop. So:

  * SIGTERM and SIGHUP raise `SystemExit(128 + signal)`, which runs the
    harness's `finally:` restores, as SIGINT's `KeyboardInterrupt` already
    does. A harness that installs its own handler keeps it.
  * A grade refuses to start, with exit 2, while such a backup is present: an
    untracked `<tracked file>.<tag>bak` anywhere in this repository. It
    prints the `mv` that restores each one.

The declared ids are read from the harness's own module globals — every
upper-case list whose items carry an `id` or a `name`, or are tuples whose first
field is the id — so there is no second registry of arm ids to drift from the
arms. A harness in which nothing is found is refused too: a check over nothing
is not a check.

`--subject <path>` and `--owed` NARROW A RUN TO WHAT A LEDGER LINE OWES. The
drift gate (`ci/test/mutation-control-drift.sh`) ledgers a re-grade per
(control, subject): "re-run the arms whose needles sit in it". Which arms
those are was a hand search through the arm table. `--subject <path>` (repeat
it, or give several paths separated by commas) selects every arm in which the
path appears — an edit's file, or a suite the arm is graded by — and `--owed`
selects the subjects this harness's control has ledgered. The flags are
rewritten to `--only=<those ids>` before anything else reads the command
line, so every harness takes them without a parser change; a subject no arm
names is refused, with exit 2, rather than graded as nothing.
"""

from __future__ import annotations

import re


def declared_arm_ids(namespace: dict) -> set:
    """Every arm id the harness module declares."""
    ids = set()
    for name, value in list(namespace.items()):
        if not (name.isupper() and isinstance(value, (list, tuple))):
            continue
        for item in value:
            ident = getattr(item, "id", None)
            if not isinstance(ident, str):
                ident = getattr(item, "name", None)
            if not isinstance(ident, str) and isinstance(item, (tuple, list)) \
                    and len(item) >= 3 and isinstance(item[0], str):
                ident = item[0]
            if isinstance(ident, str):
                ids.add(ident)
    return ids


def _split(value: str) -> list:
    return [s.strip() for s in value.split(",") if s.strip()]


def requested_arm_ids(argv: list) -> tuple:
    """(whether `--only` was given, the arm ids the command line names)."""
    only_given = False
    ids = []
    i = 0
    while i < len(argv):
        arg = argv[i]
        if arg == "--only":
            only_given = True
            if i + 1 < len(argv):
                ids += _split(argv[i + 1])
                i += 1
        elif arg.startswith("--only="):
            only_given = True
            ids += _split(arg[len("--only="):])
        elif arg == "--explain":
            if i + 1 < len(argv):
                ids.append(argv[i + 1])
                i += 1
        elif not arg.startswith("-"):
            ids.append(arg)
        i += 1
    return only_given, ids


def _raise_system_exit(signum, _frame):
    raise SystemExit(128 + signum)


def restore_on_signal() -> None:
    """SIGTERM and SIGHUP raise SystemExit, so the harness's `finally:`
    restores run before it exits. A handler the harness installed is left
    alone."""
    import signal
    for sig in (signal.SIGTERM, signal.SIGHUP):
        if signal.getsignal(sig) in (signal.SIG_DFL, None):
            signal.signal(sig, _raise_system_exit)


BACKUP_NAME = re.compile(r"^(?P<orig>.+)\.[A-Za-z0-9]+bak$")


def interrupted_backups(root) -> list:
    """`(backup, original)` for each untracked `<tracked>.<tag>bak` under the
    repository at `root`, which a harness left when it was killed mid-arm."""
    import subprocess
    from pathlib import Path
    root = Path(root)

    def ls(*args):
        out = subprocess.run(["git", "-C", str(root), "ls-files", "-z", *args],
                             capture_output=True, text=True)
        if out.returncode != 0:
            return []
        return [p for p in out.stdout.split("\0") if p]
    tracked = set(ls())
    found = []
    for rel in ls("--others", "--exclude-standard"):
        m = BACKUP_NAME.match(rel)
        if m and m.group("orig") in tracked:
            found.append((rel, m.group("orig")))
    return sorted(found)


def refuse_interrupted_grade(root) -> int:
    """0 when no harness backup is left in the repository at `root`;
    otherwise prints the restore commands and answers 2."""
    left = interrupted_backups(root)
    if not left:
        return 0
    print("an interrupted mutation grade left its backup(s); the tree is not "
          "at its sources. Restore first, from the repository root:")
    for bak, orig in left:
        print(f"  mv {bak} {orig}")
    return 2


def _repo_root():
    from pathlib import Path
    return Path(__file__).resolve().parents[2]


LEDGER = "ci/test/mutation-control-drift.known-stale.txt"


def _strings(value, seen=None):
    """Every string inside an arm, however the harness spells arms: tuples
    and lists, dicts, and objects (their attributes)."""
    if seen is None:
        seen = set()
    if id(value) in seen:
        return
    seen.add(id(value))
    if isinstance(value, str):
        yield value
    elif hasattr(value, "__fspath__"):
        yield str(value)
    elif isinstance(value, dict):
        for v in value.values():
            yield from _strings(v, seen)
    elif isinstance(value, (list, tuple, set, frozenset)):
        for v in value:
            yield from _strings(v, seen)
    elif hasattr(value, "__dict__") and not callable(value):
        for v in vars(value).values():
            yield from _strings(v, seen)


def _arm_id(item):
    ident = getattr(item, "id", None)
    if not isinstance(ident, str):
        ident = getattr(item, "name", None)
    if not isinstance(ident, str) and isinstance(item, (tuple, list)) \
            and len(item) >= 3 and isinstance(item[0], str):
        ident = item[0]
    return ident if isinstance(ident, str) else None


def _names(text: str, subject: str) -> bool:
    return text == subject or text.endswith("/" + subject)


def arm_ids_touching(namespace: dict, subjects: list) -> list:
    """The declared arms in which any of `subjects` appears (as an edited
    file or a suite), in declaration order."""
    found = []
    for name, value in list(namespace.items()):
        if not (name.isupper() and isinstance(value, (list, tuple))):
            continue
        for item in value:
            ident = _arm_id(item)
            if ident is None or ident in found:
                continue
            if any(_names(t, s) for t in _strings(item) for s in subjects):
                found.append(ident)
    return found


def owed_subjects(namespace: dict, ledger_path=None) -> list:
    """The subjects the drift ledger holds against this harness's control
    (`<dir>/<name>-mutation-control.sha256` beside `run-<name>-mutations.py`)."""
    from pathlib import Path
    here = Path(namespace.get("__file__", "")).resolve()
    stem = here.name
    if not (stem.startswith("run-") and stem.endswith("-mutations.py")):
        return []
    root = _repo_root()
    control = (here.parent / (stem[len("run-"):-len("-mutations.py")] +
                              "-mutation-control.sha256"))
    try:
        control_rel = str(control.relative_to(root))
    except ValueError:
        control_rel = str(control)
    ledger = Path(ledger_path) if ledger_path else root / LEDGER
    subjects = []
    if ledger.exists():
        for line in ledger.read_text().splitlines():
            fields = line.split("\t")
            if len(fields) >= 2 and fields[0] == control_rel and \
                    fields[1] not in subjects:
                subjects.append(fields[1])
    return subjects


def expand_subject_selection(argv: list, namespace: dict, ledger_path=None) -> int:
    """Rewrite `--subject <path>` / `--subject=<path>` / `--owed` in `argv`
    (and in `sys.argv`, which most harnesses parse) into one `--only=<ids>`.
    0 when there was nothing to rewrite or the rewrite named arms; 2, with a
    reason, when a subject (or the ledger) names no arm."""
    import sys
    subjects, owed, dropped, i = [], False, [], 0
    while i < len(argv):
        arg = argv[i]
        if arg == "--subject" and i + 1 < len(argv):
            subjects += _split(argv[i + 1])
            dropped += [i, i + 1]
            i += 2
            continue
        if arg.startswith("--subject="):
            subjects += _split(arg[len("--subject="):])
            dropped.append(i)
        elif arg == "--owed":
            owed = True
            dropped.append(i)
        i += 1
    if not dropped:
        return 0
    if owed:
        ledgered = owed_subjects(namespace, ledger_path)
        if not ledgered:
            print("no such arm(s): --owed, and the drift ledger holds nothing "
                  "against this harness's control")
            return 2
        subjects += [s for s in ledgered if s not in subjects]
    if not subjects:
        print("no such arm(s): --subject names no file")
        return 2
    ids = arm_ids_touching(namespace, subjects)
    if not ids:
        print(f"no such arm(s): no arm edits or is graded by {subjects}; "
              "nothing in this harness reads them")
        return 2
    print(f"--subject {', '.join(subjects)} -> --only={','.join(ids)}")
    original = [argv[j] for j in dropped]
    first = dropped[0]
    for j in reversed(dropped):
        del argv[j]
    argv.insert(first, "--only=" + ",".join(ids))
    tail = sys.argv[1:]
    for k in range(len(tail) - len(original) + 1):
        if tail[k:k + len(original)] == original:
            sys.argv[1 + k:1 + k + len(original)] = ["--only=" + ",".join(ids)]
            break
    return 0


def refuse_undeclared_arms(argv: list, namespace: dict) -> int:
    """0 when the command line's arm ids are all declared; otherwise prints
    why and answers 2, before the harness has touched anything. It also
    refuses a tree an interrupted grade left mutated, and installs
    `restore_on_signal`."""
    restore_on_signal()
    left = refuse_interrupted_grade(_repo_root())
    if left:
        return left
    selected = expand_subject_selection(argv, namespace)
    if selected:
        return selected
    declared = declared_arm_ids(namespace)
    if not declared:
        print("no such arm(s): the harness declares no arm ids this guard can "
              "read — refusing rather than checking nothing")
        return 2
    only_given, wanted = requested_arm_ids(argv)
    if only_given and not wanted:
        print("no such arm(s): --only names no arm (an empty filter is not "
              "'every arm')")
        return 2
    unknown = [w for w in wanted if w not in declared]
    if unknown:
        print(f"no such arm(s): {unknown}; this harness declares "
              f"{len(declared)}: {', '.join(sorted(declared))}")
        return 2
    return 0


BUILD_TIMEOUT_ENV = "CT_MUTATION_BUILD_TIMEOUT"


def build_timeout(default: int, environ=None) -> int:
    """The seconds a harness's `build_with` gives one build: `default`, the
    harness's own TIMEOUT, unless `$CT_MUTATION_BUILD_TIMEOUT` names a positive
    integer. Every harness reads it through here, so the variable is spelled
    once.

    Why it exists: with repro 0.2.27 a desktop rebuild under load takes longer
    than the harnesses' 3600 s (reprobuild-pm issues 6afc8f22, serial producer
    interface extraction). plat54, plat60 and plat70f were killed inside their
    builds and graded nothing. The suites keep their own TIMEOUT; only the
    build step is widened, and the Electron gates whose capture builds the
    desktop prefix first (`scripts/plat45-desktop-prefix.sh`: plat47, plat48,
    plat50, plat51, plat52, plat57), whose cost is that build. A value that is not a positive integer exits 2, the
    harnesses' usage-error code, rather than falling back silently."""
    import os
    env = os.environ if environ is None else environ
    raw = env.get(BUILD_TIMEOUT_ENV, "")
    if raw == "":
        return default
    try:
        value = int(raw)
    except ValueError:
        value = 0
    if value <= 0:
        print(f"{BUILD_TIMEOUT_ENV}={raw!r}: wanted a positive number of seconds")
        raise SystemExit(2)
    return value


def _self_test() -> int:
    """The guard's own contract, run by `ci/test/harness-argument-refusal.sh`
    before it probes the harnesses: it accepts declared ids and the flags
    that name none, and refuses each refusable shape — so a guard that let
    everything through cannot make that probe pass vacuously."""
    import contextlib
    import io

    class _Arm:
        def __init__(self, ident):
            self.id = ident

    namespace = {"ARMS": [_Arm("A1"), _Arm("B2")],
                 "SURVIVORS": [("S1", "path", "find", "replace")]}
    cases = [
        ([], 0), (["--needle-scan"], 0), (["--only=A1,B2"], 0),
        (["--only", "S1"], 0), (["A1"], 0), (["--explain", "B2"], 0),
        (["--only="], 2), (["--only=,"], 2), (["--only=ZZ"], 2),
        (["ZZ"], 2), (["--explain", "ZZ"], 2), (["--only=A1,ZZ"], 2),
    ]
    failed = 0
    for argv, want in cases:
        with contextlib.redirect_stdout(io.StringIO()):
            got = refuse_undeclared_arms(argv, namespace)
        if got != want:
            print(f"harness_guard self-test: {argv} -> {got}, want {want}")
            failed += 1
    with contextlib.redirect_stdout(io.StringIO()):
        if refuse_undeclared_arms([], {"ARMS": []}) != 2:
            print("harness_guard self-test: a harness with no arms was not refused")
            failed += 1
    # --subject / --owed: selected by the file an arm edits or is graded by,
    # in declaration order; a file no arm names is refused.
    import tempfile
    from pathlib import Path
    subject_ns = {
        "ARMS": [("E1", [("src/a/edited.nim", "find", "replace")],
                  [("src/tests/t_one.nim", "")], "edits a"),
                 ("E2", [("src/b/other.nim", "x", "y")],
                  [("src/tests/t_two.nim", "")], "edits b"),
                 ("E3", [("src/a/edited.nim", "p", "q")],
                  [("src/tests/t_two.nim", "")], "edits a again")]}
    subject_cases = [
        (["--subject", "src/a/edited.nim"], 0, ["--only=E1,E3"]),
        (["--subject=src/tests/t_two.nim"], 0, ["--only=E2,E3"]),
        (["--subject=src/b/other.nim,src/tests/t_one.nim", "--needle-scan"], 0,
         ["--only=E1,E2", "--needle-scan"]),
        (["--subject=src/nowhere.nim"], 2, None),
    ]
    for argv, want, after in subject_cases:
        argv = list(argv)
        with contextlib.redirect_stdout(io.StringIO()):
            got = expand_subject_selection(argv, subject_ns)
        if got != want or (after is not None and argv != after):
            print(f"harness_guard self-test: subject {argv} -> {got}, want "
                  f"{want} {after}")
            failed += 1
    with tempfile.TemporaryDirectory() as tmp:
        root = _repo_root()
        harness = root / "ci" / "test" / "run-guardselftest-mutations.py"
        ledger = Path(tmp) / "ledger.txt"
        ledger.write_text(
            "# prose\n"
            "ci/test/guardselftest-mutation-control.sha256\tsrc/b/other.nim\t"
            + "0" * 64 + "\t" + "1" * 64 + "\n"
            "ci/test/elsewhere-mutation-control.sha256\tsrc/a/edited.nim\t"
            + "0" * 64 + "\t" + "1" * 64 + "\n")
        owed_ns = dict(subject_ns, __file__=str(harness))
        argv = ["--owed"]
        with contextlib.redirect_stdout(io.StringIO()):
            got = expand_subject_selection(argv, owed_ns, ledger)
        if got != 0 or argv != ["--only=E2"]:
            print(f"harness_guard self-test: --owed -> {got} {argv}, want 0 "
                  "['--only=E2']")
            failed += 1
        argv = ["--owed"]
        ledger.write_text("# nothing owed\n")
        with contextlib.redirect_stdout(io.StringIO()):
            got = expand_subject_selection(argv, owed_ns, ledger)
        if got != 2:
            print(f"harness_guard self-test: --owed over an empty ledger -> {got}, want 2")
            failed += 1
    timeout_cases = [({}, 3600), ({BUILD_TIMEOUT_ENV: ""}, 3600),
                     ({BUILD_TIMEOUT_ENV: "9000"}, 9000)]
    for env, want in timeout_cases:
        got = build_timeout(3600, env)
        if got != want:
            print(f"harness_guard self-test: build_timeout {env} -> {got}, want {want}")
            failed += 1
    for bad in ["0", "-5", "soon"]:
        try:
            with contextlib.redirect_stdout(io.StringIO()):
                build_timeout(3600, {BUILD_TIMEOUT_ENV: bad})
            print(f"harness_guard self-test: build_timeout accepted {bad!r}")
            failed += 1
        except SystemExit as e:
            if e.code != 2:
                print(f"harness_guard self-test: build_timeout {bad!r} exit {e.code}, want 2")
                failed += 1
    if failed == 0:
        print(f"harness_guard self-test: "
              f"{len(cases) + 1 + len(subject_cases) + 2 + len(timeout_cases) + 3}"
              " cases as required")
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(_self_test())
