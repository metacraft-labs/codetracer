## config_file_write_node_test.nim — `common/config_file_write` on Node, the
## backend the desktop's main process (and its renderer's settings) run on.
##
## The cases are `src/common/config_file_write_test.nim`'s, included here so
## the JavaScript primitives (`fs.lstatSync`, `realpathSync`, `openSync` +
## `fsyncSync`, …) are pinned by the same twelve cases the C backend runs:
## a symlink, a chain, relative targets, hardlinks, a Stow layout, the mode,
## a concurrent edit, dangling links, journal recovery, removal, a read-only
## target and a loop — over a real temporary directory. No mocks.
##
## Lane: `main-process` — `nim js -d:nodejs -d:ctIndex -d:server`, run under
## node.

import std/[jsffi, strutils]

import ../../common/[config_file_write, node_os]

include ../../common/config_file_write_test
