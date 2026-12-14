#!/usr/bin/env python3
"""native-recording-suites-run-where-rr-is-test.py -- a job that runs a suite
recording a native program under rr must provide rr and build `ct-native-replay`
first.

WHY THIS EXISTS
---------------
`src/frontend/tui/tests/test_plat60_native_low_level_code.nim` opens an rr
recording of `codetracer-native-test-programs/c/sudoku_solver`, made by
`src/frontend/tui/tests/fixtures/native_recording.nim` through rr and replayed
through `ct-native-replay`. It sat in the `tui` lane, which the `tui-tests` job
of `codetracer.yml` runs on the generic Linux hosts -- where rr does not work and
no step builds `ct-native-replay`. So the suite skipped every case
("ct-native-replay was not found"), and the lane, which fails an all-skipped
file, was red (codetracer-pm
issues/2026-11-09-tui-job-runs-plat60-and-plat65-without-their-prerequisites.md).

The fix moves such suites into a lane of their own, `tui-native`, run by the
`test-tui-native` recipe in `test-ui-tests-rr` -- the job the workflow routes
rr work to, which already sets rr up and builds `ct-native-replay` (through
`just test-gui` -> `build-siblings` -> `scripts/build-siblings.sh`) for its
`plat60-native-capture-electron` step. This test keeps that true, for every
job and every lane, so a native-recording suite added to any lane a job runs
is covered with no edit here.

WHAT IS ASSERTED, for every job of the workflow
-----------------------------------------------
A job "runs a native-recording suite" when a step of it invokes a `just` recipe
that reaches (through `just <recipe>` calls and recipe dependencies) a lane of
`ci/lib/run-nim-test-lane.sh` whose files, as `ci/lib/test-lane-files.sh` lists
them, `import` `fixtures/native_recording` outside a comment. Every such job
must, in steps BEFORE the first step that runs such a lane:

  1. run `ci/setup-rr-backend.sh`, which puts rr on the PATH of later steps
     and checks out `../codetracer-native-backend`;
  2. run a `just` recipe that reaches `ensure-ct-native-replay` or
     `scripts/build-siblings.sh`, the two routes that build
     `../codetracer-native-backend/target/debug/ct-native-replay`, the path
     the fixture's `findCtNativeReplay` looks at.

SCENARIO LANES TOO
------------------
A scenario lane records the same fixture through its `native-recording` stage
(`src/tests/scenarios/stages/ct_stages.nim` -> `nativeRecording`). The GPUI
lane's `gpui/low-level-code-native-steps-by-instruction` did, on whichever
`gpui-window-captures` shard the lane's slicing dealt it to, and that shard had
neither the fixture's checkout nor rr: "native-recording: MISSING-PREREQ SKIP:
native_sudoku_c" (runs 46311652441 and 46568972886, shard 5; codetracer-pm
issues/2026-12-01-gpui-shard-5-has-no-native-sudoku-c-fixture.md). So a job
that runs `ci/test/scenarios.sh lane <L>`, where lane <L> applies a scenario
that uses `native-recording`, must, in steps BEFORE that one:

  3. provision `codetracer-native-test-programs` (an `extra-siblings` entry,
     or a clone of it), which the fixture's `nativeTestPrograms` reads;
  4. run `ci/setup-rr-backend.sh` (rr on the PATH, ct-native-replay built);
     a step that runs it only on some shards must decide that from the slice,
     through `scenario-slice-uses-stage.sh <L> ... native-recording`, so a
     rebalance moves the setup with the scenario.

Not asserted here: that the job is ROUTED to a host where rr works. That is a
fact about the runner pool, not about the workflow file; the comment on
`test-ui-tests-rr` records it.

CONTROLS
--------
  * Positive: the detector finds `test_plat60_native_low_level_code.nim` in
    some lane. The live workflow has at least one job that runs a
    native-recording suite, `test-ui-tests-rr` is one of them, and `tui-tests`
    is not.
  * Negative: copies of the live workflow with the rr setup step removed from
    `test-ui-tests-rr`, with its `just test-gui` step removed, with its
    native-lane step moved before both, and with that native-lane step copied
    into `tui-tests`, must each be reported, naming the job. These prove the
    checker sees the absence it exists to report.

No mocks: the subject is the committed workflow, justfile and lane file list;
the negative arms are real copies of the parsed workflow with one step changed.
Needs python3 and PyYAML (stock ubuntu-latest has both), and bash for the lane
list. The structure follows `ci/test/launcher-suites-build-launcher-test.py`,
which asks the same question about the launcher binary.

Run:  python3 ci/test/native-recording-suites-run-where-rr-is-test.py
Lane: a step of `ci-contract-suites` in `.github/workflows/codetracer.yml`.
"""

import copy
import pathlib
import re
import subprocess
import sys

try:
    import yaml
except ImportError:  # pragma: no cover
    print("native-recording-suites-run-where-rr-is: PyYAML is required", file=sys.stderr)
    sys.exit(2)

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
WORKFLOW = REPO_ROOT / ".github" / "workflows" / "codetracer.yml"
sys.path.insert(0, str(REPO_ROOT / "ci" / "lib"))
import codetracer_workflow  # noqa: E402  (codetracer.yml with its called workflows inlined)

# The suite the issue names. The positive control requires the detector to find
# it, so a detector that stopped seeing it cannot pass vacuously.
KNOWN_NATIVE_SUITE = "src/frontend/tui/tests/test_plat60_native_low_level_code.nim"
# The job rr work is routed to, and the job it must not reach.
RR_JOB = "test-ui-tests-rr"
TUI_JOB = "tui-tests"

# An `import` of the fixture, by any relative spelling (`./fixtures/...`,
# `../../tui/tests/fixtures/...`), alone or in a list. The same dependency
# `ci/lib/test-lane-files.sh` selects the `tui-native` lane by.
NATIVE_IMPORT_RE = re.compile(r"^\s*import\s+.*\bfixtures/native_recording\b")
LANE_RE = re.compile(r"run-nim-test-lane\.sh\s+([A-Za-z0-9_-]+)")
JUST_RE = re.compile(r"\bjust\s+([A-Za-z0-9_-]+)")
# A recipe header: the name at column 0, optional parameters, `:`, then the
# dependencies. `name := value` is an assignment, not a recipe.
RECIPE_HEADER_RE = re.compile(r"^(@?)([A-Za-z0-9_-]+)([^:=]*):(?!=)(.*)$")
RR_SETUP_RE = re.compile(r"(^|[\s/])ci/setup-rr-backend\.sh\b")
# The two routes that build `ct-native-replay`: the recipe of that name, or the
# sibling builder `build-siblings` drives (codetracer-native-backend among the
# siblings it builds).
NATIVE_REPLAY_RECIPE = "ensure-ct-native-replay"
# The scenario lanes: a step that runs one, the lane files, and a scenario's
# `use: native-recording` stage line.
SCENARIO_LANE_RE = re.compile(r"\bci/test/scenarios\.sh\s+lane\s+([A-Za-z0-9_-]+)")
SCENARIO_LANES = REPO_ROOT / "src" / "tests" / "scenarios" / "lanes"
NATIVE_STAGE_RE = re.compile(r"^\s*-\s*use:\s*native-recording\s*$")
KNOWN_NATIVE_SCENARIO = "gpui/low-level-code-native-steps-by-instruction.yaml"
SCENARIO_JOB = "gpui-window-captures"
FIXTURE_SIBLING = "codetracer-native-test-programs"
# The shard argument is usually an expression with spaces (`"${{ matrix.shard }}/20"`).
SLICE_NATIVE_RE = re.compile(r"scenario-slice-uses-stage\.sh\s+([A-Za-z0-9_-]+)\s+[^\n]*?\bnative-recording\b")
STEP_OUTPUT_RE = re.compile(r"steps\.([A-Za-z0-9_-]+)\.outputs\.([A-Za-z0-9_-]+)")
BUILD_SIBLINGS_RE = re.compile(r"\bscripts/build-siblings\.sh\b")


def code_lines(text):
    """`text` without shell/YAML/Nim comment lines, which name things in prose."""
    return [ln for ln in text.splitlines() if not ln.lstrip().startswith("#")]


def parse_justfile(path):
    """{recipe: (dependencies, body lines)} for every recipe in `path`."""
    recipes = {}
    current = None
    for line in path.read_text().splitlines():
        if line and not line[0].isspace():
            current = None
            m = RECIPE_HEADER_RE.match(line)
            if m and not line.startswith("#"):
                deps = re.findall(r"[A-Za-z0-9_-]+", m.group(4).split("#")[0])
                current = m.group(2)
                recipes[current] = (deps, [])
        elif current is not None:
            recipes[current][1].append(line)
    return recipes


def reachable(name, recipes, seen=None):
    """Every recipe `just <name>` runs, itself included, following `just` calls
    in bodies and dependencies in headers."""
    seen = set() if seen is None else seen
    if name in seen or name not in recipes:
        return seen
    seen.add(name)
    deps, body = recipes[name]
    body_text = "\n".join(code_lines("\n".join(body)))
    for callee in list(deps) + JUST_RE.findall(body_text):
        reachable(callee, recipes, seen)
    return seen


def body_text(name, recipes):
    return "\n".join(code_lines("\n".join(recipes[name][1])))


def recipe_lanes(name, recipes):
    """The test lanes `just <name>` runs."""
    lanes = set()
    for r in reachable(name, recipes):
        lanes |= set(LANE_RE.findall(body_text(r, recipes)))
    return lanes


def builds_native_replay(name, recipes):
    """Whether `just <name>` reaches a build of `ct-native-replay`."""
    return any(r == NATIVE_REPLAY_RECIPE or BUILD_SIBLINGS_RE.search(body_text(r, recipes))
               for r in reachable(name, recipes))


def bash_lines(script):
    out = subprocess.run(
        ["bash", "-c", "source ci/lib/test-lane-files.sh && " + script],
        cwd=REPO_ROOT, capture_output=True, text=True, check=True,
    ).stdout
    return [ln for ln in out.splitlines() if ln]


_lane_files_cache = {}


def lane_files(lane):
    if lane not in _lane_files_cache:
        _lane_files_cache[lane] = bash_lines(f'test_lane_files "{lane}"')
    return _lane_files_cache[lane]


def imports_native_recording(rel_path):
    path = REPO_ROOT / rel_path
    if not path.is_file():
        return False
    return any(NATIVE_IMPORT_RE.search(ln) for ln in code_lines(path.read_text()))


def native_suites_of_lane(lane):
    return [f for f in lane_files(lane) if imports_native_recording(f)]


def step_run(step):
    run = step.get("run") if isinstance(step, dict) else None
    return "\n".join(code_lines(run)) if isinstance(run, str) else ""


def step_recipes(step):
    return JUST_RE.findall(step_run(step))


def sets_up_rr(step):
    return bool(RR_SETUP_RE.search(step_run(step)))


def step_builds_native_replay(step, recipes):
    return any(builds_native_replay(r, recipes) for r in step_recipes(step))


def check_workflow(workflow, recipes):
    """(violations, {job: sorted native-recording suites}) for a parsed workflow."""
    violations = []
    examined = {}
    for job_id, job in (workflow.get("jobs") or {}).items():
        steps = job.get("steps") or [] if isinstance(job, dict) else []
        first_lane_step = None
        suites = set()
        for i, step in enumerate(steps):
            for recipe in step_recipes(step):
                for lane in recipe_lanes(recipe, recipes):
                    found = native_suites_of_lane(lane)
                    if found:
                        suites.update(found)
                        if first_lane_step is None:
                            first_lane_step = i
        if first_lane_step is None:
            continue
        examined[job_id] = sorted(suites)
        what = f"job `{job_id}` runs {', '.join(sorted(suites))}"
        before = steps[:first_lane_step]
        if not any(sets_up_rr(s) for s in before):
            violations.append(
                f"{what}, but no step before them runs `ci/setup-rr-backend.sh` "
                "(rr on the PATH, ../codetracer-native-backend checked out)")
        if not any(step_builds_native_replay(s, recipes) for s in before):
            violations.append(
                f"{what}, but no step before them runs a `just` recipe that builds "
                f"ct-native-replay (`{NATIVE_REPLAY_RECIPE}`, or `scripts/build-siblings.sh` "
                "as `just test-gui` reaches it)")
    return violations, examined


def lane_scenarios(lane):
    """The scenario files lane `lane` applies (`- ../<dir>/<file>.yaml` entries)."""
    path = SCENARIO_LANES / f"{lane}.lane.yaml"
    if not path.is_file():
        return []
    entries = []
    for ln in code_lines(path.read_text()):
        m = re.match(r"^\s*-\s*\.\./(\S+\.yaml)\s*$", ln)
        if m:
            entries.append(m.group(1))
    return entries


def uses_native_stage(rel):
    path = SCENARIO_LANES.parent / rel
    return path.is_file() and any(NATIVE_STAGE_RE.match(ln) for ln in code_lines(path.read_text()))


def native_scenarios_of_lane(lane):
    return [e for e in lane_scenarios(lane) if uses_native_stage(e)]


def provisions_fixture(step):
    if not isinstance(step, dict):
        return False
    with_ = step.get("with") or {}
    extra = with_.get("extra-siblings") if isinstance(with_, dict) else None
    if isinstance(extra, str) and any(
            ln.strip().startswith(FIXTURE_SIBLING + "=") or ln.strip() == FIXTURE_SIBLING
            for ln in code_lines(extra)):
        return True
    repo = with_.get("repo") if isinstance(with_, dict) else None
    return isinstance(repo, str) and repo.endswith("/" + FIXTURE_SIBLING)


def native_slice_outputs(steps, lane):
    """{(step id, output)} of the steps that decide `native-recording` from
    lane `lane`'s slice: the output a later step may be conditioned on."""
    found = set()
    for step in steps:
        run = step_run(step)
        if not isinstance(step, dict) or not step.get("id"):
            continue
        if any(m.group(1) == lane for m in SLICE_NATIVE_RE.finditer(run)):
            # An output the step writes from its native-recording answer.
            for ln in run.splitlines():
                if "native" in ln:
                    for name in re.findall(r"echo\s+\"([A-Za-z0-9_-]+)=", ln):
                        found.add((step["id"], name))
    return found


def check_scenario_lanes(workflow):
    """(violations, {job: sorted native-recording scenarios}) for the jobs that
    run a scenario lane applying a `native-recording` scenario."""
    violations = []
    examined = {}
    for job_id, job in (workflow.get("jobs") or {}).items():
        steps = job.get("steps") or [] if isinstance(job, dict) else []
        for i, step in enumerate(steps):
            for lane in SCENARIO_LANE_RE.findall(step_run(step)):
                found = native_scenarios_of_lane(lane)
                if not found:
                    continue
                examined.setdefault(job_id, set()).update(found)
                what = f"job `{job_id}` runs the `{lane}` scenario lane ({', '.join(found)})"
                before = steps[:i]
                if not any(provisions_fixture(s) for s in before):
                    violations.append(
                        f"{what}, but no step before it provisions `{FIXTURE_SIBLING}` "
                        "(an `extra-siblings` entry or a clone), the fixture's source")
                rr_steps = [s for s in before if sets_up_rr(s)]
                if not rr_steps:
                    violations.append(
                        f"{what}, but no step before it runs `ci/setup-rr-backend.sh` "
                        "(rr on the PATH, ct-native-replay built)")
                deciders = native_slice_outputs(before, lane)
                for s in rr_steps:
                    cond = s.get("if") if isinstance(s, dict) else None
                    if cond is None:
                        continue
                    refs = set(STEP_OUTPUT_RE.findall(str(cond)))
                    if not refs & deciders:
                        violations.append(
                            f"{what}, but its rr setup runs only `if: {cond}`, which no "
                            f"`scenario-slice-uses-stage.sh {lane} <shard> native-recording` "
                            "decision feeds: a shard can hold the scenario without rr")
    return violations, {j: sorted(v) for j, v in examined.items()}


# --- the test itself ---------------------------------------------------------

checks = 0
failures = 0


def ok(msg):
    global checks
    checks += 1
    print(f"  [OK]     {msg}")


def bad(msg, *detail):
    global checks, failures
    checks += 1
    failures += 1
    print(f"  [FAILED] {msg}")
    for d in detail:
        print(f"             {d}")


def main():
    recipes = parse_justfile(REPO_ROOT / "justfile")
    workflow = codetracer_workflow.load(WORKFLOW)

    print("=== native-recording-suites-run-where-rr-is — does every job that records under rr have rr and ct-native-replay? ===")
    print()
    print("Step 1: positive control — the detector sees the native-recording suite")
    detected = set()
    for lane in bash_lines("test_lane_ids"):
        detected |= set(native_suites_of_lane(lane))
    if KNOWN_NATIVE_SUITE in detected:
        ok(f"{KNOWN_NATIVE_SUITE} is detected as importing fixtures/native_recording")
    else:
        bad(f"{KNOWN_NATIVE_SUITE} is NOT detected — the detector or the lane list moved")
    print()

    print("Step 2: the live workflow provides rr and ct-native-replay wherever it runs such a suite")
    violations, examined = check_workflow(workflow, recipes)
    if RR_JOB in examined:
        ok(f"{len(examined)} job(s) run a native-recording suite, `{RR_JOB}` among them")
    else:
        bad(f"`{RR_JOB}` is not seen running a native-recording suite — the walk found: "
            + (", ".join(examined) or "nothing"))
    if TUI_JOB in examined:
        bad(f"`{TUI_JOB}` runs {', '.join(examined[TUI_JOB])}, on hosts where rr does not work")
    else:
        ok(f"`{TUI_JOB}` runs no native-recording suite")
    if violations:
        bad(f"{len(violations)} violation(s) in {WORKFLOW.relative_to(REPO_ROOT)}", *violations)
    else:
        ok("every such job sets rr up and builds ct-native-replay first")
    print()

    print("Step 3: negative controls — copies with one step changed are each reported")
    jobs = workflow["jobs"]

    def runs_native_lane(step):
        return any(native_suites_of_lane(lane)
                   for r in step_recipes(step) for lane in recipe_lanes(r, recipes))

    def arm(label, job, mutate):
        wf = copy.deepcopy(workflow)
        steps = (wf["jobs"].get(job) or {}).get("steps")
        if not steps or not mutate(steps):
            bad(f"{label}: nothing to change in the live `{job}` — the arm proves nothing")
            return
        v, _ = check_workflow(wf, recipes)
        if any(f"`{job}`" in x for x in v):
            ok(f"{label}: reported for `{job}`")
        else:
            bad(f"{label}: NOT reported — the checker cannot see this absence")

    def drop(pred):
        def mutate(steps):
            before = len(steps)
            steps[:] = [s for s in steps if not pred(s)]
            return len(steps) != before
        return mutate

    def native_lane_first(steps):
        moved = [s for s in steps if runs_native_lane(s)]
        if not moved:
            return False
        steps[:] = moved + [s for s in steps if not runs_native_lane(s)]
        return True

    def add_native_lane(steps):
        # A COPY of the live `test-ui-tests-rr` step that runs the native lane,
        # appended to `tui-tests` -- the lane split undone by running the split-
        # out lane in the job it was split out of. Copied rather than spelled
        # here: a literal `just <recipe>` in this file would read as a call to
        # `ci/test/shell-gate-coverage.sh`'s reachability walk, which would then
        # credit the recipe as reached through this test instead of through the
        # workflow (and `ci/test/ci-reached-recipes-test.sh` checks exactly
        # that credit).
        native = [s for s in (jobs.get(RR_JOB) or {}).get("steps") or [] if runs_native_lane(s)]
        if not native:
            return False
        steps.append(copy.deepcopy(native[0]))
        return True

    if RR_JOB not in jobs:
        bad(f"the live workflow has no `{RR_JOB}` job to mutate")
    else:
        arm("without the rr setup step", RR_JOB, drop(sets_up_rr))
        arm("without the step that builds ct-native-replay", RR_JOB,
            drop(lambda s: step_builds_native_replay(s, recipes)))
        arm("with the native lane moved before both", RR_JOB, native_lane_first)
    if TUI_JOB not in jobs:
        bad(f"the live workflow has no `{TUI_JOB}` job to mutate")
    else:
        arm("with the native-lane step copied into `tui-tests`", TUI_JOB, add_native_lane)

    print()
    print("Step 4: scenario lanes that record the native fixture get it, and rr")
    if any(KNOWN_NATIVE_SCENARIO in native_scenarios_of_lane(p.name[:-len(".lane.yaml")])
           for p in SCENARIO_LANES.glob("*.lane.yaml")):
        ok(f"{KNOWN_NATIVE_SCENARIO} is detected as using the `native-recording` stage")
    else:
        bad(f"{KNOWN_NATIVE_SCENARIO} is NOT detected — the detector or the lanes moved")
    sv, sexamined = check_scenario_lanes(workflow)
    if SCENARIO_JOB in sexamined:
        ok(f"{len(sexamined)} job(s) run such a lane, `{SCENARIO_JOB}` among them")
    else:
        bad(f"`{SCENARIO_JOB}` is not seen running a native-recording scenario lane — found: "
            + (", ".join(sexamined) or "nothing"))
    if sv:
        bad(f"{len(sv)} violation(s) in the scenario-lane jobs", *sv)
    else:
        ok("every such job provisions the fixture and sets rr up, decided from its slice")

    def sarm(label, mutate):
        wf = copy.deepcopy(workflow)
        steps = (wf["jobs"].get(SCENARIO_JOB) or {}).get("steps")
        if not steps or not mutate(steps):
            bad(f"{label}: nothing to change in the live `{SCENARIO_JOB}` — the arm proves nothing")
            return
        v, _ = check_scenario_lanes(wf)
        if any(f"`{SCENARIO_JOB}`" in x for x in v):
            ok(f"{label}: reported for `{SCENARIO_JOB}`")
        else:
            bad(f"{label}: NOT reported — the checker cannot see this absence")

    def drop_fixture(steps):
        hit = False
        for st in steps:
            w = st.get("with") if isinstance(st, dict) else None
            if isinstance(w, dict) and provisions_fixture(st):
                w.pop("extra-siblings", None)
                if isinstance(w.get("repo"), str) and w["repo"].endswith("/" + FIXTURE_SIBLING):
                    w["repo"] = "metacraft-labs/elsewhere"
                hit = True
        return hit

    def rr_on_other_decision(steps):
        hit = False
        for st in steps:
            if sets_up_rr(st) and isinstance(st, dict) and st.get("if"):
                st["if"] = "${{ steps.player.outputs.needed == 'true' }}"
                hit = True
        return hit

    sarm("without the fixture's checkout", drop_fixture)
    sarm("without the rr setup step", drop(sets_up_rr))
    sarm("with the rr setup decided from the visual-recording slice instead", rr_on_other_decision)
    print()
    print(f"{checks} check(s), {failures} failure(s)")
    print("RESULT: " + ("FAILED" if failures else "OK"))
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
