## ui_dispatch_test.nim — PLAT-1, the three EFFECTS the decision cannot perform.
##
## Subject: `src/ct/launch/ui_dispatch.nim` — reading `ui` out of the user's
## configuration (`codetracer-specs/CLI/ct/ui-selection.md` §5, layer 3) and
## finding the component binary a handoff names (§3, §3.2), then `exec`ing it
## with the remaining arguments (§3).
##
## ## NO MOCKS
##
## Both subjects are filesystem lookups, so every case here uses the real
## filesystem: real directories under `$TMPDIR`, real `.config.yaml` files, and
## component bundles laid down by the REAL packaging producer
## (`scripts/build-tui-component.sh`) from the REAL shipped capability file.
##
## One thing here is a stand-in and it is named rather than hidden: the
## `codetracer-tui` binary inside those bundles is a COPY OF `ct` ITSELF. That
## is not a mock of the terminal front-end — nothing in this file runs it or
## asserts anything about what it does. `resolveTuiBinary` answers "which PATH
## would be exec'd", and the only property the file at that path needs is to
## EXIST. Using `ct` means the bundle holds a real executable rather than a
## script this file wrote, and it means this suite does not require
## `just build-tui`. The suite that actually RUNS the front-end through
## `--ui=tui` is `src/tests/ui_selection/test_ct_ui_resolution.nim`, which
## requires the real binary by name.
##
## The exec case cannot run `execHandoff` in this process, which it would
## replace. It runs THIS program again as the process that execs (the child
## mode at the top of the file), and what that process becomes is `/bin/sh`,
## whose `printf` reports the arguments it was given.
##
## ## THE CASE THIS FILE EXISTS FOR
##
## `src/config/default_config.yaml` — the file every installation starts from —
## already contains a `ui:` key, nested under `flow:`, where it selects the flow
## presentation. A reader that matched `ui:` anywhere would resolve every
## default installation to `--ui=parallel` and then refuse to start. That case
## is asserted against the SHIPPED file rather than against an invented one, per
## `docs/tui-testing.md` rule 6: where the subject is a published table, read the
## publication.

import std/[os, osproc, streams, strtabs, strutils, unittest]
import ../../common/assertion_tally

import ui_dispatch
import ../../common/config
import ../../common/ct_home
import ../../frontend/test_support/state_isolation

const
  ExecHandoffChildFlag = "--plat1-exec-handoff-child"
    ## Makes this program the exec case's child; see the branch below.
  HandoffShell = "/bin/sh"
  HandoffArgs = ["-c", "printf '%s|' \"$@\"", "sh",
                 "first", "", "with space", "last"]
    ## What the child hands `execHandoff`. The shell prints each positional
    ## argument after `sh` (its `$0`) followed by `|`, so the output shows
    ## an empty argument, one holding a space, and whether the LAST one
    ## arrived.
  HandoffSeen = "first||with space|last|"

# THE EXEC CASE'S CHILD. First, before any other top-level code: the scratch
# tree below would be made by a process that never removes it (an exec'd
# process runs no exit procedure), and a `suite` would read the flag as a
# test filter. `execHandoff` does not return.
if paramCount() == 1 and paramStr(1) == ExecHandoffChildFlag:
  execHandoff(HandoffShell, @HandoffArgs)

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads exactly this
# spelling as a RUNTIME assertion count, and inside a `const` block the
# declaration is invisible to it.
const ExpectedAssertions = 66

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

proc repoRoot(): string =
  var dir = currentSourcePath().parentDir
  while true:
    if dirExists(dir / "src" / "db-backend") and fileExists(dir / "justfile"):
      return dir
    let parent = dir.parentDir
    if parent == dir:
      break
    dir = parent
  raise newException(IOError,
    "could not locate the codetracer checkout from " & currentSourcePath())

let
  root = repoRoot()
  shippedDefaultConfig = root / "src" / "config" / "default_config.yaml"
  shippedCaps = root / "packaging" / "codetracer-tui.caps"

# Made here, before any case, rather than by the first case: `ct test` runs
# each case alone, in its own process, and a case that found `scratch` empty
# would write its configuration files into the working directory. The first
# case asserts the tree exists; the last removes it.
let
  originalDir = getCurrentDir()
  scratch = getTempDir() / ("plat1-ui-dispatch-" & $getCurrentProcessId())
removeDir(scratch)
createDir(scratch)

proc writeConfig(dir, body: string) =
  createDir(dir)
  writeFile(dir / configPath, body)

proc readUiFrom(dir: string): string =
  ## `configuredUiValue` as seen from `dir`. The working directory is the input
  ## to the subject — `findConfig` walks up from it — so it is set rather than
  ## passed.
  let previous = getCurrentDir()
  setCurrentDir(dir)
  try:
    configuredUiValue()
  finally:
    setCurrentDir(previous)

proc configFilesOnTheWalk(dir: string): seq[string] =
  ## Every configuration file the walk up from `dir` meets, `dir` and the
  ## filesystem root included: what has to be empty for the user's own
  ## configuration to be the one `configuredUiValue` reads.
  var current = dir
  while true:
    if fileExists(current / configPath):
      result.add current / configPath
    let parent = current.parentDir
    if parent == current or parent.len == 0:
      break
    current = parent

template withEnv(pairs: openArray[(string, string)]; body: untyped) =
  ## Set (or, for "", DELETE) each variable for `body`, then put every one
  ## back as it was, whatever `body` does.
  block:
    var saved: seq[(string, bool, string)] = @[]
    for (k, v) in pairs:
      saved.add((k, existsEnv(k), getEnv(k)))
      if v.len == 0: delEnv(k) else: putEnv(k, v)
    try:
      body
    finally:
      for (k, had, old) in saved:
        if had: putEnv(k, old) else: delEnv(k)

proc writeExecutable(path: string) =
  ## A real executable file: the resolver only ever needs one to EXIST, and
  ## `PATH` lookup is about executables.
  writeFile(path, "#!/bin/sh\nexit 0\n")
  setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec})

proc handoffPlan(frontEnd: UiFrontEnd; component: string): UiPlan =
  ## A handoff plan as `ui_selection` builds one: the component and its binary
  ## share a name.
  UiPlan(kind: upkHandoff, frontEnd: frontEnd, source: usFlag,
         componentName: component, componentBin: component)

suite "PLAT-1 §5 layer 3: reading `ui` out of a real configuration file":

  test "the scratch tree and the shipped default config both exist":
    # FIRST AND SEPARATELY, so a missing checkout file reports as itself rather
    # than as a resolution failure several cases later. Not a skip.
    ck fileExists(shippedDefaultConfig)
    ck fileExists(shippedCaps)
    ck dirExists(scratch)

  test "a top-level `ui` key is read, in every spelling a user writes":
    var compared = 0
    for (body, wanted) in [("ui: tui\n", "tui"),
                           ("ui: \"webui\"\n", "webui"),
                           ("ui: 'electron'\n", "electron"),
                           ("ui:    gui   \n", "gui"),
                           ("ui: tui  # the terminal\n", "tui"),
                           ("theme: \"x\"\nui: tui\ndebug: true\n", "tui")]:
      inc compared
      let dir = scratch / ("read-" & $compared)
      writeConfig(dir, body)
      let got = readUiFrom(dir)
      checkpoint(body.strip() & " -> '" & got & "'")
      ck got == wanted
    ck compared == 6

  test "THE SHIPPED DEFAULT CONFIG resolves to NO front-end":
    # `flow:` / `  ui: "parallel"` is in this file, and a reader that matched
    # `ui:` anywhere would answer `parallel` — an unknown value, so every
    # default installation would refuse to start. Read from the publication.
    let shipped = readFile(shippedDefaultConfig)
    # The trap is present in the bytes being read, so this is a statement about
    # a real file rather than about a hypothetical one.
    ck shipped.contains("  ui: \"parallel\"")
    let dir = scratch / "shipped"
    writeConfig(dir, shipped)
    let got = readUiFrom(dir)
    checkpoint("shipped default config -> '" & got & "'")
    ck got == ""
    # THE POSITIVE TWIN, in the same file: append a top-level key and it IS
    # found, so the "" above is about column zero and not about this reader
    # finding nothing at all.
    writeConfig(dir, shipped & "\nui: tui\n")
    ck readUiFrom(dir) == "tui"

  test "an indented `ui` key is never a front-end, whatever it is under":
    var compared = 0
    for body in ["flow:\n  ui: tui\n",
                 "flow:\n  ui: \"tui\"\n",
                 "somewhere:\n    ui: webui\n",
                 "  ui: tui\n"]:
      inc compared
      let dir = scratch / ("indent-" & $compared)
      writeConfig(dir, body)
      checkpoint(body.strip() & " -> '" & readUiFrom(dir) & "'")
      ck readUiFrom(dir) == ""
    ck compared == 4

  test "a config with no `ui` key, or an empty one, answers nothing":
    let noKey = scratch / "no-key"
    writeConfig(noKey, "theme: \"default_dark\"\ndebug: true\n")
    ck readUiFrom(noKey) == ""
    let empty = scratch / "empty-value"
    writeConfig(empty, "ui:\n")
    ck readUiFrom(empty) == ""
    let emptyFile = scratch / "empty-file"
    writeConfig(emptyFile, "")
    ck readUiFrom(emptyFile) == ""

  test "a quoted empty value answers nothing, not the two quote characters":
    # The quotes are the YAML spelling, not the value: `ui: ""` is the empty
    # string, which is "no answer". Read as the two characters themselves it
    # would be an unknown front-end, and `ct` would refuse to start.
    var compared = 0
    for body in ["ui: \"\"\n", "ui: ''\n", "ui: \"\"  # not chosen yet\n"]:
      inc compared
      let dir = scratch / ("quoted-empty-" & $compared)
      writeConfig(dir, body)
      let got = readUiFrom(dir)
      checkpoint(body.strip() & " -> '" & got & "'")
      ck got == ""
    ck compared == 3

  test "the FIRST top-level `ui` key answers, even when it is empty":
    # The reader's rule: the first top-level key in the file wins, and an
    # empty one is "no answer" for the file rather than "look further down".
    # The last body is the positive twin: of two keys that both answer, the
    # first does.
    var compared = 0
    for (body, wanted) in [("ui:\nui: tui\n", ""),
                           ("ui:  # unset\nui: tui\n", ""),
                           ("ui: webui\nui: tui\n", "webui")]:
      inc compared
      let dir = scratch / ("first-key-" & $compared)
      writeConfig(dir, body)
      let got = readUiFrom(dir)
      checkpoint(body.strip() & " -> '" & got & "'")
      ck got == wanted
    ck compared == 3

  test "the NEAREST configuration wins, and stops the walk":
    # `common/config.findConfig` walks up from the working directory and stops
    # at the first file it finds. A reader that kept walking would let a config
    # three directories up answer for a project that has one of its own — the
    # setting would then depend on where the user stood.
    let outer = scratch / "walk"
    let inner = outer / "a" / "b"
    writeConfig(outer, "ui: webui\n")
    createDir(inner)
    # From `outer/a/b` with no file of its own, the walk finds `outer`'s.
    ck readUiFrom(inner) == "webui"
    # …and a file at `outer/a` shadows it.
    writeConfig(outer / "a", "ui: tui\n")
    ck readUiFrom(inner) == "tui"
    # …and one at `inner` shadows that.
    writeConfig(inner, "ui: electron\n")
    ck readUiFrom(inner) == "electron"
    # A nearer file with NO key answers "" rather than deferring outward. That
    # is the same rule stated from the other side, and it is the one a reader
    # that "kept looking for an answer" would get wrong.
    writeConfig(inner, "theme: \"x\"\n")
    ck readUiFrom(inner) == ""

  test "with no configuration on the walk, the user's own configuration answers":
    # The second place `configuredUiValue` looks, as `findConfig` does: when
    # nothing from the working directory up to the root holds a file, the one
    # in the user's config directory (`userConfigDir`, which follows
    # `CODETRACER_HOME`) is THE configuration.
    #
    # This case WRITES that file, so only where it is a test's own: under the
    # scratch `CODETRACER_HOME` every test program is given
    # (`test_support/state_isolation`). Anything already there is put back.
    let userConfig = userConfigDir / configPath
    let isolated = codetracerHomeIsTestScratch(codetracerHome()) and
                   userConfigDir == ctHomeArea(chaConfig)
    checkpoint("userConfigDir: " & userConfigDir & "  CODETRACER_HOME: " &
               codetracerHome())
    ck isolated
    if isolated:
      let project = scratch / "user-config" / "project"
      createDir(project)
      let hadDir = dirExists(userConfigDir)
      let hadFile = fileExists(userConfig)
      let previous = if hadFile: readFile(userConfig) else: ""
      createDir(userConfigDir)
      writeFile(userConfig, "ui: gpui\n")
      try:
        # The walk must really find nothing, or this would be the NEAREST
        # case again.
        let onTheWalk = configFilesOnTheWalk(project)
        checkpoint("configuration files on the walk: " & $onTheWalk)
        ck onTheWalk.len == 0
        ck readUiFrom(project) == "gpui"
        # THE CONTROL: a file on the walk, even one with no `ui` key, is THE
        # configuration, and the user's is not read for a missing key.
        writeConfig(project, "theme: \"x\"\n")
        ck readUiFrom(project) == ""
      finally:
        if hadFile: writeFile(userConfig, previous) else: removeFile(userConfig)
        if not hadDir: removeDir(userConfigDir)

  test "reading the configuration creates nothing and rewrites nothing":
    # `common/config.loadConfig` — the ordinary loader — CREATES
    # `~/.config/codetracer/` and COPIES the default config in, and on a parse
    # failure it REPLACES the user's file. §3.1 puts this read before any of
    # that, so it must have no effect at all. Asserted on a directory holding a
    # file this reader cannot parse.
    let dir = scratch / "no-side-effects"
    createDir(dir)
    let body = "this: is: not: yaml:\n\t- [\n"
    writeFile(dir / configPath, body)
    var before: seq[string] = @[]
    for kind, path in walkDir(dir):
      before.add path.lastPathPart
    ck readUiFrom(dir) == ""
    var after: seq[string] = @[]
    for kind, path in walkDir(dir):
      after.add path.lastPathPart
    ck after == before
    ck after.len == 1
    # Byte for byte: the file the reader could not use is the file that is
    # still there.
    ck readFile(dir / configPath) == body

suite "PLAT-1 §3: finding the component the handoff names":

  test "an explicit CODETRACER_TUI_BIN wins over everything":
    let pinned = scratch / "pinned-binary"
    writeFile(pinned, "#!/bin/sh\nexit 0\n")
    putEnv(tuiBinaryEnvVar, pinned)
    ck resolveTuiBinary("codetracer-tui") == pinned
    delEnv(tuiBinaryEnvVar)

  test "an installed component bundle is found through the launcher's roots":
    # THE REAL PACKAGING PRODUCER over the real capability file. A test that
    # assembled its own bundle would pass over a packaging script that had
    # stopped working — which is how the component would go missing in the
    # field while this stayed green.
    delEnv(tuiBinaryEnvVar)
    let componentsRoot = scratch / "components"
    let standIn = root / "src" / "build-debug-repro" / "bin" / "ct"
    if not fileExists(standIn):
      checkpoint("missing " & standIn & " — run `just build-once`")
    ck fileExists(standIn)
    let p = startProcess("/usr/bin/env",
                         args = @["bash", "-euo", "pipefail",
                                  root / "scripts" / "build-tui-component.sh",
                                  "--out-root", componentsRoot,
                                  "--tui-bin", standIn, "--link"],
                         options = {poStdErrToStdOut})
    let output = p.outputStream.readAll()
    let rc = p.waitForExit()
    p.close()
    checkpoint("build-tui-component.sh exit " & $rc & "\n" & output)
    ck rc == 0

    var bundle = ""
    for kind, path in walkDir(componentsRoot):
      if kind == pcDir: bundle = path
    ck bundle.len > 0
    ck bundle.lastPathPart.startsWith("codetracer-tui@")
    # BYTE FOR BYTE, so the lookup below is about the bundle the product ships.
    ck readFile(bundle / "capabilities") == readFile(shippedCaps)

    putEnv(componentsRootEnvVar, componentsRoot)
    let resolved = resolveTuiBinary("codetracer-tui")
    checkpoint("resolved: " & resolved)
    ck resolved == bundle / "bin" / "codetracer-tui"
    ck fileExists(resolved) or symlinkExists(resolved)

    # THE CONTROL: with the root emptied, the same call must not answer with
    # this bundle. Without it, "the bundle was found" is satisfied by any
    # arrangement that returns a path — including one that ignored the root.
    let emptyRoot = scratch / "components-empty"
    createDir(emptyRoot)
    putEnv(componentsRootEnvVar, emptyRoot)
    let afterEmpty = resolveTuiBinary("codetracer-tui")
    checkpoint("with an empty root: '" & afterEmpty & "'")
    ck afterEmpty != bundle / "bin" / "codetracer-tui"
    delEnv(componentsRootEnvVar)

  test "CODETRACER_COMPONENT_DIR's own root is searched FIRST":
    # The launcher exports the bundle it execed; a component looking for a
    # SIBLING should look where it was itself found before it looks anywhere
    # else. Two roots, each holding a bundle, and the one named by
    # `CODETRACER_COMPONENT_DIR` must win.
    delEnv(tuiBinaryEnvVar)
    let standIn = root / "src" / "build-debug-repro" / "bin" / "ct"
    var roots: seq[string] = @[]
    for name in ["self-root", "other-root"]:
      let r = scratch / name
      let p = startProcess("/usr/bin/env",
                           args = @["bash", "-euo", "pipefail",
                                    root / "scripts" / "build-tui-component.sh",
                                    "--out-root", r, "--tui-bin", standIn,
                                    "--link"],
                           options = {poStdErrToStdOut})
      discard p.outputStream.readAll()
      ck p.waitForExit() == 0
      p.close()
      roots.add r
    putEnv(componentsRootEnvVar, roots[1])
    # No `CODETRACER_COMPONENT_DIR`: the override root answers.
    delEnv(componentDirEnvVar)
    ck resolveTuiBinary("codetracer-tui").startsWith(roots[1])
    # With it, the sibling root answers instead — the same call, one variable
    # apart, so this is about the variable rather than about the roots.
    putEnv(componentDirEnvVar, roots[0] / "codetracer-desktop@0.0.0")
    ck resolveTuiBinary("codetracer-tui").startsWith(roots[0])
    delEnv(componentDirEnvVar)
    delEnv(componentsRootEnvVar)

  test "nothing installed anywhere answers with the empty string":
    # "" rather than a bare filename, so the caller can report the component by
    # name instead of exec'ing something that does not exist and turning a
    # missing install into ENOENT.
    delEnv(tuiBinaryEnvVar)
    delEnv(componentDirEnvVar)
    let emptyRoot = scratch / "components-empty"
    createDir(emptyRoot)
    putEnv(componentsRootEnvVar, emptyRoot)
    let answer = resolveTuiBinary("codetracer-tui-that-does-not-exist")
    checkpoint("answer: '" & answer & "'")
    ck answer == ""
    delEnv(componentsRootEnvVar)

  test "a component that only PATH holds is found on PATH":
    # The LAST step of the one search order (`resolveComponentBinary`: an
    # override, an installed bundle, beside this binary, the developer build
    # tree, then `PATH`). Every earlier step is made to find nothing: an
    # override variable that is unset, an empty components root (which
    # replaces the user, system and distro levels), and a binary name no
    # install or build tree holds.
    const unsetOverride = "CODETRACER_PLAT1_TEST_UNSET_BIN"
    const component = "codetracer-plat1-path-only"
    let binName = "ct-plat1-path-only-" & $getCurrentProcessId()
    let pathDir = scratch / "path-only"
    createDir(pathDir)
    let onPath = pathDir / binName
    writeExecutable(onPath)
    let emptyRoot = scratch / "path-only-empty-root"
    createDir(emptyRoot)
    let nothingInstalled = @[(unsetOverride, ""), (componentDirEnvVar, ""),
                             (componentsPathEnvVar, ""),
                             (componentsRootEnvVar, emptyRoot)]
    withEnv(nothingInstalled & @[("PATH", pathDir & PathSep & getEnv("PATH"))]):
      let found = resolveComponentBinary(component, binName, unsetOverride)
      checkpoint("with " & pathDir & " on PATH: '" & found & "'")
      ck found == onPath
    # THE CONTROL: the same call with PATH as it was answers "", so the answer
    # above came from PATH and from no earlier step.
    withEnv(nothingInstalled):
      ck resolveComponentBinary(component, binName, unsetOverride) == ""

  test "a handoff plan resolves the binary of its OWN front-end":
    # `resolveHandoffBinary` is the one place a front-end picks its lookup.
    # Each front-end's override names a different file, so a plan resolved
    # with another front-end's lookup answers with that front-end's file.
    let tuiBin = scratch / "handoff-tui"
    let gpuiBin = scratch / "handoff-gpui"
    let zguiBin = scratch / "handoff-zgui"
    for path in [tuiBin, gpuiBin, zguiBin]:
      writeExecutable(path)
    withEnv([(tuiBinaryEnvVar, tuiBin), (gpuiBinaryEnvVar, gpuiBin),
             (zguiBinaryEnvVar, zguiBin)]):
      ck resolveHandoffBinary(handoffPlan(uiTui, "codetracer-tui")) == tuiBin
      ck resolveHandoffBinary(handoffPlan(uiGpui, "codetracer-gpui")) == gpuiBin
      ck resolveHandoffBinary(handoffPlan(uiZgui, "codetracer-zgui")) == zguiBin
      # A plan that hands nothing off names no binary, although every
      # override above is set.
      for plan in [UiPlan(kind: upkInProcess, frontEnd: uiGpui),
                   UiPlan(kind: upkRewrite, frontEnd: uiWebui),
                   UiPlan(kind: upkUsageError, frontEnd: uiTui,
                          message: "ct: refused")]:
        checkpoint("plan kind " & $plan.kind)
        ck resolveHandoffBinary(plan) == ""

  test "the scratch tree is removed":
    # Not a convenience: this suite writes bundles, symlinks and config files
    # under $TMPDIR, and a run that left them behind would make the next run's
    # walk-order cases depend on the previous one.
    setCurrentDir(originalDir)
    removeDir(scratch)
    ck not dirExists(scratch)

suite "PLAT-1 §3: the handoff becomes the component":

  test "the handoff execs the binary with EVERY remaining argument, the last included":
    # §3: the handoff "`exec`s it with the remaining arguments", and the last
    # of them is the trace of `ct replay --ui=tui <trace>`. The child (the
    # branch at the top of this file) execs `/bin/sh` with `HandoffArgs`, so
    # what the shell prints is the argument list `execHandoff` passed on.
    #
    # The child's temporary directory is this case's own (the scratch tree
    # is gone by now): what the child makes there at start-up
    # (`test_support/state_isolation`) is never removed by the process an
    # exec replaced it with, so it is removed here.
    let childTmp = getTempDir() / ("plat1-exec-handoff-" & $getCurrentProcessId())
    removeDir(childTmp)
    createDir(childTmp)
    let childEnv = newStringTable(modeCaseSensitive)
    for name, value in envPairs():
      childEnv[name] = value
    childEnv["TMPDIR"] = childTmp
    try:
      let p = startProcess(getAppFilename(), args = [ExecHandoffChildFlag],
                           env = childEnv, options = {poStdErrToStdOut})
      let output = p.outputStream.readAll()
      let rc = p.waitForExit()
      p.close()
      checkpoint("child exit " & $rc & ", output '" & output & "'")
      ck rc == 0
      ck output == HandoffSeen
    finally:
      removeDir(childTmp)

# A run of one case (`ct test`) leaves the tree the case above removes; this
# removes it, and is a no-op after that case.
removeDir(scratch)

whenEveryTestRan "assertion count":
  echo "CHECKS: " & $countedAssertions
  checkpoint("counted assertions: " & $countedAssertions)
  check countedAssertions == ExpectedAssertions
