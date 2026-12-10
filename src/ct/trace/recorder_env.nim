## recorder_env — how `ct record` hands options to the MCR recorder.
##
## NORMATIVE SOURCE: `codetracer-specs/CLI/ct/record.md`, "Recorder options".
##
## An MCR recording runs `db-backend-record` -> `ct-native-replay record
## --backend mcr` -> `ct-mcr record -o <out> -- <program> <args>`.  Neither
## intermediate tool knows ct-mcr's options: `db-backend-record` files every
## argument it does not recognise as a PROGRAM argument, and `ct-native-replay`
## puts them after `--`.  So a flag `ct` appended for the recorder used to
## reach the recorded PROGRAM instead -- which is what `--use-interpose` did:
## the recorder never saw it, and the program got an unexpected `--interpose`.
##
## The environment passes through both tools unchanged, and every ct-mcr
## option has an environment twin (`CT_<NAME>`, the CLI-Parameter-Patterns
## Rule-3 parity).  So `ct` forwards recorder options ONLY through this table:
## each `ct record` option meant for the recorder names its twin here, and an
## option without one is refused by name rather than appended to anybody's
## argv.  Adding a recorder option to `ct record` means adding its row.
##
## A row is a SWITCH, which sets its twin to a fixed value (`--portable` is
## `CT_PORTABLE=on`), or a VALUED option, whose twin carries the value as the
## user wrote it (`--mode=instrumented` is `CT_MODE=instrumented`).  A valued
## row lists the values ct-mcr takes, and any other value is refused by name
## (`ct record` asks this table before it builds or spawns anything).
##
## Some rows are options of the MCR recorder alone (`--mode`, the recording
## mode): `mcrRecorderForwarding` carries them only on the native MCR route,
## and refuses them by name on any other, so that none is silently dropped.
##
## PURE: a function of the options (and the route), asserted by
## `src/tests/cli/recorder_env_test.nim`.

import std/strutils

type
  RecorderForwarding* = object
    env*: seq[(string, string)]  ## set these for the recording process chain
    refusal*: seq[string]        ## non-empty: print and exit 1, record nothing

  RecorderOptionShape* = enum
    ## How a row's `ct record` option is written, and so what its twin carries.
    rosSwitch  ## `--<name>`, no value: the twin is set to the row's `value`
    rosValued  ## `--<name>=<value>`: the twin carries the value, which must
               ## be one of the row's `accepted`

  RecorderEnvTwin* = object
    ## One row: a `ct record` option meant for the MCR recorder, and the
    ## ct-mcr environment variable that carries it.
    option*: string           ## the `ct record` option, e.g. "--mode"
    envVar*: string           ## its ct-mcr environment twin, e.g. "CT_MODE"
    case shape*: RecorderOptionShape
    of rosSwitch:
      value*: string          ## what the twin is set to
    of rosValued:
      accepted*: seq[string]  ## the values ct-mcr takes, matched exactly

const RecorderEnvTwins* = [
  # `--mode`: ct-mcr's recording mode, `hook` (API interposition only, its
  # default) or `instrumented` (a program built with atomic and tick
  # instrumentation).  Only the native MCR route takes it.
  RecorderEnvTwin(option: "--mode", envVar: "CT_MODE", shape: rosValued,
                  accepted: @["hook", "instrumented"]),
  RecorderEnvTwin(option: "--portable", envVar: "CT_PORTABLE",
                  shape: rosSwitch, value: "on"),
  RecorderEnvTwin(option: "--use-interpose", envVar: "CT_INTERPOSE",
                  shape: rosSwitch, value: "on"),
]

proc splitWritten(written: string): tuple[name: string, hasValue: bool,
                                          value: string] =
  ## An option as written on `ct record`'s line: `--<name>`, or
  ## `--<name>=<value>` (the value may itself hold `=`, or be empty).
  let eq = written.find('=')
  if eq < 0:
    (written, false, "")
  else:
    (written[0 ..< eq], true, written[eq + 1 .. ^1])

proc alternatives(values: openArray[string]): string =
  ## A valued row's values as a refusal names them: `'a' or 'b'`,
  ## `'a', 'b' or 'c'`.
  for i, value in values:
    if i > 0:
      result.add(if i == values.high: " or " else: ", ")
    result.add("'" & value & "'")

proc twinRow(option: string): int =
  ## The index of `option`'s row in `RecorderEnvTwins`; -1 when it has none.
  for i, twin in RecorderEnvTwins:
    if twin.option == option:
      return i
  -1

proc recorderForwarding*(options: openArray[string]): RecorderForwarding =
  ## The environment that carries `options` to ct-mcr, or a refusal naming
  ## each option it cannot carry.  Each option is written as on `ct record`'s
  ## line: a switch by its name ("--use-interpose"), a valued option with its
  ## value ("--mode=instrumented").
  for written in options:
    let (name, hasValue, value) = splitWritten(written)
    let row = twinRow(name)
    if row < 0:
      result.refusal.add("error: `ct record " & name & "` has no way to " &
        "reach the MCR recorder: it has no environment twin in " &
        "src/ct/trace/recorder_env.nim, and a flag would reach the recorded " &
        "program instead of the recorder.")
      continue
    let twin = RecorderEnvTwins[row]
    case twin.shape
    of rosSwitch:
      if hasValue:
        result.refusal.add("error: " & name & " takes no value, got '" &
          value & "'")
      else:
        result.env.add((twin.envVar, twin.value))
    of rosValued:
      if not hasValue:
        result.refusal.add("error: " & name & " needs a value: " &
          alternatives(twin.accepted))
      elif value notin twin.accepted:
        result.refusal.add("error: " & name & " must be " &
          alternatives(twin.accepted) & ", got '" & value & "'")
      else:
        result.env.add((twin.envVar, value))

proc mcrRecorderForwarding*(options: openArray[string]; viaDispatchTable: bool;
                            recorderLabel, nativeBackend: string):
                            RecorderForwarding =
  ## `recorderForwarding` of options only the MCR recorder takes (`--mode`),
  ## on the route the dispatcher selected.  `viaDispatchTable`: a dedicated
  ## recorder records the target, which `recorderLabel` names; otherwise the
  ## native backend `nativeBackend` (`mcr`, `rr`, `ttd`) records it.
  ##
  ## Only the native MCR route carries them, as it alone takes
  ## `--use-interpose`: the dispatch-table route refuses both, a `.nim`
  ## source included, which it records with ct-mcr after its own `nim c`
  ## (that program's binary, recorded natively, takes `--mode`).  On any
  ## other route each option is refused by name, after any refusal of its
  ## value, and nothing is forwarded: a recording made without the option the
  ## user asked for would look like the one they asked for.
  result = recorderForwarding(options)
  if not viaDispatchTable and nativeBackend == "mcr":
    return
  result.env.setLen(0)
  for written in options:
    let name = splitWritten(written).name
    if viaDispatchTable:
      result.refusal.add("error: " & name & " is only supported for native " &
        "MCR recordings; " & recorderLabel & " targets are recorded by a " &
        "dedicated recorder.")
    else:
      result.refusal.add("error: " & name & " requires the MCR backend; " &
        "current backend is '" & nativeBackend & "'.")
      result.refusal.add("  Pass --backend=mcr explicitly or unset " & name &
        ".")
