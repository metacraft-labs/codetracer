#!/usr/bin/env python3
"""Every scenario file is in a lane, or says where else it runs.

A scenario that no lane lists runs nowhere: `ci/test/scenarios.sh lane <name>`
runs a lane's `applicable:` list, and the scenario lanes' legs shard exactly
those lists. Writing a scenario and not adding it to a lane is easy, and it
fails nothing. `event-log/columns-handle-enter-moves-row-down.yaml` sat beside
its siblings for days without a lane, and the proof that its fix holds could
not include it.

A file under src/tests/scenarios/ that ends in .yaml or .yml is a scenario,
except under the directories that hold other things (lanes, pack, bindings,
inventory, drafts, fixtures). A file is covered when some lane's
`applicable:` or `unsupported:` list names it, or when
src/tests/scenarios/lanes/no-lane.tsv names it with the reason it is in no
lane. A row there whose file does not exist, or that a lane now lists, is
refused too, so the allowance cannot go stale.

Usage: ci/test/scenario-lane-coverage.py    (exit 1 naming each file)
"""

import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
SCENARIOS = os.path.join(ROOT, "src/tests/scenarios")
LANES = os.path.join(SCENARIOS, "lanes")
NO_LANE = os.path.join(LANES, "no-lane.tsv")
NOT_SCENARIOS = {"lanes", "pack", "bindings", "inventory", "drafts", "fixtures"}
LIST_ENTRY = re.compile(r"^\s*-\s*(\.\./\S+\.ya?ml)\s*(#.*)?$")
LIST_KEY = re.compile(r"^([a-z-]+):")


def scenario_files():
    found = set()
    for top in sorted(os.listdir(SCENARIOS)):
        path = os.path.join(SCENARIOS, top)
        if top in NOT_SCENARIOS or not os.path.isdir(path):
            continue
        for d, _, files in os.walk(path):
            for f in files:
                if f.endswith((".yaml", ".yml")):
                    found.add(os.path.relpath(os.path.join(d, f), SCENARIOS))
    return found


def listed_in_lanes():
    listed = {}
    for name in sorted(os.listdir(LANES)):
        if not name.endswith(".lane.yaml"):
            continue
        key = None
        with open(os.path.join(LANES, name)) as lane:
            for line in lane:
                k = LIST_KEY.match(line)
                if k:
                    key = k.group(1)
                    continue
                m = LIST_ENTRY.match(line)
                if m and key in ("applicable", "unsupported"):
                    rel = os.path.normpath(os.path.join("lanes", m.group(1)))
                    listed.setdefault(rel, []).append(name)
    return listed


def allowed():
    rows = {}
    with open(NO_LANE) as f:
        for n, line in enumerate(f, 1):
            line = line.rstrip("\n")
            if not line or line.startswith("#") or line.startswith("scenario\t"):
                continue
            path, _, why = line.partition("\t")
            if not why.strip():
                print(f"no-lane.tsv:{n}: {path} gives no reason", file=sys.stderr)
                sys.exit(1)
            rows[path] = why
    return rows


def main():
    files = scenario_files()
    listed = listed_in_lanes()
    allow = allowed()
    failures = []
    for f in sorted(files):
        if f not in listed and f not in allow:
            failures.append(f"{f}: in no lane, and no-lane.tsv does not say why")
    for f in sorted(allow):
        if f not in files:
            failures.append(f"no-lane.tsv names {f}, which does not exist")
        elif f in listed:
            failures.append(f"no-lane.tsv names {f}, which {', '.join(listed[f])} lists")
    if failures:
        print("scenario-lane-coverage: FAILED", file=sys.stderr)
        for line in failures:
            print(f"  {line}", file=sys.stderr)
        sys.exit(1)
    print(f"scenario-lane-coverage: ok — {len(files)} scenario files, "
          f"{len(files) - len(allow)} in a lane, {len(allow)} named in no-lane.tsv")


if __name__ == "__main__":
    main()
