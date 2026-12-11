## codetracerconf_test.nim
##
## What `codetracerconf.nim` itself adds to ct's command line, around the
## clispec description that parses it, and what a user sees of each part:
##
## * ct's own value parsers: an integer option refuses a word that is not a
##   number, and `--omniscient-db` takes its four modes in any letter case,
##   each sent on as its lowercase, hyphenated wire spelling.
## * `toCodetracerConf`: a parsed line fills the field it names. `record-test`
##   keeps the test's line and column apart; `ct host` without `--port`
##   reports -1, the value that lets `CODETRACER_HOST_PORT` choose the port
##   (an explicit `--port 0` is auto-assign said out loud, and wins over it);
##   `--new-tab` and `--new-window` are separate switches.
## * The environment: an option the line leaves out is read from
##   `<this binary's path>_<NAME>`, as confutils read it, and the line wins.
## * `run`, `remote` and `electron`: the words after the command (after the
##   program, for `run`) are forwarded verbatim to what they start.
## * Refusals: of several faults on one line, the one confutils reported is
##   reported, in confutils' words and with the kind a caller branches on
##   (`codetracer.nim`'s `record ... --` probe reads `kind`): the first
##   rejected value on the line, then the first missing positional in
##   declaration order.
## * Shell completion: `ct __complete <shell> <words>` is answered on stdout
##   before anything else runs; any other line is left to the loader, with
##   nothing written.
## * Help: a page is rendered at the width asked, but never wider than
##   clispec's `CliMaxWidth`.
## * `customValidateConfig`: `replay`, `console` and `upload` open the trace
##   menu only when no trace is selected, and refuse a line that selects one
##   in two ways.
##
## Each of these is ct's code rather than clispec's, and a slip in any of them
## changes what `ct` does with a line that still parses: an argument meant for
## the traced program goes missing, `--omniscient-db=lazy` uploads as `off`,
## `CODETRACER_HOST_PORT` stops working, a script is told about the wrong
## fault, or `ct replay calc` opens the menu instead of the trace.
##
## No mocks: every line goes through `CodetracerConf.load`, the call `ct`
## makes, with `quitOnFailure = false` so that a refusal is an exception the
## test can read, and the exported procs are called as `ct` calls them.
##
## Two of the behaviours end the process (the answer to a completion request,
## which `ct` follows with `quit`, and `customValidateConfig`'s refusal), so
## they run in a child: this binary re-executes itself with `ChildFlag`,
## before any suite runs, and the test reads the child's output and exit code.
##
## Lane: `ct-cli-units` (discovered by `src/ct/**/*_test.nim`).

import
  std/[options, os, osproc, strutils, unittest],
  confutils/defs,
  confutils/clispec_config,
  ./codetracerconf,
  ./globals

from std/unicode import runeLen

const
  ChildFlag = "--codetracerconf-child"
    ## argv[1] of a child run: this binary re-executed by `runChild` to do one
    ## thing that ends the process (see `runChildMode`).
  NotAnswered = 3
    ## A `complete` child's exit code when `ctAnswerCompletionRequest`
    ## returned false.
  RefusedByLoader = 4
    ## A `validate` child's exit code when the loader refused its line, so
    ## that `customValidateConfig` never saw it (its own refusal exits 1).
  TestVersion = "0.0.0-codetracerconf-test"
    ## The version text help requests are made with.

# ---------------------------------------------------------------------------
# The child: one call that ends the process
# ---------------------------------------------------------------------------

proc runChildMode(mode: string; argv: seq[string]) =
  ## The child's whole run, `<this binary> ChildFlag <mode> <ct argv...>`:
  ##
  ## * `complete`: `ctAnswerCompletionRequest(argv)`, as `codetracer.nim`
  ##   calls it before any of its own dispatch; exits 0 when it answered and
  ##   `NotAnswered` when it did not.
  ## * `validate`: parses `argv` as `ct` does, then runs
  ##   `customValidateConfig`, which prints its refusal and exits 1 itself;
  ##   a line it accepts prints the interactive choice and exits 0.
  case mode
  of "complete":
    quit(if ctAnswerCompletionRequest(argv): QuitSuccess else: NotAnswered)
  of "validate":
    let conf =
      try:
        CodetracerConf.load(cmdLine = argv, printUsage = false,
          quitOnFailure = false)
      except ConfigurationError as e:
        echo "refused by the loader: ", e.msg
        quit(RefusedByLoader)
    customValidateConfig(conf)
    echo "accepted, interactive = ", globals.replayInteractive
    quit(QuitSuccess)
  else:
    echo "unknown child mode: ", mode
    quit(QuitFailure)

# Must come before any `suite`: the child does one thing and exits; it runs no
# tests.
if paramCount() >= 2 and paramStr(1) == ChildFlag:
  runChildMode(paramStr(2), commandLineParams()[2 .. ^1])

proc runChild(mode: string; argv: openArray[string]):
    tuple[output: string, exitCode: int] =
  ## Runs `runChildMode(mode, argv)` in a child of this binary and returns
  ## what it wrote (stderr merged into stdout) and its exit code.
  execCmdEx(quoteShellCommand(@[getAppFilename(), ChildFlag, mode] & @argv),
    options = {poStdErrToStdOut})

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

proc parseCt(args: openArray[string]): CodetracerConf =
  ## `ct <args>` parsed exactly as `ct` parses it, except that a refusal
  ## raises `ConfigurationError` instead of ending the test process.
  CodetracerConf.load(cmdLine = @args, printUsage = false,
    quitOnFailure = false)

proc refusalOf(args: openArray[string]): ref ConfigurationError =
  ## The error `ct <args>` is refused with, or nil when it parses.
  try:
    discard parseCt(args)
  except ConfigurationError as e:
    return e
  nil

proc refusal(args: openArray[string]):
    tuple[kind: ConfigurationErrorKind, msg: string] =
  ## The kind and the sentence `ct <args>` is refused with, as a caller of
  ## `load` reads them; `(cekOther, "<parsed>")` when the line parses, so a
  ## check against a real refusal fails with a readable value.
  let e = refusalOf(args)
  if e == nil:
    (ConfigurationErrorKind.cekOther, "<parsed>")
  else:
    (e.kind, e.msg)

proc ctEnvVar(name: string): string =
  ## The variable ct reads the parameter declared with `env = [name]` from:
  ## confutils' name for it, `<this binary's path>_<NAME>` upper-cased with
  ## `-` and spaces as `_`.
  (getAppFilename() & "_" & name).toUpperAscii.multiReplace(("-", "_"),
    (" ", "_"))

proc interactiveAfterValidation(args: openArray[string];
                                before: bool): bool =
  ## `globals.replayInteractive` once `customValidateConfig` has accepted
  ## `ct <args>`, starting from `before` (so that the result shows what the
  ## validation set, not what it left); the global is restored afterwards.
  ## Only for lines the validation accepts: its refusal ends the process.
  let saved = globals.replayInteractive
  try:
    globals.replayInteractive = before
    customValidateConfig(parseCt(args))
    result = globals.replayInteractive
  finally:
    globals.replayInteractive = saved

proc helpRequest(argv: openArray[string]): ref CliHelpRequest =
  ## The help request ct's description raises for `ct <argv>`, as ct's loader
  ## receives it, or nil when the line asks for no help.
  try:
    discard CtCli.load(@argv, CliSources(), ctCliOptions(TestVersion))
  except CliHelpRequest as e:
    return e
  except CatchableError:
    discard
  nil

proc widestLine(page: string): int =
  ## The widest line of an unstyled help page, in characters.
  for line in page.splitLines:
    result = max(result, line.runeLen)

proc answeredValues(answer: string): seq[string] =
  ## The values of a zsh completion answer: one per line, each line
  ## `<value>` or `<value><TAB><description>`.
  for line in answer.splitLines:
    if line.len > 0:
      result.add line.split('\t')[0]

# ---------------------------------------------------------------------------
# The suites
# ---------------------------------------------------------------------------

suite "ct's own value parsers":
  test "an integer option refuses a word that is not a number, saying why":
    let e = refusalOf(["print", "trace.jsonl", "--limit", "abc"])
    check e != nil
    if e != nil:
      check e.kind == ConfigurationErrorKind.cekInvalidValue
      check e.msg ==
        "Error while processing the limit=abc parameter: invalid integer: abc"
      check e.option == "--limit"
      check e.value == "abc"
      check e.detail == "invalid integer: abc"

  test "--omniscient-db sends the mode the user typed, in any letter case":
    for (typed, wire) in [("off", "off"), ("on", "on"), ("lazy", "lazy"),
                          ("pre-prepared", "pre-prepared"), ("LAZY", "lazy"),
                          ("Pre-Prepared", "pre-prepared"), ("O_N", "on")]:
      let conf = parseCt(["upload", "--omniscient-db=" & typed])
      checkpoint("--omniscient-db=" & typed)
      check omniscientDbModeToWireString(conf.uploadOmniscientDbMode) == wire
    check parseCt(["upload"]).uploadOmniscientDbMode == OmniscientDbMode.off

  test "--omniscient-db refuses a mode it does not know":
    let r = refusal(["upload", "--omniscient-db=eager"])
    check r.kind == ConfigurationErrorKind.cekInvalidValue
    check r.msg == "Error while processing the omniscient-db=eager " &
      "parameter: Invalid enum value: eager"

suite "omniscient-DB wire strings":
  test "each mode is sent as its lowercase, hyphenated wire spelling":
    check omniscientDbModeToWireString(OmniscientDbMode.off) == "off"
    check omniscientDbModeToWireString(OmniscientDbMode.on) == "on"
    check omniscientDbModeToWireString(OmniscientDbMode.lazy) == "lazy"
    check omniscientDbModeToWireString(OmniscientDbMode.`pre-prepared`) ==
      "pre-prepared"

suite "a parsed line fills the fields it names":
  test "record-test keeps the test's line and column apart":
    let conf = parseCt(["record-test", "adds two numbers",
                        "tests/test_calc.py", "12", "5"])
    check conf.cmd == StartupCommand.`record-test`
    check conf.recordTestTestName == "adds two numbers"
    check conf.recordTestPath == "tests/test_calc.py"
    check conf.recordTestLine == 12
    check conf.recordTestColumn == 5

  test "host without --port reports -1, so CODETRACER_HOST_PORT can choose":
    check parseCt(["host"]).hostPort == -1
    check parseCt(["host", "--port", "0"]).hostPort == 0
    check parseCt(["host", "--port", "5005"]).hostPort == 5005

  test "--new-tab and --new-window are separate switches":
    let tab = parseCt(["--new-tab", "replay"])
    check tab.newTab
    check not tab.newWindow
    let window = parseCt(["--new-window", "replay"])
    check window.newWindow
    check not window.newTab

suite "options from the environment":
  test "an option the line leaves out is read from <binary path>_<NAME>, " &
       "and the line wins":
    let key = ctEnvVar("LIMIT")
    let saved = if existsEnv(key): some(getEnv(key)) else: none(string)
    try:
      putEnv(key, "7")
      check parseCt(["print", "trace.jsonl"]).printLimit == some(7)
      check parseCt(["print", "trace.jsonl", "--limit", "3"]).printLimit ==
        some(3)
    finally:
      if saved.isSome: putEnv(key, saved.get) else: delEnv(key)
    check parseCt(["print", "trace.jsonl"]).printLimit.isNone

suite "run, remote and electron forward the rest of the line":
  test "run takes the program from its first word and forwards every later " &
       "word":
    let conf = parseCt(["run", "calc.py", "a", "b"])
    check conf.cmd == StartupCommand.run
    check conf.runTracePathOrId == "calc.py"
    check conf.runArgs == @["a", "b"]
    let flagged = parseCt(["run", "calc.py", "--verbose", "x"])
    check flagged.runTracePathOrId == "calc.py"
    check flagged.runArgs == @["--verbose", "x"]
    check parseCt(["run", "calc.py"]).runArgs.len == 0

  test "remote and electron forward every word after the command":
    check parseCt(["remote", "share", "abc"]).remoteArgs == @["share", "abc"]
    check parseCt(["electron", "--no-sandbox", "main.js"]).electronAppArgs ==
      @["--no-sandbox", "main.js"]

suite "a line with several faults is refused for the one confutils reported":
  test "of two rejected values, the first on the line is reported":
    let jsonFirst = refusal(["install", "--json=maybe", "--bpf=nah"])
    check jsonFirst.kind == ConfigurationErrorKind.cekInvalidValue
    check jsonFirst.msg == "Error while processing the json=maybe " &
      "parameter: 'maybe' is not a valid boolean value. Supported values " &
      "are on/off, yes/no, true/false or 1/0"
    let bpfFirst = refusal(["install", "--bpf=nah", "--json=maybe"])
    check bpfFirst.kind == ConfigurationErrorKind.cekInvalidValue
    check bpfFirst.msg == "Error while processing the bpf=nah " &
      "parameter: 'nah' is not a valid boolean value. Supported values " &
      "are on/off, yes/no, true/false or 1/0"

  test "a rejected value before an unknown option is reported instead of it":
    let r = refusal(["print", "--limit", "abc", "--bogus", "trace.jsonl"])
    check r.kind == ConfigurationErrorKind.cekInvalidValue
    check r.msg ==
      "Error while processing the limit=abc parameter: invalid integer: abc"

  test "of several missing positionals, the first declared is named":
    let noWords = refusal(["record-test"])
    check noWords.kind == ConfigurationErrorKind.cekMissingRequired
    check noWords.msg ==
      "The required option 'recordTestTestName' was not specified"
    let oneWord = refusal(["record-test", "adds two numbers"])
    check oneWord.kind == ConfigurationErrorKind.cekMissingRequired
    check oneWord.msg ==
      "The required option 'recordTestPath' was not specified"

  test "a rejected value is reported before a missing positional, as an " &
       "invalid value":
    let r = refusal(["print", "--limit", "abc"])
    check r.kind == ConfigurationErrorKind.cekInvalidValue
    check r.msg ==
      "Error while processing the limit=abc parameter: invalid integer: abc"

  test "an unknown option, a value-less option and an extra word are " &
       "refused in confutils' words":
    let unknown = refusalOf(["print", "trace.jsonl", "--bogus"])
    check unknown != nil
    if unknown != nil:
      check unknown.kind == ConfigurationErrorKind.cekUnknownOption
      check unknown.msg == "Unrecognized option 'bogus'"
      check unknown.option == "--bogus"
    let valueless = refusal(["print", "trace.jsonl", "--filter"])
    check valueless.kind == ConfigurationErrorKind.cekMissingValue
    check valueless.msg == "The option '--filter' requires a value"
    let extra = refusal(["replay", "calc", "other"])
    check extra.kind == ConfigurationErrorKind.cekUnexpectedArgument
    check extra.msg ==
      "The subcommand 'replay' does not accept additional arguments"

suite "shell completion requests":
  test "a line that is not a completion request is left to the loader":
    # False, so that `codetracer.nim` goes on to parse the line ...
    check not ctAnswerCompletionRequest(["print", "trace.jsonl"])
    check not ctAnswerCompletionRequest(["--help"])
    check not ctAnswerCompletionRequest(newSeq[string]())
    # ... and silent: nothing reaches stdout.
    let (output, exitCode) = runChild("complete", ["print", "trace.jsonl"])
    check exitCode == NotAnswered
    check output == ""

  test "a __complete request is answered on stdout and returns true":
    let (output, exitCode) = runChild("complete", ["__complete", "zsh", "pri"])
    checkpoint("answer: " & output)
    check exitCode == QuitSuccess
    let values = answeredValues(output)
    check "print" in values
    for value in values:
      check value.startsWith("pri")

suite "help screens":
  test "a help page is as wide as asked, but never wider than CliMaxWidth":
    let req = helpRequest(["record", "--help"])
    check req != nil
    if req != nil:
      let options = ctCliOptions(TestVersion)
      let capped = ctHelpScreen(req, options, CliMaxWidth)
      check widestLine(capped) <= CliMaxWidth
      # A terminal wider than the cap gets the capped page ...
      check ctHelpScreen(req, options, CliMaxWidth + 60) == capped
      # ... and a narrower one a page that fits it.
      let narrow = ctHelpScreen(req, options, 60)
      check narrow != capped
      check widestLine(narrow) <= 60
      # No width known: the default width.
      check ctHelpScreen(req, options, 0) ==
        ctHelpScreen(req, options, CliDefaultWidth)

suite "customValidateConfig: when the trace menu opens":
  test "replay, console and upload with no trace selected open the menu":
    check interactiveAfterValidation(["replay"], before = false)
    check interactiveAfterValidation(["console"], before = false)
    check interactiveAfterValidation(["upload"], before = false)
    check interactiveAfterValidation(["replay", "-i"], before = false)

  test "a pattern, an --id or a --trace-folder selects the trace without " &
       "the menu":
    check not interactiveAfterValidation(["replay", "calc"], before = true)
    check not interactiveAfterValidation(["replay", "--id=0190a1b2"],
                                         before = true)
    check not interactiveAfterValidation(["replay", "-t", "/tmp/trace"],
                                         before = true)
    check not interactiveAfterValidation(["console", "--id=0190a1b2"],
                                         before = true)
    check not interactiveAfterValidation(["upload", "-t", "/tmp/trace"],
                                         before = true)

  test "a trace selected in two ways is refused, and the run ends with 1":
    for line in [@["replay", "--id=0190a1b2", "calc"],
                 @["console", "-t", "/tmp/trace", "calc"],
                 @["upload", "-i", "calc"]]:
      let (output, exitCode) = runChild("validate", line)
      checkpoint("ct " & line.join(" ") & ": " & output)
      check exitCode == QuitFailure
      check ("configuration error: expected no more than one arg to " &
        "command to be passed") in output
      check "Try `ct --help` for more information" in output
    # The same child accepts a line with one selector.
    let (output, exitCode) = runChild("validate", ["replay", "calc"])
    check exitCode == QuitSuccess
    check output.strip == "accepted, interactive = false"
