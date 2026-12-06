#!/usr/bin/env bash
# NOT-A-CI-GATE: a developer entry point, a one-part wrapper of
# build-storybook-recipe-outputs.sh; it checks nothing of its own.
# build-storybook-public.sh -- build the public resources StoryBook serves
# (`just storybook-public`): the `frontend-public-resources` target, which
# `storybook/.storybook/main.ts` mounts as `/public`.
#
# `just storybook` and `just storybook-build` build these together with the
# stylesheets, in one build; see scripts/build-storybook-recipe-outputs.sh for
# why, and for what is built.
set -euo pipefail
exec bash "$(dirname -- "${BASH_SOURCE[0]}")/build-storybook-recipe-outputs.sh" public
