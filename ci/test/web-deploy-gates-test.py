#!/usr/bin/env python3
"""web-deploy-gates-test.py -- the web IDE deploy runs all three web shell gates first.

The web IDE's bundle-level behaviour is held by three shell gates under
`ci/test/`: `web-bundle-assets.sh` (the bundle carries what it declares),
`web-renderer-mounts.sh` (the renderer mounts in a real browser) and
`web-front-door-local.sh` (the front door's Functions, served by the pinned
wrangler). They are meant to run before every deploy.

`.github/workflows/deploy-web-codetracer.yml`, which publishes
ide.codetracer.com, ran the first two and never the third. The front door's
gate ran only in `codetracer.yml`, a separate workflow the deploy neither
`needs:` nor waits for, so a direct push to `cloud` -- or a merge while that
check was red or still running -- published the front door without its only
gate having passed. Nothing reported the gap, because each workflow was green
on its own terms.

THE CONTRACT, read from the workflow file as committed:

1. The publish steps are the steps that run `wrangler pages deploy`, and there
   is at least one. A check over no publish step would hold vacuously.
2. No publish step runs after a failure: its `if:` calls none of `always()`,
   `failure()` and `cancelled()` (`!cancelled()` included). Any of them runs
   the upload after a gate has failed.
3. Each gate runs in a step of the SAME JOB, BEFORE the publish step, that
   nothing can bypass:
   - no `continue-on-error`, which turns the gate's failure into a success the
     publish step's implicit `success()` cannot see;
   - no `if:` other than `success()`, `always()`, `!cancelled()` or `true`,
     since any other condition can skip the gate while the publish still runs;
   - no `|| true`, `|| :` or `|| exit 0` after the gate on its line.

WHY THE SAME JOB, and not a job the publishing job `needs:`. The deploy job's
`if: always() && needs.freshness.outputs.fresh != 'false'` runs it whatever its
`needs:` concluded -- on purpose, so a broken freshness check cannot starve the
deploy -- and so a failed gate JOB would not stop the publish. A gate moved into
another job therefore fails this check until the check is taught that shape.

WHAT "RUNS A GATE" MEANS. A line of the step's `run:` that is not a shell
comment names the gate's script, `ci/test/<gate>.sh`, or calls `just` with the
gate's recipe, `test-<gate>` -- and the recipe counts only if, read from the
justfile, it runs the script. A comment naming a gate is not a wire. This reads
the step's shape, not its shell semantics: an invocation inside a shell `if`
that never fires is beyond it.

NEGATIVE CONTROLS. A check that cannot fail is the defect it exists to report,
so after the live check this applies each way of losing a gate to a copy of
the workflow and requires the check to name it: per gate, its step removed,
moved after the publish step, given `continue-on-error`, given a condition,
commented out, and followed by `|| true`, plus the justfile recipe no longer
running the script when the recipe is the step's only route; then the publish
step given `if: always()`, and the publish step removed. A gate the live
workflow does not run has nothing to mutate; the live check has already failed
on it.

Usage:
  python3 ci/test/web-deploy-gates-test.py [WORKFLOW [JUSTFILE]]

The defaults are the deploy workflow and the justfile of this checkout. Needs
python3 and PyYAML, no network. Exit status 0 when the contract holds and
every negative control is reported, 1 otherwise, 2 on a usage or input error.
"""

import copy
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]
DEFAULT_WORKFLOW = ROOT / ".github/workflows/deploy-web-codetracer.yml"
DEFAULT_JUSTFILE = ROOT / "justfile"

# The three gates, by the stem of their script under `ci/test/`. Each one's
# `just` recipe is `test-<stem>`.
GATES = ("web-bundle-assets", "web-renderer-mounts", "web-front-door-local")

# The command that uploads to Cloudflare Pages. `publish` is wrangler's older
# spelling of `deploy`.
PUBLISH = re.compile(r"\bwrangler\s+pages\s+(?:deploy|publish)\b")

# Status-check functions that let a step run after an earlier step failed.
# `success()` is the default and the only one that does not.
STATUS_AFTER_FAILURE = re.compile(r"\b(?:always|failure|cancelled)\s*\(\s*\)")

# The conditions under which a gate step runs whenever the steps before it ran,
# compared with whitespace removed. GitHub adds `success()` to a condition that
# calls no status function, so anything else can skip the gate.
UNCONDITIONAL = {"success()", "always()", "!cancelled()", "true"}

# Shell idioms that turn a failed command into a successful one.
MASKED = re.compile(r"\|\|\s*(?:true|:|exit\s+0)(?=\s*(?:$|[;&|)]))")


def script_re(gate):
    """The gate's script path as a word: `ci/test/<gate>.sh`, optionally behind
    a directory (`"$(pwd)"/ci/test/...`), but not inside a longer name."""
    return re.compile(r"(?<![\w.-])ci/test/" + re.escape(gate) + r"\.sh(?![\w.-])")


def recipe_re(gate):
    """A `just` invocation naming the gate's recipe, `test-<gate>`."""
    return re.compile(
        r"\bjust\b[^\n]*?(?<![\w-])test-" + re.escape(gate) + r"(?![\w-])"
    )


def code_lines(script):
    """The lines of a shell script that are not whole-line comments. Trailing
    comments are kept: `#` also appears in code (`nix develop .#ci`,
    `${var#prefix}`), and cutting there would lose real invocations."""
    return [line for line in script.splitlines() if not line.lstrip().startswith("#")]


def recipe_runs_script(justfile_text, gate):
    """Whether the justfile's `test-<gate>` recipe runs `ci/test/<gate>.sh` on a
    line that is not a comment. The body is every indented or blank line after
    the recipe's header, up to the next line at column 0."""
    header = re.compile(
        r"^test-"
        + re.escape(gate)
        + r"(?![\w-])[^\n:]*:(?!=)[^\n]*\n((?:(?:[ \t]+[^\n]*)?\n)*)",
        re.MULTILINE,
    )
    m = header.search(justfile_text)
    if not m:
        return False
    return any(script_re(gate).search(line) for line in code_lines(m.group(1)))


def condition(entry):
    """An `if:` with its `${{ }}` wrapper removed, or None when there is none."""
    raw = entry.get("if") if isinstance(entry, dict) else None
    if raw is None:
        return None
    if isinstance(raw, bool):
        return "true" if raw else "false"
    text = str(raw).strip()
    m = re.fullmatch(r"\$\{\{\s*(.*?)\s*\}\}", text, re.DOTALL)
    return (m.group(1) if m else text).strip()


def steps_of(job):
    """A job's steps as written, so an index means the same thing to the check
    and to the mutations; a job that calls a reusable workflow has none."""
    steps = job.get("steps") if isinstance(job, dict) else None
    return steps if isinstance(steps, list) else []


def run_script(step):
    run = step.get("run") if isinstance(step, dict) else None
    return run if isinstance(run, str) else ""


def step_name(step):
    name = step.get("name") if isinstance(step, dict) else None
    return name or "<unnamed step>"


def is_publish(step):
    return any(PUBLISH.search(line) for line in code_lines(run_script(step)))


def gate_lines(step, gate, recipe_is_route):
    """The lines of `step`'s script that run `gate`."""
    return [
        line
        for line in code_lines(run_script(step))
        if script_re(gate).search(line)
        or (recipe_is_route and recipe_re(gate).search(line))
    ]


def bypass(step, lines):
    """Why the publish could still run after this gate step failed, or None."""
    coe = step.get("continue-on-error")
    if coe is not None and coe is not False and str(coe).strip().lower() != "false":
        return f"it has `continue-on-error: {coe}`, so its failure does not stop the publish"
    cond = condition(step)
    if cond is not None and re.sub(r"\s+", "", cond) not in UNCONDITIONAL:
        return f"its `if: {cond}` can skip it while the publish still runs"
    for line in lines:
        if MASKED.search(line):
            return f"`{line.strip()}` absorbs its failure"
    return None


def publish_sites(doc):
    """(job_id, index) of every publish step, in file order."""
    jobs = doc.get("jobs") if isinstance(doc, dict) else None
    if not isinstance(jobs, dict):
        return []
    return [
        (job_id, index)
        for job_id, job in jobs.items()
        for index, step in enumerate(steps_of(job))
        if is_publish(step)
    ]


def findings(doc, justfile_text):
    """Every way the parsed workflow `doc` lets a publish happen without each
    gate having passed first, as sentences that start with the gate's name
    where there is one. Empty when the contract holds. Pure: reads its
    arguments only, so another check can reuse it."""
    sites = publish_sites(doc)
    if not sites:
        return [
            "no step runs `wrangler pages deploy`: there is no publish step to hold the gates to"
        ]

    out = []
    routes = {gate: recipe_runs_script(justfile_text, gate) for gate in GATES}
    for job_id, index in sites:
        steps = steps_of(doc["jobs"][job_id])
        publish = steps[index]
        label = f"{job_id}: {step_name(publish)}"
        cond = condition(publish)
        if cond is not None and STATUS_AFTER_FAILURE.search(cond):
            out.append(
                f"`{label}` runs after a failure (`if: {cond}`), so no gate before it can stop it"
            )
        for gate in GATES:
            before = [(s, gate_lines(s, gate, routes[gate])) for s in steps[:index]]
            before = [(s, lines) for s, lines in before if lines]
            if not before:
                later = any(
                    gate_lines(s, gate, routes[gate]) for s in steps[index + 1 :]
                )
                where = (
                    "it runs only after the publish"
                    if later
                    else "nothing in that job runs it"
                )
                out.append(f"{gate}: no step before `{label}` runs it ({where})")
                continue
            reasons = [(s, bypass(s, lines)) for s, lines in before]
            if all(reason is not None for _, reason in reasons):
                out.append(
                    f"{gate}: every step before `{label}` that runs it can be bypassed: "
                    + "; ".join(f"`{step_name(s)}`: {reason}" for s, reason in reasons)
                )
    return out


def comment_out(line):
    """A shell line turned into a comment."""
    return "# " + line


def mask_failure(line):
    """A shell line whose failure `|| true` absorbs."""
    return line.rstrip() + " || true"


def mutants(doc, justfile_text):
    """(label, gate or None, expected fragment, mutated doc, justfile text) for
    every way of losing a gate that `findings` must report, built around the
    first publish step. A gate the live workflow does not run before that step
    yields none."""
    sites = publish_sites(doc)
    if not sites:
        return []
    job_id, index = sites[0]
    routes = {gate: recipe_runs_script(justfile_text, gate) for gate in GATES}
    steps = steps_of(doc["jobs"][job_id])
    out = []

    def mutate(edit):
        clone = copy.deepcopy(doc)
        edit(steps_of(clone["jobs"][job_id]))
        return clone

    def publish_index(st):
        return next(i for i, s in enumerate(st) if is_publish(s))

    for gate in GATES:
        idxs = [
            i for i, s in enumerate(steps[:index]) if gate_lines(s, gate, routes[gate])
        ]
        if not idxs:
            continue

        def removed(st, idxs=idxs):
            for i in reversed(idxs):
                del st[i]

        def moved(st, idxs=idxs):
            gone = [st[i] for i in idxs]
            for i in reversed(idxs):
                del st[i]
            at = publish_index(st) + 1
            st[at:at] = gone

        def tolerated(st, idxs=idxs):
            for i in idxs:
                st[i]["continue-on-error"] = True

        def conditional(st, idxs=idxs):
            for i in idxs:
                st[i]["if"] = "${{ github.event_name == 'workflow_dispatch' }}"

        def rewrite(st, edit_line, idxs=idxs, gate=gate):
            for i in idxs:
                hits = set(gate_lines(st[i], gate, routes[gate]))
                st[i]["run"] = "\n".join(
                    edit_line(line) if line in hits else line
                    for line in st[i]["run"].split("\n")
                )

        def commented(st, rewrite=rewrite):
            rewrite(st, comment_out)

        def masked(st, rewrite=rewrite):
            rewrite(st, mask_failure)

        out += [
            (
                f"{gate}: its step removed",
                gate,
                "no step before",
                mutate(removed),
                justfile_text,
            ),
            (
                f"{gate}: its step moved after the publish",
                gate,
                "only after the publish",
                mutate(moved),
                justfile_text,
            ),
            (
                f"{gate}: its step given continue-on-error",
                gate,
                "continue-on-error",
                mutate(tolerated),
                justfile_text,
            ),
            (
                f"{gate}: its step given a condition",
                gate,
                "can skip it",
                mutate(conditional),
                justfile_text,
            ),
            (
                f"{gate}: its invocation commented out",
                gate,
                "no step before",
                mutate(commented),
                justfile_text,
            ),
            (
                f"{gate}: its invocation followed by `|| true`",
                gate,
                "absorbs its failure",
                mutate(masked),
                justfile_text,
            ),
        ]

        # When the recipe is the steps' only route to the gate, a recipe that
        # stops running the script must cost the gate its step.
        direct = any(
            script_re(gate).search(line)
            for i in idxs
            for line in gate_lines(steps[i], gate, routes[gate])
        )
        if not direct:
            renamed = script_re(gate).sub(f"ci/test/{gate}-renamed.sh", justfile_text)
            out.append(
                (
                    f"{gate}: its recipe no longer runs ci/test/{gate}.sh",
                    gate,
                    "no step before",
                    copy.deepcopy(doc),
                    renamed,
                )
            )

    def always(st):
        st[publish_index(st)]["if"] = "${{ always() }}"

    def unpublished(st):
        st[:] = [s for s in st if not is_publish(s)]

    out += [
        (
            "the publish step given `if: always()`",
            None,
            "runs after a failure",
            mutate(always),
            justfile_text,
        ),
        (
            "the publish step removed",
            None,
            "no step runs `wrangler pages deploy`",
            mutate(unpublished),
            justfile_text,
        ),
    ]
    return out


class Report:
    """The ok/FAIL lines and the failure count of one run."""

    def __init__(self):
        self.failures = 0

    def ok(self, msg):
        print(f"  ok   {msg}")

    def note(self, msg):
        print(f"  note {msg}")

    def bad(self, msg, *detail):
        self.failures += 1
        print(f"  FAIL {msg}")
        for d in detail:
            print(f"         {d}")


def main(argv):
    if len(argv) > 3:
        print(
            "usage: python3 ci/test/web-deploy-gates-test.py [WORKFLOW [JUSTFILE]]",
            file=sys.stderr,
        )
        return 2
    try:
        import yaml
    except ImportError:  # the lint shell declares `python3:yaml`
        print("PyYAML is not available; this suite cannot run", file=sys.stderr)
        return 2
    workflow = pathlib.Path(argv[1]) if len(argv) > 1 else DEFAULT_WORKFLOW
    justfile = pathlib.Path(argv[2]) if len(argv) > 2 else DEFAULT_JUSTFILE
    try:
        doc = yaml.safe_load(workflow.read_text())
        justfile_text = justfile.read_text()
    except (OSError, yaml.YAMLError) as err:
        print(f"web-deploy-gates: cannot read the inputs: {err}", file=sys.stderr)
        return 2
    if not isinstance(doc, dict):
        print(
            f"web-deploy-gates: {workflow} is not a workflow mapping", file=sys.stderr
        )
        return 2

    report = Report()
    print(f"== {workflow.name} runs every web shell gate before it publishes")
    for gate in GATES:
        if recipe_runs_script(justfile_text, gate):
            report.ok(f"recipe test-{gate} runs ci/test/{gate}.sh")
        else:
            # Not fatal by itself: a step may name the script directly. A step
            # that names only the recipe is then not counted, and the contract
            # below reports the gate.
            report.note(
                f"recipe test-{gate} does not run ci/test/{gate}.sh, so it is no route to the gate"
            )
    live = findings(doc, justfile_text)
    if live:
        report.bad("a publish can happen without every gate having passed", *live)
    else:
        for job_id, index in publish_sites(doc):
            name = step_name(steps_of(doc["jobs"][job_id])[index])
            report.ok(
                f"{', '.join(GATES)} run before `{job_id}: {name}`, in its job, "
                "where nothing skips them or absorbs their failure"
            )

    print("== negative controls: each way of losing a gate is reported")
    controls = mutants(doc, justfile_text)
    if not controls:
        report.bad(
            "no negative control could be built: there is no publish step to mutate around"
        )
    for label, gate, expected, mutated, mutated_justfile in controls:
        got = findings(mutated, mutated_justfile)
        hit = [
            f
            for f in got
            if expected in f and (gate is None or f.startswith(gate + ":"))
        ]
        if hit:
            report.ok(f"{label} -> reported")
        else:
            report.bad(
                f"{label} -> NOT reported: the check cannot see this way of losing the gate",
                *(got or ["(no findings)"]),
            )
    for gate in GATES:
        if controls and not any(g == gate for _, g, *_ in controls):
            report.note(f"{gate}: no control built; no step runs it before the publish")

    if report.failures:
        print(f"web-deploy-gates: {report.failures} failure(s)")
        return 1
    print(f"web-deploy-gates: ok ({len(controls)} negative controls reported)")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
