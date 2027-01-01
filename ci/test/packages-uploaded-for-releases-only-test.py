#!/usr/bin/env python3
"""packages-uploaded-for-releases-only-test.py -- no run but a release uploads a package.

Only a release uploads its packages: nothing but a pushed version tag may send
one out. The checks that need a package run in the job that builds it.

A job one of whose steps names a package (in `run`, `with` or `env`), builds the
flake's package or downloads every artifact of the run may send something out
only by a step on the list ALLOWED below, or by a step that is switched off
(`if: false`, its own or its job's). Sending out is: uploading an artifact,
saving a cache, publishing a page or a release, or a command that COMMAND below
knows. In every other job, no artifact, cache or page may name a package.

This test covers artifacts, caches, pages and the commands COMMAND knows,
nothing else.

A job that builds and sends out a package takes nothing from `repro`'s shared
binary cache and puts nothing there: SWITCH is set for all its steps, and the
step LOOK is its first, which is run here against an empty home and against
homes that hold something. LOOK names the store for the later steps, and the
step STILL, directly before the release's build, holds that it is the same.
The job that publishes the web version may run on a runner that is used again,
so its first step FRESH names new folders instead; it is run here too, and so
is its step BUNDLE, which builds in a new cache folder and a new temporary one.

`repro`'s helper for Nix listens at HELPER*.sock, or in the folder SOCKETS
names. Both first steps name a new, private folder there, and LOOK refuses when
an earlier build's socket is left. Here they run with a folder of the test in
place of /tmp, and look and write nowhere else.

Negative control: each planted fault must be reported.
"""

import os
import pathlib
import re
import shutil
import stat
import subprocess
import sys
import tempfile

import yaml

WORKFLOWS = pathlib.Path(__file__).resolve().parents[2] / ".github" / "workflows"
PACKAGE = re.compile(r"\.(appimage|deb|rpm|dmg|msi|zsync)\b|setup[-.\w]*exe|appimage|\bdmg\b|release-linux|mcr_emulator", re.I)
SENDS = re.compile(r"upload|cache/save|actions/cache@|gh-release|release-action|pages|deploy", re.I)
COMMAND = re.compile(
    r"\baws\b[^\n]*\bs3(api)?\b|rclone|wrangler|gsutil|gh release (create|upload|edit)|gh api [^\n]*(--method|-X) *(POST|PUT)|"
    r"attic push|npm publish|git push|\bscp\b|\brsync\b|curl [^\n]*(--upload-file|--data-binary|--form|-T |-F )",
    re.I,
)
WHOLE_PACKAGE = re.compile(r"nix build [^\n]*#(codetracer|default|appimage)\b|macos-daemon-build\.sh")
RELEASE = "needs.plan.outputs.publish == 'true'"
TAG = "github.event_name == 'push' && startsWith(github.ref, 'refs/tags/')"
SIGN = f"{RELEASE} && {TAG}"
PUBLISH_JOB = (
    "!cancelled() && needs.linux.result == 'success' && needs.verify-assets.result == 'success' && "
    f"needs.sign.result == 'success' && {RELEASE} && github.event_name == 'push' && github.ref_type == 'tag'"
)
# (workflow, job, artifact name or step name): the condition the step or its job
# must have, and an artifact's paths (None: a script's step).
ALLOWED = {
    ("release.yml", "linux", "release-linux-x86_64"): (
        RELEASE,
        "CodeTracer-${{ env.VERSION }}-amd64.AppImage codetracer_${{ env.VERSION }}-1_amd64.deb "
        "codetracer-${{ env.VERSION }}-1.x86_64.rpm resources.tar.xz",
    ),
    ("release.yml", "sign", "release-signatures"): (SIGN, "dist/*.asc dist/SHA256SUMS"),
    ("release.yml", "publish", "Publish the GitHub Release"): (PUBLISH_JOB, None),
    ("release.yml", "publish", "Publish the packages into the organisation's repositories"): (PUBLISH_JOB, None),
    ("release.yml", "publish", "Publish the AppImage to downloads.codetracer.com"): (PUBLISH_JOB, None),
    # Not packages: the results of UI tests of the package it builds.
    ("test-ui-tests-rr.yml", "test-ui-tests-rr", "ui-tests-rr-artifacts"): (
        "failure()",
        "src/tests/gui/test-results/ src/tests/gui/playwright-report/ test-logs/test-tui-native.log",
    ),
    # Not packages: this job names the library only to leave it out (EXACT).
    ("ct-build.yml", "ct-build", "build-once-diagnostics"): ("", "${{ runner.temp }}/build-once-diagnostics"),
    ("ct-build.yml", "ct-build", "ct-build-products"): ("", "${{ runner.temp }}/ct-build-products.tar.gz"),
}
SWITCH = "REPRO_CACHE_DISABLE"
LOOK, STILL = "No earlier repro build on this runner", "Still the release's own repro store"
BUILD = "./ci/build/appimage.sh"
SOCKETS, HELPER = "REPROBUILD_NIX_DAEMON_SOCKET_DIR", "/tmp/reprobuild-nix-daemon-"
WEB, FRESH = ("deploy-web-codetracer.yml", "deploy"), "New, empty repro folders for this run"
BUNDLE = "Build browser-replay bundle"
FOLDERS = ("REPRO_STORE_ROOT", "REPROBUILD_STORE_ROOT", "REPROBUILD_ACTION_CACHE_ROOT", "REPRO_LOCAL_STORE", "REPRO_WORKSPACE_CLONES", "REPRO_MANIFEST_CACHE")
ELSEWHERE = (
    "REPRO_STORE_ROOT", "REPROBUILD_STORE_ROOT", "REPROBUILD_ACTION_CACHE_ROOT", "REPRO_LOCAL_STORE", "REPRO_WORKSPACE_CLONES",
    "REPRO_MANIFEST_CACHE", "REPROSTORED_ENDPOINT", "REPRO_DAEMON_ENDPOINT", "REPRO_DAEMON_RUNTIME_DIR", "REPRO_DAEMON_STATE_DIR", SOCKETS,
)
# `mktemp` that makes what belongs in /tmp in $BOX/tmp, and names it as in /tmp.
# RUNNER_TEMP is a folder of the test, and may lie below /tmp itself.
MKTEMP = """mktemp() {
  [[ "${!#}" == /tmp/* && "${!#}" != "$RUNNER_TEMP"/* ]] || { command mktemp "$@"; return; }
  local made; made="$(command mktemp "${@:1:$#-1}" "$BOX${!#}")" && printf '%s\\n' "${made#"$BOX"}"
}
"""
# These sign or publish packages of a branch and stay off.
OFF = ("sign-appimage", "sign-dmg", "windows-installer-publish", "create-release")
NOTICE = 'echo "::notice::CodeTracer $version (publish=$publish)"'
# Lines that must stand in a workflow exactly as here, and the pattern whose
# matches they must account for: (workflow, pattern, lines).
EXACT = [
    ("release.yml", r"^ *publish: .*$", ["publish: ${{ steps.plan.outputs.publish }}"]),
    ("release.yml", r"^.*\bpublish=.*$", ["publish=false", "publish=true", 'echo "publish=$publish" >> "$GITHUB_OUTPUT"', NOTICE]),
    (
        "release.yml",
        r"^ *if .*GITHUB_EVENT_NAME.*$",
        ['if [ "${GITHUB_EVENT_NAME}" = push ] && [ "${GITHUB_REF_TYPE}" = tag ]; then'],
    ),
    ("ct-build.yml", r"^ *tar .*-czf.*ct-build-products.*$", ["tar --exclude='*mcr_emulator*' -czf \"${RUNNER_TEMP}/ct-build-products.tar.gz\" \\"]),
]


def condition(thing):
    text = " ".join(str(thing.get("if", "")).split())
    return text[3:-2].strip() if text.startswith("${{") and text.endswith("}}") else text


def off(thing):
    return condition(thing).lower() == "false"


def names_a_package(step):
    given = step.get("with") or {}
    if "download-artifact" in str(step.get("uses", "")) and str(given.get("name") or given.get("pattern") or "*") == "*":
        return True
    text = " ".join(str(step.get(k, "")) for k in ("run", "with", "env"))
    return bool(PACKAGE.search(text) or WHOLE_PACKAGE.search(text))


def start(script, home, **given):
    """Runs a job's first step with HOME/box/tmp in place of /tmp; what it did, and what it names for later steps."""
    out, box = pathlib.Path(home, "github-env"), f"{home}/box"
    out.write_text("")
    os.makedirs(f"{box}/tmp", exist_ok=True)
    env = {"PATH": os.environ["PATH"], "HOME": home, "RUNNER_TEMP": home, "TMPDIR": f"{home}/tmp", "GITHUB_ENV": str(out), "BOX": box, **given}
    ran = subprocess.run([shutil.which("bash"), "-c", MKTEMP + script.replace(HELPER, box + HELPER)], env=env, capture_output=True, text=True)
    return ran, dict(line.split("=", 1) for line in out.read_text().splitlines())


def helper_problems(files):
    """The first steps of both jobs: the folder for the helper's socket, and the release's look for an earlier one."""
    found = []
    for name, job in (("release.yml", "linux"), WEB):
        script, where = yaml.safe_load(files[name])["jobs"][job]["steps"][0].get("run", ""), f"{name}, {job}: the first step"
        with tempfile.TemporaryDirectory() as home:
            seen, wrong = [], []
            for _ in "12":
                ran, named = start(script, home)
                seen.append(named.get(SOCKETS, ""))
                made = pathlib.Path(f"{home}/box{seen[-1]}")
                if ran.returncode or not seen[-1].startswith("/tmp/") or not made.is_dir() or os.listdir(made) or stat.S_IMODE(made.stat().st_mode) != 0o700:
                    wrong.append(f"{where} must name a new, private folder in /tmp as {SOCKETS}, got {seen[-1]!r}: {ran.stdout}{ran.stderr}")
            if seen[0] == seen[1]:
                wrong.append(f"{where} names the same folder in every run: {seen[0]!r}")
            # the longest name of a user with which the socket's path has 100 bytes, and one more
            most = 100 - len(f"{seen[0]}/reprobuild-nix-daemon--0123456789abcdef.sock")
            for size, passes in () if wrong else ((32, True), (most, True), (most + 1, False)):
                ran, _ = start(script, home, USER="u" * size)
                if (ran.returncode == 0) != passes or not passes and "::error::" not in ran.stdout:
                    wrong.append(f"{where} exits with {ran.returncode} for a user's name of {size} bytes: {ran.stdout}{ran.stderr}")
            found += wrong
        if (name, job) == WEB:
            continue
        if HELPER not in script:
            found.append(f"{where} must look for {HELPER}*.sock")
            continue
        for user, link in (("me", False), ("me-0123456789abcdef", False), ("else-0123456789abcdef", False), ("", False), ("me", True)):
            with tempfile.TemporaryDirectory() as home:
                left, what = pathlib.Path(f"{home}/box{HELPER}{user}.sock"), f"{HELPER}{user}.sock" + " (a dangling link)" * link
                left.parent.mkdir(parents=True)
                if link:
                    left.symlink_to(f"{home}/nothing")
                else:
                    left.touch()
                ran, _ = start(script, home, USER="me")
                if ran.returncode == 0:
                    found.append(f"{where} goes on although {what} is there")
                elif "::error::" not in ran.stdout:
                    found.append(f"{where} ends without a message for {what}: {ran.stderr}")
                elif not os.path.lexists(left):
                    found.append(f"{where} must leave {what} where it is")
    return found


def bundle_problems(files):
    """Runs the step BUNDLE with stand-ins for `nix develop` and the build, which writes down what it was given."""
    script = next(s["run"] for s in yaml.safe_load(files[WEB[0]])["jobs"][WEB[1]]["steps"] if s.get("name") == BUNDLE)
    found = []
    for given, nix in (({"NIX_CACHE_HOME": "/nix-cache"}, "/nix-cache"), ({"XDG_CACHE_HOME": "/cache"}, "/cache/nix"), ({}, "/home/.cache/nix")):
        with tempfile.TemporaryDirectory() as temp:
            for path, text in (("reprobuild-packages/packages/interfaces/shellcheck/repro.nim", ""), ("codetracer/browser-replay/build-dist.sh", 'env >"$SEEN"\n')):
                pathlib.Path(temp, path).parent.mkdir(parents=True)
                pathlib.Path(temp, path).write_text(text)
            env = {"PATH": os.environ["PATH"], "HOME": "/home", "RUNNER_TEMP": temp, "SEEN": f"{temp}/seen", **given}
            command = [shutil.which("bash"), "-c", 'nix() { shift 3; "$@"; }\n' + script]
            ran = subprocess.run(command, cwd=f"{temp}/codetracer", env=env, capture_output=True, text=True)
            seen = pathlib.Path(temp, "seen")
            got = dict(line.split("=", 1) for line in seen.read_text().splitlines() if "=" in line) if seen.exists() else {}
            if got.get("NIX_CACHE_HOME") != nix:
                found.append(f"{WEB[0]}: '{BUNDLE}' must leave Nix the cache {nix}, got {got.get('NIX_CACHE_HOME')}: {ran.stderr}")
            for v in ("XDG_CACHE_HOME", "TMPDIR"):
                new = pathlib.Path(got.get(v, "/"))
                if pathlib.Path(temp) not in new.parents or not new.is_dir() or os.listdir(new):
                    found.append(f"{WEB[0]}: '{BUNDLE}' must build in a new, empty {v}, got {new}: {ran.stderr}")
    return found


def shared_cache_problems(workflow, body, start=LOOK):
    steps = body.get("steps") or []
    found = []
    if str({**(workflow.get("env") or {}), **(body.get("env") or {})}.get(SWITCH)) != "1":
        found.append(f'must build with {SWITCH}: "1"')
    for step in steps:
        if SWITCH in (step.get("env") or {}) or SWITCH in str(step.get("run", "")):
            found.append(f"has a step that changes {SWITCH}: '{step.get('name')}'")
    first = steps[0] if steps else {}
    if first.get("name") != start or "if" in first or "continue-on-error" in first:
        found.append(f"must start with the step '{start}', on every run")
    return found


def web_problems(workflow):
    """The web version's job: the same, with the folders FOLDERS that its step FRESH names."""
    body = workflow["jobs"][WEB[1]]
    found = shared_cache_problems(workflow, body, FRESH)
    if str({**(workflow.get("env") or {}), **(body.get("env") or {})}.get("REPRO_DAEMON")) != "off":
        found.append('must build with REPRO_DAEMON: "off"')
    for step in body["steps"][1:]:
        script = str(step.get("run", ""))
        found += [f"has a step that changes {v}: '{step.get('name')}'" for v in (*FOLDERS, SOCKETS, "REPRO_DAEMON") if v in (step.get("env") or {}) or v in script]
        starts = re.search(r"\brepro (exec|build|develop)\b|build-dist\.sh|build_wasm\.sh", script)
        for v in ("XDG_CACHE_HOME", "TMPDIR"):
            if starts and v + '="$(mktemp -d "$RUNNER_TEMP/' not in script[: starts.start()]:
                found.append(f"must build in a new {v}: '{step.get('name')}'")
    with tempfile.TemporaryDirectory() as temp:
        seen = [start(body["steps"][0].get("run", ""), temp, REPRO_STORE_ROOT="/elsewhere")[1] for _ in "12"]
        for v in FOLDERS:
            a, b = (pathlib.Path(s.get(v, "/")) for s in seen)
            if a == b or any(pathlib.Path(temp) not in p.parents or p.exists() and os.listdir(p) for p in (a, b)):
                found.append(f"must give {v} a new, empty folder below RUNNER_TEMP in every run, got {a} and {b}")
    return [f"{WEB[0]}, {WEB[1]}: the job {p}" for p in found]


def look_problems(files):
    """Runs the steps LOOK and STILL of the release's build as they are written there."""
    steps = yaml.safe_load(files["release.yml"])["jobs"]["linux"]["steps"]
    script = steps[0].get("run", "")
    runtime = f"tmp/repro-{os.getuid()}"
    # what there is: a folder in the home, or a variable; and whether it passes
    cases = [(None, {}, True), (".cache/nix", {}, True), (runtime, {"XDG_RUNTIME_DIR": "run"}, True)]
    compiled = (".cache/repro-nimcache-provider", ".cache/repro-nimcache-interface")
    for folder in (".cache/repro/store", ".cache/reprobuild", ".local/share/repro", ".local/state/repro/daemon", *compiled, runtime):
        cases.append((folder, {}, False))
    for var, folder in (("XDG_CACHE_HOME", "x/repro/store"), ("XDG_CACHE_HOME", "x/repro-nimcache-interface"), ("XDG_STATE_HOME", "x/repro"), ("XDG_RUNTIME_DIR", "x/repro")):
        cases.append((folder, {var: "x"}, False))
    for var in ELSEWHERE:
        cases.append((None, {var: "elsewhere"}, False))
    cases.append((None, {"XDG_CACHE_HOME": "x"}, True))
    found = []
    for folder, given, passes in cases:
        with tempfile.TemporaryDirectory() as home:
            if folder:
                pathlib.Path(home, folder).mkdir(parents=True)
            ran, named = start(script, home, **{k: f"{home}/{v}" for k, v in given.items()})
            if (ran.returncode == 0) != passes or not passes and "::error::" not in ran.stdout:
                found.append(f"release.yml, linux: '{LOOK}' exits with {ran.returncode} for {folder} and {given}: {ran.stderr}")
            if passes and named.get("REPRO_STORE_ROOT") != f"{home}/{given.get('XDG_CACHE_HOME', '.cache')}/repro/store":
                found.append(f"release.yml, linux: '{LOOK}' must name the runner's own store for the later steps, got {named!r}")
    build = next(i for i, step in enumerate(steps) if BUILD in str(step.get("run", "")))
    still = steps[build - 1]
    if still.get("name") != STILL or "if" in still or "continue-on-error" in still:
        return [*found, f"release.yml, linux: the step '{STILL}' must stand directly before the build, on every run"]
    own = {"REPRO_STORE_ROOT": "/h/.cache/repro/store", SOCKETS: "/tmp/rn.a1B2c3"}
    for given, passes in [(own, True), *(({k: v}, False) for k, v in own.items()), *(({**own, var: "/elsewhere"}, False) for var in ELSEWHERE)]:
        env = {"PATH": os.environ["PATH"], "HOME": "/h", **given}
        ran = subprocess.run([shutil.which("bash"), "-c", still.get("run", "")], env=env, capture_output=True, text=True)
        if (ran.returncode == 0) != passes or not passes and "::error::" not in ran.stdout:
            found.append(f"release.yml, linux: '{STILL}' exits with {ran.returncode} for {given}: {ran.stderr}")
    return found


def problems(files):
    found = []
    for name, text in files.items():
        workflow = yaml.safe_load(text)
        for job, body in (workflow.get("jobs") or {}).items():
            steps = body.get("steps") or []
            if name == "codetracer.yml" and job in OFF and not off(body):
                found.append(f"{name}: the job {job} is switched on")
            handles = any(names_a_package(s) for s in steps)
            for step in steps:
                given = step.get("with") or {}
                uses, script = str(step.get("uses", "")), str(step.get("run", ""))
                sends = bool(SENDS.search(uses.replace("download", "")))
                if not sends and not COMMAND.search(script) or off(step) or off(body):
                    continue
                if not handles and not (sends and PACKAGE.search(str(given))):
                    continue
                label = str(given.get("name", "")) if sends else str(step.get("name", ""))
                want, paths = ALLOWED.get((name, job, label), (None, None))
                where = f"{name}, {job}: the step '{step.get('name') or uses or script[:40]}'"
                if want is None:
                    found.append(
                        f"{where} sends something out of a job that handles a package. If that holds no package, "
                        f"add ({name}, {job}, {label or 'a name for the step'}) to ALLOWED in this test; else switch it off"
                    )
                elif want and want not in (condition(step), condition(body)):
                    found.append(f"{where} must run only if: {want}")
                elif (paths is None) == sends or sends and " ".join(str(given.get("path", "")).split()) != paths:
                    found.append(f"{where} no longer sends out what ALLOWED in this test says: {paths}")
                if paths and PACKAGE.search(paths):
                    found += [f"{name}, {job}: the job {p}" for p in shared_cache_problems(workflow, body)]
        if name == WEB[0]:
            found += web_problems(workflow)
    for name, pattern, lines in EXACT:
        got = [m.strip() for m in re.findall(pattern, files[name], re.M)]
        if sorted(got) != sorted(lines):
            found.append(f"{name}: expected exactly {lines}, found {got}")
    return found


def main():
    files = {p.name: p.read_text() for p in sorted(WORKFLOWS.glob("*.y*ml"))}
    found = problems(files) or look_problems(files) or helper_problems(files) or bundle_problems(files)
    for p in found:
        print(f"  FAIL {p}")
    if found:
        return 1

    def edit(name, old, new):
        assert files[name].count(old) == 1, old
        return name, files[name].replace(old, new)

    def on(package):  # without the `if: false` of the upload named PACKAGE
        text, line = files["codetracer.yml"], "        if: ${{ false }}\n"
        at = text.rindex(line, 0, text.index(f"          name: {package}\n        ".rstrip(" "), text.index(line)))
        return "codetracer.yml", text[:at] + text[at + len(line) :]

    def job_on(job):
        text = files["codetracer.yml"]
        at = text.index(f"\n  {job}:\n")
        return "codetracer.yml", text[:at] + text[at:].replace("    if: ${{ false }}\n", "", 1)

    def step(before, body, name="codetracer.yml"):
        return edit(name, f"      - name: {before}\n", f"      - name: Planted\n{body}\n      - name: {before}\n")

    def upload(path, label="build-output"):
        return f"        uses: actions/upload-artifact@v4\n        with:\n          name: {label}\n          path: {path}\n"

    appimage, dmg, installer = "Hand the AppImage to the signing job", "Hand the dmg to the signing job", "Upload installer artifact"
    release_if = f"        if: {RELEASE}\n        uses: actions/upload-artifact@"
    web, web_start = WEB[0], f"      - name: {FRESH}\n"
    planted = {
        "the web version with the shared cache": edit(web, f'      {SWITCH}: "1"\n', ""),
        "the web version with a daemon": edit(web, '      REPRO_DAEMON: "off"\n', ""),
        "the web version's folders for some runs": edit(web, web_start, web_start + "        if: github.event_name == 'push'\n"),
        "a step before the web version's folders": edit(web, web_start, "      - name: Planted\n        run: 'true'\n\n" + web_start),
        "the same folder in every run": edit(web, '"$(mktemp -d "$RUNNER_TEMP/repro.XXXXXX")"', '"$RUNNER_TEMP/repro"'),
        "the web version's folders outside the run's": edit(web, '"$(mktemp -d "$RUNNER_TEMP/repro.XXXXXX")"', '"/elsewhere/$$"'),
        **{f"the web version without {v}": edit(web, f" {v}={f}", "") for v, f in zip(FOLDERS, ("store", "store", "action-cache", "local-store", "clones", "manifests"))},
        "a later step with another store": edit(web, "            bash browser-replay/build-dist.sh\n", "            export REPRO_STORE_ROOT=/elsewhere\n            bash browser-replay/build-dist.sh\n"),
        "a new step that starts repro in the shared temporary folder": edit(web, "      - name: Verify bundle contents\n", "      - name: Planted\n        run: nix develop .#ci --command repro exec . -- true\n\n      - name: Verify bundle contents\n"),
        "the web version in the shared temporary folder": edit(web, '            TMPDIR="$(mktemp -d "$RUNNER_TEMP/tmp.XXXXXX")"\n', ""),
        "the web version in the shared cache folder": edit(web, '            XDG_CACHE_HOME="$(mktemp -d "$RUNNER_TEMP/cache.XXXXXX")"\n', ""),
        "a later step with another folder for the helper": edit(
            web, "            bash browser-replay/build-dist.sh\n", f"            export {SOCKETS}=/tmp\n            bash browser-replay/build-dist.sh\n"
        ),
        "the AppImage's upload switched on": on("codetracer-appimage"),
        "the dmg's upload switched on": on("codetracer-dmg"),
        "the installer's upload switched on": on("codetracer-setup-exe"),
        "a dry run uploads": edit("release.yml", release_if, "        uses: actions/upload-artifact@"),
        "a pull request uploads": edit("release.yml", release_if, release_if.replace(RELEASE, RELEASE + " || github.event_name == 'pull_request'")),
        "any branch publishes": edit("release.yml", ' && [ "${GITHUB_REF_TYPE}" = tag ]; then', "; then"),
        "publish true from the start": edit("release.yml", "          publish=false\n", '          publish="true"\n'),
        "publish true as the output": edit("release.yml", "publish: ${{ steps.plan.outputs.publish }}", "publish: 'true'"),
        "publish true after a semicolon": edit("release.yml", "          publish=false\n", "          publish=false; if true; then publish=true; fi\n"),
        "a second publish output": edit("release.yml", 'echo "publish=$publish" >> "$GITHUB_OUTPUT"', 'echo "publish=$publish" >> "$GITHUB_OUTPUT"; echo "publish=true" >> "$GITHUB_OUTPUT"'),
        "the signing job hands on the packages": edit("release.yml", "            dist/*.asc\n", "            dist/*\n"),
        "the signing job on a branch": edit("release.yml", f"    if: ${{{{ {SIGN} }}}}\n", "    if: always()\n"),
        "ct-build's archive with the library": edit("ct-build.yml", "tar --exclude='*mcr_emulator*' -czf", "tar -czf"),
        "a package in a job without one": step("Upload the build-once stall diagnostics", upload("x/CodeTracer.dmg"), "ct-build.yml"),
        "the folder with the dmg": step(dmg, upload("non-nix-build")),
        "the app itself": step(dmg, upload("non-nix-build/CodeTracer.app")),
        "the installer's folder": step(installer, upload("non-nix-build")),
        "the whole checkout": step(appimage, upload("${{ github.workspace }}")),
        "the unpacked AppImage": step(appimage, upload("squashfs-root")),
        "a package in an archive": step(appimage, upload("out.tar.gz")),
        "the build folder": step(appimage, upload("src/db-backend/target/release")),
        "the library by its name": step(appimage, upload("libmcr_emulator.so")),
        "a folder of whatever the run built": edit("gpui-window-captures.yml", "          pattern: ctf-p1b-gpui-captures-*\n", ""),
        "a cache": step(appimage, "        uses: actions/cache/save@v4\n        with:\n          key: k\n          path: out\n"),
        "a page": step(appimage, "        uses: actions/upload-pages-artifact@v3\n        with:\n          path: out\n"),
        "a release of its own": step(appimage, "        uses: softprops/action-gh-release@v2\n        with:\n          files: out\n"),
        "a bucket": step(appimage, '        run: aws --endpoint-url="$URL" s3 cp out s3://bucket/\n'),
        "the release with the shared cache": edit("release.yml", f'  {SWITCH}: "1"\n', ""),
        "the release's build with the shared cache": edit(
            "release.yml", "    steps:\n      # It also starts", f'      {SWITCH}: "0"\n    steps:\n      # It also starts'
        ),
        "a step with the shared cache": edit("release.yml", "          CT_REQUIRE_LICENSING_DEFAULTS: ${{ needs.plan", f'          {SWITCH}: ""\n          CT_REQUIRE_LICENSING_DEFAULTS: ${{{{ needs.plan'),
        "a step that turns the shared cache on": edit("release.yml", "          tar -cJf resources.tar.xz resources/\n", f"          unset {SWITCH}\n"),
        "a release on top of an earlier build": edit("release.yml", f"      - name: {LOOK}\n", "      - name: Planted\n        run: 'true'\n\n" + f"      - name: {LOOK}\n"),
        "the look at the runner for a tag only": edit("release.yml", f"      - name: {LOOK}\n", f"      - name: {LOOK}\n        if: {RELEASE}\n"),
        "a bucket in the release's build": edit("release.yml", "      - name: Upload build artifact\n", "      - name: Planted\n        run: aws s3 cp out s3://bucket/\n\n      - name: Upload build artifact\n"),
        "another request": step(appimage, '        run: curl --data-binary @out "$URL"\n'),
        **{f"{job} switched on": job_on(job) for job in OFF},
    }
    failed = 0
    for what, (name, text) in planted.items():
        if text == files[name] or not problems({**files, name: text}):
            print(f"  FAIL control '{what}' isn't reported")
            failed += 1
    own, last = '          echo "REPRO_STORE_ROOT=$cache/repro/store" >>"$GITHUB_ENV"\n', f"      - name: {STILL}\n"
    for what, old, new in (
        ("the look passes over folders", '[ ! -e "$dir" ]', "true"),
        ("the look passes over settings", """[ -z "${!name:-}" ] || { echo "::error::$name is set; a release build uses the runner's own, empty""", 'true || { echo "'),
        ("the look names no store", own, ""),
        ("the look names another store", own, own.replace("$cache/repro/store", "/srv/store")),
        ("no second look", last, "      - name: Planted\n"),
        ("the second look for a tag only", last, f"{last}        if: {RELEASE}\n"),
        ("the second look isn't the last step before the build", "      - name: Build the AppImage\n", "      - name: Planted\n        run: 'true'\n\n      - name: Build the AppImage\n"),
        ("the second look passes over the helper's folder", f'[[ "${{{SOCKETS}:-}}" == /tmp/rn.?????? ]]', "true"),
        ("the second look passes over the store", '[ "${REPRO_STORE_ROOT:-}" = "$store" ]', "true"),
        ("the second look passes over settings", """[ -z "${!name:-}" ] || { echo "::error::$name is set; a release build uses the runner's own folders""", 'true || { echo "'),
    ):
        name, text = edit("release.yml", old, new)
        if not look_problems({**files, name: text}):
            print(f"  FAIL control '{what}' isn't reported")
            failed += 1
    release, every, there = "release.yml", f"{HELPER}*.sock", '[ -e "$path" ] || [ -L "$path" ]'
    make, name_it = "$(mktemp -d /tmp/rn.XXXXXX)", f'          echo "{SOCKETS}=$helper" >>"$GITHUB_ENV"\n'
    not_new = ("must name a new, private folder", "names the same folder")
    nix, caches = '            NIX_CACHE_HOME="${NIX_CACHE_HOME:-${XDG_CACHE_HOME:-$HOME/.cache}/nix}"\n', "export NIX_CACHE_HOME XDG_CACHE_HOME TMPDIR"
    # what, the fault, the check that must report it, and a text for each of its findings
    faults = [
        ("the release doesn't look for a helper", edit(release, every, "/nowhere/*"), helper_problems, ("must look for",)),
        ("the release looks for a helper elsewhere", edit(release, every, '"$TMPDIR"' + every[4:]), helper_problems, ("must look for",)),
        ("the release looks for one user's helper", edit(release, every, f"{HELPER}${{USER:-}}*.sock"), helper_problems, ("-else-0123456789abcdef.sock", "daemon-.sock")),
        (
            "the release looks for a name without a key",
            edit(release, every, f"{HELPER}${{USER:-}}.sock"),
            helper_problems,
            ("-me-0123456789abcdef.sock", "-else-0123456789abcdef.sock", "daemon-.sock"),
        ),
        ("the release passes over a dangling link", edit(release, there, '[ -e "$path" ]'), helper_problems, ("dangling link",)),
        ("the release goes on beside a helper", edit(release, 'repro build"\n              exit 1\n', 'repro build"\n'), helper_problems, ("goes on although",)),
        ("the bundle without Nix's own cache", edit(web, nix, ""), bundle_problems, ("must leave Nix",)),
        ("the bundle's cache folder isn't handed on", edit(web, caches, "export NIX_CACHE_HOME TMPDIR"), bundle_problems, ("empty XDG_CACHE_HOME",)),
        ("the bundle's temporary folder isn't handed on", edit(web, caches, "export NIX_CACHE_HOME XDG_CACHE_HOME"), bundle_problems, ("empty TMPDIR",)),
    ]
    for job, name in (("the release", release), ("the web version", web)):
        long = make.replace("XXXXXX", "folder-of-the-helper-of-this-run.XXXXXX")
        faults += [
            (f"{job} names no folder for the helper", edit(name, name_it, ""), helper_problems, not_new),
            (f"{job} has one folder for the helper", edit(name, make, "/tmp/rn.000000"), helper_problems, not_new),
            (f"{job} has a long folder for the helper", edit(name, make, long), helper_problems, ("name of 32 bytes",)),
            (f"{job} doesn't look at the length", edit(name, '[ "${#socket}" -le 100 ]', "true"), helper_problems, ("exits with 0 for a user's name",)),
        ]
    for what, (name, text), check, whys in faults:
        got = check({**files, name: text})
        if not got or any(not any(why in g for why in whys) for g in got) or any(not any(why in g for g in got) for why in whys):
            print(f"  FAIL control '{what}' brings {got}, not findings with {whys}")
            failed += 1
    if failed:
        return 1
    print(f"packages-uploaded-for-releases-only: OK ({len(files)} workflows, {len(planted) + len(faults)} planted faults reported)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
