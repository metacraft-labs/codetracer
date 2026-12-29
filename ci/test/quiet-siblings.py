#!/usr/bin/env python3
"""Every command that enters one of SIBLINGS is run by ci/lib/build-quietly.sh.

SIBLINGS is the one list of the repositories whose builds and tools are
reported in one line. A command enters one when it changes into its checkout,
names the checkout to nix, direnv, repro, just, cargo, cmake, make or nim, runs
a script of it, or has git print its history or its submodules. A variable that
holds such a path, or is named after one, counts as the path. After a bare
`cd`, each tool or script started up to the end of the subshell or the step
counts too.

EXCEPTIONS lists the entries that need no wrapper, each with its reason. One
that no longer matches anything fails the check as well.

    quiet-siblings.py [--root DIR]    print the entries in the open; exit 1 if any
"""

import pathlib
import re
import subprocess
import sys

SIBLINGS = (
    "codetracer-flame-demo",
    "codetracer-launcher",
    "codetracer-native-backend",
    "codetracer-native-recorder",
    "codetracer-native-test-programs",
    "codetracer-observability-e2e",
    "codetracer-rr",
    "codetracer-snapshot-codecs",
    "codetracer-visual-replay",
    "isonim-platform",
    "isonim-zgui",
    "lldb-sys.rs",
)

# (file, pattern over the command, reason)
CI = ".github/workflows/"
ALLOW = "approves the checkout's .envrc and runs none of it"
READS = "reads the shell's variables into a variable or a file and prints the paths alone"
DEMO = "a developer's demo, run by hand; no workflow calls it"
TEXT = "text of a message"
EXCEPTIONS = [
    (CI + "codetracer.yml", r"direnv allow ", ALLOW),
    (CI + "cross-repo-tests.yml", r"direnv allow ", ALLOW),
    (CI + "release.yml", r"direnv allow ", ALLOW),
    (CI + "cross-repo-tests.yml", r'^RAW="\$\(nix develop "\$CLONE_DIR"', READS),
    (CI + "cross-repo-tests.yml", r"cd '\$CLONE_DIR' && cargo build", "CLONE_DIR is codetracer-shell-recorders in this job"),
    (CI + "visual-replay-tools.yml", r"record-runtime-closure\.sh", "writes store paths to a file in the checkout and builds nothing"),
    ("ci/setup-rr-backend.sh", r"^git submodule --quiet init$", "prints nothing"),
    ("ci/test/visual-replay-private-cargo-preflight.sh", r"^cargo fetch .* 2>&1$", "read into a variable, which goes through the wrapper"),
    ("ci/setup-rr-backend.sh", r'^raw="\$\(nix develop "\$\{CLONE_DIR\}"', READS),
    ("ci/setup-rr-backend.sh", r'&& pwd\)/ct-native-replay"$', "resolves a path"),
    ("ci/test/scenario-lane-provision.sh", r'^nix develop "\$ws/codetracer-native-backend"', READS),
    ("ci/test/scenario-lane-provision.sh", r"git submodule update --init --depth 1 third_party/godot-cpp", "fetches the submodule of a public repository; the build after it is wrapped"),
    ("ci/test/scenario-lane-provision.sh", r"^nim c .* scripts/hcr_patch_driver\.nim$", "compiles a public repository's driver and names the sibling as the output folder"),
    ("ci/test/host-image-serves-in-incus-vm.sh", r"--print-out-paths .*#sessionctl", "reads the path of the package a wrapped command built"),
    ("justfile", r"just demo-request-panel-(python|ruby|php|elixir|js|native)\b", DEMO),
    ("scripts/detect-siblings.sh", r"rr-soft#rr", READS),
    ("scripts/run-cross-repo-tests.sh", r'^\(cd "\$sibling" && pwd\)$', "resolves a path"),
    ("scripts/run-cross-repo-tests.sh", r'^cd (\$rr_repo|codetracer-native-backend) && cargo build"?$', TEXT),
    ("scripts/run-cross-repo-tests.sh", r'^rr_raw="\$\(cd "\$rr_repo" && nix develop', READS),
]

# A message that names a command runs none.
MESSAGE = re.compile(r"^\s*(?:echo|skip)\s(?!.*\$\()")
WRAPPED = re.compile(r'build-quietly\.sh|"?\$\{?quietly\b|BUILD_QUIETLY')
# `git checkout` and `git reset` print the commit's subject unless quiet.
GIT = r"(?:(?:log|show|diff|shortlog|submodule)\b|(?:checkout|switch|reset)\b(?!.*(?:\s-q\b|--quiet)))"
TOOL = (
    r"(?:(?:nix|direnv|repro|just|cargo|cmake|make|nim|nimble|scons|npm|npx|bash|sh|python3|node)\s"
    r"|\./|git\s+" + GIT + ")"
)
NAMED = r"\$\{?(?:native_backend|native_recorder|native_replay|visual_replay|rr|rr_backend|zgui)_(?:repo|root|dir|sibling)\b"
SKIPPED = re.compile(r"-test\.(sh|py)$|\.(md|txt|json|tsv|nim|js|mjs|ts|py|nix|awk|rs|html|css|patch|lock|toml)$")


def commands(text):
    """(line number, command, indentation), continuations joined, comments out."""
    joined, start = "", 0
    for number, line in enumerate(text.split("\n"), 1):
        if re.match(r"\s*#", line):
            continue
        if not joined:
            start = number
        joined += line
        if joined.endswith("\\"):
            joined = joined[:-1] + " "
            continue
        # A workflow's `${{ github.workspace }}` is one word of a path.
        joined = re.sub(r"\$\{\{.*?\}\}", "$EXPRESSION", joined)
        yield start, joined, len(joined) - len(joined.lstrip())
        joined = ""


def entries(name, text):
    lines = list(commands(text))
    sibling = "(?:%s)(?![\\w.-])" % "|".join(map(re.escape, SIBLINGS))
    # The variables of this file that hold a path into a sibling, followed
    # through assignments until no more are found.
    held = {
        m[1]
        for _, line, _ in lines
        for m in re.finditer(r'(\w+)="?\$\(find_rr_backend_repo', line)
    }
    while True:
        inside = sibling + "|(?i:" + NAMED + ")" + "".join(r"|\$\{?%s\b" % v for v in sorted(held))
        more = {
            m[1]
            for _, line, _ in lines
            for m in re.finditer(r'(?:^|[\s;(])([A-Za-z_]\w*)=("[^"]*"|[^\s;]*)', line)
            if re.search(inside, m[2])
        }
        if more <= held:
            break
        held |= more
    path = r"""["']?[^\s;|&]*(?:%s)""" % inside
    enter = re.compile(
        r"(?:\b(?:cd|pushd)\s+|\bnix (?:develop|build|run|shell)\b[^|;&]*?\s"
        r"|\b(?:direnv|repro) exec\s+|--manifest-path[= ]"
        r"|\b(?:just|cmake|make)\b[^|;&]*\s(?:-d|-f|-C|-S|--justfile|--working-directory)[= ]"
        r"|\bnim (?:c|js|r|cpp|e|check)\b[^|;&]*?\s"
        r"|(?:^|[;&|(!]\s*|\b(?:if|then|do|else|run:|bash|sh|python3|node|exec)\s+)(?=[^\s;|&=]*\.(?:sh|py|nims|js)\b)"
        r"|\bworking-directory:\s*)" + path
        + r"|\bgit\s+-C\s+" + path + r"[^\s;|&]*\s+" + GIT
    )
    bare = re.compile(r"^\s*(?:-?\s*working-directory:\s*|(?:\(\s*)?(?:cd|pushd)\s+)%s[^\s;|&]*\s*$" % path)
    tool = re.compile(r"^\s*(?:run:\s*)?(?:\w+=(?:\"[^\"]*\"|\S*)\s+)*(?:if !?\s*|exec\s+|env\s[^|;&]*?)?%s" % TOOL)
    follow = None
    for number, line, indent in lines:
        if MESSAGE.search(line):
            continue
        if follow is not None and line.strip():
            if line.strip().startswith(")") or indent < follow or re.match(r"\s*- (name|uses|run):", line):
                follow = None
            elif tool.search(line) and not WRAPPED.search(line):
                yield number, line.strip()
                continue
        if bare.search(line):
            follow = indent
            continue
        if enter.search(line) and not WRAPPED.search(line):
            yield number, line.strip()


def main(argv):
    root = pathlib.Path(argv[1] if argv[:1] == ["--root"] else ".")
    names = subprocess.run(
        ["git", "-C", str(root), "ls-files", ".github", "ci", "scripts", "justfile"],
        check=True, capture_output=True, text=True,
    ).stdout.split("\n")
    used, loud, seen = set(), [], 0
    for name in names:
        if not name or SKIPPED.search(name) or not (root / name).is_file():
            continue
        for number, line in entries(name, (root / name).read_text(errors="replace")):
            seen += 1
            hit = [i for i, (f, p, _) in enumerate(EXCEPTIONS) if f == name and re.search(p, line)]
            used.update(hit)
            if not hit:
                loud.append(f"{name}:{number}: {line[:200]}")
    for i, (f, p, _) in enumerate(EXCEPTIONS):
        if i not in used:
            loud.append(f"{f}: the exception '{p}' matches nothing")
    print("\n".join(loud) if loud else f"quiet-siblings: {seen} entries outside the wrapper, each listed with its reason")
    return 1 if loud else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
