#!/usr/bin/env python3
"""Every GitHub App token this repository's CI mints names the repositories it is
for and asks for `contents: read` on them, no more:

    uses: actions/create-github-app-token@<commit> # v2.2.2
    with:
      app-id: ...
      private-key: ...
      owner: metacraft-labs
      repositories: codetracer-native-recorder
      permission-contents: read

Without `repositories:` the token reads every repository the App is installed
on, and without a `permission-` input it has every permission of the App. An
action that is handed the App's key mints with it, so it is handed the list too.
A job that reads public repositories only needs no App token: `github.token`
reads them.

    app-token-scope.py [--root DIR]    print what breaks this; exit 1 if any
"""

import pathlib
import re
import sys

import yaml

MINT = "actions/create-github-app-token@"
KEY_INPUTS = ("private-key", "app-private-key")
KEY = re.compile(r"secrets\s*(\.\s*|\[\s*['\"])CI_TOKEN_PROVIDER_PRIVATE_KEY", re.I)
NAME = re.compile(r"[\w.-]+")

# A composite action passes its caller's list on.
PASSED_ON = "${{ inputs.repositories }}"
PASSED_ON_READ = "${{ inputs.repositories != '' && 'read' || '' }}"

# The mints that write, by file and job: the one permission each may ask for.
WRITERS = {
    (".github/workflows/codetracer.yml", "push-tag"): "contents",
    (".github/workflows/release.yml", "publish"): "contents",
}

# setup-dev-env keeps a token for the steps after it only when it is given no
# list, and later steps of these two jobs fetch private repositories.
WITHOUT_LIST = {
    (".github/workflows/deploy-web-codetracer.yml", "deploy"),
    (".github/workflows/launcher-recorder-e2e.yml", "launcher-recorder-e2e"),
}
SETUP_DEV_ENV = "metacraft-labs/metacraft-github-actions/setup-dev-env@"


def get(node, key):
    if isinstance(node, yaml.MappingNode):
        for k, v in node.value:
            if k.value == key:
                return v
    return None


def text(node):
    return node.value if isinstance(node, yaml.ScalarNode) else ""


def scalars(node, path=()):
    """Every scalar value below NODE with the keys that lead to it."""
    if isinstance(node, yaml.MappingNode):
        for k, v in node.value:
            yield from scalars(v, path + (k.value,))
    elif isinstance(node, yaml.SequenceNode):
        for v in node.value:
            yield from scalars(v, path)
    elif isinstance(node, yaml.ScalarNode):
        yield path, node


def jobs(root):
    """(name, node, steps) of each job, or of a composite action as a whole."""
    for k, v in getattr(get(root, "jobs"), "value", []):
        yield k.value, v, getattr(get(v, "steps"), "value", [])
    runs = get(root, "runs")
    if runs is not None:
        yield "", runs, getattr(get(runs, "steps"), "value", [])


class Check:
    def __init__(self):
        self.bad, self.mints, self.used = [], 0, set()

    def names(self, where, given, composite):
        """Whether GIVEN, a `repositories:` value, names repositories."""
        if composite and given.strip() == PASSED_ON:
            return
        names = [n for n in re.split(r"[\s,]+", given) if n]
        if not names:
            self.bad.append(f"{where}: name the token's repositories with `repositories:`")
        elif not all(NAME.fullmatch(n) for n in names):
            self.bad.append(f"{where}: `repositories:` holds something other than repository names")

    def step(self, file, job, step, composite):
        action, given, env = text(get(step, "uses")), get(step, "with"), get(step, "env")
        where = f"{file}:{step.start_mark.line + 1}: {job or 'the action'}"
        if action.startswith(MINT):
            self.mints += 1
            self.names(where, text(get(given, "repositories")), composite)
            asked = {
                k.value[len("permission-"):]: text(v)
                for k, v in getattr(given, "value", [])
                if k.value.startswith("permission-")
            }
            if composite and asked == {"contents": PASSED_ON_READ}:
                return
            writes = WRITERS.get((file, job))
            if writes and asked == {writes: "write"}:
                self.used.add((file, job))
            elif asked != {"contents": "read"}:
                self.bad.append(f"{where}: ask for `permission-contents: read` and nothing else")
        elif any(text(get(given, k)) for k in KEY_INPUTS):
            self.mints += 1
            if action.startswith(SETUP_DEV_ENV) and (file, job) in WITHOUT_LIST and get(given, "repositories") is None:
                self.used.add((file, job))
            else:
                self.names(where, text(get(given, "repositories")), composite)
        # keep-refreshing.sh mints with the key in its environment.
        if get(env, "APP_PRIVATE_KEY") is not None:
            self.mints += 1
            self.names(where, text(get(env, "GITHUB_TOKEN_REPOSITORIES")), composite)

    def file(self, path, name):
        root = yaml.compose(path.read_text(), Loader=yaml.SafeLoader)
        for job, node, steps in jobs(root):
            for step in steps:
                self.step(name, job, step, "/actions/" in name)
        for keys, node in scalars(root):
            if not KEY.search(node.value):
                continue
            # A step's input is judged above; a called workflow is a file here.
            judged = keys[-2:-1] == ("with",) and keys[-1] in KEY_INPUTS
            called = len(keys) == 4 and keys[0] == "jobs" and keys[2] == "secrets"
            if not (judged or called or keys[-2:] == ("env", "APP_PRIVATE_KEY")):
                self.bad.append(f"{name}:{node.start_mark.line + 1}: the App's key goes to an action's `private-key:` only")


def main(argv):
    root = pathlib.Path(argv[1] if argv[:1] == ["--root"] else ".")
    check = Check()
    for path in sorted(p for p in (root / ".github").rglob("*") if p.suffix in (".yml", ".yaml")):
        check.file(path, path.relative_to(root).as_posix())
    for file, job in sorted({*WRITERS, *WITHOUT_LIST} - check.used):
        if (root / file).exists():
            check.bad.append(f"{file}: {job} is an exception of this check and does not need to be; remove it from the check")
    if not check.mints:
        check.bad.append("no App token found under .github; the check reads nothing")
    print("\n".join(check.bad) or f"app-token-scope: {check.mints} places mint an App token, all but {len(WITHOUT_LIST)} for named repositories")
    return 1 if check.bad else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
