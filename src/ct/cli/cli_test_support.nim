## Test support for the `src/ct/cli` suites that read what a command prints
## (`list_test.nim`, `logging_test.nim`).
##
## The CLI prints with `echo`, so its output lands on file descriptor 1. The
## capture redirects the descriptor itself rather than Nim's `stdout` object,
## which is the technique of `src/ct/trace/ctfs_sources_test.nim`.

import std/[os, posix]

proc captureStdout*(body: proc ()): string =
  ## Everything `body` writes to file descriptor 1. `stdout` is flushed on
  ## both sides of the switch, so nothing buffered before or during `body`
  ## lands on the wrong side of it, and descriptor 1 is restored even when
  ## `body` raises.
  let capturePath = getTempDir() / ("ct-cli-test-stdout-" &
    $getCurrentProcessId() & ".txt")
  flushFile(stdout)
  let saved = dup(1)
  doAssert saved >= 0, "dup(1) failed"
  let fd = posix.open(capturePath.cstring, O_WRONLY or O_CREAT or O_TRUNC,
    0o600.Mode)
  doAssert fd >= 0, "cannot open " & capturePath
  doAssert dup2(fd, 1) >= 0, "dup2 onto fd 1 failed"
  discard posix.close(fd)
  try:
    body()
  finally:
    flushFile(stdout)
    doAssert dup2(saved, 1) >= 0, "restoring fd 1 failed"
    discard posix.close(saved)
  result = readFile(capturePath)
  removeFile(capturePath)
