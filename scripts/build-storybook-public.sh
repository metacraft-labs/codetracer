#!/usr/bin/env bash
# build-storybook-public.sh -- build the public resources StoryBook serves.
#
# `storybook/.storybook/main.ts` mounts `src/build-debug-repro/public` as
# `/public` (`staticDirs`), and `storybook build` refuses a static directory
# that does not exist: "Failed to load static files, no such directory", exit
# 7. That tree is the output of the `frontend-public-resources` target in
# `repro.nim` (a copy of `src/public`, without `dist`). Only `just build-once`
# built it, so `just storybook-build` failed on every tree that had never run
# a full build -- a fresh worktree, or a CI checkout used only for StoryBook
# frame checks.
#
# WHY THROUGH THE BUILD AND NOT `cp` HERE. The target is the one definition of
# what the tree holds (which root, which prefixes are left out); copying it a
# second way would give the tree two writers that can disagree. The build
# caches it, so a StoryBook build after no change costs a cache check. This is
# the same shape as `scripts/build-storybook-styles.sh`.
#
# CODETRACER_REPROBUILD_PARTIAL=1 tells build-once.sh that this build makes no
# `ct`, so its checks on `bin/ct` are not run over a tree that has none. The
# output tree is fixed to `debug` because `main.ts` reads
# `src/build-debug-repro`, whatever `CODETRACER_CONFIG` the caller has set.
set -euo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
cd -- "${repo_root}"

CODETRACER_CONFIG=debug \
	CODETRACER_REPROBUILD_COMMAND=build \
	CODETRACER_REPROBUILD_PARTIAL=1 \
	CODETRACER_REPROBUILD_TARGET=".#frontend-public-resources" \
	bash scripts/build-once.sh

# The build succeeding is not the directory existing: assert what `storybook
# build` needs, so a target that stops writing it fails here, by name.
test -d src/build-debug-repro/public

# `build-once.sh` also regenerates isonim's Tailwind files, which the
# components freshness check walks. Recorded as `scripts/build-storybook-styles.sh`
# records them, for a run of this after the components compile; see
# `RECIPE_OUTPUTS` in `tools/visual-review/storybook-freshness.mjs`.
node tools/visual-review/record-storybook-outputs.mjs "${repo_root}"
