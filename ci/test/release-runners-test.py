#!/usr/bin/env python3
"""release-runners-test.py -- where the jobs of a release run, and what they take there.

Read from .github/workflows/release.yml, the actions of this repository that it
runs, and the scripts that build the AppImage:

  * the job BUILD runs on a runner of our own that is new for each run (OWN);
    every other job runs on GitHub's machine (HOSTED), named in the job itself,
    so that no variable and no other workflow picks a runner;
  * a job that isn't on GitHub's machine has no environment, may write nothing
    with its token, and reads no secret but those in BUILD_SECRETS;
  * the cache's login is the one for reading, ATTIC_PULL_TOKEN;
  * `nixpkgs#...` is the nixpkgs of this repository's flake.lock: each such
    command, in the actions too, says `--inputs-from .` and runs in the checkout,
    and the scripts say `--inputs-from "${ROOT_PATH}"`, the checkout's root;
  * no step, action or script here starts nimble, npx, corepack or a yarn from
    PATH, or installs with npm or with yarn's dlx, add or up: each can take the
    newest package there is. The
    AppImage's build names the Nim packages in libs/, so that the build script of
    the trace writer, in a sibling repository, doesn't install them either. What
    else a sibling's build script downloads can't be seen here;
  * every action and workflow of another repository is named by its full commit,
    in release.yml and in the actions of this repository that it runs, however
    deep. A branch or a tag can name other code tomorrow. What such an action
    runs in turn isn't in this checkout: look there before naming a new commit.

Negative control: each planted fault must be reported, and nothing else.
"""

import pathlib
import re
import sys

import yaml

ROOT = pathlib.Path(__file__).resolve().parents[2]
RELEASE = ".github/workflows/release.yml"
APPIMAGE = "appimage-scripts/build_appimage.sh"
SCRIPTS = ("appimage-scripts/*.sh", "ci/build/appimage.sh")
ACTIONS = ".github/actions/*/action.y*ml"
FIXED = re.compile(r"[\w.-]+/[\w./-]+@[0-9a-f]{40}|docker://[^@\s]+@sha256:[0-9a-f]{64}")
HOSTED = "ubuntu-24.04"
BUILD, OWN = "linux", ["self-hosted", "linux", "x64", "ephemeral", "gpu"]
BUILD_SECRETS = {"CI_TOKEN_PROVIDER_APP_ID", "CI_TOKEN_PROVIDER_PRIVATE_KEY", "ATTIC_PULL_TOKEN"}
CHECKOUT = ('"${GITHUB_WORKSPACE}"', '"$GITHUB_WORKSPACE"')
NIX = re.compile(r"\bnix (?:shell|build|run|eval|develop|profile)\b")
NEWEST = re.compile(r"(?:^|[\s;&|(\"'`])((?:npx|corepack|yarn|yarnpkg)(?![\w./=-])|npm(?: +-\S+(?: +[^\s-]\S*)??)* +(?:install|i|add|exec|x|update)\b|nimble(?: +-\S+)* +\w+|\"\$\{YARN\[@\]\}\" +(?:dlx|add|up)\b|dlx\b)", re.M)
# Where an action may run besides the workspace: the codetracer checkout that its caller names.
NAMED_CHECKOUT = "${{ inputs.codetracer-dir || github.workspace }}"
APPIMAGE_ENV = {
    "CT_EMULATOR_EXTRA_NIM_PATHS": ":".join("${{ github.workspace }}/libs/" + lib for lib in ("nim-stew/stew", "nim-stew", "nim-result")),
    "CODETRACER_TRACE_FORMAT_NIM_SKIP_NIMBLE_INSTALL": "1",
}
APPIMAGE_ENV["CODETRACER_TRACE_FORMAT_NIM_EXTRA_PATHS"] = APPIMAGE_ENV["CT_EMULATOR_EXTRA_NIM_PATHS"]
NIXPKGS = re.compile(r"([\w:/.+-]*nixpkgs[\w/.-]*)#")


def strings(thing):
    if isinstance(thing, dict):
        for key, value in thing.items():
            yield str(key)
            yield from strings(value)
    elif isinstance(thing, list):
        for value in thing:
            yield from strings(value)
    elif thing is not None:
        yield str(thing)


def secrets(thing):
    """The names of the secrets that THING's expressions read; None for one not read as `secrets.NAME`."""
    found = set()
    for text in strings(thing):
        for expression in re.findall(r"\$\{\{(.*?)\}\}", text, re.S):
            found |= {name or None for name in re.findall(r"\bsecrets\b(?:\.(\w+))?", expression)}
    return found


def writes(permissions):
    return permissions == "write-all" or isinstance(permissions, dict) and "write" in permissions.values()


def plain_nixpkgs(script, root):
    """The packages that SCRIPT takes from a nixpkgs other than the one in the flake.lock of ROOT."""
    lines = [line for line in script.replace("\\\n", " ").splitlines() if not line.lstrip().startswith("#")]
    found = []
    for line in lines:
        for m in NIXPKGS.finditer(line):
            starts = [n.start() for n in NIX.finditer(line[: m.start()])]
            if m[1] != "nixpkgs" or not starts or f" --inputs-from {root} " not in line[starts[-1] : m.start()]:
                found.append(f"takes {line[m.start():].split()[0]} from elsewhere than flake.lock: say `nix ... --inputs-from {root} nixpkgs#...`")
        if re.search(r"\bnix-(?:shell|env)\b|<nixpkgs", line):
            found.append(f"takes packages from elsewhere than flake.lock: use `nix shell --inputs-from {root} nixpkgs#...`")
    return found


def newest(script):
    """The commands in SCRIPT that can take the newest version of a package."""
    script = re.sub(r"^\s*#.*$", "", script.replace("\\\n", " "), flags=re.M)
    return [f"runs `{m[1]}`, which can take the newest package: name its version and its hash" for m in NEWEST.finditer(script)]


def nixpkgs_problems(step, body, workflow):
    script = str(step.get("run", "")).replace("\\\n", " ")
    found = plain_nixpkgs(script, ".")
    if NIXPKGS.search(script):
        # `(cd dist && ...)` changes the folder for itself only
        here, inner = script, None
        while here != inner:
            inner, here = here, re.sub(r"\([^()]*\)", lambda m: m[0] if NIXPKGS.search(m[0]) else "", here)
        for folder in re.findall(r"\b(?:cd|pushd) +(?:-- +)?(\S+)", here):
            if folder not in CHECKOUT:
                found.append(f"changes to {folder}, where `--inputs-from .` doesn't find flake.lock")
        folder = step.get("working-directory", NAMED_CHECKOUT)
        if folder != NAMED_CHECKOUT or any("working-directory" in str(level.get("defaults")) for level in (body, workflow)):
            found.append("has a working-directory, where `--inputs-from .` may not find flake.lock")
    return found


def release_problems(text):
    workflow = yaml.safe_load(text)
    found, builds = [], []
    if secrets(workflow.get("env")):
        found.append("the workflow's env gives a secret to every job")
    if "permissions" not in workflow or writes(workflow["permissions"]):
        found.append("the workflow's permissions must let no job write")
    if any(re.search(r"\bATTIC_TOKEN\b", s) for s in strings(workflow)):
        found.append("reads ATTIC_TOKEN; a release only reads the cache, with ATTIC_PULL_TOKEN")
    for job, body in workflow["jobs"].items():
        where, runner, want = f"the job {job}", body.get("runs-on"), OWN if job == BUILD else HOSTED
        if "uses" in body:
            found.append(f"{where} calls another workflow, which picks a runner: {body['uses']}")
        elif runner != want:
            found.append(f"{where} runs on {runner}, not on {want}")
        if runner != HOSTED:
            other = sorted(str(s) for s in secrets(body) - BUILD_SECRETS) + ["all"] * (body.get("secrets") == "inherit")
            if other:
                found.append(f"{where} isn't on GitHub's machine and reads the secrets {other}")
            if "environment" in body:
                found.append(f"{where} isn't on GitHub's machine and has the environment {body['environment']}")
            if writes(body.get("permissions")):
                found.append(f"{where} isn't on GitHub's machine and may write with its token")
        for step in body.get("steps") or []:
            named = f"{where}: the step '{step.get('name')}'"
            found += [f"{named} {p}" for p in nixpkgs_problems(step, body, workflow) + newest(str(step.get("run", "")))]
            if "ci/build/appimage.sh" in str(step.get("run", "")):
                builds.append(job)
                env = step.get("env") or {}
                found += [f"{named} needs {name}: {value}" for name, value in APPIMAGE_ENV.items() if str(env.get(name)) != value]
    if builds != [BUILD]:
        found.append(f"ci/build/appimage.sh runs in {builds}, not once in {BUILD}")
    return [f"{RELEASE}: {p}" for p in found]


def uses(thing):
    """What THING, a workflow or an action, names with `uses:`."""
    if isinstance(thing, dict):
        for key, value in thing.items():
            if key == "uses":
                yield str(value)
            else:
                yield from uses(value)
    elif isinstance(thing, list):
        for value in thing:
            yield from uses(value)


def chain_problems(files):
    """What a release runs that isn't named by a commit, and what its local actions fetch by another name."""
    found, queue, seen = [], [RELEASE], set()
    while queue:
        name = queue.pop()
        if name in seen:
            continue
        seen.add(name)
        here = yaml.safe_load(files[name])
        for step in (here.get("runs") or {}).get("steps") or []:
            fetches = nixpkgs_problems(step, {}, {}) + newest(str(step.get("run", "")))
            found += [f"{name}: the step '{step.get('name')}' {p}" for p in fetches]
        for used in uses(here):
            if used.startswith("./"):
                path = used[2:].rstrip("/")
                here = [p for p in (path, f"{path}/action.yml", f"{path}/action.yaml") if p in files]
                queue += here
                if not here:
                    found.append(f"{name}: runs {used}, which this test doesn't find")
            elif not FIXED.fullmatch(used):
                found.append(f"{name}: {used} isn't named by its full commit")
    return found


def problems(files):
    found = release_problems(files[RELEASE]) + chain_problems(files)
    for name in sorted(files):
        if name.endswith(".sh"):
            found += [f"{name}: {p}" for p in plain_nixpkgs(files[name], '"${ROOT_PATH}"') + newest(files[name])]
    if "\nROOT_PATH=$(git rev-parse --show-toplevel)\n" not in files[APPIMAGE]:
        found.append(f"{APPIMAGE}: ROOT_PATH must be the checkout's root")
    return found


def main():
    paths = [ROOT / RELEASE] + [p for pattern in (*SCRIPTS, ACTIONS) for p in sorted(ROOT.glob(pattern))]
    files = {p.relative_to(ROOT).as_posix(): p.read_text() for p in paths}
    text, script = files[RELEASE], files[APPIMAGE]
    found = problems(files)
    for p in found:
        print(f"  FAIL {p}")
    if found:
        return 1

    def job(name, old, new):
        """TEXT with OLD, which stands once in the job NAME, replaced there."""
        start = text.index(f"\n  {name}:\n") + 1
        end = re.compile(r"^  \w[\w-]*:$", re.M).search(text, start + len(name) + 4)
        end = end.start() if end else len(text)
        assert text.count(old, start, end) == 1, (name, old)
        return text[:start] + text[start:end].replace(old, new) + text[end:]

    def step(name, body):
        return job(name, "    steps:\n", f"    steps:\n      - name: Planted\n{body}\n")

    def script_edit(old, new):
        assert script.count(old) == 1, old
        return script.replace(old, new)

    own, hosted = f"    runs-on: [{', '.join(OWN)}]\n", f"    runs-on: {HOSTED}\n"
    shared = "    runs-on: eph-linux-x64-release\n"
    chosen = "    runs-on: ${{ fromJSON(needs.choose.outputs.runs_on) }}\n"
    fallback = (
        "jobs:\n  choose:\n    uses: metacraft-labs/devops-modules/.github/workflows/reusable-choose-runner.yml@dev\n"
        "    with:\n      fallback: '[\"eph-linux-x64-release\"]'\n\n"
    )
    pull, gh = "${{ secrets.ATTIC_PULL_TOKEN }}", "nix shell --inputs-from . nixpkgs#gh -c gh api"
    key = "        env:\n          KEY: ${{ secrets.%s }}\n        run: 'true'\n"
    others = [name for name in yaml.safe_load(text)["jobs"] if name != BUILD]
    # what, the workflow with the fault, and a text for each of its findings
    planted = [
        ("the build on another runner", job(BUILD, own, shared), (f"{BUILD} runs on eph-linux-x64-release",)),
        ("the build on that runner, in a list", job(BUILD, own, "    runs-on: [eph-linux-x64-release]\n"), (f"{BUILD} runs on ['eph-linux-x64-release']",)),
        ("the build on a runner that is used again", job(BUILD, own, "    runs-on: [self-hosted, linux, x64]\n"), (f"{BUILD} runs on ['self-hosted'",)),
        ("the build where a variable says", job(BUILD, own, "    runs-on: ${{ vars.RUNNER }}\n"), (f"{BUILD} runs on ${{{{ vars",)),
        ("another workflow picks a runner", text.replace("\njobs:\n", "\n" + fallback, 1), ("choose calls another workflow", "reusable-choose-runner.yml@dev isn't named by")),
        ("the signing on our runner", job("sign", hosted, own), ("sign runs on", "sign isn't on GitHub's machine and reads", "sign isn't on GitHub's machine and has the environment")),
        ("the signing on the other runner", job("sign", hosted, shared), ("sign runs on", "sign isn't on GitHub's machine and reads", "sign isn't on GitHub's machine and has the environment")),
        ("the publishing on our runner", job("publish", hosted, own), ("publish runs on", "publish isn't on GitHub's machine and reads", "publish isn't on GitHub's machine and may write")),
        *((f"{name} where the selector says", job(name, hosted, chosen), (f"{name} runs on ${{{{ fromJSON", f"{name} isn't on GitHub's machine")) for name in ("sign", "publish")),
        *((f"{name} on another runner", job(name, hosted, shared), (f"{name} runs on eph-linux",)) for name in others if name not in ("sign", "publish")),
        ("the signing key in the build", step(BUILD, key % "CODETRACER_AUR_GPG_PRIVATE_KEY"), (f"{BUILD} isn't on GitHub's machine and reads the secrets ['CODETRACER_AUR_GPG_PRIVATE_KEY']",)),
        ("a bucket's key in the build", step(BUILD, key % "R2_CODETRACER_BUCKET_ACCESS_KEY"), (f"{BUILD} isn't on GitHub's machine and reads the secrets ['R2_",)),
        ("every secret in the build", step(BUILD, "        env:\n          ALL: ${{ toJSON(secrets) }}\n        run: 'true'\n"), (f"{BUILD} isn't on GitHub's machine and reads the secrets ['None']",)),
        ("the signing environment in the build", job(BUILD, own, own + "    environment: release-signing\n"), (f"{BUILD} isn't on GitHub's machine and has the environment release-signing",)),
        ("a build that may write", job(BUILD, own, own + "    permissions:\n      contents: write\n"), (f"{BUILD} isn't on GitHub's machine and may write",)),
        ("every job may write", text.replace("\npermissions:\n  contents: read\n", "\npermissions:\n  contents: write\n", 1), ("permissions must let no job write",)),
        ("a secret for every job", text.replace("\nenv:\n", "\nenv:\n  KEY: ${{ secrets.ANY }}\n", 1), ("env gives a secret to every job",)),
        ("the cache's other login in the build", job(BUILD, pull, "${{ secrets.ATTIC_PULL_TOKEN || secrets.ATTIC_TOKEN }}"), ("reads ATTIC_TOKEN", f"{BUILD} isn't on GitHub's machine and reads the secrets ['ATTIC_TOKEN']")),
        ("the cache's other login in publish", job("publish", pull, "${{ secrets.ATTIC_TOKEN }}"), ("reads ATTIC_TOKEN",)),
        ("the cache's other login by its name in quotes", job("publish", pull, "${{ secrets['ATTIC_TOKEN'] }}"), ("reads ATTIC_TOKEN",)),
        ("a plain nixpkgs", job("publish", gh, "nix shell nixpkgs#gh -c gh api"), ("takes nixpkgs#gh from elsewhere",)),
        ("a plain nixpkgs in a function", job("publish", "gh() { nix shell --inputs-from . nixpkgs#gh", "gh() { nix shell nixpkgs#gh"), ("takes nixpkgs#gh from elsewhere",)),
        ("a plain nixpkgs in a shell of ours", step(BUILD, "        run: |\n          nix develop --inputs-from . .#ci --command \\\n            nix shell nixpkgs#rpm -c rpm --version\n"), ("takes nixpkgs#rpm from elsewhere",)),
        ("a nixpkgs of another name", step(BUILD, "        run: nix run --inputs-from . github:NixOS/nixpkgs/master#hello\n"), ("takes github:NixOS/nixpkgs/master#hello from elsewhere",)),
        ("the inputs of another folder", job("publish", gh, gh.replace("from .", "from ..")), ("takes nixpkgs#gh from elsewhere",)),
        ("nix-shell", step(BUILD, "        run: nix-shell -p hello --run hello\n"), ("use `nix shell",)),
        ("a command in the folder of the release files", job("publish", f"          {gh}", f"          cd dist\n          {gh}"), ("changes to dist",)),
        ("a command in that folder, in parentheses", step("publish", "        run: (cd dist && nix run --inputs-from . nixpkgs#hello)\n"), ("changes to dist",)),
        ("the packages before the lock", step("publish", "        run: nix shell nixpkgs#hello --inputs-from . -c hello\n"), ("takes nixpkgs#hello from elsewhere",)),
        ("a step in the folder of the release files", step("publish", "        working-directory: dist\n        run: nix run --inputs-from . nixpkgs#hello\n"), ("has a working-directory",)),
    ]
    root = ' --inputs-from "${ROOT_PATH}"'
    planted_scripts = [
        *((f"a plain {ref} in the AppImage's script", script_edit(f'{root} "nixpkgs#{ref}"', f' "nixpkgs#{ref}"'), (f'takes nixpkgs#{ref}" from elsewhere',)) for ref in ("libbpf", "libbpf.out", "elfutils", "elfutils.out")),
        ("the AppImage's script with the inputs of its folder", script_edit(f'{root} "nixpkgs#elfutils"', ' --inputs-from . "nixpkgs#elfutils"'), ('takes nixpkgs#elfutils" from elsewhere',)),
        ("another root in the AppImage's script", script_edit("\nROOT_PATH=$(git rev-parse --show-toplevel)\n", "\nROOT_PATH=$PWD\n"), ("must be the checkout's root",)),
    ]
    nix, siblings = (f".github/actions/{name}/action.yml" for name in ("setup-nix", "setup-db-backend-siblings"))
    commit = re.search(r"/setup-nix@([0-9a-f]{40})\n", files[nix])[1]

    def uses_step(name):
        return step("publish", f"        uses: {name}")

    def in_action(name, used):
        assert files[name].count("\n  steps:\n") == 1, name
        return files[name].replace("\n  steps:\n", f"\n  steps:\n    - uses: {used}\n")

    deep = ".github/actions/planted/action.yml"
    planted_names = [
        *((f"an action named by {what}", {RELEASE: uses_step(f"actions/cache@{ref}")}, (f"{RELEASE}: actions/cache@{ref} isn't named",)) for what, ref in (("a tag", "v4"), ("a branch", "main"), ("a short commit", commit[:12]), ("a tag like a commit", commit + "0"))),
        ("an action without a name for its version", {RELEASE: uses_step("actions/cache")}, ("actions/cache isn't named",)),
        ("a container named by a tag", {RELEASE: uses_step("docker://alpine:3.20")}, ("docker://alpine:3.20 isn't named",)),
        ("setup-nix named by a branch", {nix: files[nix].replace(commit, "dev")}, (f"{nix}: metacraft-labs/metacraft-github-actions/setup-nix@dev isn't named",)),
        ("a tag in the siblings' action", {siblings: in_action(siblings, "actions/cache@v4")}, (f"{siblings}: actions/cache@v4 isn't named",)),
        ("a tag in an action of an action", {nix: in_action(nix, "./.github/actions/planted"), deep: "runs:\n  steps:\n    - uses: actions/cache@v4\n"}, (f"{deep}: actions/cache@v4 isn't named",)),
        ("an action that isn't here", {nix: in_action(nix, "./.github/actions/planted")}, (f"{nix}: runs ./.github/actions/planted, which",)),
    ]
    # A name that a release doesn't reach, and a container named by its digest, are no faults.
    fine = {deep: "runs:\n  steps:\n    - uses: actions/cache@v4\n", RELEASE: uses_step("docker://alpine@sha256:" + "0" * 64)}
    if problems({**files, **fine}):
        print(f"  FAIL control 'names that are no faults' brings {problems({**files, **fine})}")
        return 1
    fresh, provision = (f".github/actions/{name}/action.yml" for name in ("refresh-github-token", "provision-repro-lock-siblings"))
    node_deps = "appimage-scripts/setup_node_deps.sh"

    def changed(name, old, new):
        assert files[name].count(old) == 1, (name, old)
        return {name: files[name].replace(old, new)}

    libs = APPIMAGE_ENV["CT_EMULATOR_EXTRA_NIM_PATHS"]
    skip, writer = '          CODETRACER_TRACE_FORMAT_NIM_SKIP_NIMBLE_INSTALL: "1"\n', "CODETRACER_TRACE_FORMAT_NIM_EXTRA_PATHS"
    planted_fetches = [
        *(
            (f"a plain nixpkgs in {name}", changed(name, " --inputs-from . nixpkgs#openssl", " nixpkgs#openssl"), tuple(f"takes nixpkgs#{tool} from elsewhere" for tool in tools.split()))
            for name, tools in ((fresh, "openssl curl jq"), (provision, "openssl curl jq gnugrep gnused gawk coreutils"))
        ),
        ("the refresher in another folder", changed(fresh, "      if: inputs.keep-refreshing == 'true'\n", "      if: inputs.keep-refreshing == 'true'\n      working-directory: ..\n"), (f"{fresh}: the step 'Keep refreshing it in the background' has a working-directory",)),
        ("nimble in the build", {RELEASE: step(BUILD, "        run: |\n          nix develop --command \\\n            bash -c 'cd ../x && nimble install --depsOnly -y'\n")}, ("runs `nimble install`",)),
        ("npx in the build", {RELEASE: step(BUILD, "        run: echo y | npx yarn\n")}, ("runs `npx`", "runs `yarn`")),
        ("npm in an action", {nix: in_action(nix, "./.github/actions/planted"), deep: "runs:\n  steps:\n    - name: P\n      run: npm install wrangler\n"}, (f"{deep}: the step 'P' runs `npm install`",)),
        ("npx in the AppImage's script", changed(node_deps, '\n"${YARN[@]}"\n', "\necho y | npx yarn\n"), (f"{node_deps}: runs `npx`", f"{node_deps}: runs `yarn`")),
        ("the yarn on PATH there", changed(node_deps, '\n"${YARN[@]}"\n', "\nyarn\n"), (f"{node_deps}: runs `yarn`",)),
        *(
            (f"in the AppImage's script: {line}", changed(node_deps, '\n"${YARN[@]}"\n', f"\n{line}\n"), (f"{node_deps}: runs `{seen}`",))
            for line, seen in (
                ("nimble -y install results", "nimble -y install"),
                ("npm --prefix web install", "npm --prefix web install"),
                ("yarnpkg install", "yarnpkg"),
                ('"${YARN[@]}" dlx foo', '"${YARN[@]}" dlx'),
            )
        ),
        ("the trace writer installs its packages", {RELEASE: job(BUILD, skip, "")}, ("needs CODETRACER_TRACE_FORMAT_NIM_SKIP_NIMBLE_INSTALL: 1",)),
        ("the trace writer without results", {RELEASE: job(BUILD, f"{writer}: {libs}", f"{writer}: {libs.rpartition(':')[0]}")}, (f"needs {writer}: ",)),
        ("the emulator without them", {RELEASE: job(BUILD, f"          CT_EMULATOR_EXTRA_NIM_PATHS: {libs}\n", "")}, ("needs CT_EMULATOR_EXTRA_NIM_PATHS: ",)),
        ("no build of the AppImage", {RELEASE: job(BUILD, "./ci/build/appimage.sh", "./build.sh")}, ("ci/build/appimage.sh runs in []",)),
    ]
    planted = [(what, {RELEASE: faulty}, whys) for what, faulty, whys in planted] + planted_fetches + [(what, {APPIMAGE: faulty}, whys) for what, faulty, whys in planted_scripts] + planted_names
    failed = 0
    for what, faulty, whys in planted:
        got = problems({**files, **faulty})
        if not got or any(not any(why in g for why in whys) for g in got) or any(not any(why in g for g in got) for why in whys):
            print(f"  FAIL control '{what}' brings {got}, not findings with {whys}")
            failed += 1
    if failed:
        return 1
    print(f"release-runners: OK ({len(others) + 1} jobs, {len(planted)} planted faults reported)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
