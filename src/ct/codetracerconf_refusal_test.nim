## codetracerconf_refusal_test.nim
##
## A refusal of ct's command line describes ONE fault in all of its fields.
##
## `CodetracerConf.load(..., quitOnFailure = false)` raises a
## `ConfigurationError` whose `msg` and `kind` are confutils' words for the
## refusal, and whose `option`, `value` and `detail` name the parameter, the
## rejected value and what the parameter accepts. ct parses with clispec,
## which checks a line in a different order from confutils, so `load`
## rewrites clispec's refusal into the one confutils printed
## (`ctConfutilsErrorOrder`): the first rejected value in argv order, or the
## first missing parameter in declaration order. The rewrite replaced the
## `msg` and the `kind` but left `option`, `value` and `detail` describing
## clispec's refusal, a different fault: `ct print --limit abc --bogus x` was
## refused with "Error while processing the limit=abc parameter: invalid
## integer: abc" and `option` "--bogus", and `ct trace extract-gfx` with
## "The required option 'output-dir' was not specified" and `option`
## "<traceExtractGfxPath>". A caller that reports or acts on the fields
## (a front-end highlighting the offending flag) pointed at the wrong one.
##
## Each case states every field. The lines where clispec and confutils agree
## are here too, so the rewrite cannot be fixed by breaking them.
##
## No mocks: the argument vectors go through ct's real parser, the same
## `load` call `ct` makes (`codetracer.nim`), with its own description.
##
## Lane: `ct-cli-units` (discovered by `src/ct/**/*_test.nim`).

import
  std / [ strutils, unittest ],
  confutils / defs,
  ./codetracerconf

type
  Refusal = object
    ## Every field of a `ConfigurationError` a test states.
    kind: ConfigurationErrorKind
    msg, option, value, detail: string

const
  NotBoolean = " is not a valid boolean value. Supported values are " &
    "on/off, yes/no, true/false or 1/0"
    ## The tail of confutils' message for a switch given a non-boolean value.

proc refusalOf(args: openArray[string]): Refusal =
  ## The refusal `ct <args>` raises, every field of it. A line that parses is
  ## a test failure: each case below is one ct must refuse.
  try:
    discard CodetracerConf.load(cmdLine = @args, printUsage = false,
                                quitOnFailure = false)
    checkpoint "`ct " & args.join(" ") & "` parsed; it must be refused"
    fail()
  except ConfigurationError as e:
    result = Refusal(kind: e.kind, msg: e.msg, option: e.option,
                     value: e.value, detail: e.detail)

proc invalidValue(name, option, value, detail: string): Refusal =
  ## A rejected value, as confutils words it: `name` is the parameter's long
  ## name, `option` the spelling the line used.
  Refusal(kind: cekInvalidValue,
          msg: "Error while processing the " & name & "=" & value &
               " parameter: " & detail,
          option: option, value: value, detail: detail)

proc missingRequired(name, option: string): Refusal =
  ## A required parameter no source supplied: `option` is its display name
  ## (`--name` for a flag, `<name>` for a positional), as clispec gives it.
  Refusal(kind: cekMissingRequired,
          msg: "The required option '" & name & "' was not specified",
          option: option)

template checkRefusal(args: openArray[string]; expected: Refusal) =
  let got = refusalOf(args)
  checkpoint "ct " & @args.join(" ")
  check got.kind == expected.kind
  check got.msg == expected.msg
  check got.option == expected.option
  check got.value == expected.value
  check got.detail == expected.detail

suite "a refusal's option, value and detail describe the fault its msg names":
  # --- clispec refuses a later word; confutils refused an earlier value ---

  test "a rejected value before an unknown flag":
    checkRefusal(["print", "--limit", "abc", "--bogus", "x"],
      invalidValue("limit", "--limit", "abc", "invalid integer: abc"))

  test "a rejected value before a valued flag left without its value":
    checkRefusal(["print", "--limit", "abc", "x", "--filter"],
      invalidValue("limit", "--limit", "abc", "invalid integer: abc"))

  test "a valued flag that took the next flag as its value":
    checkRefusal(["print", "--limit", "--new-tab", "5", "t.jsonl"],
      invalidValue("limit", "--limit", "--new-tab",
                   "invalid integer: --new-tab"))

  test "a rejected value spelled with the short flag":
    checkRefusal(["print", "-n", "abc", "--bogus", "x"],
      invalidValue("limit", "-n", "abc", "invalid integer: abc"))

  test "the first of two rejected switch values":
    checkRefusal(["install", "--json=maybe", "--bpf=nah"],
      invalidValue("json", "--json", "maybe", "'maybe'" & NotBoolean))

  # --- a missing parameter, and confutils refused something else first ---

  test "a rejected value and a missing positional":
    checkRefusal(["print", "--limit", "abc"],
      invalidValue("limit", "--limit", "abc", "invalid integer: abc"))

  test "a rejected switch value and a missing required flag":
    checkRefusal(["gfx-replay", "--http=maybe"],
      invalidValue("http", "--http", "maybe", "'maybe'" & NotBoolean))

  test "two missing parameters: the first declared is named":
    checkRefusal(["trace", "extract-gfx"],
      missingRequired("output-dir", "--output-dir"))
    checkRefusal(["trace", "export"],
      missingRequired("output", "--output"))

  # --- clispec and confutils agree: the fields were right and stay so ---

  test "a lone rejected value":
    checkRefusal(["print", "t.jsonl", "--limit", "abc"],
      invalidValue("limit", "--limit", "abc", "invalid integer: abc"))
    checkRefusal(["install", "--bpf=nah", "--json=maybe"],
      invalidValue("bpf", "--bpf", "nah", "'nah'" & NotBoolean))

  test "a lone unknown flag":
    checkRefusal(["print", "t.jsonl", "--bogus"],
      Refusal(kind: cekUnknownOption, msg: "Unrecognized option 'bogus'",
              option: "--bogus"))

  test "a lone missing positional":
    checkRefusal(["print"], missingRequired("printPath", "<printPath>"))

  test "a lone missing value":
    let got = refusalOf(["print", "t.jsonl", "--limit"])
    check got.kind == cekMissingValue
    check got.option == "--limit"
    check got.value == ""
