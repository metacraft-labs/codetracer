#!/usr/bin/env bash
# build-storybook-recipe-outputs.sh -- build the recipe outputs StoryBook serves.
#
# Usage: build-storybook-recipe-outputs.sh [styles] [public]
#
#   styles  the stylesheets, the `frontend-styles` target (`/frontend` mount)
#   public  the public resources, the `frontend-public-resources` target
#           (`/public` mount)
#
# Both parts are built by ONE `repro build`. `just storybook` and
# `just storybook-build` need both, and `just storybook-styles` /
# `just storybook-public` (scripts/build-storybook-styles.sh,
# scripts/build-storybook-public.sh) run this with one part each.
#
# WHY ONE BUILD FOR BOTH. Most of what a `repro build` costs here does not
# depend on the target: it loads `repro.nim` and every sibling recipe it
# reaches and checks each one's cached interface, about 45 s on a warm tree,
# where the cache check of both targets' own actions is a fraction of a
# second. Building the two parts one `scripts/build-once.sh` call each paid
# that twice on every StoryBook build; one call naming both targets pays it
# once and builds the same actions.
#
# THE STYLESHEETS. StoryBook draws CodeTracer's components with the app's own
# CSS: `storybook/.storybook/main.ts` mounts `src/build-debug-repro/frontend`
# as `/frontend`, and `appStyles.js` links the stylesheets
# `src/frontend/index.html` names from there (`frontend/styles/*.css`). Those
# files are outputs of the `frontend-styles` target in `repro.nim` (one
# `stylus-<name>` edge per entry point in `StylusCssEntryPoints`, plus the
# `default_dark_theme.css` copy). Without this step `just storybook-build`
# rebuilt the components bundle and the static tree but compiled no
# stylesheet: a StoryBook built after an edit under `src/frontend/styles/`
# drew the CSS from before the edit, and nothing reported it -- a visual
# review rendered a control at 62x24 px from the old CSS where the edited
# stylesheet gives 32x18 px.
#
# THE PUBLIC RESOURCES. `main.ts` also mounts `src/build-debug-repro/public`
# as `/public` (`staticDirs`), and `storybook build` refuses a static
# directory that does not exist: "Failed to load static files, no such
# directory", exit 7. That tree is the output of the
# `frontend-public-resources` target (a copy of `src/public`, without
# `dist`). Only `just build-once` built it, so `just storybook-build` failed
# on every tree that had never run a full build -- a fresh worktree, or a CI
# checkout used only for StoryBook frame checks.
#
# WHY THROUGH THE BUILD AND NOT `stylus` OR `cp` HERE. The targets are the one
# definition of how these files are made (which compiler, which entry points,
# which output names; which root, which prefixes are left out), and they are
# cached: a StoryBook build after no change costs a cache check, not five
# compiles and a copy. Making them a second way here would give each tree two
# writers that can disagree.
#
# CODETRACER_REPROBUILD_PARTIAL=1 tells build-once.sh that this build makes
# no `ct`, so its checks on `bin/ct` are not run over a tree that has none.
#
# The output tree is fixed to `debug` because `main.ts` reads
# `src/build-debug-repro`, whatever `CODETRACER_CONFIG` the caller has set.
#
# THE STAMP (styles only). After a successful build this sets
# `src/build-debug-repro/frontend-styles.compiled` to the time the build
# STARTED. `tools/visual-review/storybook-freshness.mjs` refuses a corpus whose
# compiled stylesheets are older than a `.styl` source, and it reads them as
# compiled at the later of that stamp and the oldest `.css`: the stylus edges
# are cached, so a build that has nothing to recompile leaves every `.css` with
# its old mtime, and without the stamp the guard would refuse it. The start
# time, not the end, so that an edit made while the build reads the sources is
# still newer than the stamp; the same ordering as
# `scripts/build-storybook-components.sh`. A failed build is not stamped
# (`set -e` stops before the `touch`). The stamp sits beside `frontend/`, not
# in it, so `storybook build` does not copy it into the corpus.
set -euo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
cd -- "${repo_root}"

want_styles=0
want_public=0
for part in "$@"; do
	case "${part}" in
	styles) want_styles=1 ;;
	public) want_public=1 ;;
	*)
		echo "build-storybook-recipe-outputs.sh: unknown part '${part}' (expected: styles, public)" >&2
		exit 2
		;;
	esac
done
if [[ ${want_styles} -eq 0 && ${want_public} -eq 0 ]]; then
	echo "usage: build-storybook-recipe-outputs.sh [styles] [public]" >&2
	exit 2
fi

targets=()
[[ ${want_styles} -eq 0 ]] || targets+=(".#frontend-styles")
[[ ${want_public} -eq 0 ]] || targets+=(".#frontend-public-resources")

styles_stamp=src/build-debug-repro/frontend-styles.compiled
start_stamp="$(mktemp)"
trap 'rm -f -- "${start_stamp}"' EXIT

# build-once.sh passes each whitespace-separated selector to `repro build`.
CODETRACER_CONFIG=debug \
	CODETRACER_REPROBUILD_COMMAND=build \
	CODETRACER_REPROBUILD_PARTIAL=1 \
	CODETRACER_REPROBUILD_TARGET="${targets[*]}" \
	bash scripts/build-once.sh

if [[ ${want_styles} -eq 1 ]]; then
	# `touch -r` copies the reference's mtime: the portable spelling (BSD
	# touch has no GNU `-d @epoch`).
	touch -r "${start_stamp}" "${styles_stamp}"
fi

if [[ ${want_public} -eq 1 ]]; then
	# The build succeeding is not the directory existing: assert what
	# `storybook build` needs, so a target that stops writing it fails here,
	# by name.
	test -d src/build-debug-repro/public
fi

# THE FILES THIS BUILD REWROTE IN ISONIM. `build-once.sh` regenerates isonim's
# Tailwind files (`scripts/build-tailwind.sh`) on every run. isonim is one
# of the checkouts the components freshness check walks whole, so without a
# record a run of this after the components compile (`just storybook-styles`
# on its own; `just storybook-build` runs this before the compile) made the
# bundle read as stale. The record lists only files whose bytes are still the
# ones the compile read; one this build changed is left out and the bundle is
# refused, truthfully, until it is recompiled. See `RECIPE_OUTPUTS` in
# `tools/visual-review/storybook-freshness.mjs`.
node tools/visual-review/record-storybook-outputs.mjs "${repo_root}"
