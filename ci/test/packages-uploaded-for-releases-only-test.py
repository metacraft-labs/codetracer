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

Negative control: each planted fault must be reported.
"""

import pathlib
import re
import sys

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


def problems(files):
    found = []
    for name, text in files.items():
        for job, body in (yaml.safe_load(text).get("jobs") or {}).items():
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
    for name, pattern, lines in EXACT:
        got = [m.strip() for m in re.findall(pattern, files[name], re.M)]
        if sorted(got) != sorted(lines):
            found.append(f"{name}: expected exactly {lines}, found {got}")
    return found


def main():
    files = {p.name: p.read_text() for p in sorted(WORKFLOWS.glob("*.y*ml"))}
    found = problems(files)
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
    planted = {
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
        "a bucket in the release's build": edit("release.yml", "      - name: Upload build artifact\n", "      - name: Planted\n        run: aws s3 cp out s3://bucket/\n\n      - name: Upload build artifact\n"),
        "another request": step(appimage, '        run: curl --data-binary @out "$URL"\n'),
        **{f"{job} switched on": job_on(job) for job in OFF},
    }
    failed = 0
    for what, (name, text) in planted.items():
        if text == files[name] or not problems({**files, name: text}):
            print(f"  FAIL control '{what}' isn't reported")
            failed += 1
    if failed:
        return 1
    print(f"packages-uploaded-for-releases-only: OK ({len(files)} workflows, {len(planted)} planted faults reported)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
