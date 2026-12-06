#!/usr/bin/env bash
# NOT-A-CI-GATE: a developer entry point, a one-part wrapper of
# build-storybook-recipe-outputs.sh; it checks nothing of its own.
# build-storybook-styles.sh -- compile the stylesheets StoryBook serves
# (`just storybook-styles`): the `frontend-styles` target, and the
# `frontend-styles.compiled` stamp the freshness check reads.
#
# `just storybook` and `just storybook-build` build these together with the
# public resources, in one build; see scripts/build-storybook-recipe-outputs.sh
# for why, and for what is built and stamped.
set -euo pipefail
exec bash "$(dirname -- "${BASH_SOURCE[0]}")/build-storybook-recipe-outputs.sh" styles
