## logging_test.nim
##
## What `ct` prints for a command its backend does not implement.
##
## `ct console` is routed to `notSupportedCommand` (`launch/launch.nim`), and
## the line it prints is all the command does: without it `ct console` would
## end without a word, which reads as success.
##
## No mocks: the line is read back from file descriptor 1, where `ct` prints
## it.
##
## Lane: `ct-cli-units` (discovered by `src/ct/**/*_test.nim`).

import
  std/unittest,
  ./[cli_test_support, logging]

suite "ct: a command the backend does not implement":
  test "it says so, naming the command":
    check captureStdout(proc () = notSupportedCommand("console")) ==
      "console not supported with this backend\n"
