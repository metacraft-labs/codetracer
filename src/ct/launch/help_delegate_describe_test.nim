## help_delegate_describe_test.nim — what `ct-describe-commands` and
## `ct --help` print, and two routing rules that only show with more than one
## capabilities line or component.
##
## The cases hold `help_delegate.nim` to what its doc comments promise:
##
## * the line-oriented describe format (`formatDescribeBlock`,
##   `renderDescribeCommands`): a block per command -- `command`,
##   `description`, `file-types`, `project-markers`, `note` -- ending in a
##   blank line, and nothing at all for the hidden commands
##   (`describeIgnoredCommands`: the "no subcommand" sentinel, the
##   help-delegate plumbing and the desktop's implementation-detail
##   subcommands);
## * the parser of another component's describe output
##   (`parseDescribeCommandsOutput`), which keeps every field, `note`
##   included, and drops the hidden commands;
## * the help screen's sections (`renderHelpScreen`): Commands without the
##   hidden commands, and "Not installed:" listing exactly the registry's
##   components that are not installed;
## * the registry grammar (`readRegistry`): a component's subkeys indented
##   with two spaces or with a tab;
## * routing by rank (`scanInstalledComponents`): when a capabilities file
##   declares a command on several lines, the best line counts, not the last;
## * the upgrade section (`assembleHelp`): a registry command that an
##   installed component declares but another component runs is installed,
##   and is not offered as an upgrade.
##
## WHAT IS REAL: the subjects are the production renderers, parsers and
## scanners. The routing and upgrade cases lay out real component trees, each
## component's `bin` a real script that answers `ct-describe-commands`, and a
## real registry file, driven through the launcher's own
## `CODETRACER_COMPONENTS_ROOT`, `CODETRACER_COMPONENTS_PATH`,
## `CODETRACER_CTRC_PATH` and `CODETRACER_REGISTRY_PATH` overrides, which
## every such case sets and restores. No mocks.
##
## Every assertion helper is a `template`: a `check` inside a plain `proc`
## reports the failure and then `[OK]`. The tally at the end fails a run in
## which a case returned early or lost a check.
##
## Compile and run (lane `ct-cli-units`):
##   nim c -r --mm:refc src/ct/launch/help_delegate_describe_test.nim

import std/[os, strutils, tables, unittest]
import ../../common/assertion_tally
import ./help_delegate, ./help_delegate_test_support

const ExpectedAssertions = 25
  ## Written from a run, and asserted against the tally at the end of the file.

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

template ckEq(a, b: untyped) =
  inc countedAssertions
  check a == b

const hiddenCommands = ["noCommand", "ct-describe-commands", "ct-help",
                        "electron", "trace-metadata", "start_backend"]
  ## The commands `help_delegate.nim` keeps out of everything the user reads:
  ## confutils' "no subcommand" sentinel, the launcher's help-delegate
  ## plumbing, and the desktop's implementation-detail subcommands.

const envVars = ["CODETRACER_COMPONENTS_ROOT", "CODETRACER_COMPONENTS_PATH",
                 "CODETRACER_CTRC_PATH", "CODETRACER_REGISTRY_PATH"]

let scratch = getTempDir() / ("ct-help-describe-" & $getCurrentProcessId())

# A command carrying every field of the describe format, and its block.
let fullCommand = newRuntimeCommand(
  "record",
  description = "Record a program execution",
  fileTypes = @[".py", ".rb"],
  projectMarkers = @["pyproject.toml", "Gemfile"],
  note = "Requires active license")
const fullBlock =
  "command record\n" &
  "description Record a program execution\n" &
  "file-types .py .rb\n" &
  "project-markers pyproject.toml Gemfile\n" &
  "note Requires active license\n" &
  "\n"

type CommandFields = tuple[name, description: string;
                           fileTypes, projectMarkers: seq[string];
                           note: string]

func fieldsOf(commands: seq[RuntimeCommand]): seq[CommandFields] =
  ## The fields the describe format carries, command by command.
  for c in commands:
    result.add (c.name, c.description, c.fileTypes, c.projectMarkers, c.note)

proc rowsUnder(screen, header: string): seq[(string, string)] =
  ## The rows of the help-screen section headed by the line `header`, each as
  ## its first column and the rest of the line, up to the blank line that
  ## ends the section.
  var inside = false
  for line in screen.splitLines:
    if line == header:
      inside = true
      continue
    if inside:
      if line.len == 0: break
      let cols = line.strip.splitWhitespace(maxsplit = 1)
      if cols.len == 0: result.add ("", "")
      elif cols.len == 1: result.add (cols[0], "")
      else: result.add (cols[0], cols[1])

proc describedAs(screen, cmd: string): string =
  ## The description `ct --help` prints for `cmd` in its Commands section.
  for (name, rest) in rowsUnder(screen, "Commands:"):
    if name == cmd: return rest

# ---------------------------------------------------------------------------
# Component trees (the layout `ct install` produces), as the routing suite
# lays them out.
# ---------------------------------------------------------------------------

var caseNo = 0

type Roots = object
  base, user, system: string

proc freshRoots(): Roots =
  ## A higher-priority (`user`) and a lower (`system`) components root and an
  ## empty registry directory, new for each case.
  inc caseNo
  result.base = scratch / $caseNo
  removeDir(result.base)
  result.user = result.base / "user"
  result.system = result.base / "system"
  createDir(result.user)
  createDir(result.system)
  createDir(result.base / "registry")

proc install(root, name, version: string; commands: openArray[string];
             capabilityLines: openArray[string] = []) =
  ## `<root>/<name>@<version>/` holding `capabilities` and `bin/<name>`. The
  ## binary answers `ct-describe-commands` with every command in `commands`,
  ## described as "<command> of <name>@<version>". The capabilities file
  ## names the bin (an entry naming none runs nothing) and declares each
  ## command on a bare line, or `capabilityLines` instead when given.
  let dir = root / (name & "@" & version)
  createDir(dir / "bin")
  var describe = "#!/bin/sh\ncat <<'EOF'\n"
  for c in commands:
    describe.add "command " & c & "\ndescription " & c & " of " & name & "@" &
      version & "\n\n"
  describe.add "EOF\n"
  let bin = dir / "bin" / name
  writeFile(bin, describe)
  setFilePermissions(bin, {fpUserRead, fpUserWrite, fpUserExec})
  let lines = if capabilityLines.len > 0: @capabilityLines else: @commands
  writeFile(dir / "capabilities",
            "name " & name & "\nversion " & version & "\nbin " & name & "\n" &
            lines.join("\n") & "\n")

template withRoots(r: Roots, body: untyped) =
  ## `body` with the launcher's overrides pointing at `r` (no `.ctrc` pin);
  ## the process's own values come back afterwards.
  var saved: seq[(string, bool, string)]
  for v in envVars:
    saved.add((v, existsEnv(v), getEnv(v)))
    delEnv(v)
  putEnv("CODETRACER_COMPONENTS_ROOT", r.user)
  putEnv("CODETRACER_COMPONENTS_PATH", r.system)
  putEnv("CODETRACER_CTRC_PATH", r.base / "no-such.ctrc")
  putEnv("CODETRACER_REGISTRY_PATH", r.base / "registry")
  try:
    body
  finally:
    for (k, had, val) in saved:
      if had: putEnv(k, val) else: delEnv(k)

suite "ct-describe-commands: the describe format":

  test "a command renders as its name and fields, one line each, then a blank line":
    ckEq formatDescribeBlock(fullCommand), fullBlock
    # Fields left empty print no line at all.
    ckEq formatDescribeBlock(newRuntimeCommand("bare")), "command bare\n\n"

  test "a hidden plumbing command renders to nothing":
    for name in hiddenCommands:
      checkpoint "hidden command: " & name
      ckEq formatDescribeBlock(newRuntimeCommand(
        name, description = "internal", fileTypes = @[".x"],
        note = "not for users")), ""
    ckEq formatDescribeBlock(newRuntimeCommand("", description = "nameless")),
         ""

  test "a surface's describe output is its visible commands' blocks in order":
    # The hidden commands between them leave no trace.
    let surface = newRuntimeCommandSurface("peer", commands = @[
      fullCommand,
      newRuntimeCommand("ct-help", description = "help-delegate plumbing"),
      newRuntimeCommand("replay", description = "Replay a recorded trace"),
      newRuntimeCommand("electron", description = "internal")])
    ckEq renderDescribeCommands(surface),
         fullBlock &
         "command replay\n" &
         "description Replay a recorded trace\n" &
         "\n"

  test "this binary's own describe output lists its commands and hides the plumbing ones":
    # `ct-describe-commands` prints `renderDescribeCommands(selfSurface())`,
    # and ct's own command-line model declares the plumbing commands, so this
    # is the output where hiding them matters. `completion` is a command the
    # launcher hands to the help delegate, so it is listed.
    let output = renderDescribeCommands(selfSurface())
    var missing, leaked: seq[string]
    for name in ["record", "replay", "completion"]:
      if ("command " & name & "\n") notin output: missing.add name
    for name in hiddenCommands:
      if ("command " & name & "\n") in output: leaked.add name
    ckEq missing, newSeq[string]()
    ckEq leaked, newSeq[string]()

suite "ct-describe-commands: another component's output, parsed":

  test "the describe output parses back to the same commands, notes included":
    let surface = newRuntimeCommandSurface("peer", commands = @[
      fullCommand,
      newRuntimeCommand("ct-describe-commands", description = "plumbing"),
      newRuntimeCommand("replay", description = "Replay a recorded trace",
                        note = "Trace format 3 only"),
      newRuntimeCommand("bare")])
    let parsed = parseDescribeCommandsOutput(renderDescribeCommands(surface),
                                             "peer")
    ckEq parsed.programName, "peer"
    ckEq fieldsOf(parsed.commands), fieldsOf(@[
      fullCommand,
      newRuntimeCommand("replay", description = "Replay a recorded trace",
                        note = "Trace format 3 only"),
      newRuntimeCommand("bare")])

  test "the parser keeps a note line and drops the hidden commands' blocks":
    # A peer's output as the grammar allows it: comments, a key this version
    # does not know, hidden blocks before and after, no final blank line.
    let output =
      "# ct-describe-commands of a peer component\n" &
      "command ct-help\n" &
      "description help-delegate plumbing\n" &
      "\n" &
      "command record\n" &
      "description Record a program execution\n" &
      "file-types .py .rb\n" &
      "project-markers pyproject.toml Gemfile\n" &
      "x-future-key ignored\n" &
      "note Requires active license\n" &
      "\n" &
      "command noCommand\n" &
      "\n" &
      "command start_backend\n" &
      "description internal"
    ckEq fieldsOf(parseDescribeCommandsOutput(output).commands),
         fieldsOf(@[fullCommand])

suite "ct --help: the help screen's sections":

  test "the Commands section lists the merged commands without the hidden plumbing ones":
    var commands = @[newRuntimeCommand("record",
                                       description = "Record a program execution")]
    for name in hiddenCommands:
      commands.add newRuntimeCommand(name, description = "internal")
    commands.add newRuntimeCommand("replay",
                                   description = "Replay a recorded trace",
                                   note = "Requires active license")
    let assembly = HelpAssembly(
      merged: newRuntimeCommandSurface("ct", commands = commands),
      latestByComponent: initTable[string, string]())
    ckEq rowsUnder(renderHelpScreen(assembly), "Commands:"),
         @[("record", "Record a program execution"),
           ("replay", "Replay a recorded trace  [Requires active license]")]

  test "Not installed lists the registry's components that are not installed, with their install hints":
    let assembly = HelpAssembly(
      installed: @[InstalledComponent(name: "foo", version: "1",
                                      levelLabel: "user")],
      registry: @[
        RegistryEntry(name: "bar", installHint: "ct install bar"),
        RegistryEntry(name: "baz", installHint: "ct install baz"),
        RegistryEntry(name: "foo", installHint: "ct install foo")],
      latestByComponent: initTable[string, string]())
    ckEq rowsUnder(renderHelpScreen(assembly), "Not installed:"),
         @[("bar", "ct install bar"), ("baz", "ct install baz")]

  test "with every registry component installed there is no Not installed section":
    let assembly = HelpAssembly(
      installed: @[InstalledComponent(name: "foo", version: "1",
                                      levelLabel: "user"),
                   InstalledComponent(name: "bar", version: "2",
                                      levelLabel: "system")],
      registry: @[
        RegistryEntry(name: "bar", installHint: "ct install bar"),
        RegistryEntry(name: "foo", installHint: "ct install foo")],
      latestByComponent: initTable[string, string]())
    let screen = renderHelpScreen(assembly)
    checkpoint screen
    ck "Not installed:" notin screen

suite "readRegistry: the registry grammar":

  test "a component's subkeys are read whether indented with two spaces or a tab":
    let r = freshRoots()
    let path = r.base / "registry" / "registry.txt"
    writeFile(path,
              "# a comment line\n" &
              "component foo\n" &
              "description Foo tools\n" &
              "install-hint ct install foo\n" &
              "tier free\n" &
              "latest 2.0.0\n" &
              "  commands foo-run foo-check\n" &
              "  file-types .foo .fo\n" &
              "\n" &
              "component bar\n" &
              "description Bar tools\n" &
              "install-hint ct install bar\n" &
              "tier pro\n" &
              "latest 1.5.0\n" &
              "\tcommands bar-run bar-check\n" &
              "\tfile-types .bar\n")
    ckEq readRegistry(path), @[
      RegistryEntry(name: "foo", description: "Foo tools",
                    installHint: "ct install foo", tier: "free",
                    latest: "2.0.0", commands: @["foo-run", "foo-check"],
                    fileTypes: @[".foo", ".fo"]),
      RegistryEntry(name: "bar", description: "Bar tools",
                    installHint: "ct install bar", tier: "pro",
                    latest: "1.5.0", commands: @["bar-run", "bar-check"],
                    fileTypes: @[".bar"])]

suite "help_delegate: where the launcher runs a command, and what it offers":

  test "the best of a component's lines for a command ranks it, whichever order they come in":
    # With no file argument, `foo`'s `shared noext` line matches (rank 3) and
    # its `shared .py` line does not (rank 0); `bar`'s bare `shared` line in
    # the lower root matches unqualified (rank 1). The best line counts, so
    # `ct shared` runs `foo` and is described by it, whichever of `foo`'s two
    # lines comes last.
    for lines in [["shared noext", "shared .py"], ["shared .py", "shared noext"]]:
      let r = freshRoots()
      install(r.user, "foo", "1", ["shared"], capabilityLines = lines)
      install(r.system, "bar", "1", ["shared"])
      checkpoint "foo's capabilities lines: " & $lines
      withRoots(r):
        ckEq findComponentForCommand("shared").name, "foo"
        ckEq describedAs(renderHelpScreen(assembleHelp()), "shared"),
             "shared of foo@1"

  test "a registry command that another component runs is not offered as an upgrade":
    # `foo` in the user root runs `shared`; `bar` in the system root declares
    # it too, so it is one of `bar`'s shadowed commands. The registry's newer
    # `bar` lists `shared`, `baronly` and `barnew`: `ct shared` and
    # `ct baronly` already run, so only `barnew` needs the upgrade.
    let r = freshRoots()
    install(r.user, "foo", "1", ["shared"])
    install(r.system, "bar", "1", ["shared", "baronly"])
    writeFile(r.base / "registry" / "registry.txt",
              "component bar\nlatest 2\n  commands shared baronly barnew\n")
    withRoots(r):
      let assembly = assembleHelp()
      var shadowed, offered: seq[string]
      for c in assembly.installed:
        if c.name == "bar": shadowed.add c.shadowedCommands
      for u in assembly.upgradeCommands:
        if u.component == "bar": offered.add u.cmd.name
      ckEq shadowed, @["shared"]
      ckEq offered, @["barnew"]

removeDir(scratch)

whenEveryTestRan "the tally":
  check countedAssertions == ExpectedAssertions
