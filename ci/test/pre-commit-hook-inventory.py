#!/usr/bin/env python3
"""pre-commit-hook-inventory.py -- nix/pre-commit.nix, held to the local gate's rules.

The local gate is what a commit and a push run on the developer's machine: the
hooks nix/pre-commit.nix declares, on the staged files at commit time and over
the pushed range at push time. It is kept light -- a few minutes on a warm
checkout, with everything slower left to CI -- and it is still a gate. Two
properties of the declaration make that true, and each went missing once
without anything noticing:

  1. THE PUSH RUNS LINT-NIM'S FAST GATES. Exactly one enabled hook runs
     `ci/lint/nim.sh --fast`. It runs in the pre-push stage and not in the
     pre-commit one (the gates scan the whole tree, so per commit they would
     cost every commit), it is passed no file names (nim.sh refuses them), and
     its `files` pattern selects the Nim sources and the gates' own machinery,
     by path, so a push that touches them runs it. Before this existed, a
     ViewModel module importing a view was pushed with only the whitespace and
     large-file hooks run, and only the `lint-nim` CI job could find it.

  2. EVERY CHECK RECORDS ITS MEASURED DURATION WHERE IT IS DECLARED: each
     enabled hook carries `description = "measured: ..."` in the format
     MEASURED_FORMAT spells out below, and the recorded warm durations add up
     to a few minutes (BUDGET_SECONDS). A gate's cost is the property that
     decides whether it belongs in the local gate at all, so it is written
     beside the gate, where the next change to the gate has to look at it.

The declaration is read with ci/dev/portable-pre-commit.py's evaluator
(`load_nix_settings`, `canonical_config`) -- the one that renders it for hosts
without Nix, and that its `compare` subcommand holds in lockstep with what
git-hooks.nix generates -- so this checks what both hook paths run.
`description` is a git-hooks.nix hook option that is not rendered into the
generated config; the evaluator still reads it.

Every rule is also run against a mutated copy of the real declaration that
breaks it, and the copy must be refused by name: a check that has never been
seen failing is not evidence (CONTROLS).

Usage:
  python3 ci/test/pre-commit-hook-inventory.py [--hook-name-to FILE]

`--hook-name-to` writes the lint-nim hook's display name, for the end-to-end
push in ci/test/pre-commit-hook-inventory-test.sh to look for in pre-commit's
output. Exit status: 0 every rule holds, 1 a rule is broken, 2 could not run.
"""

from __future__ import annotations

import copy
import importlib.util
import re
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent.parent
EVALUATOR = REPO_ROOT / "ci" / "dev" / "portable-pre-commit.py"

# The one invocation of lint-nim's fast gates. Matched anywhere in the entry, so
# a `bash -c 'cd "$(git rev-parse --show-toplevel)" && exec bash ci/lint/nim.sh
# --fast'` wrapper is found too; `--fast` must be a whole word.
FAST_ENTRY = re.compile(r"\bci/lint/nim\.sh --fast(?![\w-])")

# Paths a push must be able to touch and get the fast gates run: a ViewModel
# module (the front-end layering gate's subject), a gate's committed baseline,
# and the stage script itself.
SAMPLE_INPUTS = (
    "src/frontend/headless_app/headless_app.nim",
    "ci/test/front-end-layering.allow",
    "ci/lint/nim.sh",
)

# measured: <warm> warm[, <cold> cold[ (<note>)]]; <what ran>; <host>, <date>, at <commit>
#
# e.g. "measured: 0.3 s warm; one staged script; 4-vCPU Linux VM, 2026-12-10, at 67e14451a"
MEASURED_FORMAT = (
    "measured: <warm> warm[, <cold> cold[ (<note>)]]; <what ran>; <host>, <YYYY-MM-DD>, at <commit>"
)
_DURATION = r"\d+(?:\.\d+)? (?:ms|s|min)"
MEASURED = re.compile(
    r"^measured: (?P<warm>\d+(?:\.\d+)?) (?P<unit>ms|s|min) warm"
    rf"(?:, {_DURATION} cold(?: \([^()]*\))?)?"
    r"; (?P<what>[^;]+); (?P<where>[^;]+), (?P<date>\d{4}-\d{2}-\d{2}), at (?P<sha>[0-9a-f]{9,40})$"
)
UNIT_SECONDS = {"ms": 0.001, "s": 1.0, "min": 60.0}

# "A few minutes": the sum of every hook's recorded warm duration. A commit runs
# only the hooks whose files it stages and a push only the pre-push ones, so the
# sum overstates any single commit or push; it is the ceiling, not the typical.
#
# It also counts a figure measured for several hooks at once for each of them,
# deliberately. clippy, cargo-check and rustfmt were timed together (one staged
# .rs file runs all three) and each records that joint figure, so the sum counts
# it three times: a conservative upper bound, kept until each Rust hook is timed
# on its own in a checkout that has the db-backend's sibling repositories.
BUDGET_SECONDS = 300.0


def load_evaluator():
    spec = importlib.util.spec_from_file_location("portable_pre_commit", EVALUATOR)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"cannot load {EVALUATOR}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def lint_nim_hooks(config: dict) -> list[dict]:
    return [h for h in config["repos"][0]["hooks"] if FAST_ENTRY.search(h["entry"])]


def check(settings: dict, evaluator) -> tuple[list[str], dict | None]:
    """Every broken rule as one finding, and the lint-nim hook when there is one."""
    findings: list[str] = []
    try:
        config = evaluator.canonical_config(copy.deepcopy(settings))
    except evaluator.NixSubsetError as exc:
        return [f"nix/pre-commit.nix does not render: {exc}"], None

    # Rule 1: the push runs lint-nim's fast gates.
    hooks = lint_nim_hooks(config)
    hook = hooks[0] if len(hooks) == 1 else None
    if not hooks:
        findings.append(
            "no enabled hook runs `ci/lint/nim.sh --fast`: a push runs none of lint-nim's fast gates"
        )
    elif len(hooks) > 1:
        findings.append(
            "more than one hook runs `ci/lint/nim.sh --fast` ("
            + ", ".join(h["id"] for h in hooks)
            + "): every push would pay for the fast gates more than once"
        )
    if hook is not None:
        hid = hook["id"]
        if "pre-push" not in hook["stages"]:
            findings.append(f"{hid}: not in the pre-push stage (stages: {hook['stages']}), so no push runs it")
        if "pre-commit" in hook["stages"]:
            findings.append(
                f"{hid}: in the pre-commit stage; the fast gates scan the whole tree, so they belong "
                "to the push, not to every commit"
            )
        if hook["pass_filenames"]:
            findings.append(
                f"{hid}: pass_filenames is true; the gates scan the whole tree and nim.sh refuses file names"
            )
        if hook["types"] != ["file"] or hook["types_or"]:
            findings.append(
                f"{hid}: selects by file type (types {hook['types']}, types_or {hook['types_or']}); "
                "it must select by path, so every input of the gates counts"
            )
        for path in SAMPLE_INPUTS:
            reasons = []
            if not re.search(hook["files"], path):
                reasons.append(f"its files pattern {hook['files']!r} does not match it")
            if re.search(hook["exclude"], path):
                reasons.append(f"its exclude {hook['exclude']!r} matches it")
            if config.get("exclude") and re.search(config["exclude"], path):
                reasons.append("the global exclude matches it")
            if reasons:
                findings.append(f"{hid}: a push touching {path} does not run it: " + "; ".join(reasons))

    # Rule 2: every enabled hook records its measured duration, and they add up
    # to a few minutes.
    total = 0.0
    for hid in sorted(settings["hooks"]):
        spec = settings["hooks"][hid]
        if not isinstance(spec, dict) or not spec.get("enable", False):
            continue
        description = spec.get("description")
        if not isinstance(description, str) or not description.strip():
            findings.append(
                f"{hid}: records no measured duration where it is declared "
                f'(add `description = "{MEASURED_FORMAT}";`)'
            )
            continue
        match = MEASURED.match(description)
        if match is None:
            findings.append(
                f"{hid}: its description is not a measured duration in the form "
                f'"{MEASURED_FORMAT}": {description!r}'
            )
            continue
        total += float(match["warm"]) * UNIT_SECONDS[match["unit"]]
    if total > BUDGET_SECONDS:
        findings.append(
            f"the recorded warm durations add up to {total:.1f} s, over the local gate's budget of "
            f"{BUDGET_SECONDS:.0f} s: move the slowest check to CI"
        )
    return findings, hook


def _set_description(hid: str, text: str | None):
    def mutate(settings: dict) -> None:
        if text is None:
            settings["hooks"][hid].pop("description", None)
        else:
            settings["hooks"][hid]["description"] = text

    return mutate


# Each control breaks one rule in a copy of the real declaration; the copy must
# be refused with a finding that contains the expected phrase.
def controls(real: dict, hook: dict | None) -> list[tuple[str, object, str]]:
    out: list[tuple[str, object, str]] = []
    timed = sorted(h for h, s in real["hooks"].items() if isinstance(s, dict) and s.get("enable"))
    first = timed[0] if timed else None
    if hook is not None:
        hid = hook["id"]

        def drop(settings: dict) -> None:
            del settings["hooks"][hid]

        def at_commit(settings: dict) -> None:
            settings["hooks"][hid]["stages"] = ["pre-commit"]

        def with_names(settings: dict) -> None:
            settings["hooks"][hid]["pass_filenames"] = True

        def docs_only(settings: dict) -> None:
            settings["hooks"][hid]["files"] = "\\.md$"

        out += [
            ("the lint-nim hook removed", drop, "no enabled hook runs"),
            ("the lint-nim hook moved to the pre-commit stage", at_commit, "not in the pre-push stage"),
            ("the lint-nim hook passed file names", with_names, "pass_filenames is true"),
            ("the lint-nim hook selecting only Markdown", docs_only, "does not run it"),
        ]
    if first is not None:
        out += [
            ("a hook's measured duration removed", _set_description(first, None), "records no measured duration"),
            (
                "a measured duration with no date or commit",
                _set_description(first, "measured: 1 s warm; one file; a VM"),
                "is not a measured duration",
            ),
            (
                "a hook measured at ten minutes",
                _set_description(first, "measured: 10 min warm; one file; a VM, 2026-12-10, at 0123456789"),
                "over the local gate's budget",
            ),
        ]
    return out


def main(argv: list[str]) -> int:
    hook_name_to = None
    if argv[:1] == ["--hook-name-to"] and len(argv) == 2:
        hook_name_to = Path(argv[1])
    elif argv:
        print(__doc__.split("Usage:")[1].split("Exit status")[0].strip(), file=sys.stderr)
        return 2

    try:
        evaluator = load_evaluator()
        real = evaluator.load_nix_settings()
    except Exception as exc:  # the evaluator raises NixSubsetError and OSError alike
        print(f"FAIL nix/pre-commit.nix could not be read: {exc}")
        return 2

    failures = 0
    findings, hook = check(real, evaluator)
    if findings:
        failures += 1
        print("FAIL nix/pre-commit.nix breaks the local gate's rules:")
        for finding in findings:
            print(f"       - {finding}")
    else:
        print(
            f"ok   the push runs lint-nim's fast gates ({hook['id']}), and every enabled hook "
            "records its measured duration"
        )

    planned = controls(real, hook)
    if hook is None:
        failures += 1
        print("FAIL the lint-nim hook's controls cannot be built: there is no single lint-nim hook")
    for label, mutate, phrase in planned:
        mutated = copy.deepcopy(real)
        mutate(mutated)
        got, _ = check(mutated, evaluator)
        if any(phrase in finding for finding in got):
            print(f"ok   control: {label} is refused")
        else:
            failures += 1
            print(f"FAIL control: {label} is NOT refused (expected a finding containing {phrase!r})")
            for finding in got:
                print(f"       - {finding}")

    if hook_name_to is not None and hook is not None:
        hook_name_to.write_text(hook["name"] + "\n", encoding="utf-8")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
