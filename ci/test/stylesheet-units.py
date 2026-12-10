#!/usr/bin/env python3
"""stylesheet-units.py -- no stylesheet sizes anything in px, run on its own.

THE DEFECT
----------
`ci/test/ui-design-decisions.py` runs its checks in order and stops at the
first one that fails. While a recorded decision's guard text was missing from
the tree, the px check after it never ran, and three px sizes reached `agents`
with nothing reporting them:

    components/status_bar.styl
        box-shadow: inset 0 1px 0 0 colors-ui-divider-subtle
    components/status_bar.styl
        border-left: 1px solid colors-ui-divider-subtle
    components/text_editor.styl
        padding: 2px 0

They are written in rem now, px / 16 with the root at 16px: `0.0625rem` for
1px and `0.125rem` for 2px, the spelling the rest of the stylesheets use. A rem
is the root element's font size (CSS Values and Units Level 4,
https://www.w3.org/TR/css-values-4/#font-relative-lengths), so at the 16px
root these are the same whole pixels as before.

WHAT THIS CHECKS
----------------
The guard's px check, whatever the guard's earlier checks say: every `.styl`
file under the guard's `STYLES_DIR` is read with the guard's own `px_values`.
The predicate is imported, not written a second time, so this check and the
units rule cannot disagree about what "sizes something in px" means. The rule
itself is "Units" under "Standing rules" in `docs/UI-Design-Decisions.md`.

The subject is spelled here as `STYLES_DIR.rglob("*.styl")` because the guard
keeps that expression inside its `main()`, and the guard belongs to the design
owner. Keep the two the same.

CONTROLS FIRST
--------------
A scan that can no longer see px reports a clean tree, so before the tree is
judged:

  * the guard's own controls run (`run_controls`). `python3 -O` is refused,
    because it strips the `assert` statements those controls are made of;
  * the three declarations above, exactly as the guard reported them, must be
    found, and the same declarations in rem must not be;
  * the subject must be the stylesheet tree: at least MIN_STYLESHEETS files,
    with the two files the defect was in among them.

Standard library only and no build. It runs from any directory and writes
nothing (no bytecode cache either):

    python3 ci/test/stylesheet-units.py

CI runs it in the ViewModel workflow, beside the other stylesheet checks.
Exit status: 0 when every control passes and no stylesheet sizes anything in
px; 1 otherwise, with the reason on stdout.
"""

import importlib.util
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
GUARD = REPO_ROOT / "ci" / "test" / "ui-design-decisions.py"

# What this check takes from the guard. If a refactor of the guard drops one,
# this check fails and names it. It does not quietly use less of the guard.
GUARD_NAMES = ("px_values", "run_controls", "STYLES_DIR", "DECISIONS_DOC")

# There were 104 stylesheets on 2026-12-10, 80 of them in components/. The
# floor is below 104, so retiring a few sheets does not trip it, and above 80,
# so a scan narrowed to components/ does. A wrong directory or a broken glob
# finds none.
MIN_STYLESHEETS = 90

# The files the defect was found in, relative to the guard's STYLES_DIR.
DEFECT_FILES = ("components/status_bar.styl", "components/text_editor.styl")

# Each declaration the guard reported, verbatim, beside the same declaration
# in rem as the stylesheets now write it.
REPORTED_DECLARATIONS = (
    ("box-shadow: inset 0 1px 0 0 colors-ui-divider-subtle",
     "box-shadow: inset 0 0.0625rem 0 0 colors-ui-divider-subtle"),
    ("border-left: 1px solid colors-ui-divider-subtle",
     "border-left: 0.0625rem solid colors-ui-divider-subtle"),
    ("padding: 2px 0",
     "padding: 0.125rem 0"),
)


class CheckUnusable(Exception):
    """The guard is unusable or a control failed; the check is untrusted."""


def load_guard(path=None):
    """The guard (default GUARD) as a module, loaded by path because its file
    name is not an identifier.

    Loading it runs only its definitions; its `main()` sits behind
    `if __name__ == "__main__"`. No bytecode is written into the worktree.
    """
    path = GUARD if path is None else Path(path)
    if not path.is_file():
        raise CheckUnusable(f"{path} is missing")
    spec = importlib.util.spec_from_file_location("ui_design_decisions", path)
    if spec is None or spec.loader is None:
        raise CheckUnusable(f"{path} cannot be loaded as a module")
    guard = importlib.util.module_from_spec(spec)
    writes_bytecode = sys.dont_write_bytecode
    sys.dont_write_bytecode = True
    try:
        spec.loader.exec_module(guard)
    finally:
        sys.dont_write_bytecode = writes_bytecode
    missing = [name for name in GUARD_NAMES if not hasattr(guard, name)]
    if missing:
        raise CheckUnusable(f"{path} no longer defines {', '.join(missing)}")
    return guard


def check_controls(guard):
    """Raise CheckUnusable unless the guard's predicate sees this defect's px.

    The control sheet interleaves each reported declaration with its rem form,
    so a predicate that flags every line, or no line, or only some of the
    three, gives a different list of line numbers from the one expected.
    """
    if not __debug__:
        raise CheckUnusable(
            "python3 -O strips the assert statements the guard's controls are"
            " made of; run without -O")
    try:
        guard.run_controls()
    except AssertionError as error:
        raise CheckUnusable(
            f"the guard's own controls failed: {error}") from error

    lines = [".control"]
    expected = []
    for px, rem in REPORTED_DECLARATIONS:
        lines.append(f"  {px}")
        expected.append(len(lines))
        lines.append(f"  {rem}")
    found = [number for number, _ in guard.px_values("\n".join(lines) + "\n")]
    if found != expected:
        raise CheckUnusable(
            "px_values should flag the reported declarations"
            f" (lines {expected}) and not their rem forms, but it flagged"
            f" lines {found}")


def stylesheets(guard):
    """The guard's subject: every `.styl` file under its STYLES_DIR, sorted."""
    return sorted((REPO_ROOT / guard.STYLES_DIR).rglob("*.styl"))


def check_subject(guard, paths):
    """Raise CheckUnusable unless `paths` is the stylesheet tree."""
    styles_dir = REPO_ROOT / guard.STYLES_DIR
    if len(paths) < MIN_STYLESHEETS:
        raise CheckUnusable(
            f"found {len(paths)} stylesheets under {styles_dir};"
            f" expected at least {MIN_STYLESHEETS}")
    scanned = {path.relative_to(styles_dir).as_posix() for path in paths}
    absent = [name for name in DEFECT_FILES if name not in scanned]
    if absent:
        raise CheckUnusable(
            f"the scan of {styles_dir} does not include {', '.join(absent)},"
            " the files this check was written for; if they moved, update"
            " DEFECT_FILES")


def px_sizes(guard, paths):
    """(path, line number, line) for each px size in `paths`, as the guard
    reports them."""
    return [
        (path.relative_to(REPO_ROOT).as_posix(), number, line)
        for path in paths
        for number, line in guard.px_values(path.read_text(encoding="utf-8"))
    ]


def main():
    try:
        guard = load_guard()
        check_controls(guard)
        paths = stylesheets(guard)
        check_subject(guard, paths)
    except CheckUnusable as error:
        print(f"FAILED: the px check cannot be trusted: {error}")
        return 1

    found = px_sizes(guard, paths)
    if found:
        print("FAILED: a stylesheet sizes something in px.\n")
        for path, number, line in found:
            print(f"  {path}:{number}: {line}")
        print("\nWrite it in rem (px / 16) or em; see Units in"
              f" {guard.DECISIONS_DOC}.")
        return 1

    print(f"OK: no px in the {len(paths)} stylesheets under {guard.STYLES_DIR};"
          " the guard's controls pass, and its predicate finds the reported"
          " declarations in px and not in rem.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
