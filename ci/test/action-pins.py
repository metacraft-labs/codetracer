#!/usr/bin/env python3
"""Every third-party action a workflow or a composite action runs is named by a
full commit, with the release it is in a comment:

    uses: actions/checkout@<40 hex digits> # v5.1.0

A tag or a branch can be moved to other code; a commit cannot. The
organisation's own actions (metacraft-labs/...) and the ones of this repository
(./...) are not checked. A `docker://` image is named by its sha256 digest.

    action-pins.py [--root DIR]    print the entries that are not; exit 1 if any
"""

import pathlib
import re
import sys

import yaml

COMMIT = re.compile(r"[\w.-]+/[\w./-]+@[0-9a-f]{40}")
IMAGE = re.compile(r"docker://\S+@sha256:[0-9a-f]{64}")
OWN = ("./", "metacraft-labs/")


def uses(node):
    """Every `uses` of NODE (a job, a step or anything above), with its line."""
    if isinstance(node, yaml.MappingNode):
        for key, value in node.value:
            if key.value == "uses" and isinstance(value, yaml.ScalarNode):
                yield value.end_mark.line, value.end_mark.column, value.value
            else:
                yield from uses(value)
    elif isinstance(node, yaml.SequenceNode):
        for item in node.value:
            yield from uses(item)


def main(argv):
    root = pathlib.Path(argv[1] if argv[:1] == ["--root"] else ".")
    files = sorted(p for p in (root / ".github").rglob("*") if p.suffix in (".yml", ".yaml"))
    seen, bad = 0, []
    for path in files:
        text = path.read_text()
        lines = text.split("\n")
        for line, column, action in uses(yaml.compose(text, Loader=yaml.SafeLoader)):
            if action.startswith(OWN):
                continue
            seen += 1
            where = f"{path.relative_to(root)}:{line + 1}: {action}"
            if not (COMMIT.fullmatch(action) or IMAGE.fullmatch(action)):
                bad.append(f"{where}: name the action by its full commit")
            elif not re.match(r"\s+# \S", lines[line][column:]):
                bad.append(f"{where}: say in a comment which release the commit is")
    if not seen:
        bad.append("no third-party action found under .github; the check reads nothing")
    print("\n".join(bad) if bad else f"action-pins: {seen} uses of third-party actions, each named by its commit")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
