## `ct completion <shell>` prints clispec's completion script for the shell,
## and `ct __complete <shell> <words...>`, the request that script makes on
## every Tab, is answered by clispec's completion engine over `ct`'s
## command-line description, before any of `ct`'s own dispatch runs.
##
## Everything runs the BUILT `ct` (no in-process stand-in for the binary):
##
##   * `ct completion bash|zsh|fish|powershell|pwsh` prints exactly what
##     `cliCompletionScript(<shell>, "ct")` (nim-cli-spec's
##     `clispec/completion_scripts`) renders in this process, exits 0 and
##     writes nothing on stderr; `pwsh` prints PowerShell's script; every
##     script calls `ct __complete`; zsh's starts with `#compdef ct`.  A shell
##     clispec does not know, or no shell at all, is a usage error: exit
##     non-zero, nothing on stdout, and (for an unknown one) every accepted
##     name on stderr.  `ct --help` lists the command.
##   * `ct __complete` in each shell's argument form (see the protocol table
##     in `clispec/completion`): subcommands (`rec` offers `record` and
##     `record-test`), flags, an enum's values, the closed value set of
##     `completion`'s own positional (equal to `CtCompletionShells`, in
##     order), and the path completers the description names (`ct record`'s
##     program narrowed to the extensions a recorder exists for, `ct
##     review`'s dataset to `.json`, directories always kept, plain files for
##     `ct edit`).  Lines the hand-written dispatch would act on (`--ui=bogus`,
##     which the `--ui` prologue refuses with exit 2; `review collect`; a
##     `record ... --` line; `shell-session`; `agent`) are answered with exit
##     0 and nothing on stderr, and no file appears in the scratch `HOME` or
##     `CODETRACER_HOME`.
##   * `--ui` is declared on the four commands that present a session
##     (`UiSelectingCommands`) and `--headless` on `replay` alone, so they
##     are offered there and nowhere else, `--ui`'s values being
##     `AcceptedUiValues` in order; the `--ui` prologue still takes them out
##     of a line to run.
##   * While the first word is completed, the commands other installed
##     components run are offered too, read from their capabilities files
##     under `CODETRACER_COMPONENTS_ROOT` (the launcher sends a line whose
##     command word is one of them to that component); a component's
##     command wins a clash with one of ct's own (offered once, with the
##     component's description), and nothing is added past the first word.
##   * The completion `ct` had before clispec's is gone: `ct-complete` and
##     `ct-completions` are not commands (a usage error, nothing on stdout),
##     and `COMP_LINE` / `COMP_POINT` (confutils' `complete -C` protocol) are
##     not read: `ct --version` with them set prints the version, where the
##     old answer printed candidates instead.  The help delegate advertises
##     `completion` in `ct ct-describe-commands` and `ct ct-help`, because
##     the launcher passes `ct completion` to it unchanged.
##   * Real shells, as a user installs the script: bash (with
##     bash-completion's loader and the script in the per-user completions
##     directory when a loader is found, and always with `source <(ct
##     completion bash)`), zsh (`_ct` on `$fpath`, then `compinit`) and fish
##     (`ct.fish` in the user's completions directory), each started without
##     the user's startup files, with `HOME` (and the XDG directories) in a
##     fresh `mktemp` directory and the built `ct` first on `PATH`.  The test
##     types `ct compl<Tab>`, `ct reco<Tab>` and the like on a
##     pseudo-terminal and reads back the completed line; a file the
##     description's completer filters out is not completed, because none of
##     these shells falls back to file completion when the program offers
##     nothing.  A control shell with nothing installed does not complete.
##   * A `record` line past its program is handed to the recorder `ct record`
##     would run for it, and its candidates are added to ct's own (the ct CLI
##     spec, "`record` hands the rest of its line to the recorder"):
##     `ct record prog.c --<Tab>` offers the native recorder's flags, in every
##     shell's argument form and in real bash, zsh and fish; the recorder gets
##     the request unchanged with `CODETRACER_COMPLETION_DELEGATED=1`; nothing
##     is handed on with no program yet, after `--`, for the value of one of
##     `record`'s flags (in the next word or the same one), for an unknown
##     extension, a `.py` program or `--backend rr`; a quoted program, one
##     under `~` and a project directory are found; a `ct-mcr` reachable
##     only through a relative `PATH` entry is never run; and a missing
##     recorder, one that fails as `ct-mcr`
##     does today, one that hangs (killed, the answer back within the
##     second) and one that writes more than 1 MiB all leave ct's own answer,
##     exit 0.
##
## THE STAND-IN RECORDER, AND WHY IT IS ONE.  The native recorder, `ct-mcr`
## (codetracer-native-recorder), does not answer `__complete` yet: its command
## dispatch is hand-written and turns clispec's completion entry off, and it
## moves onto clispec as a whole in a later milestone.  So the recorder ct
## hands the request to is this test binary itself, started again with
## `CTM8D_STANDIN_RECORDER` set: a real clispec program
## (`CsM8dStandinRecorder`, below, a few of `ct-mcr record`'s options) whose
## generated `load` answers the request, found the way `ct record` finds
## `ct-mcr` (`CODETRACER_CT_MCR_CMD`).  It stands in for the recorder only;
## `ct` is the built binary, unchanged, and every process is real.  Its other
## modes reproduce what a recorder can do wrong: `fail` answers as `ct-mcr`
## does today (`unknown command: __complete` on stdout, exit 1,
## `codetracer-native-recorder/ct_cli/src/ct_cli.nim`'s `main`), `hang`
## sleeps for 30 seconds and `flood` writes 2 MiB.
##
## A missing shell (zsh, fish, or a bash with programmable completion) or a
## missing bash-completion loader FAILS its case: a case that did not run is
## not a pass.  `CT_E2E_OPTIONAL_SHELLS` (comma-separated: bash, zsh, fish,
## bash-completion) names the ones a run may do without, and each of those
## is then a loud SKIP.  CI's shells (`nix/shells/ci-base.nix`) carry all
## four.  The bash-completion loader is `$CT_TEST_BASH_COMPLETION`, else
## `bash-completion/bash_completion` under the first `$XDG_DATA_DIRS` entry
## that has it (a Nix shell lists its packages' `share/` there), else the
## first of the usual system paths.
##
## The binary is `$CODETRACER_E2E_CT_PATH`, else `$CODETRACER_BUILD_DIR/bin/ct`,
## else `src/build-debug-repro/bin/ct` (the order the other CLI suites use).
## The test kills only the processes it started, by pid.  Nothing is mocked.
##
## Lane: `cli-record` (`ci/lib/test-lane-files.sh` globs `src/tests/cli`).

when not (defined(linux) or defined(macosx)):
  {.error: "cs_m8d_ct_completion_test: needs POSIX shells and a pseudo-terminal".}

import std/[algorithm, base64, options, os, osproc, posix, sequtils, streams,
            strtabs, strutils, tempfiles,
            times, unittest]
import confutils/clispec_config
import ../../ct/cli/ct_completion
import ../../ct/ui_selection
import ./shell_pty

# ---------------------------------------------------------------------------
# The stand-in recorder (see the header): this binary, run again with
# `CTM8D_STANDIN_RECORDER` set, before any suite.
# ---------------------------------------------------------------------------

cliProgram(CsM8dStandinRecorder, "ct-mcr"):
  flagMatching ignoreStyle
  subcmd "record":
    flag standinOutput is Option[string], perSource = [cli = "output"],
      short = 'o', help = "Output trace file"
    flag standinAttach is Option[string], perSource = [cli = "attach"],
      values = ["instruction0", "premain", "cooperative", "late"],
      help = "Attach mode"
    flag standinCheckpointInterval is Option[string],
      perSource = [cli = "checkpoint-interval"],
      help = "Checkpoint interval in milliseconds"
    boolFlag standinSplit is bool, perSource = [cli = "split"],
      help = "Slice the trace as it is recorded"
    pos standinProgram is seq[string], required = false,
      help = "Program to record"

if existsEnv("CTM8D_STANDIN_RECORDER"):
  let argv = commandLineParams()
  let log = getEnv("CTM8D_STANDIN_LOG")
  if log.len > 0:
    # What the recorder was given: its pid, the delegation marker, its words.
    writeFile(log, $getCurrentProcessId() & "\n" &
      getEnv("CODETRACER_COMPLETION_DELEGATED", "<unset>") & "\n" &
      argv.join("\n"))
  case getEnv("CTM8D_STANDIN_RECORDER")
  of "fail":
    echo "unknown command: " & (if argv.len > 0: argv[0] else: "")
    echo "Run 'ct-mcr --help' for usage."
    quit(1)
  of "hang":
    sleep(30_000)
  of "flood":
    let line = repeat('x', 1023) & "\n"
    for i in 0 ..< 2048:
      stdout.write line
    quit(0)
  else:
    discard
  try:
    discard CsM8dStandinRecorder.load(argv)
  except CliCompletionRequest as e:
    stdout.write e.text
    quit(0)
  except CatchableError:
    quit(1)
  quit(2)

const
  ThisDir = currentSourcePath.parentDir
  RepoRoot = ThisDir.parentDir.parentDir.parentDir
  DeadlineSeconds = 60
  BashWordBreaks = " \t\n\"'><=;|&(:"
    ## bash's default `COMP_WORDBREAKS`, which the bash script passes first.

type Run = tuple[output, errors: string, code: int]

proc ctBinary(): string =
  result = getEnv("CODETRACER_E2E_CT_PATH", "")
  if result.len == 0:
    result = getEnv("CODETRACER_BUILD_DIR", RepoRoot / "src" / "build-debug-repro") /
      "bin" / "ct"
  result = absolutePath(result)

proc newScratch(name: string): string =
  ## A fresh directory with `home`, `cthome`, `tmp` and `work` in it.
  result = createTempDir("cs_m8d_" & name & "_", "")
  for d in ["home", "cthome", "tmp", "work"]:
    createDir(result / d)

proc filesUnder(dir: string): seq[string] =
  for p in walkDirRec(dir, yieldFilter = {pcFile, pcDir, pcLinkToFile,
      pcLinkToDir}):
    result.add p

proc runCt(scratch: string; args: openArray[string]; cwd = "";
           extraEnv: openArray[(string, string)] = []): Run =
  ## Runs the built `ct args` under `timeout`, in `cwd` (the scratch `work`
  ## directory by default), with a scratch `HOME`, `TMPDIR` and
  ## `CODETRACER_HOME`, and stdout and stderr read separately.
  var env = newStringTable(modeCaseSensitive)
  env["PATH"] = getEnv("PATH")
  env["HOME"] = scratch / "home"
  env["TMPDIR"] = scratch / "tmp"
  env["CODETRACER_HOME"] = scratch / "cthome"
  for v in ["CODETRACER_LD_LIBRARY_PATH", "LD_LIBRARY_PATH", "LOCALE_ARCHIVE"]:
    if existsEnv(v): env[v] = getEnv(v)
  for (k, v) in extraEnv:
    env[k] = v
  # Not followed: on a coreutils multi-call install `timeout` is a link to
  # `coreutils`, which acts as `timeout` only when called by that name.
  let timeoutExe = findExe("timeout", followSymlinks = false)
  doAssert timeoutExe.len > 0, "no `timeout` on PATH"
  let errFile = scratch / "tmp" / "stderr.txt"
  # stderr goes to a file so that neither pipe can fill while the other is
  # read.
  let p = startProcess("/bin/sh", workingDir = (if cwd.len > 0: cwd
                       else: scratch / "work"),
    args = @["-c", "exec \"$@\" 2>" & quoteShell(errFile), "sh", timeoutExe,
             "-k", "5", $DeadlineSeconds, ctBinary()] & @args,
    env = env, options = {})
  p.inputStream.close()
  let o = p.outputStream.readAll()
  let code = p.waitForExit()
  p.close()
  result = (o, readFile(errFile), code)

proc values(answer: string): seq[string] =
  ## The values of a zsh or fish answer (`value` or `value<TAB>description`
  ## lines).
  for line in answer.splitLines:
    if line.len > 0:
      result.add line.split('\t')[0]

proc shellOf(name: string): CliShell =
  doAssert cliParseShell(name, result), name

# ---------------------------------------------------------------------------
# `ct completion <shell>`
# ---------------------------------------------------------------------------

suite "ct completion <shell> prints clispec's script":
  test "every accepted shell prints cliCompletionScript(<shell>, \"ct\")":
    check CtCompletionShells == ["bash", "zsh", "fish", "powershell", "pwsh"]
    let s = newScratch("scripts")
    for name in CtCompletionShells:
      let r = runCt(s, ["completion", name])
      checkpoint name & ": exit " & $r.code & ", stderr: " & r.errors
      check r.code == 0
      check r.errors == ""
      check r.output == cliCompletionScript(shellOf(name), "ct")
      check "__complete" in r.output
    check runCt(s, ["completion", "pwsh"]).output ==
      runCt(s, ["completion", "powershell"]).output
    check runCt(s, ["completion", "zsh"]).output.startsWith("#compdef ct")

  test "an unknown or missing shell is a usage error":
    let s = newScratch("badshell")
    let bad = runCt(s, ["completion", "tcsh"])
    checkpoint bad.errors
    check bad.code != 0
    check bad.output == ""
    check "tcsh" in bad.errors
    for name in CtCompletionShells:
      check name in bad.errors
    let missing = runCt(s, ["completion"])
    checkpoint missing.errors
    check missing.code != 0
    check missing.output == ""
    check missing.errors.len > 0

  test "ct --help lists the command":
    let s = newScratch("help")
    let r = runCt(s, ["--help"])
    check r.code == 0
    var listed = false
    for line in r.output.splitLines:
      if line.strip.startsWith("completion ") and "completion script" in line:
        listed = true
    check listed

suite "the completion ct had before clispec's is retired":
  test "ct-complete and ct-completions are not commands":
    let s = newScratch("retired")
    for args in [@["ct-complete"], @["ct-complete", "record", ""],
                 @["ct-completions", "bash"]]:
      let r = runCt(s, args)
      checkpoint $args & ": exit " & $r.code & ", stdout: " & r.output &
        ", stderr: " & r.errors
      check r.code == 1
      check r.output == ""
      check "no such subcommand" in r.errors

  test "COMP_LINE and COMP_POINT are not read":
    let s = newScratch("compline")
    let version = runCt(s, ["--version"])
    check version.code == 0
    check version.output.len > 0
    let r = runCt(s, ["--version"],
                  extraEnv = [("COMP_LINE", "ct li"), ("COMP_POINT", "5")])
    checkpoint "exit " & $r.code & ", stdout: " & r.output & ", stderr: " &
      r.errors
    check r.code == 0
    check r.errors == ""
    check r.output == version.output
    check "list" notin r.output.splitLines

  test "the help delegate advertises completion":
    let s = newScratch("describe")
    let d = runCt(s, ["ct-describe-commands"])
    check d.code == 0
    check "command completion\n" in d.output
    check "command ct-complete" notin d.output
    check "command ct-completions" notin d.output
    let h = runCt(s, ["ct-help"])
    check h.code == 0
    var listed = false
    for line in h.output.splitLines:
      if line.strip.startsWith("completion "): listed = true
    checkpoint h.output
    check listed

# ---------------------------------------------------------------------------
# `ct __complete <shell> <words...>`
# ---------------------------------------------------------------------------

suite "ct __complete is clispec's engine over ct's description":
  test "subcommands, in each shell's argument form":
    let s = newScratch("subcommands")
    for shell in ["zsh", "fish"]:
      let r = runCt(s, ["__complete", shell, "rec"])
      checkpoint shell & ": " & r.output
      check r.code == 0
      check r.errors == ""
      check values(r.output) == @["record", "record-test"]
    let b = runCt(s, ["__complete", "bash", BashWordBreaks, "ct rec"])
    checkpoint "bash: " & b.output
    check b.code == 0
    check b.output.splitLines.filterIt(it.len > 0) == @["record", "record-test"]
    # PowerShell passes each word as `:` and base64 of its UTF-8 bytes, and
    # reads `completion text<TAB>list text<TAB>tooltip` lines.
    let p = runCt(s, ["__complete", "powershell", ":" & encode("rec")])
    checkpoint "powershell: " & p.output
    check p.code == 0
    check values(p.output) == @["record", "record-test"]
    # The new command itself, and its closed value set in declaration order.
    check "completion" in values(runCt(s, ["__complete", "zsh", "compl"]).output)
    check values(runCt(s, ["__complete", "zsh", "completion", ""]).output) ==
      @CtCompletionShells

  test "flags and an enum's values":
    let s = newScratch("flags")
    check "--output-folder" in
      values(runCt(s, ["__complete", "zsh", "record", "--output-f"]).output)
    check "--trace-folder" in
      values(runCt(s, ["__complete", "zsh", "replay", "--trace-f"]).output)
    check values(runCt(s, ["__complete", "zsh", "upload",
        "--omniscient-db="]).output) == @["--omniscient-db=off",
        "--omniscient-db=on", "--omniscient-db=lazy",
        "--omniscient-db=pre-prepared"]
    # bash breaks the word at `=`, and gets back the part after it.
    let b = runCt(s, ["__complete", "bash", BashWordBreaks,
                      "ct upload --omniscient-db=pre"])
    check b.output.splitLines.filterIt(it.len > 0) == @["pre-prepared"]

  test "the path completers the description names":
    let s = newScratch("paths")
    let w = s / "work"
    createDir(w / "sub")
    for f in ["prog.py", "notes.txt", "data.json"]:
      writeFile(w / f, "")
    # `record`'s program: a file a recorder exists for, and directories.
    check values(runCt(s, ["__complete", "zsh", "record", ""]).output) ==
      @["prog.py", "sub/"]
    check values(runCt(s, ["__complete", "zsh", "run", ""]).output) ==
      @["prog.py", "sub/"]
    # `record-test`'s test source (its second positional).
    check values(runCt(s, ["__complete", "zsh", "record-test", "t",
        ""]).output) == @["prog.py", "sub/"]
    # `review`'s dataset: a `.json` file or a directory.
    check values(runCt(s, ["__complete", "zsh", "review", ""]).output) ==
      @["data.json", "sub/"]
    # `edit`'s path: any file.
    check values(runCt(s, ["__complete", "zsh", "edit", ""]).output) ==
      @["data.json", "notes.txt", "prog.py", "sub/"]
    # `record --output-folder`: directories only.
    check values(runCt(s, ["__complete", "zsh", "record", "--output-folder",
        ""]).output) == @["sub/"]
    # Into a directory, keeping what was typed.
    writeFile(w / "sub" / "inner.rb", "")
    check values(runCt(s, ["__complete", "zsh", "record", "sub/"]).output) ==
      @["sub/inner.rb"]

  test "nothing of ct's own dispatch runs for a completion request":
    let s = newScratch("intercept")
    let before = filesUnder(s / "home") & filesUnder(s / "cthome")
    for words in [@["replay", "--ui=bogus", ""], @["run", "--ui=bogus", "x"],
        @["review", "collect", "--"], @["record", "prog.py", "--", "-x"],
        @["record", "--lang", "--", "p"], @["shell-session", ""],
        @["agent", ""], @["test", ""], @["--deepreview", ""]]:
      let r = runCt(s, @["__complete", "zsh"] & words)
      checkpoint $words & ": exit " & $r.code & ", stderr: " & r.errors &
        ", stdout: " & r.output
      check r.code == 0
      check r.errors == ""
    # The `--ui` prologue reads `--ui` up to the first positional after the
    # command word, which in a well-formed request is the shell's name, so
    # the lines above cannot reach it.  A request with no shell name can:
    # `ct __complete --ui=bogus` is still a completion request (clispec's
    # empty answer, exit 0), and the prologue, had it run first, would have
    # refused it with exit 2, as it refuses the same flag on a real command.
    for words in [@["--ui=bogus"], @["--ui", "bogus", "replay"]]:
      let r = runCt(s, @["__complete"] & words)
      checkpoint "__complete " & $words & ": exit " & $r.code & ", stderr: " &
        r.errors
      check r.code == 0
      check r.output == ""
      check r.errors == ""
    let control = runCt(s, ["replay", "--ui=bogus"])
    check control.code == 2
    check filesUnder(s / "home") & filesUnder(s / "cthome") == before
    # An unknown shell gets clispec's empty answer, still exit 0.
    let unknown = runCt(s, ["__complete", "tcsh", "rec"])
    check unknown.code == 0
    check unknown.output == ""

suite "--ui and --headless are completed where they are accepted":
  test "the four commands that present a session offer --ui, replay --headless":
    let s = newScratch("ui")
    for command in UiSelectingCommands:
      let flags = values(runCt(s, ["__complete", "zsh", command, "--"]).output)
      checkpoint command & ": " & $flags
      check "--ui" in flags
      # `--headless` only where the prologue carries it to the terminal
      # front-end: it refuses it on `edit` and `review` whatever the
      # front-end, and `run` does not pass it to the replay it spawns.
      check ("--headless" in flags) == (command == "replay")
      # The closed value set is the prologue's own, in its order.
      check values(runCt(s, ["__complete", "zsh", command, "--ui",
          ""]).output) == @AcceptedUiValues
      check values(runCt(s, ["__complete", "zsh", command,
          "--ui=t"]).output) == @["--ui=tui"]
    let b = runCt(s, ["__complete", "bash", BashWordBreaks,
                      "ct replay --headl"])
    check b.output.splitLines.filterIt(it.len > 0) == @["--headless"]

  test "commands that refuse them do not offer them":
    let s = newScratch("noui")
    for command in ["record", "list", "host", "upload"]:
      let flags = values(runCt(s, ["__complete", "zsh", command, "--"]).output)
      checkpoint command & ": " & $flags
      check "--ui" notin flags
      check "--headless" notin flags
    let root = values(runCt(s, ["__complete", "zsh", "--"]).output)
    check "--ui" notin root
    check "--headless" notin root

  test "the prologue still takes them out before the parse":
    # Help lists them now, and a line that carries them still reaches the
    # prologue's decision rather than the parser: `--headless` with the
    # desktop front-end is the prologue's usage error (exit 2), not an
    # accepted parse.
    let s = newScratch("prologue")
    let r = runCt(s, ["replay", "--ui=electron", "--headless", "x"])
    checkpoint r.errors
    check r.code == 2
    check "contradict" in r.errors

suite "the first word offers the commands of other installed components":
  proc component(root, name, caps: string) =
    createDir(root / (name & "@1.0.0") / "bin")
    writeFile(root / (name & "@1.0.0") / "capabilities", caps)
    writeFile(root / (name & "@1.0.0") / "bin" / "mock", "")

  test "read from their capabilities files, in each shell's form":
    let s = newScratch("others")
    let root = s / "components"
    component(root, "codetracer-backend",
      "bin mock\ndescription A backend with a shell\nshell\nrecord .c\n")
    component(root, "codetracer-desktop",
      "bin mock\nhelp-delegate\nreplay\nfrobnicate-desktop\n")
    let env = [("CODETRACER_COMPONENTS_ROOT", root)]
    let z = runCt(s, ["__complete", "zsh", "sh"], extraEnv = env)
    checkpoint z.output
    check z.code == 0
    check z.errors == ""
    check z.output == "shell\tA backend with a shell\n"
    check "shell" in values(runCt(s, ["__complete", "fish", ""],
                                  extraEnv = env).output)
    let b = runCt(s, ["__complete", "bash", BashWordBreaks, "ct sh"],
                  extraEnv = env)
    check b.output == "shell\n"
    let p = runCt(s, ["__complete", "powershell", ":" & encode("sh")],
                  extraEnv = env)
    check values(p.output) == @["shell"]
    # A command ct has itself is offered as the component's, with the
    # component's description (A27, changed on 2026-12-05); one the help
    # delegate's capabilities name but its description lacks is not offered
    # (the delegate is the running binary, whose description is the truth).
    let rec = runCt(s, ["__complete", "zsh", "rec"], extraEnv = env)
    checkpoint rec.output
    check values(rec.output).sorted == @["record", "record-test"]
    check "record\tA backend with a shell" in rec.output.splitLines
    check values(rec.output).count("record") == 1
    # Without the component, `record` keeps ct's own description (control).
    let own = runCt(s, ["__complete", "zsh", "rec"])
    check "record\tA backend with a shell" notin own.output.splitLines
    check values(own.output) == @["record", "record-test"]
    check "frobnicate-desktop" notin
      values(runCt(s, ["__complete", "zsh", "fr"], extraEnv = env).output)
    # Past the first word nothing is added: the launcher sends a line whose
    # command word is `shell` to the backend.
    check runCt(s, ["__complete", "zsh", "shell", ""],
                extraEnv = env).output == ""
    # With no component installed the answer is ct's alone (control).
    check values(runCt(s, ["__complete", "zsh", "sh"]).output) ==
      newSeq[string]()

# ---------------------------------------------------------------------------
# Real shells on a pseudo-terminal (driven by `shell_pty.nim`).
# ---------------------------------------------------------------------------

type World = object
  dir, home, bin, path: string
  extra: seq[(string, string)]
    ## More environment for the shells (and so for the `ct` they run).

proc newWorld(name: string): World =
  ## A scratch HOME (with the XDG directories under it), a `bin` holding a
  ## link to the built `ct` and links to the shells only, and a `work`
  ## directory holding `prog.py` and `notes.txt`.
  result.dir = newScratch(name)
  result.home = result.dir / "home"
  result.bin = result.dir / "bin"
  createDir(result.bin)
  createSymlink(ctBinary(), result.bin / "ct")
  let shells = result.dir / "shells"
  createDir(shells)
  for name in ["bash", "zsh", "fish"]:
    let exe = findShell(name)
    if exe.len > 0:
      createSymlink(exe, shells / name)
  result.path = result.bin & ":" & shells
  writeFile(result.dir / "work" / "prog.py", "")
  writeFile(result.dir / "work" / "notes.txt", "")

proc shellEnv(w: World): seq[(string, string)] =
  writeFile(w.dir / "inputrc", "set bell-style none\n")
  result = @[("HOME", w.home), ("PATH", w.path), ("CTM8D_PATH", w.path),
    ("XDG_DATA_HOME", w.home / ".local/share"),
    ("XDG_CONFIG_HOME", w.home / ".config"),
    ("XDG_DATA_DIRS", w.dir / "share"),
    ("TMPDIR", w.dir / "tmp"), ("CODETRACER_HOME", w.dir / "cthome"),
    ("TERM", "xterm-256color"), ("INPUTRC", w.dir / "inputrc"),
    ("PS1", "CTM8D> "), ("HISTFILE", w.dir / "history"),
    ("LANG", getEnv("LANG", "C.UTF-8"))]
  for v in ["CODETRACER_LD_LIBRARY_PATH", "LD_LIBRARY_PATH", "LOCALE_ARCHIVE"]:
    if existsEnv(v): result.add (v, getEnv(v))
  result.add w.extra

proc startShell(w: World; shell: string): ShellSession =
  let args =
    case shell
    of "bash": @["--norc", "--noprofile", "-i"]
    of "zsh": @["-f", "-i"]
    else: @["--no-config", "-i"]
  result = spawnShell(w.dir / "shells" / shell, args, w.shellEnv, w.dir / "work")
  result.settle(1500, 20_000)

proc resetPath(shell: string): string =
  ## Startup files the options do not skip may assign PATH (NixOS's
  ## /etc/zshenv does): set it again, to the built ct and the shells only.
  if shell == "fish": "set -gx PATH (string split : $CTM8D_PATH)"
  else: "export PATH=\"$CTM8D_PATH\""

proc installScript(w: World; shell, dest: string) =
  ## Saves what the built `ct completion <shell>` prints at `dest`.
  let r = runCt(w.dir, ["completion", shell])
  doAssert r.code == 0, r.errors
  createDir(dest.parentDir)
  writeFile(dest, r.output)

const ShellCases = [
  # (typed, completed line)
  ("ct compl", "ct completion"),
  ("ct completion po", "ct completion powershell"),
  ("ct record --output-f", "ct record --output-folder"),
  ("ct replay --headl", "ct replay --headless"),
  # `record`'s completer offers the recordable file...
  ("ct record pr", "ct record prog.py"),
  # ...and not the text file, and the shell does not fall back to its own
  # file completion.
  ("ct record no", "ct record no")]

template checkCases(s: var ShellSession; shell: string) =
  for (typed, expected) in ShellCases:
    let got = s.completedLine(typed)
    checkpoint shell & ": " & typed & "<Tab> -> " & got
    check got == expected

template withShell(w: World; shell: string; body: untyped) =
  if (w.dir / "shells" / shell).fileExists or
      (w.dir / "shells" / shell).symlinkExists:
    var s {.inject.} = w.startShell(shell)
    try:
      body
    finally:
      checkpoint s.output.replace("\e", "<ESC>")
      s.stop()
  elif optional(shell):
    echo "SKIP-LOUD: " & shell & " is not on PATH and CT_E2E_OPTIONAL_SHELLS " &
      "names it; its real-shell case did not run"
    skip()
  else:
    checkpoint shell & " is not on PATH (CT_E2E_OPTIONAL_SHELLS does not " &
      "name it, so its case fails rather than being skipped)"
    fail()

suite "real shells complete ct from the script ct completion prints":
  test "bash, the script sourced":
    let w = newWorld("bash_source")
    withShell(w, "bash"):
      check s.ready(resetPath("bash") & "; source <(ct completion bash)")
      checkCases(s, "bash")
      # An ambiguous word completes to what the candidates share.
      check s.completedLine("ct reco") == "ct record"

  test "bash, bash-completion's loader and the per-user completions file":
    let loader = bashLoader()
    if loader.len == 0:
      if optional("bash-completion"):
        echo "SKIP-LOUD: no bash-completion loader on this machine and " &
          "CT_E2E_OPTIONAL_SHELLS names it; the loader case did not run"
        skip()
      else:
        checkpoint "no bash-completion loader (set CT_TEST_BASH_COMPLETION, " &
          "or name bash-completion in CT_E2E_OPTIONAL_SHELLS)"
        fail()
    else:
      let w = newWorld("bash_loader")
      w.installScript("bash", w.home / ".local/share/bash-completion/completions/ct")
      withShell(w, "bash"):
        check s.ready(resetPath("bash") & "; source " & quoteShell(loader))
        checkCases(s, "bash")

  test "zsh, _ct on fpath before compinit":
    let w = newWorld("zsh")
    w.installScript("zsh", w.home / ".zfunc" / "_ct")
    withShell(w, "zsh"):
      check s.ready(resetPath("zsh") & "; fpath=(" &
        quoteShell(w.home / ".zfunc") & " $fpath); autoload -U compinit && " &
        "compinit -u -D")
      checkCases(s, "zsh")
      check s.completedLine("ct reco") == "ct record"

  test "fish, ct.fish in the user's completions directory":
    let w = newWorld("fish")
    w.installScript("fish", w.home / ".config/fish/completions/ct.fish")
    withShell(w, "fish"):
      # `--no-config` leaves fish's search path empty: set it in fish's
      # documented order, the user's directory first.
      check s.ready(resetPath("fish") & "; set -g fish_complete_path " &
        "$XDG_CONFIG_HOME/fish/completions $__fish_data_dir/completions")
      checkCases(s, "fish")
      # fish's own completion machinery, asked for the whole list.
      s.settle(300, 10_000)
      let mark = s.output.len
      s.send("complete -C 'ct rec'; echo CTM8D_LIST''_END\r")
      discard s.waitFor("CTM8D_LIST_END", 15_000)
      let drawn = s.output[mark .. ^1]
      check "record" in drawn
      check "record-test" in drawn

  test "a shell with nothing installed does not complete (control)":
    let w = newWorld("control")
    withShell(w, "bash"):
      check s.ready(resetPath("bash"))
      check s.completedLine("ct compl") == "ct compl"
    withShell(w, "zsh"):
      check s.ready(resetPath("zsh") & "; autoload -U compinit && compinit -u -D")
      check s.completedLine("ct compl") == "ct compl"
    withShell(w, "fish"):
      check s.ready(resetPath("fish") & "; set -g fish_complete_path " &
        "$XDG_CONFIG_HOME/fish/completions $__fish_data_dir/completions")
      check s.completedLine("ct compl") == "ct compl"

# ---------------------------------------------------------------------------
# A `record` line past its program is handed to the recorder.
# ---------------------------------------------------------------------------

const RecorderFlags = ["--output", "--attach", "--checkpoint-interval",
                       "--split"]
  ## The stand-in recorder's long flags (`CsM8dStandinRecorder`); none of
  ## them is a flag of ct's `record`.

proc recorderEnv(s, mode: string): seq[(string, string)] =
  ## The stand-in recorder in `mode`, found as `ct record` finds `ct-mcr`,
  ## logging what it was given to `<scratch>/tmp/recorder.log`.
  @[("CODETRACER_CT_MCR_CMD", getAppFilename()),
    ("CTM8D_STANDIN_RECORDER", mode),
    ("CTM8D_STANDIN_LOG", s / "tmp" / "recorder.log")]

proc noRecorderEnv(s: string): seq[(string, string)] =
  ## No recorder at all: the variable names a path with nothing there, and
  ## PATH holds no `ct-mcr` or `ct_cli` (it is searched only when neither
  ## variable is set).
  @[("CODETRACER_CT_MCR_CMD", s / "no-such-ct-mcr")]

proc recorderLog(s: string): seq[string] =
  ## What the stand-in recorder logged (pid, delegation marker, words), or
  ## nothing when it did not run.
  let log = s / "tmp" / "recorder.log"
  if fileExists(log): readFile(log).splitLines else: @[]

proc dropLog(s: string) =
  removeFile(s / "tmp" / "recorder.log")

proc nativeScratch(name: string): string =
  ## A scratch with `prog.c`, `notes.xyz`, `prog.py`, an extension-less
  ## `prog` and a `sub/` directory in `work`.
  result = newScratch(name)
  for f in ["prog.c", "notes.xyz", "prog.py", "prog"]:
    writeFile(result / "work" / f, "")
  createDir(result / "work" / "sub")

suite "a record line past its program is handed to the recorder":
  test "ct record prog.c --<Tab> offers the recorder's flags, in each shell's form":
    let s = nativeScratch("delegate")
    let env = recorderEnv(s, "answer")
    # zsh and fish: ct's own flags, then the recorder's it lacks.
    for shell in ["zsh", "fish"]:
      dropLog(s)
      let own = runCt(s, ["__complete", shell, "record", "prog.c", "--"],
                      extraEnv = noRecorderEnv(s))
      let r = runCt(s, ["__complete", shell, "record", "prog.c", "--"],
                    extraEnv = env)
      checkpoint shell & ": exit " & $r.code & ", stderr: " & r.errors &
        "\n" & r.output
      check r.code == 0
      check r.errors == ""
      for flag in RecorderFlags:
        check flag in values(r.output)
        check flag notin values(own.output)
      # ct's own answer comes first and whole; `--help`, which both offer,
      # is listed once.
      check r.output.startsWith(own.output)
      check values(r.output).count("--help") == 1
      check "--output-folder" in values(r.output)
      # The recorder got the request unchanged, marked as delegated.
      let log = recorderLog(s)
      check log.len == 7
      if log.len == 7:
        check log[1 .. ^1] ==
          @["1", "__complete", shell, "record", "prog.c", "--"]
    # A prefix only the recorder's flag has.
    check values(runCt(s, ["__complete", "zsh", "record", "prog.c", "--spl"],
                       extraEnv = env).output) == @["--split"]
    # The recorder's values for its own flag.
    check values(runCt(s, ["__complete", "zsh", "record", "prog.c",
        "--attach="], extraEnv = env).output) ==
      @["--attach=instruction0", "--attach=premain", "--attach=cooperative",
        "--attach=late"]
    # bash: the line, broken at bash's word breaks by both programs alike.
    let b = runCt(s, ["__complete", "bash", BashWordBreaks,
                      "ct record prog.c --spl"], extraEnv = env)
    check b.output == "--split\n"
    # PowerShell: `:` and base64 words, three-field lines.
    let p = runCt(s, @["__complete", "powershell"] &
      @["record", "prog.c", "--spl"].mapIt(":" & encode(it)), extraEnv = env)
    checkpoint p.output
    check values(p.output) == @["--split"]
    # ct's own flags before the program, and the program found past them.
    check values(runCt(s, ["__complete", "zsh", "record", "--lang", "c",
        "-o", "sub", "prog", "--spl"], extraEnv = env).output) == @["--split"]
    check values(runCt(s, ["__complete", "zsh", "record", "--lang=c", "prog",
        "--spl"], extraEnv = env).output) == @["--split"]

  test "a compiled .nim and an executable are handed to the same recorder":
    let s = nativeScratch("nimexe")
    let env = recorderEnv(s, "answer")
    writeFile(s / "work" / "prog.nim", "")
    check values(runCt(s, ["__complete", "zsh", "record", "prog.nim",
        "--spl"], extraEnv = env).output) == @["--split"]
    let exe = s / "work" / "a.out"
    writeFile(exe, "")
    setFilePermissions(exe, {fpUserRead, fpUserWrite, fpUserExec})
    check values(runCt(s, ["__complete", "zsh", "record", "a.out", "--spl"],
                       extraEnv = env).output) == @["--split"]

  test "nothing is handed on where no recorder applies":
    let s = nativeScratch("nodelegate")
    let env = recorderEnv(s, "answer")
    for words in [
        # No program yet: the program itself, or a flag before it.
        @["record", ""], @["record", "--"], @["record", "--lang", "c", "--"],
        # The value of one of `record`'s own flags.
        @["record", "prog.c", "--output-folder", ""],
        # After `--`, the words are the program's.
        @["record", "prog.c", "--", "--"], @["record", "--", "prog.c", "--"],
        # A target identified only by running the recognizer.
        @["record", "notes.xyz", "--"], @["record", "prog", "--"],
        # A program with a recorder that is not a program of its own.
        @["record", "prog.py", "--"],
        # A `.nims` script, recorded by the compiler's VM.
        @["record", "prog.nims", "--"],
        # Another command that takes a program.
        @["run", "prog.c", "--"]]:
      dropLog(s)
      let own = runCt(s, @["__complete", "zsh"] & words,
                      extraEnv = noRecorderEnv(s))
      let r = runCt(s, @["__complete", "zsh"] & words, extraEnv = env)
      checkpoint $words & ": " & r.output
      check r.code == 0
      check r.errors == ""
      check r.output == own.output
      check recorderLog(s).len == 0
    when defined(linux):
      # rr records it on Linux, and rr is not a clispec program.
      dropLog(s)
      check "--split" notin values(runCt(s, ["__complete", "zsh", "record",
        "--backend", "rr", "prog.c", "--"], extraEnv = env).output)
      check recorderLog(s).len == 0
    # A request that is itself delegated hands nothing on.
    dropLog(s)
    check "--split" notin values(runCt(s, ["__complete", "zsh", "record",
      "prog.c", "--"], extraEnv = env &
        @[("CODETRACER_COMPLETION_DELEGATED", "1")]).output)
    check recorderLog(s).len == 0

  test "a missing, failing, hanging or flooding recorder leaves ct's own answer":
    let s = nativeScratch("fallback")
    let words = @["__complete", "zsh", "record", "prog.c", "--"]
    let own = runCt(s, words, extraEnv = noRecorderEnv(s))
    check own.code == 0
    check "--output-folder" in values(own.output)
    # Missing: no file at the path, or one that is not executable.
    check runCt(s, words, extraEnv = noRecorderEnv(s)).output == own.output
    writeFile(s / "work" / "not-exec", "")
    check runCt(s, words, extraEnv = @[("CODETRACER_CT_MCR_CMD",
      s / "work" / "not-exec")]).output == own.output
    for mode in ["fail", "flood"]:
      dropLog(s)
      let r = runCt(s, words, extraEnv = recorderEnv(s, mode))
      checkpoint mode & ": exit " & $r.code & ", stderr: " & r.errors
      check r.code == 0
      check r.errors == ""
      check r.output == own.output
      check recorderLog(s).len > 0   # it did run
    # Hanging: killed, and the answer is back within the second.
    dropLog(s)
    let started = epochTime()
    let h = runCt(s, words, extraEnv = recorderEnv(s, "hang"))
    let took = epochTime() - started
    checkpoint "hang: " & $took & " s"
    check h.code == 0
    check h.output == own.output
    check took < 5.0
    let log = recorderLog(s)
    check log.len > 0
    if log.len > 0:
      # The process ct started is gone (killed, and reaped by ct).
      check posix.kill(Pid(parseInt(log[0])), 0) != 0
    # A recorder variable that names ct itself: ct answers that request
    # without handing it on again, so the answer is ct's own.
    check runCt(s, words, extraEnv = @[("CODETRACER_CT_MCR_CMD",
      ctBinary())]).output == own.output

  test "a quoted, a ~ and a directory program are found as ct record finds them":
    let s = nativeScratch("forms")
    let env = recorderEnv(s, "answer")
    writeFile(s / "work" / "my prog.c", "")
    # Quoted, or with an escaped space, the program is one word.
    for line in ["ct record 'my prog.c' --spl", "ct record \"my prog.c\" --spl",
                 "ct record my\\ prog.c --spl"]:
      check runCt(s, ["__complete", "bash", BashWordBreaks, line],
                  extraEnv = env).output == "--split\n"
    check values(runCt(s, ["__complete", "zsh", "record", "my prog.c",
        "--spl"], extraEnv = env).output) == @["--split"]
    # A leading `~` (as bash and zsh carry it) is the home the shell expands
    # it to before `ct record` runs: an executable there is found.
    let exe = s / "home" / "a.out"
    writeFile(exe, "")
    setFilePermissions(exe, {fpUserRead, fpUserWrite, fpUserExec})
    check values(runCt(s, ["__complete", "zsh", "record", "~/a.out",
        "--spl"], extraEnv = env).output) == @["--split"]
    check runCt(s, ["__complete", "bash", BashWordBreaks,
      "ct record ~/a.out --spl"], extraEnv = env).output == "--split\n"
    # A directory whose manifest names a native language.
    createDir(s / "work" / "crate" / "src")
    writeFile(s / "work" / "crate" / "Cargo.toml",
      "[package]\nname = \"c\"\nversion = \"0.1.0\"\n")
    writeFile(s / "work" / "crate" / "src" / "main.rs", "")
    check values(runCt(s, ["__complete", "zsh", "record", "crate",
        "--spl"], extraEnv = env).output) == @["--split"]

  test "a value of record's own flag written in the same word is not handed on":
    let s = nativeScratch("attached")
    let env = recorderEnv(s, "answer")
    for words in [@["record", "prog.c", "--lang="],
                  @["record", "prog.c", "--lang=c"],
                  @["record", "prog.c", "-osu"]]:
      dropLog(s)
      let own = runCt(s, @["__complete", "zsh"] & words,
                      extraEnv = noRecorderEnv(s))
      let r = runCt(s, @["__complete", "zsh"] & words, extraEnv = env)
      checkpoint $words & ": " & r.output
      check r.output == own.output
      check recorderLog(s).len == 0
    # Control: the flag's name alone is still handed on.
    dropLog(s)
    discard runCt(s, ["__complete", "zsh", "record", "prog.c", "-o"],
                  extraEnv = env)
    check recorderLog(s).len > 0

  test "a recorder found through a relative PATH entry is not run":
    let s = nativeScratch("relpath")
    # A `ct-mcr` in the working directory, reachable only through `.` on
    # PATH; neither recorder variable is set.
    let planted = s / "work" / "ct-mcr"
    writeFile(planted, "#!/bin/sh\ntouch \"$PWD/planted-ran\"\n" &
      "printf -- '--planted\\n'\n")
    setFilePermissions(planted, {fpUserRead, fpUserWrite, fpUserExec})
    let r = runCt(s, ["__complete", "zsh", "record", "prog.c", "--"],
                  extraEnv = @[("PATH", ".:" & getEnv("PATH"))])
    check r.code == 0
    check "--planted" notin values(r.output)
    check not fileExists(s / "work" / "planted-ran")
    # Control: the same file named by its absolute path is run.
    let named = runCt(s, ["__complete", "zsh", "record", "prog.c", "--"],
                      extraEnv = @[("CODETRACER_CT_MCR_CMD", planted)])
    check "--planted" in values(named.output)
    check fileExists(s / "work" / "planted-ran")

  test "control: without the recorder the same line offers ct's flags only":
    let s = nativeScratch("control")
    let r = runCt(s, ["__complete", "zsh", "record", "prog.c", "--"],
                  extraEnv = noRecorderEnv(s))
    check r.code == 0
    check "--output-folder" in values(r.output)
    for flag in RecorderFlags:
      check flag notin values(r.output)
    check values(runCt(s, ["__complete", "zsh", "record", "prog.c", "--spl"],
                       extraEnv = noRecorderEnv(s)).output).len == 0

suite "real shells complete a recorder's flags after the program":
  proc recorderWorld(name: string; withRecorder: bool): World =
    result = newWorld(name)
    writeFile(result.dir / "work" / "prog.c", "")
    result.extra =
      if withRecorder:
        @[("CODETRACER_CT_MCR_CMD", getAppFilename()),
          ("CTM8D_STANDIN_RECORDER", "answer")]
      else:
        @[("CODETRACER_CT_MCR_CMD", result.dir / "no-such-ct-mcr")]

  const RecorderCases = [
    ("ct record prog.c --spl", "ct record prog.c --split"),
    ("ct record prog.c --checkp", "ct record prog.c --checkpoint-interval"),
    # ct's own flags are still completed after the program.
    ("ct record prog.c --output-f", "ct record prog.c --output-folder")]

  template recorderCases(s: var ShellSession; shell: string;
                         withRecorder: bool) =
    for (typed, expected) in RecorderCases:
      let got = s.completedLine(typed)
      checkpoint shell & ": " & typed & "<Tab> -> " & got
      if withRecorder or "--output-f" in typed:
        check got == expected
      else:
        check got == typed

  for withRecorder in [true, false]:
    let label = if withRecorder: "" else: " (control: no recorder)"
    test "bash, the script sourced" & label:
      let w = recorderWorld("rec_bash", withRecorder)
      withShell(w, "bash"):
        check s.ready(resetPath("bash") & "; source <(ct completion bash)")
        recorderCases(s, "bash", withRecorder)

    test "zsh, _ct on fpath before compinit" & label:
      let w = recorderWorld("rec_zsh", withRecorder)
      w.installScript("zsh", w.home / ".zfunc" / "_ct")
      withShell(w, "zsh"):
        check s.ready(resetPath("zsh") & "; fpath=(" &
          quoteShell(w.home / ".zfunc") & " $fpath); autoload -U compinit && " &
          "compinit -u -D")
        recorderCases(s, "zsh", withRecorder)

    test "fish, ct.fish in the user's completions directory" & label:
      let w = recorderWorld("rec_fish", withRecorder)
      w.installScript("fish", w.home / ".config/fish/completions/ct.fish")
      withShell(w, "fish"):
        check s.ready(resetPath("fish") & "; set -g fish_complete_path " &
          "$XDG_CONFIG_HOME/fish/completions $__fish_data_dir/completions")
        recorderCases(s, "fish", withRecorder)
