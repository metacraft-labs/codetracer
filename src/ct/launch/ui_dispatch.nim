## ui_dispatch.nim — the EFFECT half of `--ui`. PLAT-1.
##
## Specification: `codetracer-specs/CLI/ct/ui-selection.md` §3.
##
## `ui_selection.nim` decides; this module does the three things a decision
## cannot do by itself: read the `ui` key out of the user's configuration file,
## find the component binary a handoff names, and `exec` it.
##
## ## WHY THIS IS NOT `common/config.loadConfig`
##
## §3.1: the `--ui` decision is taken before any configuration file is touched,
## and §5 nevertheless puts the configuration third in the resolution order.
## Those are reconciled by asking a much smaller question than `loadConfig`
## asks: `configuredUiValue` reads ONE top-level key and has no other effect.
## `loadConfig` parses the whole schema through NimYAML, and — on a first run or
## a schema mismatch — CREATES `~/.config/codetracer/`, COPIES the default
## config into it and REWRITES a config it could not parse. Doing any of that
## before deciding which front-end to start would be a side effect of asking a
## question, on a path whose whole budget is a handful of milliseconds.
##
## The narrow reader is only ever consulted when the flag and the environment
## have BOTH declined to answer (`ui_selection.uiNeedsConfig`), so
## `ct replay --ui=tui <trace>` reads no file at all.
##
## ## WHY THE KEY MUST BE AT COLUMN ZERO
##
## `src/config/default_config.yaml` already contains a `ui:` key — nested under
## `flow:`, where it selects the flow presentation and has nothing to do with a
## front-end. A reader that matched `ui:` anywhere would resolve every default
## installation to `--ui=parallel` and refuse to start. Column zero is what
## distinguishes a document's own key from a key inside a mapping, and
## `ui_dispatch_test.nim` asserts exactly that case against the shipped default
## config rather than against an invented fixture.

import std/[os, oserrors, strutils]

import ../ui_selection
import ../../common/config
import component_roots

when defined(posix):
  import std/posix
else:
  import std/osproc

# The component-root environment variables are part of this module's surface: a
# caller that resolves a handoff has to be able to say where it looked, and a
# test that isolates one has to be able to name the variable rather than spell
# it.
export ui_selection
export component_roots

const
  tuiBinaryEnvVar* = "CODETRACER_TUI_BIN"
    ## An explicit override for the terminal front-end's binary.
    ##
    ## It exists for the same reason `CODETRACER_COMPONENTS_ROOT` does: a
    ## developer running out of a checkout has no installed component bundle,
    ## and a test that needs the handoff to reach a KNOWN binary must be able to
    ## say which one without installing anything. It is checked first, so it
    ## also lets a user pin a build.

  gpuiBinaryEnvVar* = "CODETRACER_GPUI_BIN"
    ## PLAT-20. The same override for the GPUI front-end's binary, and the same
    ## reasons hold word for word.

  zguiBinaryEnvVar* = "CODETRACER_ZGUI_BIN"
    ## The same override for the zgui front-end's binary.

proc topLevelUiValue(file: string): tuple[declared: bool, value: string] =
  ## The first top-level (column zero) `ui` key in `file`: `declared` is
  ## whether there is one, `value` its value with quotes and a trailing
  ## comment removed ("" for an empty one). A file that does not exist or
  ## cannot be read declares nothing: it is not an answer to "which
  ## front-end", and refusing to start over it would make an unrelated
  ## mistake fatal to every command.
  var raw = ""
  try:
    if not fileExists(file):
      return
    raw = readFile(file)
  except CatchableError:
    return
  for line in raw.splitLines():
    # COLUMN ZERO ONLY — see the module header. `line[0]` is safe because an
    # empty line cannot start with 'u'.
    if not line.startsWith(UiConfigKey & ":"):
      continue
    var value = line[UiConfigKey.len + 1 .. ^1]
    let hash = value.find('#')
    if hash >= 0:
      value = value[0 ..< hash]
    value = value.strip()
    if value.len >= 2 and
       ((value[0] == '"' and value[^1] == '"') or
        (value[0] == '\'' and value[^1] == '\'')):
      value = value[1 ..< ^1]
    # The FIRST top-level `ui` key wins.
    return (declared: true, value: value)

proc configuredUiValue*(): string =
  ## §5's third layer: `ui = "<value>"` in the USER's configuration,
  ## `<config dir>/.config.yaml` (`common/config.userConfigFilePath`).
  ##
  ## Returns "" when the user has no configuration file, when it has no
  ## top-level `ui` key or an empty one ("no answer" rather than "the empty
  ## front-end"), or when anything at all goes wrong reading it.
  ##
  ## A `.config.yaml` found in or above the working directory is never
  ## consulted. `ct` is started from inside whatever checkout the user is
  ## looking at, and such a file can come with that checkout: it must not
  ## choose the front-end, and with it whether `ct` opens a local web server
  ## (`webui` is `ct host`). `ui` is a user-only setting
  ## (`common/user_only_settings`); `ignoredFolderUiSetting` finds a folder's
  ## `ui` so the caller can say it was ignored. Read WITHOUT `loadConfig`'s
  ## create-and-copy fallback, see the module header.
  try:
    topLevelUiValue(userConfigFilePath()).value
  except CatchableError, Defect:
    ""

proc ignoredFolderUiSetting*(): tuple[file, value: string] =
  ## The `ui` key that the `.config.yaml` `common/config.findConfig` would
  ## read for the working directory (the first one found walking up from
  ## it) declares, when that file is not the user's own: `configuredUiValue`
  ## never takes it, and the caller says so. `file` is "" when there is no
  ## such key. Reads only; creates and rewrites nothing.
  try:
    var current = getCurrentDir()
    while true:
      let candidate = current / configPath
      if fileExists(candidate):
        if isUserConfigFile(candidate):
          return
        let found = topLevelUiValue(candidate)
        if found.declared:
          return (file: candidate, value: found.value)
        # The walk stops at the first file found, as `findConfig`'s does.
        return
      let parent = current.parentDir
      if parent == current or parent.len == 0:
        return
      current = parent
  except CatchableError, Defect:
    return

proc ignoredFolderUiWarning*(): string =
  ## The line `ct` prints on stderr when the folder's configuration declares
  ## a non-empty `ui` that `configuredUiValue` did not take
  ## (`ignoredFolderUiSetting`); "" when there is none.
  let ignored = ignoredFolderUiSetting()
  if ignored.file.len == 0 or ignored.value.len == 0:
    return ""
  "warning: " & ignored.file & " sets `ui`, which only the user " &
    "configuration (" & userConfigFilePath() & ") may set; it is ignored"

proc resolveComponentBinary*(componentName, componentBin,
                             overrideEnvVar: string): string =
  ## Where a front-end component's binary is, in the order a component should
  ## look.
  ##
  ## Returns "" when nothing is found; the caller reports that by name rather
  ## than exec'ing a bare filename and letting `execv` produce ENOENT.
  ##
  ## **ONE FUNCTION, TWO FRONT-ENDS.** PLAT-20 added a second component
  ## (`codetracer-gpui`) and the obvious way to do that was to copy the four
  ## lookup steps below with one string changed — which is
  ## Verification-Harness-Traps §14 exactly: a second copy of a predicate that
  ## goes on agreeing with itself while its twin is broken, and the copy nobody
  ## mutates is the one that stays wrong. The search ORDER is the thing being
  ## specified (an explicit override, then an installed bundle, then a sibling
  ## of this binary, then the developer build tree, then `PATH`), and it must
  ## be one order rather than two.
  let override = getEnv(overrideEnvVar, "")
  if override.len > 0:
    return override

  let installed = findComponentBinary(componentName, componentBin)
  if installed.len > 0:
    return installed

  # Beside this binary, which is where a bundled desktop install puts it.
  try:
    let sibling = getAppDir() / componentBin
    if fileExists(sibling):
      return sibling
  except CatchableError, Defect:
    discard

  # The developer layout: `src/build-{debug,release}/bin/ct` is three levels
  # under the checkout, and `just build-tui` writes `build/bin/codetracer-tui`.
  try:
    let checkout = getAppDir().parentDir.parentDir.parentDir
    let devBuild = checkout / "build" / "bin" / componentBin
    if fileExists(devBuild):
      return devBuild
  except CatchableError, Defect:
    discard

  findExe(componentBin)

proc resolveTuiBinary*(componentBin: string): string =
  ## Where `codetracer-tui` is. A thin naming of `resolveComponentBinary`,
  ## kept because PLAT-1's suites and `codetracer.nim` call it by this name.
  resolveComponentBinary("codetracer-tui", componentBin, tuiBinaryEnvVar)

proc resolveGpuiBinary*(componentBin: string): string =
  ## Where `codetracer-gpui` is. PLAT-20.
  resolveComponentBinary("codetracer-gpui", componentBin, gpuiBinaryEnvVar)

proc resolveZguiBinary*(componentBin: string): string =
  ## Where `codetracer-zgui` is.
  resolveComponentBinary("codetracer-zgui", componentBin, zguiBinaryEnvVar)

proc resolveHandoffBinary*(plan: UiPlan): string =
  ## The binary a `upkHandoff` plan names, resolved.
  ##
  ## The dispatch on the front-end lives HERE rather than at the call site, so
  ## a third component front-end is one arm in one place rather than a second
  ## `if` in `codetracer.nim`. `componentName` on the plan is what decides,
  ## because that is the field the plan carries for exactly this purpose.
  if plan.kind != upkHandoff:
    return ""
  case plan.frontEnd
  of uiGpui: resolveGpuiBinary(plan.componentBin)
  of uiZgui: resolveZguiBinary(plan.componentBin)
  else: resolveTuiBinary(plan.componentBin)

proc execHandoff*(binary: string; args: seq[string]) {.noreturn.} =
  ## Become `binary`. §3: "for a value naming a different binary, `exec`s it
  ## with the remaining arguments."
  ##
  ## `execv` rather than a subprocess, and it is load-bearing rather than
  ## stylistic: `src/frontend/tui/main.nim` refuses to draw when stdout is not a
  ## terminal (`isatty` on fd 1, exit 3). A front-end spawned as a child with
  ## pipes would get exactly that refusal, so the terminal the launcher handed
  ## this process has to be inherited rather than re-created — the same reason
  ## `launch/electron.nim` uses `execv` and the same property
  ## `src/tests/launcher/test_real_launcher_exec.nim` reads back off a pty.
  when defined(posix):
    let argc = args.len + 1
    var argv = cast[cstringArray](alloc0((argc + 1) * sizeof(cstring)))
    argv[0] = binary.cstring
    for i, arg in args:
      argv[i + 1] = arg.cstring
    argv[argc] = nil
    discard execv(binary.cstring, argv)
    # `execv` returns only on failure.
    stderr.writeLine("ct: could not start '" & binary & "': " &
                     osErrorMsg(osLastError()))
    quit(1)
  else:
    # Windows has no `execv` with the semantics above; `osproc` inherits the
    # console handles, which is what the terminal front-end needs there.
    var process = startProcess(binary, args = args,
                               options = {poParentStreams})
    quit(waitForExit(process))
