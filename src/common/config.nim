## keep this in sync with types.nim Config def
## a file with config code for the c backend, used mostly by ui_data for repl/tests

import std / [ strutils, sequtils, streams, strformat, os, tables, times ]
import json_serialization/std/tables as jsontables, yaml
import .. / common / [paths, types, config_file_write, config_toml,
                      user_config_location]

export user_config_location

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
      ## rail | nested | ide-full | compact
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
    ## The `editor:` block: soft word wrap, indentation, line numbers,
    ## whitespace, scrollbar overview ruler, gutter, and status bar preferences.
    ## Every field carries a default so older config files still load cleanly.
    wordWrap* {.defaultVal: "off".}: string
      ## off | on | wordWrapColumn | bounded
    wordWrapColumn* {.defaultVal: 80.}: int
    wordWrapPersistence* {.defaultVal: "ephemeral".}: string
      ## ephemeral | persistent: whether View > Word Wrap is remembered
      ## across restarts.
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
      style: "rail",
      showGitChanges: true,
      showDiagnostics: true,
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
      tabSize: 4, insertSpaces: true, detectIndentation: true,
      cursorSurroundingLines: 0, lineNumbers: "on",
      renderWhitespace: "selection", matchBrackets: "always",
      occurrencesHighlight: "singleFile",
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
        showFoldControls: "mouseover",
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
    ## (`ct/launch/ui_dispatch.configuredUiValue`) because it runs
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

    ## What the desktop draws its docking layout with: `goldenlayout` (the
    ## default) or `native`, the shared docking core's own DOM renderer
    ## (`ui/native_dock`). Read once per window, when its layout is set up
    ## (`ui/layout_renderer_flag`); `CODETRACER_LAYOUT_RENDERER=goldenlayout` /
    ## `=native` overrides it for one launch. Any other value is GoldenLayout.
    ## Not `layout.renderer`: `layout` is already the layout's name, a string.
    layoutRenderer* {.defaultVal: "goldenlayout".}:      string

    ## Active base keymap / modal editing mode (`cua` | `vim` | `kakoune` | `emacs`),
    ## persisted in `config.toml` and synced live across front-ends (`CFG-AREQ3`).
    keymap* {.defaultVal: "cua".}:                       string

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

let tomlConfigPath* = "config.toml"

let testConfigPath* = ".config.yaml"

let defaultConfigPath* = "default_config.yaml"

let defaultTomlConfigPath* = "default_config.toml"

let defaultLayoutPath* = "default_layout.json"

let configDir* = codetracerPrefix / "config"

# `$CODETRACER_HOME/config`, else `$XDG_CONFIG_HOME/codetracer`, else
# `~/.config/codetracer` (`ct_home.ctConfigDir`).
let userConfigDir* = ctConfigDir()
let userLayoutDir* = ctConfigDir()

proc userTomlConfigFilePath*: string =
  ## Absolute path to the user's primary TOML configuration file (`CFG-AREQ2`):
  ## `user_config_location.userConfigTomlFile`.
  userConfigTomlFile()

proc userConfigFilePath*: string =
  ## The user's active configuration file: `config.toml` when present (or
  ## when neither exists yet), falling back to the legacy `.config.yaml`.
  let existing = existingUserConfigFile()
  if existing.len > 0: existing else: userConfigTomlFile()

proc defaultConfigObject*(): ConfigObject =
  ## Shipped defaults matching `src/config/default_config.toml`.
  ConfigObject(
    theme: "default_dark",
    version: "0.1alpha",
    flow: FlowConfigObjWrapper(
      enabled: true,
      ui: "parallel",
      FlowUI: FlowParallel
    ),
    callArgs: true,
    history: true,
    repl: true,
    trace: true,
    default: "",
    calltrace: true,
    layout: "default_layout",
    telemetry: false,
    test: false,
    debug: true,
    events: true,
    bindings: initTable[string, string](),
    shortcutMap: ShortcutMap(),
    defaultBuild: "",
    showMinimap: true,
    traceSharing: TraceSharingConfigObj(enabled: true),
    rrBackend: RRBackendConfig(enabled: false, path: ""),
    skipInstall: true,
    vcs: VcsConfigObj(fileClickOpensFullFile: false),
    build: BuildPaneConfigObj(autoReveal: true, autoDismissOnSuccess: true),
    editor: EditorConfigObj(
      wordWrap: "off", wordWrapColumn: 80, wordWrapPersistence: "ephemeral",
      tabSize: 4, insertSpaces: true, detectIndentation: true,
      cursorSurroundingLines: 0, lineNumbers: "on",
      renderWhitespace: "selection", matchBrackets: "always",
      occurrencesHighlight: "singleFile",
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
      lowLevel: EditorLowLevelConfigObj(demangleNimIdentifiers: true)
    ),
    window: WindowConfigObj(initial: "maximized", width: 1900, height: 1400),
    newTracePolicy: "tab",
    ui: "",
    sharedEditor: true,
    layoutRenderer: "goldenlayout",
    keymap: "cua",
    agentHarbor: AgentHarborConfigObj(),
    autoHide: AutoHideConfigObj(leftMinimal: false, rightMinimal: false)
  )

proc rrBackendMissingGuidanceLines*: seq[string] =
  ## Standard guidance for missing rr backend installations, including the user config path.
  let configFile = userConfigFilePath()
  @[
    "This functionality requires a ct-native-replay installation.",
    fmt"To fix this issue either add ct-native-replay to your PATH or open {configFile} and set:",
    "[rrBackend]",
    "enabled = true",
    "path = \"<ct-native-replay binary or AppImage location>\"",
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

proc findConfigAny*(): string =
  ## The configuration file to load (SEC-895): the user's own
  ## (`user_config_location.existingUserConfigFile`), never one found in or
  ## above a folder. "" when the user has none yet.
  existingUserConfigFile()

proc findUserConfig*(): string =
  ## The user's own configuration file (SEC-895); one name for
  ## `user_config_location.existingUserConfigFile`.
  existingUserConfigFile()

var configLoadWarnings*: seq[string]
  ## What the last `parseConfigToml` ignored (unknown keys), for callers that
  ## want to show it; `loadConfig` prints it on stderr.

proc applyTomlKey(cfg: var ConfigObject; key: string; v: TomlValue) =
  case key
  of "theme": cfg.theme = v.asString(cfg.theme)
  of "version": cfg.version = v.asString(cfg.version)
  of "callArgs": cfg.callArgs = v.asBool(cfg.callArgs)
  of "history": cfg.history = v.asBool(cfg.history)
  of "repl": cfg.repl = v.asBool(cfg.repl)
  of "trace": cfg.trace = v.asBool(cfg.trace)
  of "default": cfg.default = v.asString(cfg.default)
  of "calltrace": cfg.calltrace = v.asBool(cfg.calltrace)
  of "layout": cfg.layout = v.asString(cfg.layout)
  of "telemetry": cfg.telemetry = v.asBool(cfg.telemetry)
  of "test": cfg.test = v.asBool(cfg.test)
  of "debug": cfg.debug = v.asBool(cfg.debug)
  of "events": cfg.events = v.asBool(cfg.events)
  of "defaultBuild": cfg.defaultBuild = v.asString(cfg.defaultBuild)
  of "showMinimap": cfg.showMinimap = v.asBool(cfg.showMinimap)
  of "skipInstall": cfg.skipInstall = v.asBool(cfg.skipInstall)
  of "newTracePolicy": cfg.newTracePolicy = v.asString(cfg.newTracePolicy)
  of "ui": cfg.ui = v.asString(cfg.ui)
  of "sharedEditor": cfg.sharedEditor = v.asBool(cfg.sharedEditor)
  of "layoutRenderer": cfg.layoutRenderer = v.asString(cfg.layoutRenderer)
  of "keymap": cfg.keymap = v.asString(cfg.keymap)
  of "flow.enabled": cfg.flow.enabled = v.asBool(cfg.flow.enabled)
  of "flow.ui":
    cfg.flow.ui = v.asString(cfg.flow.ui)
    case cfg.flow.ui
    of "inline": cfg.flow.FlowUI = FlowInline
    of "multiline": cfg.flow.FlowUI = FlowMultiline
    else: cfg.flow.FlowUI = FlowParallel
  of "window.initial": cfg.window.initial = v.asString(cfg.window.initial)
  of "window.width": cfg.window.width = v.asInt(cfg.window.width)
  of "window.height": cfg.window.height = v.asInt(cfg.window.height)
  of "autoHide.leftMinimal": cfg.autoHide.leftMinimal = v.asBool(cfg.autoHide.leftMinimal)
  of "autoHide.rightMinimal": cfg.autoHide.rightMinimal = v.asBool(cfg.autoHide.rightMinimal)
  of "vcs.fileClickOpensFullFile": cfg.vcs.fileClickOpensFullFile = v.asBool(cfg.vcs.fileClickOpensFullFile)
  of "build.autoReveal": cfg.build.autoReveal = v.asBool(cfg.build.autoReveal)
  of "build.autoDismissOnSuccess": cfg.build.autoDismissOnSuccess = v.asBool(cfg.build.autoDismissOnSuccess)
  of "traceSharing.enabled": cfg.traceSharing.enabled = v.asBool(cfg.traceSharing.enabled)
  of "traceSharing.baseUrl": cfg.traceSharing.baseUrl = v.asString(cfg.traceSharing.baseUrl)
  of "traceSharing.getUploadUrlApi": cfg.traceSharing.getUploadUrlApi = v.asString(cfg.traceSharing.getUploadUrlApi)
  of "traceSharing.downloadApi": cfg.traceSharing.downloadApi = v.asString(cfg.traceSharing.downloadApi)
  of "traceSharing.deleteApi": cfg.traceSharing.deleteApi = v.asString(cfg.traceSharing.deleteApi)
  of "rrBackend.enabled": cfg.rrBackend.enabled = v.asBool(cfg.rrBackend.enabled)
  of "rrBackend.path": cfg.rrBackend.path = v.asString(cfg.rrBackend.path)
  of "agentHarbor.baseUrl": cfg.agentHarbor.baseUrl = v.asString(cfg.agentHarbor.baseUrl)
  of "agentHarbor.apiKey": cfg.agentHarbor.apiKey = v.asString(cfg.agentHarbor.apiKey)
  of "agentHarbor.agent": cfg.agentHarbor.agent = v.asString(cfg.agentHarbor.agent)
  of "agentHarbor.agentArgs": cfg.agentHarbor.agentArgs = v.asStringSeq()
  of "agentHarbor.model": cfg.agentHarbor.model = v.asString(cfg.agentHarbor.model)
  of "editor.wordWrap": cfg.editor.wordWrap = v.asString(cfg.editor.wordWrap)
  of "editor.wordWrapColumn": cfg.editor.wordWrapColumn = v.asInt(cfg.editor.wordWrapColumn)
  of "editor.wordWrapPersistence": cfg.editor.wordWrapPersistence = v.asString(cfg.editor.wordWrapPersistence)
  of "editor.tabSize": cfg.editor.tabSize = v.asInt(cfg.editor.tabSize)
  of "editor.insertSpaces": cfg.editor.insertSpaces = v.asBool(cfg.editor.insertSpaces)
  of "editor.detectIndentation": cfg.editor.detectIndentation = v.asBool(cfg.editor.detectIndentation)
  of "editor.cursorSurroundingLines": cfg.editor.cursorSurroundingLines = v.asInt(cfg.editor.cursorSurroundingLines)
  of "editor.lineNumbers": cfg.editor.lineNumbers = v.asString(cfg.editor.lineNumbers)
  of "editor.renderWhitespace": cfg.editor.renderWhitespace = v.asString(cfg.editor.renderWhitespace)
  of "editor.matchBrackets": cfg.editor.matchBrackets = v.asString(cfg.editor.matchBrackets)
  of "editor.occurrencesHighlight": cfg.editor.occurrencesHighlight = v.asString(cfg.editor.occurrencesHighlight)
  of "editor.scrollbar.visibility": cfg.editor.scrollbar.visibility = v.asString(cfg.editor.scrollbar.visibility)
  of "editor.scrollbar.overviewRuler.enabled": cfg.editor.scrollbar.overviewRuler.enabled = v.asBool(cfg.editor.scrollbar.overviewRuler.enabled)
  of "editor.scrollbar.overviewRuler.lanes": cfg.editor.scrollbar.overviewRuler.lanes = v.asInt(cfg.editor.scrollbar.overviewRuler.lanes)
  of "editor.scrollbar.overviewRuler.showDiagnostics": cfg.editor.scrollbar.overviewRuler.showDiagnostics = v.asBool(cfg.editor.scrollbar.overviewRuler.showDiagnostics)
  of "editor.scrollbar.overviewRuler.showGitChanges": cfg.editor.scrollbar.overviewRuler.showGitChanges = v.asBool(cfg.editor.scrollbar.overviewRuler.showGitChanges)
  of "editor.scrollbar.overviewRuler.showExecutionLine": cfg.editor.scrollbar.overviewRuler.showExecutionLine = v.asBool(cfg.editor.scrollbar.overviewRuler.showExecutionLine)
  of "editor.scrollbar.overviewRuler.showBreakpoints": cfg.editor.scrollbar.overviewRuler.showBreakpoints = v.asBool(cfg.editor.scrollbar.overviewRuler.showBreakpoints)
  of "editor.scrollbar.overviewRuler.showSearchMatches": cfg.editor.scrollbar.overviewRuler.showSearchMatches = v.asBool(cfg.editor.scrollbar.overviewRuler.showSearchMatches)
  of "editor.scrollbar.overviewRuler.showCursor": cfg.editor.scrollbar.overviewRuler.showCursor = v.asBool(cfg.editor.scrollbar.overviewRuler.showCursor)
  of "editor.gutter.style": cfg.editor.gutter.style = v.asString(cfg.editor.gutter.style)
  of "editor.gutter.showGitChanges": cfg.editor.gutter.showGitChanges = v.asBool(cfg.editor.gutter.showGitChanges)
  of "editor.gutter.showDiagnostics": cfg.editor.gutter.showDiagnostics = v.asBool(cfg.editor.gutter.showDiagnostics)
  of "editor.gutter.showFoldControls": cfg.editor.gutter.showFoldControls = v.asString(cfg.editor.gutter.showFoldControls)
  of "editor.gutter.highlightActiveLineNumber": cfg.editor.gutter.highlightActiveLineNumber = v.asBool(cfg.editor.gutter.highlightActiveLineNumber)
  of "editor.statusBar.visible": cfg.editor.statusBar.visible = v.asBool(cfg.editor.statusBar.visible)
  of "editor.statusBar.compact": cfg.editor.statusBar.compact = v.asBool(cfg.editor.statusBar.compact)
  of "editor.statusBar.showDiagnostics": cfg.editor.statusBar.showDiagnostics = v.asBool(cfg.editor.statusBar.showDiagnostics)
  of "editor.statusBar.showCursorPosition": cfg.editor.statusBar.showCursorPosition = v.asBool(cfg.editor.statusBar.showCursorPosition)
  of "editor.statusBar.showDebugPosition": cfg.editor.statusBar.showDebugPosition = v.asBool(cfg.editor.statusBar.showDebugPosition)
  of "editor.statusBar.showGitBranch": cfg.editor.statusBar.showGitBranch = v.asBool(cfg.editor.statusBar.showGitBranch)
  of "editor.statusBar.showLanguage": cfg.editor.statusBar.showLanguage = v.asBool(cfg.editor.statusBar.showLanguage)
  of "editor.statusBar.showEncoding": cfg.editor.statusBar.showEncoding = v.asBool(cfg.editor.statusBar.showEncoding)
  of "editor.statusBar.showIndentation": cfg.editor.statusBar.showIndentation = v.asBool(cfg.editor.statusBar.showIndentation)
  of "editor.statusBar.showLineEndings": cfg.editor.statusBar.showLineEndings = v.asBool(cfg.editor.statusBar.showLineEndings)
  of "editor.statusBar.showWordWrap": cfg.editor.statusBar.showWordWrap = v.asBool(cfg.editor.statusBar.showWordWrap)
  of "editor.statusBar.showKeymapMode": cfg.editor.statusBar.showKeymapMode = v.asBool(cfg.editor.statusBar.showKeymapMode)
  of "editor.lowLevel.demangleNimIdentifiers": cfg.editor.lowLevel.demangleNimIdentifiers = v.asBool(cfg.editor.lowLevel.demangleNimIdentifiers)
  else:
    if key.startsWith("bindings."):
      cfg.bindings[key["bindings.".len .. ^1]] = v.asString()
    else:
      # Not a setting `ct` reads: another section a front end or a newer
      # CodeTracer owns (`[extensions]`, the sessions bar, ...). The file is
      # the user's and the Settings page keeps such keys, so `ct` ignores
      # them instead of declaring the whole file broken (and replacing it).
      configLoadWarnings.add "unknown configuration key ignored: " & key

proc parseConfigToml*(raw: string): Config =
  ## Parse a TOML configuration document (`config.toml`) against `ConfigObject`.
  ## Raises `ValueError` on syntax errors or unknown keys.
  let parsed = parseTomlConfig(raw)
  if not parsed.ok:
    raise newException(ValueError,
      fmt"config.toml line {parsed.errorLine}: {parsed.errorMessage}")
  var cfg = defaultConfigObject()
  configLoadWarnings = @[]
  for k, v in parsed.values:
    applyTomlKey(cfg, k, v)
  result = Config()
  result[] = cfg
  result.shortcutMap = initShortcutMap(cfg.bindings)

proc parseConfig*(raw: string): Config =
  ## Parse the text of a config file against the schema (supports both TOML and
  ## legacy YAML). Raises on a file the schema rejects; `loadConfig` owns what
  ## happens then.
  if isLikelyToml(raw):
    return parseConfigToml(raw)
  var config: ConfigObject
  var stream = newStringStream(raw)
  try:
    load(stream, config)
  finally:
    stream.close()
  result = Config()
  result[] = config
  result.shortcutMap = initShortcutMap(config.bindings)

proc loadConfig*(folder: string, inTest: bool): Config =
  ## The user's configuration (SEC-895: `user_config_location`). `folder` is
  ## NOT searched: a `config.toml` or `.config.yaml` in it or in any of its
  ## parents is neither read nor written. Kept as a parameter for the callers'
  ## signature only.
  # ignore inTest from now: TODO eventually remove?
  discard folder
  var file = findConfigAny()
  if file.len == 0:
    file = userTomlConfigFilePath()
    let defaultSrc =
      if fileExists(configDir / defaultTomlConfigPath):
        configDir / defaultTomlConfigPath
      else:
        configDir / defaultConfigPath
    # `config_file_write`: a `config.toml` the user links from dotfiles but
    # has not created yet (a dangling link into an existing directory) gets
    # the default THERE, and the link is kept.
    let installed = copyIntoConfigFile(defaultSrc, file)
    if not installed.ok:
      echo "error: ", installed.message
      quit(1)
  # The user's settings are private (SEC-895): a file other users can read is
  # made 0600.
  discard tightenConfigFileMode(file)
  var raw = ""
  try:
    raw = readFile(file)
  except CatchableError as e:
    echo "error: ", e.msg
    quit(1)
  try:
    var c = parseConfig(raw)
    for w in configLoadWarnings:
      stderr.writeLine "warning: ", file, ": ", w

    # Auto-discover ct-native-replay from PATH if not configured.
    if c.rrBackend.path == "":
      let nativeReplayPath = findExe("ct-native-replay")
      if nativeReplayPath != "":
        c.rrBackend.enabled = true
        c.rrBackend.path = nativeReplayPath

    return c
  except Exception as e:
    echo "ERROR: loading config: ", e.msg
    echo "  if the schema has changed, and you have an existing config file, you might get an error here"
    if not isUserConfigFile(file):
      # Defensive (SEC-895): only the user's own file is ever repaired. The
      # loader above reads nothing else, but a file that is not the user's
      # must never be overwritten with the defaults.
      echo "ERROR: ", file, " is not the user configuration; it was left untouched"
      quit(1)
    let isToml = file.endsWith(".toml") or isLikelyToml(raw)
    # A backup name of its own per repair, so an earlier backup is never
    # overwritten.
    let stampPart = $getTime().toUnix()
    let backupFilePath = userConfigDir / (
      if isToml: "backup_config-" & stampPart & ".toml"
      else: "backup_config-" & stampPart & ".yaml")
    let backup = copyIntoConfigFile(file, backupFilePath)
    if backup.ok:
      echo fmt"   for now we now have directly copied your existing config file to {backupFilePath}"
    else:
      echo "ERROR: couldn't backup your existing config file; error: ", backup.message
    let defaultSrc =
      if isToml and fileExists(configDir / defaultTomlConfigPath):
        configDir / defaultTomlConfigPath
      else:
        configDir / defaultConfigPath
    # In place, through any symlink: a stowed config file gets the default
    # content in its dotfiles copy and stays linked.
    let replaced = copyIntoConfigFile(defaultSrc, file)
    if replaced.ok:
      echo "  REPLACED with new up to date default config file"
    else:
      echo "ERROR: couldn't replace the config file: ", replaced.message
