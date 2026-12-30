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


def gpui_shim_path(root=None, environ=None):
    """The isonim-gpui shim a suite compiled in `root` loads, by the rule
    `isonim_gpui/bindings.nim` applies at compile time: the shim under the
    isonim-gpui whose `src/` Nim resolves, at `rust/target/debug`. That `src/`
    is `$ISONIM_GPUI_SRC` when it names a directory (`config.nims` adds it
    after the sibling, and Nim searches the last added path first), else the
    sibling checkout beside this repository."""
    import os
    import sys
    from pathlib import Path
    env = os.environ if environ is None else environ
    root = Path(root) if root else _repo_root()
    src = env.get("ISONIM_GPUI_SRC", "")
    base = (Path(src).parent if src and Path(src).is_dir()
            else root.parent / "isonim-gpui")
    name = {"darwin": "libgpui_nim_shim.dylib",
            "win32": "gpui_nim_shim.dll"}.get(sys.platform, "libgpui_nim_shim.so")
    return base / "rust" / "target" / "debug" / name


NIM_RUN_FAILED = "Error: execution of an external program failed"

# The labels of a run that ended before its suite reported: none is a kill.
# A harness's grade treats every one as it treated DID-NOT-COMPILE.
UNFINISHED_RUN = ("DID-NOT-COMPILE", "DID-NOT-START", "DID-NOT-FINISH")


def classify_unfinished_run(out):
    """The label for a `nim c -r` run that printed no `Check failed:` and no
    `[FAILED]`, or `None` when nothing says it ended early.

    `nim c -r` prints `Error: execution of an external program failed` only
    when the PROGRAM exits non-zero, so only after it compiled. "An `Error:`
    line and no check failure" therefore does not mean the suite did not
    compile. A suite that cannot load isonim-gpui's shim, or whose replay
    prerequisite is missing (`Error: unhandled exception: prerequisite
    missing`), dies before its first case, and was labelled DID-NOT-COMPILE:
    a start failure graded as a fault in the mutant. So:

      * DID-NOT-COMPILE: an `Error:` line and no run-failure line, so the
        program never ran;
      * DID-NOT-START: the program ran and printed no result line: a library
        it loads or a prerequisite it needs is missing, or it died before its
        first case;
      * DID-NOT-FINISH: it printed results, then died without a failure line.

    None of these is a kill: no check in the suite saw the mutant."""
    if NIM_RUN_FAILED in out:
        results = out.count("[OK]") + out.count("[FAILED]")
        return "DID-NOT-START" if results == 0 else "DID-NOT-FINISH"
    if "Error:" in out:
        return "DID-NOT-COMPILE"
    return None


# EVERY CASE A GRADED RUN SHOULD RUN, RAN.
#
# A harness read "exit 0 and at least one `[OK]`" as GREEN. A suite run that
# reported fewer cases than it has — a filter that now matches fewer names, a
# case compiled out by a `when`, a generating loop that yields fewer — passed
# as a full baseline, and a declared survivor that ran half its suite passed
# as "survived". Both certify less than the arms were graded against, and
# nothing said so. So a harness that grades by case-reporting runs declares,
# for each (suite, filter) it runs, the number of cases that run must report
# (its `EXPECTED_CASES`), and:
#
#   * a graded (suite, filter) with no declared number is refused before
#     anything is mutated (`undeclared_case_counts`);
#   * a run that exits 0 having reported another number is not GREEN but
#     WRONG_CASE_COUNT (`case_count_shortfall`), which aborts a baseline and
#     fails an arm or a declared survivor, as an unfinished run does.
#
# The number is written by hand, checked against the suite's own cases, never
# read back from a run: a count taken from a run would bless the very
# shortfall it is meant to catch.
WRONG_CASE_COUNT = "WRONG-CASE-COUNT"

_RESULT_LINE = re.compile(r"^\s*\[(?:OK|FAILED)\]\s", re.M)


def unittest_cases_ran(out: str) -> int:
    """The cases a std/unittest run reports as run: its `[OK]` and `[FAILED]`
    result lines, each at the start of a line. A `[SKIPPED]` case did not
    run, and a `[OK]` printed inside a message is not a result."""
    return len(_RESULT_LINE.findall(out))


def case_count_shortfall(ran: int, expected) -> str:
    """'' when a run reported exactly the cases expected of it, else why not."""
    if expected is None:
        return "no expected case count is declared for this run"
    if ran != expected:
        return f"ran {ran} case(s), expected {expected}"
    return ""


def undeclared_case_counts(pairs, expected: dict) -> list:
    """The graded runs, `(suite, filter)` as `expected` keys them, that have
    no declared case count, in the order given."""
    return [p for p in pairs if p not in expected]


def lane_run_env(lane, needs_gpui_shim=False, root=None, environ=None,
                 dev_shell_libs=False):
    """`(env, problem)`: the environment a suite of test lane `lane` RUNS with,
    or `(None, why)` when it cannot run as the lane runs it.

    The lane runner prepends `test_lane_run_library_path <lane>`
    (`ci/lib/test-lane-files.sh`) to `LD_LIBRARY_PATH` when it runs a suite. A
    harness that compiles and runs the same suite itself must do the same, or
    a suite that loads isonim-gpui's shim exits 1 before its first case with
    `could not load: libgpui_nim_shim.so`. It prints no result line, so the
    harness's control "ran nothing", and the grade measured the person running
    it rather than the arms. This reads the path from the same helper, so the
    lane and the harnesses cannot spell it twice.

    With `needs_gpui_shim`, a shim that is not built is a refusal ("shim not
    built"), and so, on Linux, is an empty run library path: outside the dev
    shell the shim's window-stack libraries are not on any path (the variable
    the helper reads is the dev shell's), and the run would be vacuous the
    same way.

    With `dev_shell_libs`, the dev shell's run-time libraries
    (`CT_LD_LIBRARY_PATH`, else `CODETRACER_LD_LIBRARY_PATH`: its sqlite, pcre,
    glib and OpenSSL) go between the lane's directories and the inherited
    `LD_LIBRARY_PATH`, the order `lane_run_artifact` in
    `ci/lib/run-nim-test-lane.sh` gives a native suite. Without them a suite,
    or a program it starts, dies at its start with `could not load:
    libcrypto.so`. Use it only for a run that does not compile: the lane
    keeps these libraries off the Nim compiler's loader path, so a harness
    that wants them compiles first and runs the program it built."""
    import os
    import subprocess
    import sys
    from pathlib import Path
    root = Path(root) if root else _repo_root()
    env = dict(os.environ if environ is None else environ)
    import shutil
    bash = shutil.which("bash", path=env.get("PATH") or os.environ.get("PATH")) or "bash"
    proc = subprocess.run(
        [bash, "-c", '. ci/lib/test-lane-files.sh && test_lane_run_library_path "$1"',
         "lane_run_env", lane],
        cwd=root, capture_output=True, text=True, env=env)
    if proc.returncode != 0:
        return None, (f"could not read the `{lane}` lane's run library path out "
                      f"of ci/lib/test-lane-files.sh: {proc.stderr.strip()}")
    extra = proc.stdout.strip()
    # The dev shell's libraries go on the suite's path only, not on the helper
    # that read the lane's: lane, then dev shell, then inherited.
    shell_libs = ((env.get("CT_LD_LIBRARY_PATH")
                   or env.get("CODETRACER_LD_LIBRARY_PATH") or "")
                  if dev_shell_libs else "")
    parts = [x for x in (extra, shell_libs, env.get("LD_LIBRARY_PATH", "")) if x]
    if parts:
        env["LD_LIBRARY_PATH"] = ":".join(parts)
    if needs_gpui_shim:
        shim = gpui_shim_path(root, env)
        if not shim.exists():
            return None, (f"shim not built: {shim} does not exist, so every suite "
                          f"that loads it would exit before its first case. Build "
                          f"it with `cd {shim.parents[3]} && just rust-build`")
        if sys.platform.startswith("linux") and not extra:
            return None, (f"the `{lane}` lane's run library path is empty "
                          "(CODETRACER_GPUI_RUNTIME_LIB_PATH is unset): run the "
                          "harness inside the dev shell, which exports it")
    return env, ""


RUN_LOG_ENV = "CT_MUTATION_RUN_LOGS"
_RUN_LOG = {}
_RUN_LOG_SKIP_MODES = {"--needle-scan", "--record-control-hashes",
                       "--enumerate-touched", "--explain", "--help", "-h"}


def run_log_start(harness, root=None, environ=None):
    """Keep every suite run's full output from here on, one file per run, in a
    directory of its own for this grade: `$CT_MUTATION_RUN_LOGS/<harness>/
    <time>-<pid>/` (default `test-logs/mutations/`, which git ignores). The
    directory is made at the first kept run, so a refusal, a needle scan or a
    record makes none, and an earlier grade's evidence is never overwritten.

    A failure that depends on the environment (a shim that does not load, a
    prerequisite that is missing, a display that is not there) was visible
    only as a label: the harness kept no output, and the only way to learn why
    was to run the suite again, under other conditions. Now the run itself
    says why."""
    import os
    import time
    from pathlib import Path
    env = os.environ if environ is None else environ
    root = Path(root) if root else _repo_root()
    base = Path(env.get(RUN_LOG_ENV) or root / "test-logs" / "mutations")
    stamp = time.strftime("%Y%m%d-%H%M%S") + f"-{os.getpid()}"
    _RUN_LOG.clear()
    _RUN_LOG.update(dir=base / harness / stamp, made=False, n=0, tag="baseline")
    return _RUN_LOG["dir"]


def run_log_tag(arm):
    """Name the runs that follow: `"baseline"`, `"control"`, or an arm, given
    as its id, as an object with an `id` or a `name`, or as a tuple whose first
    field is the id."""
    if isinstance(arm, str):
        tag = arm
    elif getattr(arm, "id", None) is not None:
        tag = arm.id
    elif getattr(arm, "name", None) is not None:
        tag = arm.name
    elif isinstance(arm, (tuple, list)) and arm:
        tag = arm[0]
    else:
        tag = arm
    _RUN_LOG["tag"] = str(tag)


def keep_run_output(suite, out, verdict=""):
    """Write one run's output to the run log; returns its path, or `None` when
    the harness did not start one."""
    from pathlib import Path
    if not _RUN_LOG:
        return None
    if not _RUN_LOG["made"]:
        _RUN_LOG["dir"].mkdir(parents=True, exist_ok=True)
        _RUN_LOG["made"] = True
        print(f"suite outputs are kept in {_RUN_LOG['dir']}", flush=True)
    _RUN_LOG["n"] += 1
    tag = "".join(c if c.isalnum() or c in "-_." else "_" for c in _RUN_LOG["tag"])[:40]
    name = "".join(c if c.isalnum() or c in "-_." else "_"
                   for c in Path(str(suite)).stem)[:60]
    path = _RUN_LOG["dir"] / f"{_RUN_LOG['n']:03d}-{tag}-{name}.log"
    text = out if isinstance(out, str) else out.decode("utf-8", "replace")
    path.write_text(f"# run of: {suite}\n# arm: {_RUN_LOG['tag']}\n"
                    f"# verdict: {verdict}\n\n{text}")
    return path


def _run_name(args):
    """The suite, script or tool a captured command ran, for its file name."""
    import shlex
    if isinstance(args, str):
        args = shlex.split(args) if args else []
    args = [str(a) for a in args]
    for a in reversed(args):
        if a.endswith((".nim", ".sh", ".ts", ".js", ".py", ".json")):
            return a
    return " ".join(args[:2]) or "command"


def _is_bookkeeping(args):
    text = args if isinstance(args, str) else " ".join(str(a) for a in args)
    first = text.split()[0] if text.split() else ""
    return (first.rsplit("/", 1)[-1] == "git" or "test-lane-files.sh" in text
            or first.rsplit("/", 1)[-1] in ("sha256sum", "realpath", "uname"))


def capture_subprocess_runs():
    """From here on, keep the output of every `subprocess.run` that captures
    it (a suite, a build, a scenario script), except git and lane bookkeeping.
    Installed once per process."""
    import subprocess
    if getattr(subprocess.run, "_harness_guard_keeps", False):
        return
    original = subprocess.run

    def run(*args, **kwargs):
        p = original(*args, **kwargs)
        cmd = args[0] if args else kwargs.get("args", "")
        captured = (kwargs.get("capture_output")
                    or kwargs.get("stdout") == subprocess.PIPE)
        if captured and not _is_bookkeeping(cmd):
            def text(x):
                return x if isinstance(x, str) else (x or b"").decode("utf-8", "replace")
            keep_run_output(_run_name(cmd), text(p.stdout) + text(p.stderr),
                            f"rc {p.returncode}")
        return p
    run._harness_guard_keeps = True
    subprocess.run = run


def start_run_log(namespace=None, argv=None, name=None, root=None):
    """What a harness calls once its arguments are accepted: a run log for
    this grade, filled by every captured `subprocess.run`. Not for a needle
    scan, a record or an enumeration, which grade nothing."""
    import sys
    from pathlib import Path
    argv = sys.argv[1:] if argv is None else argv
    if any(a.split("=", 1)[0] in _RUN_LOG_SKIP_MODES for a in argv):
        return None
    if name is None:
        name = Path(namespace["__file__"]).stem
        name = name.removeprefix("run-").removesuffix("-mutations")
    run_log_start(name, root)
    capture_subprocess_runs()
    return _RUN_LOG["dir"]


def shim_suite_envs(suite_lanes, root=None, environ=None):
    """`(envs, problem)` for a harness whose suites load isonim-gpui's shim:
    `suite_lanes` maps each such suite to the test lane that owns it, and
    `envs` maps it to the environment that lane runs it with
    (`lane_run_env(lane, needs_gpui_shim=True)`). `(None, why)` when any lane
    cannot run its suites: the harness refuses before its control, rather than
    grading a run that could not load the shim."""
    envs, by_lane = {}, {}
    for suite, lane in suite_lanes.items():
        if lane not in by_lane:
            env, why = lane_run_env(lane, needs_gpui_shim=True, root=root,
                                    environ=environ)
            if env is None:
                return None, f"{suite} cannot run as the `{lane}` lane runs it: {why}"
            by_lane[lane] = env
        envs[suite] = by_lane[lane]
    return envs, ""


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
    # lane_run_env: the lane's run library path is prepended; a missing shim,
    # and on Linux an empty path, are refusals, never a vacuous run.
    import os
    import sys
    with tempfile.TemporaryDirectory() as tmp:
        src = Path(tmp) / "isonim-gpui" / "src"
        src.mkdir(parents=True)
        base = {"PATH": os.environ.get("PATH", ""),
                "ISONIM_GPUI_SRC": str(src), "LD_LIBRARY_PATH": "/old",
                "CODETRACER_GPUI_RUNTIME_LIB_PATH": "/gpui/lib"}
        env, why = lane_run_env("tui", True, environ=base)
        if env is not None or not why.startswith("shim not built"):
            print(f"harness_guard self-test: lane_run_env with no shim -> {why!r}")
            failed += 1
        shim = gpui_shim_path(environ=base)
        shim.parent.mkdir(parents=True)
        shim.write_bytes(b"")
        env, why = lane_run_env("tui", True, environ=base)
        if env is None or env["LD_LIBRARY_PATH"] != "/gpui/lib:/old":
            print(f"harness_guard self-test: lane_run_env with the shim -> {why!r} "
                  f"{env and env.get('LD_LIBRARY_PATH')!r}")
            failed += 1
        bare = {k: v for k, v in base.items()
                if k != "CODETRACER_GPUI_RUNTIME_LIB_PATH"}
        env, why = lane_run_env("tui", True, environ=bare)
        if sys.platform.startswith("linux") and env is not None:
            print("harness_guard self-test: lane_run_env ran with an empty "
                  "run library path")
            failed += 1
        env, why = lane_run_env("tui", False, environ=bare)
        if env is None or env.get("LD_LIBRARY_PATH") != "/old":
            print(f"harness_guard self-test: lane_run_env without the shim need -> {why!r}")
            failed += 1
        # dev_shell_libs: the dev shell's libraries between the lane's and the
        # inherited ones; CODETRACER_LD_LIBRARY_PATH when CT_ is unset; no
        # empty element when neither is set.
        env, why = lane_run_env("tui", True, dev_shell_libs=True,
                                environ=dict(base, CT_LD_LIBRARY_PATH="/ct"))
        if env is None or env["LD_LIBRARY_PATH"] != "/gpui/lib:/ct:/old":
            print(f"harness_guard self-test: lane_run_env with the dev shell's "
                  f"libraries -> {why!r} {env and env.get('LD_LIBRARY_PATH')!r}")
            failed += 1
        env, why = lane_run_env("vm-native", False, dev_shell_libs=True,
                                environ=dict(bare, CODETRACER_LD_LIBRARY_PATH="/c2"))
        if env is None or env.get("LD_LIBRARY_PATH") != "/c2:/old":
            print(f"harness_guard self-test: lane_run_env with "
                  f"CODETRACER_LD_LIBRARY_PATH -> {why!r}")
            failed += 1
        env, why = lane_run_env("vm-native", False, dev_shell_libs=True,
                                environ=dict(bare, CT_LD_LIBRARY_PATH="/ct",
                                             CODETRACER_LD_LIBRARY_PATH="/c2"))
        if env is None or env.get("LD_LIBRARY_PATH") != "/ct:/old":
            print(f"harness_guard self-test: lane_run_env with both dev shell "
                  f"variables -> {env and env.get('LD_LIBRARY_PATH')!r}")
            failed += 1
        env, why = lane_run_env("vm-native", False, dev_shell_libs=True,
                                environ={k: v for k, v in bare.items()
                                         if k != "LD_LIBRARY_PATH"})
        if env is None or "LD_LIBRARY_PATH" in env:
            print("harness_guard self-test: lane_run_env with no libraries "
                  f"set LD_LIBRARY_PATH -> {env and env.get('LD_LIBRARY_PATH')!r}")
            failed += 1
        envs, why = shim_suite_envs({"a.nim": "tui", "b.nim": "gpui-shell"},
                                    environ=base)
        if envs is None or set(envs) != {"a.nim", "b.nim"}:
            print(f"harness_guard self-test: shim_suite_envs with the shim -> {why!r}")
            failed += 1
        shim.unlink()
        envs, why = shim_suite_envs({"a.nim": "tui"}, environ=base)
        if envs is not None or "a.nim" not in why or "shim not built" not in why:
            print(f"harness_guard self-test: shim_suite_envs with no shim -> {why!r}")
            failed += 1
    # run log: one file per run, named by the arm and the suite, in a
    # directory of this grade's own made at the first kept run; a captured
    # subprocess is kept, git is not; a needle scan starts none.
    import subprocess as _sp
    with tempfile.TemporaryDirectory() as tmp:
        log_dir = run_log_start("selftest", environ={RUN_LOG_ENV: tmp})
        made_early = log_dir.exists()
        run_log_tag("control")
        with contextlib.redirect_stdout(io.StringIO()):
            first = keep_run_output("src/a/t_one.nim", "[OK] a\n", "GREEN")
        run_log_tag(("M1", "path", "find"))
        second = keep_run_output("src/a/t_one.nim", b"could not load: x\n")
        names = sorted(p.name for p in log_dir.iterdir())
        saved_run = _sp.run
        try:
            capture_subprocess_runs()
            _sp.run(["git", "--version"], capture_output=True)
            _sp.run(["sh", "-c", "echo kept-output; exit 3", "x.sh"], capture_output=True, text=True)
            kept = sorted(p.name for p in log_dir.iterdir())
        finally:
            _sp.run = saved_run
        if (made_early or names != ["001-control-t_one.log", "002-M1-t_one.log"]
                or first.name != names[0] or "could not load: x" not in second.read_text()
                or "# arm: M1" not in second.read_text()
                or kept != names + ["003-M1-x.log"]
                or "kept-output" not in (log_dir / "003-M1-x.log").read_text()):
            print(f"harness_guard self-test: run log -> {names} {kept}")
            failed += 1
        if start_run_log({"__file__": "run-x-mutations.py"}, ["--needle-scan"]) is not None:
            print("harness_guard self-test: a needle scan started a run log")
            failed += 1
    _RUN_LOG.clear()
    # classify_unfinished_run: a run that could not load its shim is a start
    # failure, not a compile failure, and never a kill.
    run_cases = [
        ("x.nim(3, 5) Error: undeclared identifier: 'foo'", "DID-NOT-COMPILE"),
        ("could not load: libgpui_nim_shim.so\n(compile with -d:nimDebugDlOpen "
         "for more information)\n" + NIM_RUN_FAILED + ": '/tmp/t'", "DID-NOT-START"),
        (NIM_RUN_FAILED + ": '/tmp/t'", "DID-NOT-START"),
        ("Error: unhandled exception: prerequisite missing: missing replay-server\n"
         + NIM_RUN_FAILED + ": '/tmp/t'", "DID-NOT-START"),
        ("[OK] first case\n" + NIM_RUN_FAILED + ": '/tmp/t'", "DID-NOT-FINISH"),
        ("[OK] first case\n[OK] second case", None),
    ]
    for out, want in run_cases:
        got = classify_unfinished_run(out)
        if got != want:
            print(f"harness_guard self-test: classify_unfinished_run "
                  f"{out.splitlines()[0]!r} -> {got}, want {want}")
            failed += 1
    # The case count: only result lines count, a skipped case is not run, a
    # missing number and a short run are both refused, and a run that
    # reported every case passes.
    count_cases = [
        ("  [OK] a\n  [FAILED] b\n  [OK] c", 3),
        ("  [OK] a\n  [SKIPPED] b", 1),
        ("note: the log said [OK] earlier\n  [OK] a", 1),
        ("", 0),
    ]
    for out, want in count_cases:
        got = unittest_cases_ran(out)
        if got != want:
            print(f"harness_guard self-test: unittest_cases_ran {out!r} -> "
                  f"{got}, want {want}")
            failed += 1
    shortfall_cases = [((12, 12), False), ((11, 12), True), ((13, 12), True),
                       ((12, None), True), ((0, 0), False)]
    for (ran, expected), refused in shortfall_cases:
        if bool(case_count_shortfall(ran, expected)) != refused:
            print(f"harness_guard self-test: case_count_shortfall({ran}, "
                  f"{expected}) refused={not refused}, want {refused}")
            failed += 1
    if undeclared_case_counts([("a", None), ("b", "f")], {("a", None): 1}) \
            != [("b", "f")]:
        print("harness_guard self-test: undeclared_case_counts missed a run")
        failed += 1
    if failed == 0:
        print(f"harness_guard self-test: "
              f"{len(cases) + 1 + len(subject_cases) + 2 + len(timeout_cases) + 3 + 10 + 2 + len(run_cases) + len(count_cases) + len(shortfall_cases) + 1}"
              " cases as required")
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(_self_test())
