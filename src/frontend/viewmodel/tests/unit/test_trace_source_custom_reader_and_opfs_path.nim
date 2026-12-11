## Where a session's trace bytes come from: a custom source needs both of its
## procs, and an OPFS source names its file to the engine
## (`sdk/trace_source`).
##
## A `custom` source is a consumer's own reader: a proc for the container's
## length and a proc for reading a byte range. Both are required. A source
## with only one is rejected by `isValid` and `validate` at the consumer's call
## site, before a launch sends anything. Otherwise the engine would later call
## a missing reader with no way back to the consumer's code. Each one-sided
## source is checked with a complete one beside it, so the refusal is shown to
## be about the missing proc and not about custom sources in general.
##
## An `opfs` source names a file in the browser's Origin Private File System.
## Its launch arguments must carry that path, or the engine is told to open no
## file at all.
##
## Each case guards a behaviour that a mutation of the module once got past.
## Pure data: nothing here touches a filesystem, a network or a backend.

import std/[json, unittest]

import sdk/trace_source

proc fourBytes(): int64 = 4

proc emptyRead(offset: int64; length: int): seq[byte] = @[]

suite "a custom source needs both its length and its reader":
  test "a source with a length but no reader is rejected before anything is sent":
    let lengthOnly = customTrace(newBlockSource("length-only",
      length = fourBytes, readRange = nil))
    check not lengthOnly.isValid
    expect TraceSourceDefect:
      lengthOnly.validate()

  test "a source with a reader but no length is rejected too":
    let readerOnly = customTrace(newBlockSource("reader-only",
      length = nil, readRange = emptyRead))
    check not readerOnly.isValid
    expect TraceSourceDefect:
      readerOnly.validate()

  test "a source with both procs is complete":
    # The control: the two refusals above are about the missing proc.
    let complete = customTrace(newBlockSource("complete",
      length = fourBytes, readRange = emptyRead))
    check complete.isValid
    complete.validate()           # does not raise

suite "an OPFS source names its file to the engine":
  test "the launch arguments carry the OPFS path":
    check opfsTrace("traces/demo.ct").toLaunchArgs() ==
      %*{"traceSource": {"kind": "opfs", "path": "traces/demo.ct"}}
