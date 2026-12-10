## `ct install`'s skip switches: the spellings its help names, the command
## lines the desktop's first-run installation prompt runs, and the `=false`
## spellings.
##
## Each `ct install` step has a switch that is on by default, and the help of
## each says how to turn it off: "pass `--no-path` to skip", and likewise
## `--no-desktop`, `--no-bpf` and `--no-agent-harbor`. The desktop's first-run
## installation prompt passes those same spellings
## (`src/frontend/index/install_prompt_args.nim`): `ct install --no-bpf
## --no-agent-harbor --json` as the user, then, for BPF monitoring and Agent
## Harbor, `ct install --no-path --no-desktop ... --json` through `pkexec`.
## A spelling `ct` refuses stops `ct install` before its first step
## ("Unrecognized option 'no-bpf'", exit 1), so one refused spelling is enough
## for the prompt to install nothing at all.
##
## Every command line here is parsed by the loader `ct` runs
## (`CodetracerConf.load`, `src/ct/codetracerconf.nim`), in this process and
## with `quitOnFailure = false`, so a refusal is an exception and no install
## step ever runs, whatever the line asks for. What the `ct` binary prints for
## the same lines is pinned by `cs_m10_cli_surface_unchanged_test.nim`.
##
## Lane: `cli-record` (`ci/lib/test-lane-files.sh` globs `src/tests/cli`).

import std/[options, strutils, unittest]
import confutils/defs
import ../../ct/codetracerconf
import ../../frontend/index/install_prompt_args

const
  ## Each step switch of `ct install`: its `--no-` spelling and the
  ## `CodetracerConf` field it sets.
  StepSwitches = [
    ("--no-path", "installCtOnPath"),
    ("--no-desktop", "installCtDesktopFile"),
    ("--no-bpf", "installBpf"),
    ("--no-agent-harbor", "installAgentHarbor")]

  ## A path for `ct` as the prompt hands it to `pkexec`.
  CtExe = "/opt/codetracer/bin/ct"

proc parseCt(argv: seq[string]; conf: var CodetracerConf): bool =
  ## Parses `argv` (the words after `ct`) as `ct` does. A refusal is
  ## reported with the words `ct` would print, and gives false.
  try:
    conf = CodetracerConf.load(cmdLine = argv, quitOnFailure = false)
    result = true
  except ConfigurationError as e:
    checkpoint "ct " & argv.join(" ") & " is refused: " & e.msg
    result = false

proc switchOf(conf: CodetracerConf; field: string): Option[bool] =
  ## The value the parse gave the switch `field`, or none when the command
  ## that was parsed has no such field.
  for name, value in conf.fieldPairs:
    when value is bool:
      if name == field:
        return some(value)
  none(bool)

proc installCommand(): int =
  ## The index of `install` in ct's command-line description.
  let g = CtCli.cliGrammar
  for k in g.commands[0].children:
    if g.commands[k].name == "install":
      return k
  -1

proc negationsNamedIn(text: string): seq[string] =
  ## Every `--no-<name>` spelling `text` names.
  const NameChars = {'a' .. 'z', 'A' .. 'Z', '0' .. '9', '-', '_'}
  var at = text.find("--no-")
  while at >= 0:
    var stop = at + "--no-".len
    while stop < text.len and text[stop] in NameChars:
      inc stop
    var spelling = text[at ..< stop]
    spelling.removeSuffix({'-', '_'})
    if spelling.len > "--no-".len:
      result.add spelling
    at = text.find("--no-", stop)

suite "ct install: the switches that skip a step":
  test "ct install alone runs every step":
    var conf: CodetracerConf
    require parseCt(@["install"], conf)
    check conf.cmd == StartUpCommand.install
    for (_, field) in StepSwitches:
      check conf.switchOf(field) == some(true)
    check conf.switchOf("installJson") == some(false)

  test "--no-<switch> skips that step and no other":
    for (spelling, field) in StepSwitches:
      var conf: CodetracerConf
      if parseCt(@["install", spelling], conf):
        check conf.cmd == StartUpCommand.install
        for (_, other) in StepSwitches:
          check conf.switchOf(other) == some(other != field)
      else:
        fail()

  test "every --no- spelling an option's help names skips that option":
    let g = CtCli.cliGrammar
    let install = installCommand()
    require install >= 0
    var named: seq[string]
    for id in g.commands[install].ownParams:
      let p = g.params[id]
      for spelling in negationsNamedIn(p.help & "\n" & p.longHelp):
        named.add spelling
        checkpoint "the help of --" & p.longName & " names " & spelling
        var conf: CodetracerConf
        if parseCt(@["install", spelling], conf):
          check conf.switchOf(p.name) == some(false)
        else:
          fail()
    # The help names how to skip each step, so this checks something.
    check named.len > 0

  test "--<switch>=false skips that step too":
    for (spelling, field) in StepSwitches:
      let eqFalse = "--" & spelling["--no-".len .. ^1] & "=false"
      var conf: CodetracerConf
      if parseCt(@["install", eqFalse], conf):
        check conf.switchOf(field) == some(false)
      else:
        fail()

suite "ct install: the first-run installation prompt's command lines":
  test "every choice the dialog allows parses, and skips what it should":
    for path in [false, true]:
      for desktop in [false, true]:
        for bpf in [false, true]:
          for agentHarbor in [false, true]:
            let choices = InstallPromptChoices(path: path, desktop: desktop,
              bpf: bpf, agentHarbor: agentHarbor)
            checkpoint "the dialog's choices: " & $choices

            # The user's own run: never BPF or Agent Harbor, which need
            # root; PATH and the .desktop file when ticked. An unticked
            # PATH or .desktop box is not passed at all (`userInstallArgs`),
            # so nothing is checked for it here.
            var user: CodetracerConf
            if parseCt(userInstallArgs(choices), user):
              check user.cmd == StartUpCommand.install
              check user.switchOf("installBpf") == some(false)
              check user.switchOf("installAgentHarbor") == some(false)
              check user.switchOf("installJson") == some(true)
              if path:
                check user.switchOf("installCtOnPath") == some(true)
              if desktop:
                check user.switchOf("installCtDesktopFile") == some(true)
            else:
              fail()

            # The privileged run, through `pkexec`: BPF and Agent Harbor as
            # ticked, never PATH or the .desktop file (root's home).
            check needsPrivilegedInstall(choices) == (bpf or agentHarbor)
            let privileged = privilegedInstallArgs(CtExe, choices)
            require privileged.len > 1
            check privileged[0] == CtExe
            var root: CodetracerConf
            if parseCt(privileged[1 .. ^1], root):
              check root.cmd == StartUpCommand.install
              check root.switchOf("installCtOnPath") == some(false)
              check root.switchOf("installCtDesktopFile") == some(false)
              check root.switchOf("installBpf") == some(bpf)
              check root.switchOf("installAgentHarbor") == some(agentHarbor)
              check root.switchOf("installJson") == some(true)
            else:
              fail()
