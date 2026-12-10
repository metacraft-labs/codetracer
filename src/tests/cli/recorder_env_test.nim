## recorder_env_test.nim
##
## `ct record`'s recorder options reach ct-mcr through the environment, never
## as flags -- codetracer-specs `CLI/ct/record.md`, "Recorder options".  A
## flag appended for the recorder travels behind `--` to the recorded program
## (`db-backend-record` -> `ct-native-replay` -> `ct-mcr record -o X --
## <program> <args>`); that is how `--use-interpose` never reached it.
##
## A row of the table is a switch (`--portable` is `CT_PORTABLE=on`) or a
## valued option (`--mode=<mode>` is `CT_MODE=<mode>`, for the modes ct-mcr
## takes); `--mode` is the MCR recorder's alone, so any other route refuses
## it by name.
##
## Mocking justification (workspace policy on mock objects): none.  The
## production table and its lookup are called directly.  The end-to-end half
## -- that the variables arrive through the real chain and the program's argv
## is untouched -- is `src/tests/cli/recorder_env_e2e_test.nim`.
##
## Compile and run:
##   nim c -r src/tests/cli/recorder_env_test.nim

import std/[strutils, unittest]
import ../../ct/trace/recorder_env
import ../../ct/trace/portable_route

const Modes = ["hook", "instrumented"]

suite "ct record: recorder options travel as environment twins":
  test "--use-interpose is CT_INTERPOSE=on":
    let f = recorderForwarding(["--use-interpose"])
    check f.refusal.len == 0
    check f.env == @[("CT_INTERPOSE", "on")]

  test "--portable is CT_PORTABLE=on, and portable_route uses the table":
    check recorderForwarding(["--portable"]).env == @[("CT_PORTABLE", "on")]
    let r = portableRoute(false, "", "mcr", true, "", false)
    check r.env == recorderForwarding(["--portable"]).env

  test "both at once":
    let f = recorderForwarding(["--use-interpose", "--portable"])
    check f.refusal.len == 0
    check ("CT_INTERPOSE", "on") in f.env
    check ("CT_PORTABLE", "on") in f.env

  test "--mode=<mode> is CT_MODE=<mode>, for each mode ct-mcr takes":
    for mode in Modes:
      let f = recorderForwarding(["--mode=" & mode])
      checkpoint(mode)
      check f.refusal.len == 0
      check f.env == @[("CT_MODE", mode)]

  test "switches and a valued option at once, each as its twin":
    let f = recorderForwarding(["--use-interpose", "--mode=instrumented",
                                "--portable"])
    check f.refusal.len == 0
    check f.env == @[("CT_INTERPOSE", "on"), ("CT_MODE", "instrumented"),
                     ("CT_PORTABLE", "on")]

  test "--mode without a value ct-mcr takes is refused by name, never forwarded":
    # No value, an empty one, one of another case, one with a blank, one that
    # merely starts like a mode: each names `--mode` and the values it takes.
    for written in ["--mode", "--mode=", "--mode=bogus", "--mode=Instrumented",
                    "--mode= hook", "--mode=hook=1", "--mode=instrumentedx"]:
      let f = recorderForwarding([written])
      checkpoint(written & ": " & $f.refusal)
      check f.env.len == 0
      check f.refusal.len == 1
      check f.refusal[0].startsWith("error: --mode ")
      check "'hook' or 'instrumented'" in f.refusal[0]
    check recorderForwarding(["--mode=bogus"]).refusal ==
      @["error: --mode must be 'hook' or 'instrumented', got 'bogus'"]
    check recorderForwarding(["--mode"]).refusal ==
      @["error: --mode needs a value: 'hook' or 'instrumented'"]

  test "one refused option refuses the line, and the others are still named":
    let f = recorderForwarding(["--portable", "--mode=bogus", "--hook-debug"])
    check f.refusal.len == 2
    check "--mode must be" in f.refusal[0]
    check "ct record --hook-debug" in f.refusal[1]

  test "a switch takes no value":
    let f = recorderForwarding(["--portable=on"])
    check f.env.len == 0
    check f.refusal == @["error: --portable takes no value, got 'on'"]

  test "an option without a twin is refused by name, never forwarded":
    let f = recorderForwarding(["--hook-debug"])
    check f.env.len == 0
    check f.refusal.len == 1
    check "ct record --hook-debug" in f.refusal[0]
    check "environment twin" in f.refusal[0]

  test "every twin is a CT_ variable; a switch sets a value, a valued option lists the values it takes":
    var seen: seq[string]
    for twin in RecorderEnvTwins:
      checkpoint(twin.option)
      check twin.option.startsWith("--")
      check '=' notin twin.option
      check twin.option notin seen      # one row per option
      seen.add twin.option
      check twin.envVar.startsWith("CT_")
      case twin.shape
      of rosSwitch:
        check twin.value.len > 0
      of rosValued:
        check twin.accepted.len > 0
        for value in twin.accepted:
          check value.len > 0
          check value.strip == value

  test "--mode's row is CT_MODE, taking exactly hook and instrumented":
    var found = false
    for twin in RecorderEnvTwins:
      if twin.option == "--mode":
        found = true
        check twin.envVar == "CT_MODE"
        check twin.shape == rosValued
        if twin.shape == rosValued:
          check twin.accepted == @Modes
    check found

suite "ct record: options only the MCR recorder takes (--mode)":
  test "the native MCR route carries --mode to ct-mcr as CT_MODE":
    for mode in Modes:
      let f = mcrRecorderForwarding(["--mode=" & mode],
        viaDispatchTable = false, recorderLabel = "C", nativeBackend = "mcr")
      checkpoint(mode)
      check f.refusal.len == 0
      check f.env == @[("CT_MODE", mode)]

  test "another native backend refuses it by name, and forwards nothing":
    for backend in ["rr", "ttd"]:
      let f = mcrRecorderForwarding(["--mode=instrumented"],
        viaDispatchTable = false, recorderLabel = "C", nativeBackend = backend)
      checkpoint(backend)
      check f.env.len == 0
      check f.refusal == @[
        "error: --mode requires the MCR backend; current backend is '" &
          backend & "'.",
        "  Pass --backend=mcr explicitly or unset --mode."]

  test "a dedicated recorder's route refuses it by name, and forwards nothing":
    for label in ["Python", "Nim"]:
      let f = mcrRecorderForwarding(["--mode=hook"],
        viaDispatchTable = true, recorderLabel = label, nativeBackend = "")
      checkpoint(label)
      check f.env.len == 0
      check f.refusal == @["error: --mode is only supported for native MCR " &
        "recordings; " & label & " targets are recorded by a dedicated " &
        "recorder."]

  test "a value ct-mcr does not take, on a route that does not take --mode: both are named":
    let f = mcrRecorderForwarding(["--mode=bogus"],
      viaDispatchTable = false, recorderLabel = "C", nativeBackend = "rr")
    check f.env.len == 0
    check f.refusal.len == 3
    check f.refusal[0] ==
      "error: --mode must be 'hook' or 'instrumented', got 'bogus'"
    check "requires the MCR backend" in f.refusal[1]
    let g = mcrRecorderForwarding(["--mode=bogus"],
      viaDispatchTable = false, recorderLabel = "C", nativeBackend = "mcr")
    check g.env.len == 0
    check g.refusal ==
      @["error: --mode must be 'hook' or 'instrumented', got 'bogus'"]

  test "no options: nothing forwarded and nothing refused, on every route":
    let none: seq[string] = @[]
    for (dispatch, backend) in [(false, "mcr"), (false, "rr"), (false, "ttd"),
                                (true, "")]:
      let f = mcrRecorderForwarding(none, dispatch, "C", backend)
      check f.env.len == 0
      check f.refusal.len == 0
