#!/usr/bin/env bash
# NOT-A-CI-GATE: a build helper `just storybook-styles` runs; it checks nothing. CI builds the same target through scripts/build-storybook-recipe-outputs.sh, which this calls, and ci/test/storybook-styles-test.sh is the gate over it.
# build-storybook-styles.sh -- compile the stylesheets StoryBook serves
# (`just storybook-styles`): the `frontend-styles` target, and the
# `frontend-styles.compiled` stamp the freshness check reads.
#
# `just storybook` and `just storybook-build` build these together with the
# public resources, in one build; see scripts/build-storybook-recipe-outputs.sh
# for why, and for what is built and stamped.
set -euo pipefail
exec bash "$(dirname -- "${BASH_SOURCE[0]}")/build-storybook-recipe-outputs.sh" styles
