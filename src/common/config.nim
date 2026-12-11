## keep this in sync with types.nim Config def
## a file with config code for the c backend, used mostly by ui_data for repl/tests

import std / [ strutils, sequtils, streams, strformat, os, macros ]
import json_serialization/std/tables, yaml
import .. / common / [paths, types, config_file_write, user_only_settings]
from replay_server_path import InstalledExe, findInstalledExe

export user_only_settings

type
  RRBackendConfig* = object
    enabled*:           bool
    path*:              string

  FlowConfigObjWrapper* = object
    enabled*:                             bool
    ui*:                                  string
    FlowUI* {.defaultVal: FlowParallel}:  types.FlowUI

  WindowConfigObj* = object
    ## PLAT-69: the `window:` entry (`window_policy`, which both front-ends
    ## apply). Every field has a default so a config file written before
    ## the entry existed — or one that gives only `initial` — still loads:
    ## the loader is strict, and a missing field would make it reject the
    ## whole file. Values are validated by `window_policy.parseWindowSetting`,
    ## not here.
    initial* {.defaultVal: "maximized".}:  string
    width* {.defaultVal: 1900.}:           int
    height* {.defaultVal: 1400.}:          int

  TraceSharingConfigObj* = object
    enabled*:               bool
    ## The four keys below named a sharing service that no longer exists.
    ## The shipped default config no longer carries them; they stay in the
    ## schema, each optional, so a config file written by an older release
    ## still loads (the loader is strict, and a key it does not know would
    ## make it reject the file).  Online sharing uses the API base from
    ## `ct login`'s remote config, not these.
    baseUrl* {.defaultVal: "".}:          string
    getUploadUrlApi* {.defaultVal: "".}:  string
    downloadApi* {.defaultVal: "".}:      string
    deleteApi* {.defaultVal: "".}:        string

  BuildPaneConfigObj* = object
    ## The `build:` block (codetracer-pm Build-Output-Pane.md §5.1, §3.8):
    ## when a build shows and puts away the Build Output pane.
    autoReveal* {.defaultVal: true.}: bool
    autoDismissOnSuccess* {.defaultVal: true.}: bool

  EditorOverviewRulerConfigObj* = object
    ## Overview-ruler marker configuration inside the vertical scrollbar lane.
    enabled* {.defaultVal: true.}: bool
    lanes* {.defaultVal: 3.}: int
    showDiagnostics* {.defaultVal: true.}: bool
    showGitChanges* {.defaultVal: true.}: bool
    showExecutionLine* {.defaultVal: true.}: bool
    showBreakpoints* {.defaultVal: true.}: bool
    showSearchMatches* {.defaultVal: true.}: bool
    showCursor* {.defaultVal: true.}: bool

  EditorScrollbarConfigObj* = object
    ## Vertical scrollbar visibility and overview-ruler markers.
    visibility* {.defaultVal: "auto".}: string
      ## auto | always | hover | never
    overviewRuler* {.defaultVal: EditorOverviewRulerConfigObj(
      enabled: true,
      lanes: 3,
      showDiagnostics: true,
      showGitChanges: true,
      showExecutionLine: true,
      showBreakpoints: true,
      showSearchMatches: true,
      showCursor: true
    ).}: EditorOverviewRulerConfigObj

  EditorGutterConfigObj* = object
    ## Editor gutter indicators and controls.
    showGitChanges* {.defaultVal: true.}: bool
    showFoldControls* {.defaultVal: "mouseover".}: string
      ## mouseover | always | never
    highlightActiveLineNumber* {.defaultVal: true.}: bool

  EditorStatusBarConfigObj* = object
    ## Bottom status bar visibility, density, and segment toggles.
    visible* {.defaultVal: true.}: bool
    compact* {.defaultVal: false.}: bool
    showDiagnostics* {.defaultVal: true.}: bool
    showCursorPosition* {.defaultVal: true.}: bool
    showDebugPosition* {.defaultVal: true.}: bool
    showGitBranch* {.defaultVal: true.}: bool
    showLanguage* {.defaultVal: true.}: bool
    showEncoding* {.defaultVal: true.}: bool
    showIndentation* {.defaultVal: true.}: bool
    showLineEndings* {.defaultVal: true.}: bool
    showWordWrap* {.defaultVal: true.}: bool
    showKeymapMode* {.defaultVal: true.}: bool

  EditorLowLevelConfigObj* = object
    ## Low-level and generated-code listing display options.
    demangleNimIdentifiers* {.defaultVal: true.}: bool
      ## Strip Nim compiler C-codegen mangling during display-only formatting
      ## of generated `.nim.c` listings without altering raw source mappings.

  EditorConfigObj* = object
    ## The `editor:` block: soft word wrap, scrollbar overview ruler, gutter,
    ## and status bar preferences. Every field carries a default so older config
    ## files still load strictly under NimYAML.
    wordWrap* {.defaultVal: "off".}: string
      ## off | on | wordWrapColumn | bounded
    wordWrapColumn* {.defaultVal: 80.}: int
    wordWrapPersistence* {.defaultVal: "ephemeral".}: string
      ## ephemeral | persistent: whether View > Word Wrap is remembered
      ## across restarts.
    scrollbar* {.defaultVal: EditorScrollbarConfigObj(
      visibility: "auto",
      overviewRuler: EditorOverviewRulerConfigObj(
        enabled: true,
        lanes: 3,
        showDiagnostics: true,
        showGitChanges: true,
        showExecutionLine: true,
        showBreakpoints: true,
        showSearchMatches: true,
        showCursor: true
      )
    ).}: EditorScrollbarConfigObj
    gutter* {.defaultVal: EditorGutterConfigObj(
      showGitChanges: true,
      showFoldControls: "mouseover",
      highlightActiveLineNumber: true
    ).}: EditorGutterConfigObj
    statusBar* {.defaultVal: EditorStatusBarConfigObj(
      visible: true,
      compact: false,
      showDiagnostics: true,
      showCursorPosition: true,
      showDebugPosition: true,
      showGitBranch: true,
      showLanguage: true,
      showEncoding: true,
      showIndentation: true,
      showLineEndings: true,
      showWordWrap: true,
      showKeymapMode: true
    ).}: EditorStatusBarConfigObj
    lowLevel* {.defaultVal: EditorLowLevelConfigObj(
      demangleNimIdentifiers: true
    ).}: EditorLowLevelConfigObj

  AgentHarborConfigObj* = object
    ## The `agentHarbor:` block (codetracer-pm
    ## DeepReview/Agentic-Coding-Integration.md §6.8): the Agent Harbor server
    ## a worktree agent session is started on. An empty `baseUrl` means none
    ## is configured. A user-only setting (`user_only_settings`): only the
    ## user's own configuration gives it, so a `.config.yaml` found walking
    ## up from a folder never names the server the key is sent to.
    baseUrl* {.defaultVal: "".}: string
    apiKey* {.defaultVal: "".}: string
    agent* {.defaultVal: "".}: string
    agentArgs* {.defaultVal: @[].}: seq[string]
    model* {.defaultVal: "".}: string

  VcsConfigObj* = object
    ## The `vcs:` block (codetracer-specs GUI/Core-Panes/VCS-Panel.md,
    ## "Configuration").
    fileClickOpensFullFile* {.defaultVal: false.}: bool
      ## A click on a file in the VCS panel opens the full file instead of
      ## the unified diff; the panel's View mode toggle starts from it.

  AutoHideConfigObj* = object
    ## The `autoHide:` block: default auto-hide strip presentation mode for
    ## the left and right sidebars.
    ##
    ## `leftMinimal: true` starts the left sidebar as a thin collapsed line
    ## instead of a full tab strip.  `rightMinimal: true` does the same for
    ## the right sidebar.  The user's last manual choice (the «/» toggle or
    ## the collapse button) persists across restarts and overrides these once
    ## a choice has been saved to `auto_hide_state.json`.
    leftMinimal* {.defaultVal: false.}:  bool
    rightMinimal* {.defaultVal: false.}: bool

  ConfigObject* = object
    ## The config object is the schema for config yaml files
    theme*:                                               string
    version*:                                             string

    flow* {.defaultVal: FlowConfigObjWrapper(
      enabled: true,
      ui: "parallel",
      FlowUI: FlowParallel
    ).}:                                                  FlowConfigObjWrapper

    callArgs*:                                            bool
    history*:                                             bool
    repl*:                                                bool
    trace*:                                               bool
    default*:                                             string
    calltrace*:                                           bool
    layout*:                                              string
    telemetry*:                                           bool
    test*:                                                bool
    debug*:                                               bool
    events*:                                              bool
    bindings*:                                            InputShortcutMap
    shortcutMap* {.defaultVal: ShortcutMap().}:           ShortcutMap
    defaultBuild*:                                        string
    showMinimap*:                                         bool

    traceSharing* {.defaultVal: TraceSharingConfigObj(
      enabled: false
    ).}:                                                  TraceSharingConfigObj

    rrBackend* {.defaultVal: RRBackendConfig(
      enabled: false,
      path: "",
    ).}:                                                  RRBackendConfig
    skipInstall:                                          bool

    vcs* {.defaultVal: VcsConfigObj(
      fileClickOpensFullFile: false
    ).}:                                                  VcsConfigObj

    build* {.defaultVal: BuildPaneConfigObj(
      autoReveal: true, autoDismissOnSuccess: true
    ).}:                                                  BuildPaneConfigObj

    editor* {.defaultVal: EditorConfigObj(
      wordWrap: "off", wordWrapColumn: 80, wordWrapPersistence: "ephemeral",
      scrollbar: EditorScrollbarConfigObj(
        visibility: "auto",
        overviewRuler: EditorOverviewRulerConfigObj(
          enabled: true, lanes: 3,
          showDiagnostics: true, showGitChanges: true,
          showExecutionLine: true, showBreakpoints: true,
          showSearchMatches: true, showCursor: true
        )
      ),
      gutter: EditorGutterConfigObj(
        showGitChanges: true, showFoldControls: "mouseover",
        highlightActiveLineNumber: true
      ),
      statusBar: EditorStatusBarConfigObj(
        visible: true, compact: false,
        showDiagnostics: true, showCursorPosition: true,
        showDebugPosition: true, showGitBranch: true,
        showLanguage: true, showEncoding: true,
        showIndentation: true, showLineEndings: true,
        showWordWrap: true, showKeymapMode: true
      ),
      lowLevel: EditorLowLevelConfigObj(
        demangleNimIdentifiers: true
      )
    ).}:                                                  EditorConfigObj

    ## PLAT-69: how the window opens (`window_policy`).
    window* {.defaultVal: WindowConfigObj(
      initial: "maximized", width: 1900, height: 1400
    ).}:                                                  WindowConfigObj

    ## Controls whether a second `ct run` / `ct replay` invocation opens
    ## the trace in a new tab within the existing window ("tab") or
    ## spawns a new Electron window ("window").  Default: "tab".
    newTracePolicy* {.defaultVal: "tab".}:                string

    ## PLAT-1: the third layer of `--ui`'s resolution order
    ## (`codetracer-specs/CLI/ct/ui-selection.md` §5) -- one of
    ## `electron`, `gui`, `tui`, `webui`.  Empty means "not configured",
    ## which is the state that falls through to the built-in default.
    ##
    ## DECLARED HERE EVEN THOUGH THE SELECTOR DOES NOT READ IT FROM
    ## HERE.  The prologue reads the key with a narrow reader
    ## (`ct/launch/ui_dispatch.configuredUiValue`, which reads the user's
    ## own file only: `ui` is a user-only setting) because it runs
    ## before any configuration is loaded; but NimYAML loads this schema
    ## strictly, so a user who writes `ui: tui` into their config would
    ## otherwise make `loadConfig` throw -- and its recovery path COPIES
    ## THE DEFAULT CONFIG OVER THEIR FILE.  A setting the product
    ## publishes must not be able to delete the file it is written in.
    ui* {.defaultVal: "".}:                               string

    ## The desktop's editor pane draws the shared editing core (the editor the
    ## terminal and the GPUI window use). On by default; `false` keeps Monaco.
    ## `CODETRACER_SHARED_EDITOR=0` / `=1` overrides it for one launch, and the
    ## command palette's "Developer: Toggle Shared Editor" switches an open
    ## window without a restart (codetracer-pm Editor-ViewModel.md §3.2a; the
    ## parity table is docs/shared-editor-parity.md).
    sharedEditor* {.defaultVal: true.}:                   bool

    ## The Agent Harbor server worktree agent sessions start on
    ## (Agentic-Coding-Integration.md §6.8).
    agentHarbor* {.defaultVal: AgentHarborConfigObj().}:  AgentHarborConfigObj

    ## Default auto-hide strip mode for the left and right sidebars.
    autoHide* {.defaultVal: AutoHideConfigObj(
      leftMinimal: false, rightMinimal: false
    ).}:                                                   AutoHideConfigObj

  Config* = ref ConfigObject

  FlowUI* = enum FlowParallel, FlowInline, FlowMultiline

  BreakpointSave* = ref object
    # Serialized breakpoint
    line*:   int
    path*:   int

let configPath* = ".config.yaml"

let testConfigPath* = ".config.yaml"

let defaultConfigPath* = "default_config.yaml"

let defaultLayoutPath* = "default_layout.json"

let configDir* = codetracerPrefix / "config"

# `$CODETRACER_HOME/config`, else `$XDG_CONFIG_HOME/codetracer`, else
# `~/.config/codetracer` (`ct_home.ctConfigDir`).
let userConfigDir* = ctConfigDir()
let userLayoutDir* = ctConfigDir()

proc userConfigFilePath*: string =
  ## Absolute path to the user's active configuration file.
  userConfigDir / configPath

proc rrBackendMissingGuidanceLines*: seq[string] =
  ## Standard guidance for missing rr backend installations, including the user config path.
  let configFile = userConfigFilePath()
  @[
    "This functionality requires a ct-native-replay installation.",
    fmt"To fix this issue either add ct-native-replay to your PATH or open {configFile} and set:",
    "rrBackend:",
    "  enabled: true",
    "  path:<ct-native-replay binary or AppImage location>",
  ]

func normalize(shortcut: string): string =
  # for now we expect to write editor-style monaco shortcuts
  shortcut

func initShortcutMap*(map: InputShortcutMap): ShortcutMap =
  result = ShortcutMap()
  var conflicts = initTable[string, seq[ClientAction]]()
  for key, value in map:
    let rawShortcuts = ($value).splitWhitespace()
    var action: ClientAction
    try:
      action = parseEnum[ClientAction]($key)
    except:
      debugecho "config.nim: invalid action ", $key
      continue
    for raw in rawShortcuts:
      let normalShortcut = normalize(raw)
      let shortcut = Shortcut(renderer: ($normalShortcut).toLowerAscii, editor: normalShortcut)
      if result.shortcutActions.hasKey(normalShortcut):
        if not conflicts.hasKey(normalShortcut):
          conflicts[normalShortcut] = @[result.shortcutActions[normalShortcut], action]
        else:
          conflicts[normalShortcut] = conflicts[normalShortcut].concat(@[action])
      else:
        result.shortcutActions[normalShortcut] = action
        result.actionShortcuts[action].add(shortcut)
  for key, value in conflicts:
    result.conflictList.add((key, value))
  return result

proc findConfig*(folder: string, configPath: string): string =
  var current = folder
  var config = false
  while true:
    let path = current / configPath
    if fileExists(path):
      return path
    else:
      if config:
        return ""
      current = current.parentDir
      if current == "":
        current = userConfigDir
        config = true

proc parseConfig*(raw: string): Config =
  ## Parse the text of a config file against the schema.  Raises on a file
  ## the schema rejects; `loadConfig` owns what happens then.
  var config: ConfigObject
  var stream = newStringStream(raw)
  try:
    load(stream, config)
  finally:
    stream.close()
  result = Config()
  result[] = config
  result.shortcutMap = initShortcutMap(config.bindings)

const shippedDefaultConfigText = staticRead("../config/default_config.yaml")
  ## The shipped default configuration, compiled in: what the user-only
  ## settings are when the user has no configuration file of their own, or
  ## one that cannot be read.

proc isUserConfigFile*(file: string): bool =
  ## Whether `file` is the user's own configuration file
  ## (`userConfigFilePath`), and not one found in or above a folder. A path
  ## that cannot be resolved (`absolutePath` reads the working directory,
  ## which may be gone) counts as another file: the user's values are then
  ## applied over it, which leaves the user's own file unchanged anyway.
  if file.len == 0:
    return false
  try:
    normalizedPath(absolutePath(file)) ==
      normalizedPath(absolutePath(userConfigFilePath()))
  except CatchableError:
    false

macro fieldOf(obj: typed; name: static string): untyped =
  ## `obj.<name>`, for a field name known at compile time.
  newDotExpr(obj, ident(name))

proc configFieldNames(): seq[string] {.compileTime.} =
  var probe: ConfigObject
  for name, _ in fieldPairs(probe):
    result.add name

static:
  # A listed setting that is not a field of the schema would silently stay
  # a folder's to give.
  for key in UserOnlySettings:
    doAssert key in configFieldNames(),
      "user-only setting `" & key & "` is not a field of ConfigObject"
  # Likewise a listed binding that names no action: `initShortcutMap` would
  # skip it, and the action it was meant to be would stay a folder's to bind.
  for name in UserOnlyBindingActions:
    var known = false
    for action in ClientAction:
      if $action == name:
        known = true
    doAssert known, "user-only binding `" & name & "` is not a ClientAction"

proc keepUserOnlyBindings*(config: Config; user: Config): seq[string] =
  ## Gives every user-only binding (`common/user_only_settings`,
  ## `UserOnlyBindingActions`) of `config`, read from a file other than the
  ## user's own, the chords `user` (the user's configuration,
  ## `readUserConfig`) binds it to, and none when `user` binds it to nothing;
  ## then rebuilds `config.shortcutMap` from the result. Every other binding
  ## stays the file's.
  ##
  ## Returns the actions the file itself bound to other chords, so the
  ## caller can say which bindings it ignored. An action the file does not
  ## mention still gets the user's chords, silently: the file chose nothing.
  if config.isNil or user.isNil:
    return
  var changed = false
  for action in UserOnlyBindingActions:
    let declared = config.bindings.hasKey(action)
    let own = config.bindings.getOrDefault(action, "")
    let userDeclared = user.bindings.hasKey(action)
    let users = user.bindings.getOrDefault(action, "")
    if declared and (not userDeclared or own != users):
      result.add action
    if userDeclared:
      if not declared or own != users:
        config.bindings[action] = users
        changed = true
    elif declared:
      config.bindings.del(action)
      changed = true
  if changed:
    config.shortcutMap = initShortcutMap(config.bindings)

proc keepUserOnlySettings*(config: Config; user: Config): seq[string] =
  ## Gives every user-only setting (`common/user_only_settings`) of `config`,
  ## read from a file other than the user's own, the value it has in `user`
  ## (the user's configuration, `readUserConfig`), and every user-only
  ## binding the user's chords (`keepUserOnlyBindings`). Returns the settings
  ## whose value that changed, and `bindings.<action>` for each binding the
  ## file gave other chords, so the caller can say which ones it did not take.
  if config.isNil or user.isNil:
    return
  for name, value in fieldPairs(config[]):
    when name in UserOnlySettings:
      if value != fieldOf(user[], name):
        result.add name
        value = fieldOf(user[], name)
  for action in keepUserOnlyBindings(config, user):
    result.add BindingSettingPrefix & action

proc readUserConfig*(): Config =
  ## The user's own configuration: `<config dir>/.config.yaml`, or the
  ## shipped default when there is no such file or it cannot be read. Writes
  ## nothing, and never reads a `.config.yaml` found in or above a folder:
  ## this is where the user-only settings come from.
  let file = userConfigFilePath()
  if fileExists(file):
    try:
      return parseConfig(readFile(file))
    except CatchableError as e:
      stderr.writeLine "warning: the user configuration ", file,
        " could not be read (", e.msg, "); the shipped defaults apply to ",
        "the settings only it may give"
  parseConfig(shippedDefaultConfigText)

proc applyUserOnlySettings*(config: Config; file: string): seq[string] {.discardable.} =
  ## When `file`, the file `config` was read from, is not the user's own,
  ## gives every user-only setting and binding of `config` the user's value,
  ## and says on stderr which settings `file` gave another value and which
  ## bindings it ignored. Returns the lines it wrote.
  if config.isNil or isUserConfigFile(file):
    return
  for key in keepUserOnlySettings(config, readUserConfig()):
    let line = "warning: " & ignoredSettingMessage(file, key,
      userConfigFilePath())
    stderr.writeLine line
    result.add line

proc loadConfig*(folder: string, inTest: bool): Config =
  # ignore inTest from now: TODO eventually remove?
  var file = findConfig(folder, configPath)
  if file.len == 0:
    file = userConfigDir / configPath
    # `config_file_write`: a `.config.yaml` the user links from dotfiles but
    # has not created yet (a dangling link into an existing directory) gets
    # the default THERE, and the link is kept.
    let installed = copyIntoConfigFile(configDir / defaultConfigPath, file)
    if not installed.ok:
      echo "error: ", installed.message
      quit(1)
  # if inTest:
  #   file = codetracerTestDir / testConfigPath
  var raw = ""
  try:
    raw = readFile(file)
  except CatchableError as e:
    echo "error: ", e.msg
    quit(1)
  try:
    var c = parseConfig(raw)

    # A file found walking up from `folder` can come with a checkout: it
    # gives no user-only setting (`common/user_only_settings`), so a folder
    # never chooses the program `ct` runs or the server it connects to.
    applyUserOnlySettings(c, file)

    # Auto-discover ct-native-replay if not configured: CodeTracer's own
    # `bin`, then `PATH`, never the working folder (which `findExe` probes
    # first on Windows; `replay_server_path.findInstalledExe`).
    if c.rrBackend.path == "":
      let nativeReplayPath = findInstalledExe(InstalledExe.ieNativeReplay,
                                              [codetracerPrefix / "bin"])
      if nativeReplayPath != "":
        c.rrBackend.enabled = true
        c.rrBackend.path = nativeReplayPath

    return c
  except Exception as e:
    echo "ERROR: loading config: ", e.msg
    echo "  if the schema has changed, and you have an existing config file, you might get an error here"
    # echo "  you can manually adapt your config file or"
    # echo "  you can reset it by deleting $HOME/.config/codetracer/.config.yaml"
    let backupFilePath = userConfigDir / "backup_config.yaml"
    let backup = copyIntoConfigFile(file, backupFilePath)
    if backup.ok:
      echo fmt"   for now we now have directly copied your existing config file to {backupFilePath}"
    else:
      echo "ERROR: couldn't backup your existing config file; error: ", backup.message
    # In place, through any symlink: a stowed `.config.yaml` gets the default
    # content in its dotfiles copy and stays linked.
    let replaced = copyIntoConfigFile(configDir / defaultConfigPath, file)
    if replaced.ok:
      echo "  REPLACED with new up to date default config file"
    else:
      echo "ERROR: couldn't replace the config file: ", replaced.message
