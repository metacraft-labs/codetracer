---
title: Collecting a review
description: Build a LiveDiff review dataset from native or materialised recordings and a git diff using ct review collect.
kind: how-to
persona: P2
order: 1
---

# Collecting a review

A review is produced by one command and opened by another:

```sh
ct review collect …   # build a review dataset from recordings + a diff
ct review <PATH>      # open it
```

`collect` needs three things: a **diff** (a commit range, or a patch file), the
**source** the diff applies to, and one or more **recordings** of that code
running. It writes a `review.json` into the output directory, and the directory
it names is exactly what `ct review` opens.

## LiveDiff is not rr-only

`ct review collect` chooses a collector by **inspecting the recordings you give
it**. There is no `--backend` flag and you never name one.

| Recordings | Collector |
| --- | --- |
| Native / rr (C, C++, Rust recorded through the rr backend) | the native replay backend (`ct-native-replay`) |
| Materialised (Python, Ruby, JavaScript, Noir, and every other language that records a trace database) | the db-backend collector, over the same trace the debugger reads |

A directory holding recordings of **both** kinds is refused, rather than
half-collected:

```console
$ ct review collect --repo . --diff HEAD~..HEAD --recordings ./mixed -o /tmp/out
error: `ct review collect` refuses a mixed recordings directory: './mixed' holds recordings of more than one kind.
    native (rr): 1 (rr-run)
    materialized (CTFS): 1 (py-run)
  One collector is chosen per run by inspecting the recordings, and datasets produced by
  two different collectors are not merged.  Point --recordings at recordings of one kind.
```

An empty directory, a directory with no recordings in it, and a `--recordings`
path that does not exist are three different mistakes and get three different
messages:

```console
$ ct review collect --repo . --diff HEAD~..HEAD --recordings ./empty -o /tmp/out
error: `ct review collect` found no recordings in './empty': the directory is empty.
  Record the runs you want reviewed first (`ct record …`), then point --recordings at
  the directory holding them.

$ ct review collect --repo . --diff HEAD~..HEAD --recordings ./nope -o /tmp/out
error: `ct review collect` found no recordings directory at './nope'.
  --recordings names the directory that HOLDS the recordings, one subdirectory each.
```

## A worked example: reviewing a Python change

This walks the whole loop on a mainstream materialised-trace language (Python). The steps are identical for Ruby, JavaScript/TypeScript, Rust, C/C++, or Noir — only the `ct record` invocation changes (see the [Languages](/languages) guide for your language).

### 1. The program, before the change

Create `scale_sum.py`:

```python
def scale_sum(x: int) -> int:
    total = 0
    for i in range(4):
        total = total + x
    return total

if __name__ == "__main__":
    assert scale_sum(5) == 20
```

Commit it:

```sh
git init -q
git add -A
git commit -qm "base: sum x four times"
```

### 2. The change to review

Scale each term by the loop index instead of adding `x` four times:

```python
def scale_sum(x: int) -> int:
    total = 0
    for i in range(4):
        contribution = i * x
        total = total + contribution
    return total

if __name__ == "__main__":
    assert scale_sum(5) == 30
```

```sh
git add -A
git commit -qm "scale each term by the loop index"
```

### 3. Record the change running

Record the runs you want reviewed into one directory, one subdirectory per run:

```sh
ct record -o .ct/runs/run-1 scale_sum.py
```

```console
Saved trace to /home/you/scale_sum/.ct/runs/run-1
recordingId:01a016ab-5ec2-7269-ae4c-f99e9003223f
```

Record additional runs if you want multiple inputs covered (each becomes a **trace context** in the review):

```sh
ct record -o .ct/runs/run-2 scale_sum.py
```

:::note
When collecting from **Noir** (`nargo`) recordings, `ct record` prints `warning: unused import __debug_member_assign_N` diagnostics from the instrumented compile on **stdout** before the final `Saved trace` / `recordingId` lines. Scripts parsing `ct record` output on Noir should read the last lines rather than the first.
:::

### 4. Collect the dataset

```sh
ct review collect --repo . --diff HEAD~..HEAD --recordings .ct/runs --output .ct/review
```

```console
LiveDiff collect complete: 2 recordings collected, 1 files, 1 with coverage, 2 function executions
Review dataset ready: .ct/review/review.json
Open it with: ct review .ct/review
```

`collect` writes `review.json` into the output directory, so the directory it
names is exactly what `ct review` opens.

### 5. Open the review

```sh
ct review .ct/review
```

Either the directory or the `review.json` inside it works. A path that does not
exist is diagnosed by `ct` before anything launches.

What you see next is covered by [Reading a review](/live_diff/reading).

## Reviewing native (rr) recordings

Nothing about the workflow changes. On Linux, record your native runs explicitly
with `--backend rr` (since `ct record` defaults to `--backend mcr`; see
[ct record](/reference/ct_cli#ct-record)), point `--recordings` at the directory holding
them, and `ct review collect` routes to the native collector. The `collect` and
`review` commands are the same ones used above; only the recordings differ.

The native collector is reached as a subprocess. `ct` finds it on `PATH` as
`ct-native-replay`, or wherever `CODETRACER_NATIVE_REPLAY_PATH` points. If it is
missing, only native collection fails — collecting a Python or Noir recording on
a machine that never installed the rr backend works normally, and says so if it
cannot.

Reading a diff out of a git repository with `--repo` needs the native
collector's optional git support, which the default build does not enable. If
`--repo` is refused, generate the patch yourself and pass it instead:

```sh
git diff main..HEAD > change.patch
ct review collect --diff-file change.patch --recordings .ct/runs --output .ct/review
```

A patch file names no commits, so a dataset collected that way carries empty
commit ids rather than invented ones.

## Inspecting a dataset without a GUI

**The dataset the worked example above produced cannot be inspected today.**
`ct review inspect` reads only the **native** collector's format — the
directory holding a `manifest.dr` — and the materialised collector writes a
single `review.json` and no `.dr` chunks. Running it on `.ct/review` fails:

```console
$ ct review inspect .ct/review
error: `ct review inspect` needs the native replay backend, and no `ct-native-replay` binary was found.
  Add it to PATH, or point CODETRACER_NATIVE_REPLAY_PATH at it.
```

With the native backend present it gets one step further and then fails on the
missing `manifest.dr`. Either way the exit status is 1, so a CI job that shells
out to it on a materialised dataset fails rather than printing statistics.

For a materialised dataset, read `review.json` directly — it is plain JSON, and
`files[].coverage`, `files[].flow` and `files[].diff` are the same numbers
`inspect` would summarise:

```sh
jq '{files: (.files | length), commit: .commitSha, recordings: .recordingCount}' .ct/review/review.json
```

For a **native** dataset the command is:

```sh
ct review inspect <PATH> [--format text|json]
```

which prints file and symbol counts, coverage and flow steps.

## See also

- [Reading a review](/live_diff/reading) — what the three panels show.
- [The agent workflow](/live_diff/agent_workflow) — collecting from an agent
  session, and the end-of-turn hook.
- [ct CLI reference](/reference/ct_cli) — the full `ct review` flag tables.
- [Not yet available](/live_diff/not_yet_available) — the deferrals, named.
