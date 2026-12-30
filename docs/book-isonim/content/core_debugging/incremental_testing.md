---
title: Incremental Testing & CI
description: Run workspace tests with ct test, skip unaffected tests with ct test --incremental, verify test certificates, and record CI failures with ct ci.
order: 12
kind: how-to
persona: P2
---
# Incremental Testing & CI Failure Recording

Discover workspace tests, skip unaffected tests using trace-backed dependency baselines, verify content-bound test coverage, and record failing runs in CI.

## Trace-based incremental testing (`ct test --incremental`)

CodeTracer tracks which files each test touches during a baseline run and skips tests whose inputs did not change:

```sh
# Run incrementally against your baseline cache (python, ruby, or native)
ct test --incremental \
  --language python \
  --program tests/test_checkout.py \
  --source-root . \
  --cache-path .ct/incremental-cache
```

Supported flags on `ct test --incremental`: `--language <python|ruby|native>` (required), `--program <path>` (required), `--source-root <DIR>`, `--cache-path <PATH>` (alias `--cache`), `--test-id <TESTID>` (alias `--id`), `--write-artifact`, and `--artifact <PATH>`.

When a test fails, you have a recorded trace ready for time-travel replay instead of trying to reproduce a flaky failure locally.

## Workspace test discovery and verification (`ct test`)

The `ct test` group exposes three core verbs:

```sh
# List discovered workspace tests as JSON
ct test discover --workspace . --json

# Run tests via the bundled ct-test runner (issues a content-bound record in your local store)
ct test run --workspace .

# Check whether staged changes, your worktree, or a commit are covered
ct test verify --staged
ct test verify --worktree
ct test verify --commit HEAD
```

Add `ct test verify --staged` as the final line in `.git/hooks/pre-commit` if you want `git commit` to check test coverage before recording a commit. See the [ct test section of the CLI Reference](/reference/ct_cli#ct-test) for `.codetracer/test.toml` configuration, local store paths, and `test-certificates` push-hook integration.

## Recording CI runs (`ct ci`)

Integrate CodeTracer into GitHub Actions, GitLab CI, or self-hosted runners using the `ct ci` command family:

```sh
# All-in-one CI session wrapper
ct ci run pytest tests/

# Or manage multi-step CI sessions explicitly
ct ci start
ct ci exec cargo test
ct ci finish
```

### CI runner platform notes

- **Runtime recorders** (Python, Ruby, JavaScript/TypeScript, PHP, Elixir, WASM, Smart Contracts & ZK) run on standard virtualised GitHub Actions and GitLab SaaS Linux runners with no hardware PMU requirement.
- **Native `rr` recording** requires hardware PMU counters (`perf_event_paranoid <= 1`), which standard virtualised SaaS runners do not expose. Use bare-metal or vPMU-enabled self-hosted Linux runners for `rr`, or export portable traces (`--portable`) from an MCR-capable runner.
- Upload failing traces (or LiveDiff `review.json` datasets produced by `ct review collect`) as CI build artefacts so engineers can download and replay them locally with zero local reproduction time.
