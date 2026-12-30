## ct_output_test.nim — `outputLine` writes exactly what `echo` writes.
##
## Subject: `src/ct/utilities/ct_output.nim`. A probe run of THIS executable
## (the `CT_OUTPUT_PROBE` branch) prints the same arguments once through
## `echo` and once through `outputLine`, for each shape `src/ct` uses (one
## string, several arguments of mixed types, an `fmt` string, an empty line,
## non-ASCII text); the cases compare the two outputs byte for byte, so the
## move from `echo` cannot change a line of `ct`'s output.

import std/[os, osproc, strformat, strutils, unittest]
import ct_output

proc emit(useOutputLine: bool) =
  let id = 42
  let path = "/tmp/x y"
  template say(args: varargs[untyped]) =
    if useOutputLine: outputLine(args) else: echo(args)
  say "ct host: imported as trace id ", id
  say "error: ", path, ": ", 3.5, " ", true, ' ', 'c'
  say fmt"recordingId:{id}"
  say ""
  say "naïve — ünïcode ✓"
  say "  " & path

if existsEnv("CT_OUTPUT_PROBE"):
  emit(getEnv("CT_OUTPUT_PROBE") == "outputLine")
  quit(0)

proc run(mode: string): string =
  putEnv("CT_OUTPUT_PROBE", mode)
  defer: delEnv("CT_OUTPUT_PROBE")
  let (output, code) = execCmdEx(quoteShell(getAppFilename()))
  doAssert code == 0
  output

suite "outputLine":
  test "writes exactly echo's bytes, for every shape ct uses":
    let viaEcho = run("echo")
    let viaOutputLine = run("outputLine")
    check viaEcho.len > 0
    check viaEcho.countLines >= 6
    check viaOutputLine == viaEcho
