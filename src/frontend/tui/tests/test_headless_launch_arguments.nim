## test_headless_launch_arguments.nim — Tier 1: a headless session always
## states `hostSourceReads` in its `launch` request.
##
## The GPUI window and the TUI open a recording through
## `native_host.openLocalTrace` / `beginOpenLocalTrace`, which pass the trace
## index's own mark as `hostSourceReads`: an own recording reads a source it
## carries no copy of where it names it, any other only its own copies. The
## request is the subject here: both values are sent as they are given.

import std/[json, unittest]

import ../../viewmodel/headless_session

suite "a headless launch states whether it reads host sources":
  test "an own recording's launch allows host reads":
    let args = launchArguments("/recordings/own", hostSourceReads = true)
    check args["traceFolder"].getStr == "/recordings/own"
    check args.hasKey("hostSourceReads")
    check args["hostSourceReads"].kind == JBool
    check args["hostSourceReads"].getBool(false) == true

  test "any other recording's launch refuses them":
    let args = launchArguments("/recordings/other", hostSourceReads = false)
    check args["traceFolder"].getStr == "/recordings/other"
    check args.hasKey("hostSourceReads")
    check args["hostSourceReads"].kind == JBool
    check args["hostSourceReads"].getBool(true) == false
