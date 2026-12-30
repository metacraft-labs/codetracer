#!/usr/bin/env bash
# NOT-A-CI-GATE: a build helper `just storybook-public` runs; it checks nothing. CI builds the same target through scripts/build-storybook-recipe-outputs.sh, which this calls.
# build-storybook-public.sh -- build the public resources StoryBook serves
# (`just storybook-public`): the `frontend-public-resources` target, which
# `storybook/.storybook/main.ts` mounts as `/public`.
#
# `just storybook` and `just storybook-build` build these together with the
# stylesheets, in one build; see scripts/build-storybook-recipe-outputs.sh for
# why, and for what is built.
set -euo pipefail
exec bash "$(dirname -- "${BASH_SOURCE[0]}")/build-storybook-recipe-outputs.sh" public
