#!/usr/bin/env python3
"""setup-nix-github-token-test.py -- where .github/actions/setup-nix stores the job's GitHub token.

Runs the real store-github-token.sh in folders of its own, with the files that
metacraft-github-actions' setup-nix leaves, and with bash, mktemp and mv as the
only commands. Also reads in action.yml that the action runs it, with its input
gh-token; without that, every job with a private flake input fails. Every token
here is made up. No Nix, no network.
"""

import os
import pathlib
import shutil
import subprocess
import sys
import tempfile

import yaml

ROOT = pathlib.Path(__file__).resolve().parents[2]
ACTION = ROOT / ".github/actions/setup-nix/action.yml"
SCRIPT = ROOT / ".github/actions/setup-nix/store-github-token.sh"
HELPER = ROOT / "ci/git-credential-job-netrc.sh"
NEW, OLD = "made-up-new", "made-up-old"
ENTRY = f"machine github.com login x-access-token password {NEW}\n"
CACHE = "machine cache.example.com password made-up-cache\n"
OWN = (
    "machine github.com\n  login person\n  password made-up-own\n"
    "machine gitlab.example.com login x-access-token password made-up-lab\n"
    "macdef init\nmachine github.com login x-access-token password text-of-a-macro\n\n"
    "default login anonymous password none"
)
OLD_ENTRIES = (
    f"machine github.com\n  login x-access-token\n  password {OLD}\n",
    f"machine github.com login x-access-token password {OLD}\n",
)


class Job:
    """A job's folders as the setup-nix action leaves them; TOKEN is handed to the script."""

    def __init__(self, top, name, home_netrc=None, cache=True):
        self.home, self.cred, self.bin = (top / name / part for part in ("home", "cred", "bin"))
        for folder in (self.home / ".config/nix", self.cred, self.bin):
            folder.mkdir(parents=True)
        for tool in ("bash", "mktemp", "mv"):
            (self.bin / tool).symlink_to(shutil.which(tool))
        self.conf = self.home / ".config/nix/nix.conf"
        self.conf.write_text(f"fallback = true\n!include {self.cred}/nix-job.conf\n")
        (self.cred / "nix-job.conf").write_text(f"netrc-file = {self.cred}/netrc\n" if cache else "")
        if cache:
            (self.cred / "netrc").write_text(CACHE)
        if home_netrc is not None:
            (self.home / ".netrc").write_text(home_netrc)

    def run(self, token=NEW, script=SCRIPT):
        env = {"PATH": str(self.bin), "HOME": str(self.home), "MCL_JOB_CREDENTIALS_DIR": str(self.cred), "GH_TOKEN": token}
        r = subprocess.run(["bash", str(script)], env=env, capture_output=True, text=True)
        self.status, self.out = r.returncode, r.stdout + r.stderr
        return self

    def text(self, path):
        return path.read_text() if path.exists() else None

    def files(self):
        return {p.name: p for folder in (self.home, self.cred) for p in folder.rglob("*") if p.is_file()}


def stores_the_token(action):
    """Whether ACTION, the text of action.yml, stores its gh-token once Nix is there."""
    action = yaml.safe_load(action)
    installed = False
    for step in action["runs"]["steps"]:
        if "/setup-nix@" in str(step.get("uses", "")):
            installed = True
        elif step.get("run") == 'bash "$GITHUB_ACTION_PATH/store-github-token.sh"':
            return installed and "gh-token" in action["inputs"] and "if" not in step and step.get("env") == {"GH_TOKEN": "${{ inputs.gh-token }}"}
    return False


def main():
    failures = []

    def check(what, got, want=True):
        if got != want:
            failures.append(what)
            print(f"  FAIL {what}: {got!r}, not {want!r}")

    action = ACTION.read_text()
    check("action.yml stores gh-token after it has installed Nix", stores_the_token(action))
    steps = action.split("\n    - ")
    ours = [n for n, step in enumerate(steps) if step.startswith("name: Store the GitHub token")]
    nix = [n for n, step in enumerate(steps) if "/setup-nix@" in step]
    check("action.yml has one step of each", (len(ours), len(nix)), (1, 1))
    if not failures:
        without = steps[: ours[0]] + steps[ours[0] + 1 :]
        for what, faulty in (
            ("the step removed", without),
            ("the step before Nix", without[: nix[0]] + [steps[ours[0]]] + without[nix[0] :]),
            ("the input misspelled", [step.replace("inputs.gh-token", "inputs.gh_token") for step in steps]),
            ("the variable misspelled", [step.replace("GH_TOKEN:", "GITHUB_TOKEN:") for step in steps]),
        ):
            check(f"planted in action.yml, {what}: noticed", stores_the_token("\n    - ".join(faulty)), False)

    with tempfile.TemporaryDirectory() as folder:
        top = pathlib.Path(folder)
        include = "!include {}/nix-access-tokens.conf\n"

        job = Job(top, "new").run()
        check("a new runner: status", job.status, 0)
        check("Nix's token", job.text(job.cred / "nix-access-tokens.conf"), f"access-tokens = github.com={NEW}\n")
        check("nix.conf reads it", job.conf.read_text().endswith(include.format(job.cred)))
        check("the cache's login stays in the job's netrc", job.text(job.cred / "netrc"), ENTRY + CACHE)
        check("git's netrc", job.text(job.home / ".netrc"), ENTRY)
        for setting in ("extra-experimental-features = pipe-operators", "accept-flake-config = false", "fallback = true"):
            check(f"nix.conf says {setting}", setting in job.conf.read_text().splitlines())
        for name, path in job.files().items():
            if NEW in path.read_text():
                check(f"only the job's user reads {name}", path.stat().st_mode & 0o777, 0o600)
        check("no other file is left", sorted(job.files()), [".netrc", "netrc", "nix-access-tokens.conf", "nix-job.conf", "nix.conf"])
        check("the token is printed in the line that hides it only", [x for x in job.out.splitlines() if NEW in x], [f"::add-mask::{NEW}"])
        env = {"PATH": os.environ["PATH"], "MCL_JOB_CREDENTIALS_DIR": str(job.cred)}
        answer = subprocess.run(["bash", str(HELPER), "get"], env=env, input="protocol=https\nhost=github.com\n\n", capture_output=True, text=True)
        check("git's credential helper answers with it", answer.stdout, f"username=x-access-token\npassword={NEW}\n")

        for n, old in enumerate(OLD_ENTRIES):
            job = Job(top, f"used-{n}", home_netrc=old + OWN).run()
            check("a runner used before: the old token goes, all else stays", job.text(job.home / ".netrc"), ENTRY + OWN + "\n")
            job = Job(top, f"used-after-{n}", home_netrc=OWN + "\n" + old).run()
            check("the same with the old entry last", job.text(job.home / ".netrc"), ENTRY + OWN + "\n")
            check("running it again changes nothing there", job.run().text(job.home / ".netrc"), ENTRY + OWN + "\n")
            check("nor in the job's netrc", job.text(job.cred / "netrc"), ENTRY + CACHE)

        job = Job(top, "host", cache=False).run()
        check("the runner's own netrc is in force: status", job.status, 0)
        check("the job has none beside it", job.text(job.cred / "netrc"), None)
        check("Nix's token is stored", job.text(job.cred / "nix-access-tokens.conf"), f"access-tokens = github.com={NEW}\n")

        # The real script asks about /nix. A copy asks about a folder and a link of this test.
        text = SCRIPT.read_text()
        check("the script asks once whether /nix is a link", text.count("[ -L /nix ]"), 1)
        (top / "store").mkdir()
        (top / "link-to-store").symlink_to(top / "store")
        for name, want in (("store", False), ("link-to-store", True)):
            copy = top / f"asks-about-{name}.sh"
            copy.write_text(text.replace("[ -L /nix ]", f"[ -L '{top / name}' ]"))
            job = Job(top, f"with-{name}").run(script=copy)
            check(f"{name}: status", job.status, 0)
            check(f"{name}: nix.conf allows a store behind a link", "allow-symlinked-store = true" in job.conf.read_text().splitlines(), want)

        job = Job(top, "none", home_netrc=OWN).run("")
        check("no token: status", job.status, 0)
        check("no token: the settings are written", "accept-flake-config = false" in job.conf.read_text())
        check("no token: no file with one", (job.text(job.cred / "nix-access-tokens.conf"), job.text(job.home / ".netrc")), (None, OWN))

        job = Job(top, "space", home_netrc=OWN).run(f"{NEW}\nmachine example.com")
        check("a token with a line break is refused", job.status, 1)
        check("and not printed or stored", NEW in job.out or any(NEW in p.read_text() for p in job.files().values()), False)

        job = Job(top, "link")
        (job.home / "elsewhere").write_text(OWN)
        (job.home / ".netrc").symlink_to(job.home / "elsewhere")
        check("a netrc that is a link is refused", job.run().status, 1)
        check("and what it names stays", job.text(job.home / "elsewhere"), OWN)

        job = Job(top, "changed")
        (job.cred / "nix-job.conf").rename(job.cred / "other.conf")
        check("an action that writes other files is noticed", job.run().status, 1)

    if failures:
        return 1
    print("setup-nix-github-token: OK")
    return 0


if __name__ == "__main__":
    sys.exit(main())
