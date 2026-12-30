#!/usr/bin/env python3
"""checkout-credential-test.py -- every checkout says `persist-credentials: false`.

The rule holds for each use of actions/checkout, in workflows and in composite
actions. Submodules are not affected: checkout fetches them itself. A step
that needs a token takes it in its own `env:`.

Negative control: with the setting removed, or set to anything else, the
checker must name every checkout.
"""

import copy
import pathlib
import sys

import yaml

ROOT = pathlib.Path(__file__).resolve().parents[2]


def step_lists(doc):
    """(place, steps) of every job of a workflow and of a composite action."""
    for name, job in (doc.get("jobs") or {}).items():
        yield f"job '{name}'", job.get("steps") or []
    yield "action", (doc.get("runs") or {}).get("steps") or []


def checkouts(docs):
    for path, doc in docs.items():
        for place, steps in step_lists(doc):
            for step in steps:
                if str(step.get("uses") or "").lower().startswith("actions/checkout@"):
                    yield f"{path}: {place}, step '{step.get('name', step['uses'])}'", step


def defects(docs):
    return [
        where
        for where, step in checkouts(docs)
        if str((step.get("with") or {}).get("persist-credentials")).lower() != "false"
    ]


def spoiled(docs, value):
    docs = copy.deepcopy(docs)
    for _, step in checkouts(docs):
        with_ = step.setdefault("with", {})
        with_.pop("persist-credentials", None)
        if value is not None:
            with_["persist-credentials"] = value
    return docs


def main():
    github = ROOT / ".github"
    paths = [
        p
        for pattern in ("workflows/*.yml", "workflows/*.yaml", "actions/**/action.yml", "actions/**/action.yaml")
        for p in sorted(github.glob(pattern))
    ]
    docs = {str(p.relative_to(ROOT)): yaml.safe_load(p.read_text(encoding="utf-8")) or {} for p in paths}
    total = len(list(checkouts(docs)))
    failed = False
    if total == 0:
        print("  FAIL no checkout found: the test looks in the wrong place")
        failed = True
    for value in (None, True, "${{ inputs.keep }}"):
        named = len(defects(spoiled(docs, value)))
        if named != total:
            print(f"  FAIL control: with persist-credentials {value!r}, {named} of {total} checkouts are named")
            failed = True
    for where in defects(docs):
        print(f"  FAIL {where} does not say `persist-credentials: false`")
        failed = True
    if failed:
        return 1
    print(f"all checks passed: {total} checkouts")
    return 0


if __name__ == "__main__":
    sys.exit(main())
