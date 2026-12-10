#!/usr/bin/env python3
"""Every scenario file is in a lane a workflow runs, or says where else it runs.

A scenario that no lane lists runs nowhere: `ci/test/scenarios.sh lane <name>`
runs a lane's `applicable:` list, and the scenario lanes' legs shard exactly
those lists. Writing a scenario and not adding it to a lane is easy, and it
fails nothing. `event-log/columns-handle-enter-moves-row-down.yaml` sat beside
its siblings for days without a lane, and the proof that its fix holds could
not include it.

A lane runs nowhere either until a workflow runs it. This check once counted
every lane, and five editor-hosted scenarios that only the emacs and nvim lanes
list passed it while no workflow ran those lanes. So a lane counts only when a
step's `run:` command under .github/workflows calls `ci/test/scenarios.sh lane
<lane>`, or a justfile recipe that calls it (`just scenario-lane <lane>`,
`just scenario-lane-xvfb <lane>`). The command names the lane, or a variable
the workflow fills: `$LANE` from an `env:` entry (`LANE: ...`), or
`${{ matrix.lane }}`, whose values are the workflow's `lane:` keys in block or
flow form (scenario-lanes.yml builds its matrix from a table of
`{leg: ..., lane: ..., shard: ...}` rows). A lane command whose lane the
workflow does not say fails the check, naming its line, since the check cannot
tell what it runs. Comments and step names run nothing. Triggers and `if:`
conditions are not evaluated: a workflow with a lane command runs that lane.

A file under src/tests/scenarios/ that ends in .yaml or .yml is a scenario,
except under the directories that hold other things (lanes, pack, bindings,
inventory, drafts, fixtures). A file is covered when the `applicable:` or
`unsupported:` list of a lane a workflow runs names it, or when
src/tests/scenarios/lanes/no-lane.tsv names it with the reason it is in no
such lane. A row there whose file does not exist, or that a lane a workflow
runs now lists, is refused too, so the allowance cannot go stale.

ci/test/scenario-lane-coverage-test.sh is this check's contract suite.

Usage: ci/test/scenario-lane-coverage.py    (exit 1 naming each file)
"""

import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
SCENARIOS = os.path.join(ROOT, "src/tests/scenarios")
LANES = os.path.join(SCENARIOS, "lanes")
NO_LANE = os.path.join(LANES, "no-lane.tsv")
WORKFLOWS = os.path.join(ROOT, ".github/workflows")
NOT_SCENARIOS = {"lanes", "pack", "bindings", "inventory", "drafts", "fixtures"}
LANE_SUFFIX = ".lane.yaml"
LIST_ENTRY = re.compile(r"^\s*-\s*(\.\./\S+\.ya?ml)\s*(#.*)?$")
LIST_KEY = re.compile(r"^([a-z-]+):")

# A lane command: scenarios.sh's `lane` subcommand, or one of the justfile's
# recipes that call it, and the lane it is given (a word, a quoted string, or
# a `${{ ... }}` expression, which holds blanks).
LANE_COMMAND = re.compile(
    r"""(?:scenarios\.sh["']?\s+lane|\bjust\s+scenario-lane(?:-xvfb)?)\s+"""
    r"""(\$\{\{.*?\}\}|"[^"]*"|'[^']*'|[^\s;&|)'"]+)"""
)
# A step's `run:` key, and what follows it on its line.
RUN_KEY = re.compile(r"^(\s*(?:-\s+)?)run:[ \t]*(.*)$")
# A comment, to YAML and to the shell alike: `#` starting a line or after a blank.
COMMENT = re.compile(r"(?:^|\s)#.*$")
LANE_NAME = re.compile(r"^[a-z][a-z0-9-]*$")
# `$NAME` or `${NAME}`; `${{ matrix.NAME }}` or `${{ env.NAME }}`.
SHELL_VARIABLE = re.compile(r"^\$(?:\{([A-Za-z_]\w*)\}|([A-Za-z_]\w*))$")
EXPRESSION = re.compile(r"^\$\{\{\s*(?:matrix|env)\.([A-Za-z_][\w-]*)\s*\}\}$")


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
        if not name.endswith(LANE_SUFFIX):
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


def uncommented(line):
    return COMMENT.sub("", line)


def run_commands(lines):
    """Yield (line number, text) for each line of a workflow's `run:` commands.

    `run: |` and `run: >` hold the lines below them that are indented deeper
    than the key; `run: <command>` is its own line. A `run:` with nothing after
    it is a mapping (`defaults: run:`), not a command.
    """
    i = 0
    while i < len(lines):
        key = RUN_KEY.match(lines[i])
        i += 1
        value = key.group(2).strip() if key else ""
        if not value:
            continue
        if value[0] not in "|>":
            yield i, value
            continue
        depth = len(key.group(1))
        while i < len(lines) and (
            not lines[i].strip() or len(lines[i]) - len(lines[i].lstrip(" ")) > depth
        ):
            yield i + 1, lines[i]
            i += 1


def values_of(key, lines):
    """What a workflow's `lines` set `key` to.

    Each `key: value` counts, whether an env entry, a matrix key or a matrix
    `include:` item, in block or flow form (`{leg: x, lane: electron}`), and
    each item of a flow list (`lane: [electron, firefox]`).
    """
    entry = re.compile(
        r"(?:^|[{,])\s*(?:-\s+)?"
        + re.escape(key)
        + r""":\s*(\$\{\{.*?\}\}|\[[^\]]*\]|"[^"]*"|'[^']*'|[^\s,}][^,}]*)"""
    )
    values = []
    for line in lines:
        for found in entry.finditer(uncommented(line)):
            value = found.group(1).strip()
            if value.startswith("["):
                values += [v.strip() for v in value[1:-1].split(",") if v.strip()]
            else:
                values.append(value)
    return values


def lanes_named(word, lines, seen=()):
    """The lanes a lane command's `word` names in its workflow's `lines`.

    None when the workflow does not say: a variable it never sets, or sets to
    something that is neither a lane's name nor another variable it sets.
    """
    if len(word) > 1 and word[0] == word[-1] and word[0] in "'\"":
        word = word[1:-1].strip()
    if LANE_NAME.match(word):
        return {word}
    variable = SHELL_VARIABLE.match(word) or EXPRESSION.match(word)
    if not variable:
        return None
    key = next(name for name in variable.groups() if name)
    if key in seen:
        return None
    lanes = set()
    for value in values_of(key, lines):
        named = lanes_named(value, lines, seen + (key,))
        if named is None:
            return None
        lanes |= named
    return lanes or None


def lanes_workflows_run():
    """{lane: the workflow files that run it}, and a failure line for each lane
    command whose lane its workflow does not say."""
    runs, failures = {}, []
    names = sorted(os.listdir(WORKFLOWS)) if os.path.isdir(WORKFLOWS) else []
    for name in names:
        if not name.endswith((".yml", ".yaml")):
            continue
        path = os.path.join(WORKFLOWS, name)
        with open(path) as workflow:
            lines = workflow.read().splitlines()
        for number, text in run_commands(lines):
            for command in LANE_COMMAND.finditer(uncommented(text)):
                lanes = lanes_named(command.group(1), lines)
                if lanes is None:
                    failures.append(
                        f"{os.path.relpath(path, ROOT)}:{number}: runs the lane "
                        f"{command.group(1)}, and the workflow does not say which lane "
                        f"that is (name it there, or set it in an env: entry or a "
                        f"matrix lane: key)"
                    )
                    continue
                for lane in lanes:
                    runs.setdefault(lane, set()).add(name)
    return runs, failures


def lane_of(lane_file):
    return lane_file[: -len(LANE_SUFFIX)]


def main():
    files = scenario_files()
    listed = listed_in_lanes()
    runs, failures = lanes_workflows_run()
    allow = allowed()

    def run_by(f):
        """The lanes a workflow runs that list `f`, each with those workflows."""
        return [
            f"{lane} (run by {', '.join(sorted(runs[lane_of(lane)]))})"
            for lane in sorted(set(listed.get(f, [])))
            if lane_of(lane) in runs
        ]

    for f in sorted(files):
        if f in allow or run_by(f):
            continue
        if f in listed:
            failures.append(
                f"{f}: listed only by {', '.join(sorted(set(listed[f])))}, which no "
                f"workflow runs, and no-lane.tsv does not say why"
            )
        else:
            failures.append(f"{f}: in no lane, and no-lane.tsv does not say why")
    for f in sorted(allow):
        if f not in files:
            failures.append(f"no-lane.tsv names {f}, which does not exist")
        elif run_by(f):
            failures.append(f"no-lane.tsv names {f}, which {', '.join(run_by(f))} lists")
    if failures:
        print("scenario-lane-coverage: FAILED", file=sys.stderr)
        for line in failures:
            print(f"  {line}", file=sys.stderr)
        sys.exit(1)
    lanes = sorted(lane_of(n) for n in os.listdir(LANES) if n.endswith(LANE_SUFFIX))
    ran = ", ".join(lane for lane in lanes if lane in runs) or "none"
    idle = ", ".join(lane for lane in lanes if lane not in runs) or "none"
    print(
        f"scenario-lane-coverage: ok — {len(files)} scenario files, "
        f"{len(files) - len(allow)} in a lane a workflow runs, "
        f"{len(allow)} named in no-lane.tsv; lanes a workflow runs: {ran}; "
        f"lanes no workflow runs: {idle}"
    )


if __name__ == "__main__":
    main()
