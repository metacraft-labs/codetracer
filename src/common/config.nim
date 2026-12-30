## keep this in sync with types.nim Config def
## a file with config code for the c backend, used mostly by ui_data for repl/tests

import std / [ strutils, sequtils, streams, strformat, os ]
import json_serialization/std/tables, yaml
import .. / common / [paths, types, config_file_write, tool_lookup]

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
    style* {.defaultVal: "rail".}: string
      ## rail | nested | ide-full | compact (`editor_chrome_settings.GutterStyle`;
      ## the editor reads the word, this schema only has to accept it).
    showGitChanges* {.defaultVal: true.}: bool
    showDiagnostics* {.defaultVal: true.}: bool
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
    # The approved editor options (codetracer-pm
    # GUI/Editor-Configuration-Options.md §8.1; every key is documented in
    # Configuration/CodeTracer-Configuration.md §5.3). Parsed by
    # `viewmodels/editor_settings.applyEditorEntry`; declared here so the
    # strict NimYAML load accepts them.
    tabSize* {.defaultVal: 4.}: int
    insertSpaces* {.defaultVal: true.}: bool
    detectIndentation* {.defaultVal: true.}: bool
    cursorSurroundingLines* {.defaultVal: 0.}: int
    lineNumbers* {.defaultVal: "on".}: string
      ## on | off | relative
    renderWhitespace* {.defaultVal: "selection".}: string
      ## none | boundary | selection | trailing | all
    matchBrackets* {.defaultVal: "always".}: string
      ## always | near | never
    occurrencesHighlight* {.defaultVal: "singleFile".}: string
      ## off | singleFile

  AgentHarborConfigObj* = object
    ## The `agentHarbor:` block (codetracer-pm
    ## DeepReview/Agentic-Coding-Integration.md §6.8): the Agent Harbor server
    ## a worktree agent session is started on. An empty `baseUrl` means none
    ## is configured.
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
        style: "rail", showGitChanges: true, showDiagnostics: true,
        showFoldControls: "mouseover", highlightActiveLineNumber: true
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
      ),
      tabSize: 4, insertSpaces: true, detectIndentation: true,
      cursorSurroundingLines: 0, lineNumbers: "on",
      renderWhitespace: "selection", matchBrackets: "always",
      occurrencesHighlight: "singleFile"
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
    ## (`ct/launch/ui_dispatch.configuredUiValue`) because it runs
    ## before any configuration is loaded; but NimYAML loads this schema
    ## strictly, so a user who writes `ui: tui` into their config would
    ## otherwise fail to load, and `ct` would then run on the shipped
    ## default, ignoring every other setting in their file.  A setting the
    ## product publishes must be one its own schema accepts.
    ui* {.defaultVal: "".}:                               string

    ## The desktop's editor pane draws the shared editing core (the editor the
    ## terminal and the GPUI window use). On by default; `false` keeps Monaco.
    ## `CODETRACER_SHARED_EDITOR=0` / `=1` overrides it for one launch, and the
    ## command palette's "Developer: Toggle Shared Editor" switches an open
    ## window without a restart (codetracer-pm Editor-ViewModel.md §3.2a; the
    ## parity table is docs/shared-editor-parity.md).
    sharedEditor* {.defaultVal: true.}:                   bool

    ## What the desktop draws its docking layout with: `goldenlayout` (the
    ## default) or `native`, the shared docking core's own DOM renderer
    ## (`ui/native_dock`). Read once per window, when its layout is set up
    ## (`ui/layout_renderer_flag`); `CODETRACER_LAYOUT_RENDERER=goldenlayout` /
    ## `=native` overrides it for one launch. Any other value is GoldenLayout.
    ## Not `layout.renderer`: `layout` is already the layout's name, a string.
    layoutRenderer* {.defaultVal: "goldenlayout".}:      string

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

proc findUserConfig*(fileName = configPath): string =
  ## The user's own configuration file, `<user config dir>/<fileName>`
  ## (`$CODETRACER_HOME/config`, else `$XDG_CONFIG_HOME/codetracer`, else
  ## `~/.config/codetracer`), or "" when there is none.
  ##
  ## Settings come ONLY from there: no directory is ever searched
  ## from the working or opened folder upwards, so a `.config.yaml` that
  ## arrives with a checkout is neither read nor written.
  let path = userConfigDir / fileName
  if fileExists(path): path else: ""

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

proc withDiscoveredReplay(c: Config): Config =
  ## `c`, with `ct-native-replay` from `CODETRACER_CT_NATIVE_REPLAY_CMD`, or
  ## else from PATH, when the configuration names no rr backend of its own.
  ## A relative path in either is refused (`configuredTool`).
  result = c
  if result.rrBackend.path != "":
    result.rrBackend.path = configuredTool("rrBackend.path", result.rrBackend.path)
    if result.rrBackend.path == "":
      result.rrBackend.enabled = false
  else:
    const variable = "CODETRACER_CT_NATIVE_REPLAY_CMD"
    let named = getEnv(variable)
    let nativeReplayPath =
      if named.len > 0: configuredTool(variable, named)
      else: findTool("ct-native-replay")
    if nativeReplayPath != "" and fileExists(nativeReplayPath):
      result.rrBackend.enabled = true
      result.rrBackend.path = nativeReplayPath

proc configProblem*(file: string; e: ref Exception): string =
  ## Where and why `file` did not load: `<file>:<line>:<column>: <message>`
  ## for a YAML or schema error (NimYAML's message names the unknown key:
  ## `Unknown field: "style"`), `<file>: <message>` otherwise.
  if e of YamlLoadingError:
    let mark = (ref YamlLoadingError)(e).mark
    file & ":" & $mark.line & ":" & $mark.column & ": " & e.msg
  else:
    file & ": " & e.msg

proc loadConfig*(folder: string, inTest: bool): Config =
  ## The user's configuration (`findUserConfig`), created from the shipped
  ## default when absent. `folder` is NOT consulted: it is kept
  ## for the callers' signature only. The only file this proc ever writes is
  ## the default on a first run, when the user has no file yet.
  ##
  ## A user's file that does not load (broken YAML, or a key this schema
  ## does not know) is NEVER moved, overwritten or replaced: it is the
  ## user's, it may be a read-only link to a managed copy, and a key this
  ## build does not know may be one a newer build wrote. The file, the line
  ## and the reason are reported on stderr, and this run uses the shipped
  ## default, in memory only. When even the shipped default does not load,
  ## the run stops (exit 1) saying so; it never returns nil (e6753bb7).
  # ignore inTest from now: TODO eventually remove?
  discard folder
  var file = findUserConfig()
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
  # The user's settings are private: a file other users can read is
  # made 0600.
  discard tightenConfigFileMode(file)
  var raw = ""
  try:
    raw = readFile(file)
  except CatchableError as e:
    echo "error: ", e.msg
    quit(1)
  try:
    return parseConfig(raw).withDiscoveredReplay
  except CatchableError as e:
    stderr.writeLine "error: your CodeTracer configuration did not load: ",
                     configProblem(file, e)
    stderr.writeLine "  CodeTracer uses its default settings for this run. ",
                     file, " was not changed: correct or remove that entry ",
                     "to use your settings again."
  let defaultFile = configDir / defaultConfigPath
  try:
    return parseConfig(readFile(defaultFile)).withDiscoveredReplay
  except CatchableError as e:
    stderr.writeLine "error: the shipped default configuration did not load either: ",
                     configProblem(defaultFile, e)
    quit(1)
