## viewmodels/settings_page_vm.nim — Headless ViewModel for CodeTracer's
## Settings virtual file tab (`CFG-AREQ1`..`CFG-AREQ4`).
##
## Owns:
## 1. Authoritative registry (`AllSettingDescriptors`) covering 100% of user
##    configuration keys in `src/common/config.nim` (mechanically verified by
##    `test_settings_page_vm.nim`'s coverage check).
## 2. Searchable category sidebar, typed setting values, validation, modified
##    state, and per-setting / reset-all actions.
## 3. Live bidirectional TOML synchronization (`config.toml`):
##    - UI edits apply comment-preserving updates via `common/config_toml` and
##      immediately bump `configRevision` + invoke runtime propagation hooks.
##    - External TOML edits reload live without resetting `activeCategory` or
##      `searchQuery`; malformed TOML surfaces a non-destructive diagnostic
##      banner (`tomlParseError`) while keeping the last valid values active.
## 4. Interactive **Keyboard Shortcuts** category (`CFG-AREQ3`):
##    - Interactive single- and multi-chord recording (`startRecordingShortcut`,
##      `feedRecordedKey`, `commitRecordedShortcut`, `cancelRecordingShortcut`).
##    - Live conflict detection over the active `KeymapRouter` (`canBothHold`)
##      with one-click `jumpToConflict`.
##    - Stepping preset loader (`codetracer`, `vscode`, `intellij`, `chorded`,
##      `none`) backed by `keybindings.json` `include` sets.
##    - Instant live switching of modal editing modes (`CUA`, `Vim`, `Kakoune`,
##      `Emacs`) without restarting CodeTracer.
##
## Pure: no DOM, no filesystem I/O, no clock. Compiles cleanly on C, JS, and
## wasm32 so Desktop/Web, GPUI, and TUI share one ViewModel.

import std/[algorithm, json, strutils, tables]

import isonim/core/[signals, computation, owner]
import isonim/viewmodel

import ../../../common/[config_toml, key_names]
import ./keybindings_json_edit
import ../keymap/[base_keymaps, binding_sets, context_keys, editing_keymap,
                  keymap_importers, keymap_router, operation_catalogue,
                  scope_path, user_keymap, when_expr]
import ./editor_chrome_settings
import ./word_wrap_setting

export config_toml, base_keymaps, keymap_router, editing_keymap,
       keybindings_json_edit

type
  SettingsCategoryId* = enum
    scAppearance = "appearance"
    scEditor = "editor"
    scEditorChrome = "editor-chrome"
    scDebugger = "debugger"
    scBuildVcs = "build-vcs"
    scAgentSharing = "agent-sharing"
    scKeyboardShortcuts = "keyboard-shortcuts"
    scAdvanced = "advanced"

  SettingsCategoryInfo* = object
    id*: SettingsCategoryId
    label*: string
    shortLabel*: string
    description*: string

  SettingValueKind* = enum
    svkBool = "bool"
    svkEnum = "enum"
    svkInt = "int"
    svkString = "string"
    svkStringList = "string-list"
    svkKeyValueMap = "key-value-map"

  SettingEnumOption* = object
    value*: string
    label*: string

  SettingDescriptor* = object
    key*: string
      ## Exact dotted key matching `src/common/config.nim` & `config.toml`.
    category*: SettingsCategoryId
    title*: string
    description*: string
    kind*: SettingValueKind
    defaultVal*: TomlValue
    options*: seq[SettingEnumOption]
    minInt*: int
    maxInt*: int
    secret*: bool
    readOnly*: bool

  SettingApplyMode* = enum
    ## When a change takes effect in THIS front end (`SettingsPageVM.liveKeys`
    ## / `unsupportedKeys`, set by the host): shown next to the setting, so
    ## the page never implies an effect the running app does not have.
    samLive = "live"
      ## Applied to the running app at once.
    samRestart = "restart"
      ## Saved now; read when CodeTracer (or the next window) starts.
    samUnsupported = "unsupported"
      ## Saved, but this front end does not implement the setting.

  SettingItemState* = object
    descriptor*: SettingDescriptor
    value*: TomlValue
    displayValue*: string
      ## `value` as a view shows it: a `secret` setting's value is masked
      ## (`maskedSecret`), never shown in clear text.
    isModified*: bool
    validationError*: string
    applyMode*: SettingApplyMode

  KeymapPresetInfo* = object
    id*: string
    label*: string
    description*: string

  ModalModeInfo* = object
    mode*: BaseKeymap
    id*: string
    label*: string
    description*: string

  ShortcutConflict* = object
    chordText*: string
    operation*: string
    label*: string
    whenText*: string
    source*: string
      ## "base" | "user"

  ShortcutRowState* = object
    operation*: string
    label*: string
    category*: string
    chordText*: string
    whenText*: string
    source*: string
      ## "base" | "user" | "preset" | "unbound"
    isCustom*: bool
    conflicts*: seq[ShortcutConflict]
    isRecording*: bool
    isHighlighted*: bool

  SettingsPageVM* = ref object of ViewModel
    # Navigation & filtering
    activeCategory*: Signal[SettingsCategoryId]
    searchQuery*: Signal[string]
    showModifiedOnly*: Signal[bool]

    # Backing TOML configuration state
    configFilePath*: Signal[string]
    tomlText*: Signal[string]
    tomlParseError*: Signal[string]
    validationErrors*: Signal[Table[string, string]]
    values*: Signal[Table[string, TomlValue]]
    configRevision*: Signal[int]
    lastChangedKey*: Signal[string]
    lastSyncNotice*: Signal[string]
    writeError*: Signal[string]
      ## Why the last save did not reach the disk ("" after a good one): the
      ## page shows it as an error banner instead of a "saved" state.
    configProblems*: Signal[seq[string]]
      ## Values in `config.toml` that are not valid for their setting (a bad
      ## enum, an out-of-range number, the wrong type): the default is used
      ## for each, and the page lists them.
    liveKeys*: Signal[seq[string]]
    unsupportedKeys*: Signal[seq[string]]
      ## Set by the host (`setApplyModes`): which settings the running front
      ## end applies at once, and which it does not implement at all.

    # Derived settings views
    visibleItems*: Memo[seq[SettingItemState]]
    modifiedCount*: Memo[int]
    categoryCounts*: Memo[Table[SettingsCategoryId, int]]

    # Keyboard Shortcuts & Modal Modes (`CFG-AREQ3`)
    router*: KeymapRouter
    baseKeymap*: Signal[BaseKeymap]
    activePreset*: Signal[string]
    keybindingsJsonText*: Signal[string]
    keybindingsFileExists*: Signal[bool]
      ## Whether `keybindingsJsonText` came from an existing file (the base a
      ## conditional write is checked against).
    keymapRevision*: Signal[int]
    keymapErrors*: Signal[seq[string]]
    recordingOperation*: Signal[string]
    recordedChords*: Signal[seq[string]]
    highlightedOperation*: Signal[string]
    shortcutRows*: Memo[seq[ShortcutRowState]]
    recordingConflicts*: Memo[seq[ShortcutConflict]]

    # Optional host/runtime propagation hooks (wired by Desktop/Web, GPUI, TUI)
    onConfigWrite*: proc(dottedKey: string; val: TomlValue;
                         fullToml: string): string
      ## Persist one key. Returns "" when written (or, for an asynchronous
      ## host, sent: it reports the outcome later with
      ## `reportConfigWriteResult`), else why it was not: the edit is then
      ## rolled back and `writeError` set.
    onRuntimeSettingChanged*: proc(dottedKey: string; val: TomlValue)
    onRuntimeReload*: proc(values: Table[string, TomlValue])
    onKeymapModeChanged*: proc(mode: BaseKeymap)
    onKeybindingsChanged*: proc(jsonText, presetId, baseText: string;
                                baseExists: bool): string
      ## Persist `keybindings.json`. `baseText` / `baseExists` are what the
      ## edit started from: the host writes only if the file still holds
      ## them (`config_file_write`'s stamp), so an external edit is never
      ## overwritten. Returns "" or why it was not written (then rolled back).
    onKeybindingsRefresh*: proc(): tuple[ok, exists: bool; text: string]
      ## The file's current text, read by the host before each shortcut edit
      ## so the edit starts from what is on disk. Optional.

const
  ShippedDefaultToml* = staticRead("../../../config/default_config.toml")

  DerivedConfigKeys* = @[
    "shortcutMap",
    "flow.FlowUI",
  ]
    ## Internal derived fields on `ConfigObject` that are computed at load time
    ## and are never serialized to `config.toml`.

  AllSettingsCategories*: array[SettingsCategoryId, SettingsCategoryInfo] = [
    scAppearance: SettingsCategoryInfo(
      id: scAppearance, label: "Appearance & Window", shortLabel: "Appearance",
      description: "Theme, window sizing, docking renderer, and auto-hide sidebars"),
    scEditor: SettingsCategoryInfo(
      id: scEditor, label: "Editor", shortLabel: "Editor",
      description: "Shared editor, word wrap, indentation, line numbers, and highlights"),
    scEditorChrome: SettingsCategoryInfo(
      id: scEditorChrome, label: "Scrollbar, Gutter & Status Bar", shortLabel: "Chrome",
      description: "Vertical scrollbar, overview ruler lanes, gutter style, and status bar segments"),
    scDebugger: SettingsCategoryInfo(
      id: scDebugger, label: "Debugger & Flow", shortLabel: "Debugger",
      description: "Omniscient flow overlay, replay panels, native rr backend, and trace policies"),
    scBuildVcs: SettingsCategoryInfo(
      id: scBuildVcs, label: "Build & VCS", shortLabel: "Build & VCS",
      description: "Default build command, Build Output auto-reveal, and VCS file click behavior"),
    scAgentSharing: SettingsCategoryInfo(
      id: scAgentSharing, label: "Agent Harbor & Sharing", shortLabel: "Agents",
      description: "Agent Harbor server, model settings, online trace sharing, and telemetry"),
    scKeyboardShortcuts: SettingsCategoryInfo(
      id: scKeyboardShortcuts, label: "Keyboard Shortcuts", shortLabel: "Shortcuts",
      description: "Interactive chord recording, conflict detection, presets, and Vim/Kakoune/Emacs/CUA modes"),
    scAdvanced: SettingsCategoryInfo(
      id: scAdvanced, label: "Advanced & Launch", shortLabel: "Advanced",
      description: "CLI UI selection, startup behavior, schema version, and legacy shortcut table"),
  ]

  AllKeymapPresets*: seq[KeymapPresetInfo] = @[
    KeymapPresetInfo(id: "codetracer", label: "CodeTracer Default",
      description: "Classic CodeTracer stepping (F8 Continue, F10 Over, F11 Into, F12 Out)"),
    KeymapPresetInfo(id: "vscode", label: "VS Code",
      description: "VS Code stepping (F5 Continue, F10 Over, F11 Into, Shift+F11 Out)"),
    KeymapPresetInfo(id: "intellij", label: "IntelliJ IDEA",
      description: "JetBrains stepping (F9 Continue, F8 Over, F7 Into, Shift+F8 Out, Ctrl+F2 Stop)"),
    KeymapPresetInfo(id: "chorded", label: "Browser-Safe Chorded",
      description: "Modifier-chorded stepping without function keys (Ctrl+Alt+G/O/S/T/X)"),
    KeymapPresetInfo(id: "none", label: "None (Toolbar Only)",
      description: "Unbinds stepping shortcuts so every function key stays free"),
  ]

  AllModalModes*: seq[ModalModeInfo] = @[
    ModalModeInfo(mode: bkCua, id: "cua", label: "CUA (VS Code)",
      description: "Standard non-modal editor shortcuts matching VS Code conventions"),
    ModalModeInfo(mode: bkVim, id: "vim", label: "Vim",
      description: "Modal Normal/Insert/Visual editing with Vim motions and navigation"),
    ModalModeInfo(mode: bkKakoune, id: "kakoune", label: "Kakoune",
      description: "Selection-first modal editing with Kakoune object-verb commands"),
    ModalModeInfo(mode: bkEmacs, id: "emacs", label: "Emacs",
      description: "Emacs chorded navigation, mark/kill-ring editing, and GUD stepping"),
  ]

proc opt(value, label: string): SettingEnumOption =
  SettingEnumOption(value: value, label: label)

proc boolDesc(key: string; cat: SettingsCategoryId; title, desc: string;
              def: bool): SettingDescriptor =
  SettingDescriptor(key: key, category: cat, title: title, description: desc,
                    kind: svkBool, defaultVal: tomlBool(def))

proc enumDesc(key: string; cat: SettingsCategoryId; title, desc, def: string;
              options: openArray[SettingEnumOption]): SettingDescriptor =
  SettingDescriptor(key: key, category: cat, title: title, description: desc,
                    kind: svkEnum, defaultVal: tomlStr(def), options: @options)

proc intDesc(key: string; cat: SettingsCategoryId; title, desc: string;
             def, minV, maxV: int): SettingDescriptor =
  SettingDescriptor(key: key, category: cat, title: title, description: desc,
                    kind: svkInt, defaultVal: tomlInt(def),
                    minInt: minV, maxInt: maxV)

proc strDesc(key: string; cat: SettingsCategoryId; title, desc, def: string;
             secret = false; readOnly = false): SettingDescriptor =
  SettingDescriptor(key: key, category: cat, title: title, description: desc,
                    kind: svkString, defaultVal: tomlStr(def),
                    secret: secret, readOnly: readOnly)

proc strListDesc(key: string; cat: SettingsCategoryId; title, desc: string): SettingDescriptor =
  SettingDescriptor(key: key, category: cat, title: title, description: desc,
                    kind: svkStringList, defaultVal: tomlStringArray([]))

proc buildSettingDescriptors(): seq[SettingDescriptor] =
  @[
    # --- Appearance & Window ---
    enumDesc("theme", scAppearance, "Color Theme",
      "Application color theme applied across all surfaces.",
      "default_dark", [
        opt("default_dark", "Default Dark"),
        opt("default_white", "Default Light"),
        opt("default_black", "Default Black"),
        opt("mac_classic", "Mac Classic"),
      ]),
    strDesc("layout", scAppearance, "Layout Profile",
      "Named layout JSON file loaded from the configuration directory.",
      "default_layout"),
    enumDesc("layoutRenderer", scAppearance, "Docking Layout Renderer",
      "Docking layout engine used by the desktop workspace.",
      "goldenlayout", [
        opt("goldenlayout", "GoldenLayout (Default)"),
        opt("native", "Native Shared Dock"),
      ]),
    enumDesc("window.initial", scAppearance, "Initial Window State",
      "Whether new CodeTracer windows start maximized or windowed.",
      "maximized", [
        opt("maximized", "Maximized"),
        opt("windowed", "Windowed"),
      ]),
    intDesc("window.width", scAppearance, "Window Width (px)",
      "Initial window width in pixels when windowed (minimum 1050).",
      1900, 1050, 7680),
    intDesc("window.height", scAppearance, "Window Height (px)",
      "Initial window height in pixels when windowed (minimum 600).",
      1400, 600, 4320),
    boolDesc("autoHide.leftMinimal", scAppearance, "Left Sidebar Minimal Auto-Hide",
      "Start the left auto-hide sidebar as a thin collapsed line instead of a full tab strip.",
      false),
    boolDesc("autoHide.rightMinimal", scAppearance, "Right Sidebar Minimal Auto-Hide",
      "Start the right auto-hide sidebar as a thin collapsed line instead of a full tab strip.",
      false),
    enumDesc("sessionsBar", scAppearance, "Session Tabs Bar Placement",
      "Where the native front ends draw the replay session tabs.",
      "bottom", [
        opt("bottom", "Bottom (Status Line)"),
        opt("top", "Top"),
        opt("panel", "Own Panel"),
      ]),
    enumDesc("sessionsBarOverflow", scAppearance, "Session Tabs Overflow",
      "What the session tabs bar does with tabs that do not fit on its line.",
      "rows", [
        opt("rows", "Extra Rows"),
        opt("popup", "Popup Behind +N"),
      ]),

    # --- Editor ---
    boolDesc("sharedEditor", scEditor, "Use Shared Editing Core",
      "Render the editor pane with CodeTracer's shared editing core instead of Monaco.",
      true),
    boolDesc("showMinimap", scEditor, "Show Minimap (Monaco)",
      "Display Monaco's code minimap when running with the legacy Monaco editor.",
      true),
    enumDesc("editor.wordWrap", scEditor, "Word Wrap",
      "Controls how long lines wrap inside the source editor.",
      "off", [
        opt("off", "Off"),
        opt("on", "On (Viewport Width)"),
        opt("wordWrapColumn", "Wrap at Column"),
        opt("bounded", "Bounded (Viewport & Column)"),
      ]),
    intDesc("editor.wordWrapColumn", scEditor, "Word Wrap Column",
      "Column width used by wordWrapColumn and bounded wrap modes.",
      80, 1, 500),
    enumDesc("editor.wordWrapPersistence", scEditor, "Word Wrap Toggle Persistence",
      "Whether View > Word Wrap toggles last for the session or persist across restarts.",
      "ephemeral", [
        opt("ephemeral", "Ephemeral (Session Only)"),
        opt("persistent", "Persistent Across Restarts"),
      ]),
    intDesc("editor.tabSize", scEditor, "Tab Size",
      "Number of columns per tab stop when measuring and rendering tabs.",
      4, 1, 16),
    boolDesc("editor.insertSpaces", scEditor, "Insert Spaces",
      "Insert spaces instead of tab characters when pressing Tab or indenting.",
      true),
    boolDesc("editor.detectIndentation", scEditor, "Detect Indentation",
      "Automatically detect tab size and spaces vs. tabs from each opened file.",
      true),
    intDesc("editor.cursorSurroundingLines", scEditor, "Cursor Surrounding Lines (Scrolloff)",
      "Minimum number of context lines kept above and below the caret.",
      0, 0, 100),
    enumDesc("editor.lineNumbers", scEditor, "Line Numbers",
      "Controls line-number presentation in the editor gutter.",
      "on", [
        opt("on", "On (Absolute)"),
        opt("relative", "Relative"),
        opt("off", "Off"),
      ]),
    enumDesc("editor.renderWhitespace", scEditor, "Render Whitespace",
      "Controls which whitespace characters draw subtle dot/arrow glyphs.",
      "selection", [
        opt("none", "None"),
        opt("boundary", "Boundary"),
        opt("selection", "Selection"),
        opt("trailing", "Trailing"),
        opt("all", "All"),
      ]),
    enumDesc("editor.matchBrackets", scEditor, "Highlight Matching Brackets",
      "Controls when matching bracket pairs are highlighted around the caret.",
      "always", [
        opt("always", "Always"),
        opt("near", "Near Caret"),
        opt("never", "Never"),
      ]),
    enumDesc("editor.occurrencesHighlight", scEditor, "Highlight Word Occurrences",
      "Highlight matching occurrences of the symbol under the caret in the active file.",
      "singleFile", [
        opt("singleFile", "Single File"),
        opt("off", "Off"),
      ]),
    boolDesc("editor.lowLevel.demangleNimIdentifiers", scEditor,
      "Demangle Nim Identifiers in Generated C",
      "Display readable Nim names in generated .nim.c listings without altering raw source coordinates.",
      true),

    # --- Scrollbar, Gutter & Status Bar ---
    enumDesc("editor.scrollbar.visibility", scEditorChrome, "Scrollbar Visibility",
      "When the editor vertical scrollbar is shown.",
      "auto", [
        opt("auto", "Auto"),
        opt("always", "Always"),
        opt("hover", "On Hover"),
        opt("never", "Never"),
      ]),
    boolDesc("editor.scrollbar.overviewRuler.enabled", scEditorChrome,
      "Overview Ruler Enabled",
      "Draw proportional marker ticks inside the vertical scrollbar lane.",
      true),
    intDesc("editor.scrollbar.overviewRuler.lanes", scEditorChrome,
      "Overview Ruler Lanes",
      "Number of vertical marker lanes inside the overview ruler (1 unified, 2 two-lane, 3 three-lane).",
      3, 1, 3),
    boolDesc("editor.scrollbar.overviewRuler.showDiagnostics", scEditorChrome,
      "Overview Ruler: Diagnostics",
      "Show error, warning, and info diagnostic ticks in the overview ruler.",
      true),
    boolDesc("editor.scrollbar.overviewRuler.showGitChanges", scEditorChrome,
      "Overview Ruler: Git Changes",
      "Show added, modified, and deleted VCS diff ticks in the overview ruler.",
      true),
    boolDesc("editor.scrollbar.overviewRuler.showExecutionLine", scEditorChrome,
      "Overview Ruler: Execution Line",
      "Show the active debug execution pointer tick in the overview ruler.",
      true),
    boolDesc("editor.scrollbar.overviewRuler.showBreakpoints", scEditorChrome,
      "Overview Ruler: Breakpoints & Tracepoints",
      "Show breakpoint and tracepoint ticks in the overview ruler.",
      true),
    boolDesc("editor.scrollbar.overviewRuler.showSearchMatches", scEditorChrome,
      "Overview Ruler: Search Matches",
      "Show find/search match ticks in the overview ruler.",
      true),
    boolDesc("editor.scrollbar.overviewRuler.showCursor", scEditorChrome,
      "Overview Ruler: Active Cursor",
      "Show the active caret position tick in the overview ruler.",
      true),
    enumDesc("editor.gutter.style", scEditorChrome, "Gutter Style",
      "Visual layout of breakpoints, git bars, diagnostics, and fold controls in the gutter.",
      "rail", [
        opt("rail", "Rail (Default)"),
        opt("nested", "Nested"),
        opt("ide-full", "IDE Full"),
        opt("compact", "Compact"),
      ]),
    boolDesc("editor.gutter.showGitChanges", scEditorChrome, "Gutter: Show Git Changes",
      "Display vertical VCS diff bars in the editor gutter.",
      true),
    boolDesc("editor.gutter.showDiagnostics", scEditorChrome, "Gutter: Show Diagnostics",
      "Display LSP diagnostic markers and quick-fix indicators in the editor gutter.",
      true),
    enumDesc("editor.gutter.showFoldControls", scEditorChrome, "Gutter: Fold Controls",
      "Controls when expanded code-folding chevrons appear in the gutter.",
      "mouseover", [
        opt("mouseover", "On Mouseover"),
        opt("always", "Always"),
        opt("never", "Never"),
      ]),
    boolDesc("editor.gutter.highlightActiveLineNumber", scEditorChrome,
      "Gutter: Highlight Active Line Number",
      "Emphasize the line number of the active caret line.",
      true),
    boolDesc("editor.statusBar.visible", scEditorChrome, "Status Bar Visible",
      "Show the global bottom status bar.",
      true),
    boolDesc("editor.statusBar.compact", scEditorChrome, "Compact Status Bar",
      "Use high-density compact height for the bottom status bar.",
      false),
    boolDesc("editor.statusBar.showDiagnostics", scEditorChrome, "Status Bar: Diagnostics",
      "Show diagnostic error/warning counts in the status bar.",
      true),
    boolDesc("editor.statusBar.showCursorPosition", scEditorChrome, "Status Bar: Cursor Position",
      "Show Ln/Col and selection count in the status bar.",
      true),
    boolDesc("editor.statusBar.showDebugPosition", scEditorChrome, "Status Bar: Debug Position",
      "Show active debug/replay state and step position in the status bar.",
      true),
    boolDesc("editor.statusBar.showGitBranch", scEditorChrome, "Status Bar: Git Branch",
      "Show the active Git branch and dirty marker in the status bar.",
      true),
    boolDesc("editor.statusBar.showLanguage", scEditorChrome, "Status Bar: Language",
      "Show the active file or trace language in the status bar.",
      true),
    boolDesc("editor.statusBar.showEncoding", scEditorChrome, "Status Bar: Encoding",
      "Show the active file encoding (UTF-8) in the status bar.",
      true),
    boolDesc("editor.statusBar.showIndentation", scEditorChrome, "Status Bar: Indentation",
      "Show active indentation policy (Spaces/Tabs) in the status bar.",
      true),
    boolDesc("editor.statusBar.showLineEndings", scEditorChrome, "Status Bar: Line Endings",
      "Show LF/CRLF line-ending style in the status bar.",
      true),
    boolDesc("editor.statusBar.showWordWrap", scEditorChrome, "Status Bar: Word Wrap",
      "Show soft word-wrap indicator in the status bar.",
      true),
    boolDesc("editor.statusBar.showKeymapMode", scEditorChrome, "Status Bar: Keymap Mode",
      "Show the active product and keymap/modal input mode in the status bar.",
      true),

    # --- Debugger & Flow ---
    boolDesc("flow.enabled", scDebugger, "Omniscient Flow Overlay",
      "Show inline runtime values directly alongside source lines during replay.",
      true),
    enumDesc("flow.ui", scDebugger, "Flow Layout Mode",
      "How inline runtime flow values are arranged next to source lines.",
      "parallel", [
        opt("parallel", "Parallel"),
        opt("inline", "Inline"),
        opt("multiline", "Multiline"),
      ]),
    enumDesc("newTracePolicy", scDebugger, "New Trace Open Policy",
      "Whether a second `ct run` / `ct replay` opens a tab or a new window.",
      "tab", [
        opt("tab", "New Tab in Existing Window"),
        opt("window", "New Window"),
      ]),
    boolDesc("calltrace", scDebugger, "Enable Call Trace",
      "Enable call trace collection and display.",
      true),
    boolDesc("callArgs", scDebugger, "Show Call Arguments",
      "Display call arguments and return values in Call Trace and Call Stack.",
      true),
    boolDesc("trace", scDebugger, "Enable Trace Feature",
      "Legacy trace feature flag preserved for compatibility.",
      true),
    boolDesc("events", scDebugger, "Enable Event Log",
      "Enable the Event Log panel and service.",
      true),
    boolDesc("history", scDebugger, "Enable History Feature",
      "Enable experimental navigation history features.",
      true),
    boolDesc("repl", scDebugger, "Enable REPL Panel",
      "Enable the interactive REPL prompt panel.",
      true),
    boolDesc("debug", scDebugger, "Enable Debug Diagnostics",
      "Enable verbose debug diagnostic logging.",
      true),
    boolDesc("rrBackend.enabled", scDebugger, "Enable Native Replay Backend (rr)",
      "Use the native ct-native-replay backend for native executables.",
      false),
    strDesc("rrBackend.path", scDebugger, "Native Replay Backend Path",
      "Path to the ct-native-replay binary or AppImage (empty = auto-discover on PATH).",
      ""),

    # --- Build & VCS ---
    strDesc("defaultBuild", scBuildVcs, "Default Build Command",
      "Fallback shell command used by the Build pane when a project declares no build task.",
      ""),
    boolDesc("build.autoReveal", scBuildVcs, "Auto-Reveal Build Output",
      "Automatically reveal the Build Output pane when a build starts.",
      true),
    boolDesc("build.autoDismissOnSuccess", scBuildVcs, "Auto-Dismiss Build Output on Success",
      "Hide the Build Output pane after a clean successful build.",
      true),
    boolDesc("vcs.fileClickOpensFullFile", scBuildVcs, "VCS File Click Opens Full File",
      "Open the full file instead of the unified diff when clicking a file in the VCS panel.",
      false),

    # --- Agent Harbor & Sharing ---
    strDesc("agentHarbor.baseUrl", scAgentSharing, "Agent Harbor Server URL",
      "Base URL of the Agent Harbor server for worktree agent sessions.",
      ""),
    strDesc("agentHarbor.apiKey", scAgentSharing, "Agent Harbor API Key",
      "API key sent to the configured Agent Harbor server.",
      "", secret = true),
    strDesc("agentHarbor.agent", scAgentSharing, "Agent Harbor Agent",
      "Default coding agent executable/profile started on Agent Harbor.",
      ""),
    strListDesc("agentHarbor.agentArgs", scAgentSharing, "Agent Harbor Agent Arguments",
      "Additional CLI arguments passed to the Agent Harbor coding agent."),
    strDesc("agentHarbor.model", scAgentSharing, "Agent Harbor Model",
      "Default LLM model selected for Agent Harbor sessions.",
      ""),
    boolDesc("traceSharing.enabled", scAgentSharing, "Enable Online Trace Sharing",
      "Allow uploading and downloading traces via `ct upload` / `ct download`.",
      true),
    strDesc("traceSharing.baseUrl", scAgentSharing, "Legacy Trace Sharing Base URL",
      "Retired sharing service URL retained for compatibility with older config files.",
      ""),
    strDesc("traceSharing.getUploadUrlApi", scAgentSharing, "Legacy Upload Endpoint",
      "Retired upload API path retained for compatibility.",
      ""),
    strDesc("traceSharing.downloadApi", scAgentSharing, "Legacy Download Endpoint",
      "Retired download API path retained for compatibility.",
      ""),
    strDesc("traceSharing.deleteApi", scAgentSharing, "Legacy Delete Endpoint",
      "Retired delete API path retained for compatibility.",
      ""),
    boolDesc("telemetry", scAgentSharing, "Enable Telemetry Log",
      "Enable diagnostic telemetry logging.",
      false),

    # --- Advanced & Launch ---
    enumDesc("ui", scAdvanced, "Default Front-End UI",
      "Front-end launched by `ct` when `--ui` is not specified.",
      "", [
        opt("", "Automatic (Built-In Default)"),
        opt("electron", "Desktop (Electron)"),
        opt("gui", "Native GPUI Window"),
        opt("tui", "Terminal (TUI)"),
        opt("webui", "Local Web UI"),
      ]),
    strDesc("default", scAdvanced, "Default Project Path",
      "Legacy default project path retained for compatibility.",
      ""),
    boolDesc("skipInstall", scAdvanced, "Skip First-Run Install",
      "Skip the first-run CLI/desktop integration prompt.",
      true),
    boolDesc("test", scAdvanced, "Test Mode Flag",
      "Internal test-harness flag (normally passed via `--in-test`).",
      false),
    strDesc("version", scAdvanced, "Configuration Schema Version",
      "Version label written in the configuration file.",
      "0.1alpha", readOnly = true),
    enumDesc("keymap", scKeyboardShortcuts, "Base Keymap / Modal Mode",
      "Active editing & navigation keymap persisted in config.toml (`cua`, `vim`, `kakoune`, `emacs`).",
      "cua", @[
        opt("cua", "CUA (VS Code)"),
        opt("vim", "Vim (Modal)"),
        opt("kakoune", "Kakoune (Modal)"),
        opt("emacs", "Emacs"),
      ]),
    SettingDescriptor(
      key: "bindings",
      category: scAdvanced,
      title: "Legacy Bindings Table",
      description: "Legacy shortcut table imported once into keybindings.json. Customize shortcuts interactively in the Keyboard Shortcuts category.",
      kind: svkKeyValueMap,
      defaultVal: tomlStr("Managed in Keyboard Shortcuts"),
      readOnly: true),
  ]

let AllSettingDescriptors* = buildSettingDescriptors()

proc descriptorByKey*(key: string): tuple[found: bool; desc: SettingDescriptor] =
  for d in AllSettingDescriptors:
    if d.key == key:
      return (true, d)
  (false, SettingDescriptor())

proc registeredSettingKeys*(): seq[string] =
  ## All dotted configuration keys exposed by `SettingsPageVM`.
  result = newSeqOfCap[string](AllSettingDescriptors.len)
  for d in AllSettingDescriptors:
    result.add d.key

# ---------------------------------------------------------------------------
# Internal helpers
# ---------------------------------------------------------------------------

proc defaultValuesTable(): Table[string, TomlValue] =
  result = initTable[string, TomlValue]()
  for d in AllSettingDescriptors:
    result[d.key] = d.defaultVal

proc validateValue*(desc: SettingDescriptor; val: TomlValue): string =
  case desc.kind
  of svkInt:
    let n = val.asInt()
    if n < desc.minInt or n > desc.maxInt:
      return desc.title & " must be between " & $desc.minInt & " and " & $desc.maxInt
  of svkEnum:
    let s = val.asString()
    var matched = false
    for o in desc.options:
      if o.value == s:
        matched = true
        break
    if not matched:
      var allowed: seq[string] = @[]
      for o in desc.options: allowed.add o.value
      return desc.title & " must be one of: " & allowed.join(", ")
  else:
    discard
  ""

const
  MaskedSecret* = "••••••••"
    ## What every view shows for a `secret` setting that has a value.

proc displayValueOf*(desc: SettingDescriptor; val: TomlValue): string =
  ## `val` as a view shows it. A `secret` setting is masked: its text never
  ## reaches a view (`MaskedSecret`, or "" when it is not set).
  if desc.secret:
    return (if val.asString().len > 0: MaskedSecret else: "")
  case val.kind
  of tvString: val.strVal
  of tvArray: val.asStringSeq().join(", ")
  else: formatTomlValue(val)

proc typeMatches(desc: SettingDescriptor; v: TomlValue): bool =
  case desc.kind
  of svkBool: v.kind == tvBool
  of svkInt: v.kind == tvInt
  of svkEnum, svkString: v.kind == tvString
  of svkStringList: v.kind == tvArray
  of svkKeyValueMap: true

proc valuesFromToml(tomlText: string): tuple[
    ok: bool; values: Table[string, TomlValue]; errorMsg: string;
    problems: seq[string]] =
  ## The settings `tomlText` gives, over the defaults. A value that is not
  ## valid for its setting (wrong type, unknown enum value, out of range) is
  ## NOT taken: the setting keeps its default and `problems` says why, so
  ## the page and the app agree on what is in effect.
  let parsed = parseTomlConfig(tomlText)
  if not parsed.ok:
    return (false, initTable[string, TomlValue](),
            "config.toml line " & $parsed.errorLine & ": " & parsed.errorMessage,
            newSeq[string]())
  var vals = defaultValuesTable()
  var problems: seq[string] = @[]
  var legacyBindingCount = 0
  for k, v in parsed.values:
    if k.startsWith("bindings."):
      inc legacyBindingCount
      continue
    let (found, desc) = descriptorByKey(k)
    if not found or desc.kind == svkKeyValueMap:
      continue
    if not typeMatches(desc, v):
      problems.add k & ": expected " & $desc.kind & ", found " &
        formatTomlValue(v) & " (using the default)"
      continue
    let err = validateValue(desc, v)
    if err.len > 0:
      problems.add k & ": " & err & " (found " & formatTomlValue(v) &
        "; using the default)"
      continue
    vals[k] = v
  vals["bindings"] = tomlStr(
    if legacyBindingCount > 0: $legacyBindingCount & " legacy entries (edit in Keyboard Shortcuts)"
    else: "Managed in Keyboard Shortcuts")
  (true, vals, "", problems)

proc detectActivePresetFromJson*(jsonText: string): string =
  ## Inspect `keybindings.json` text for a `"stepping:<id>"` include set.
  if jsonText.strip().len == 0:
    return "codetracer"
  try:
    let root = parseJson(stripJsonc(jsonText))
    if root.kind == JArray:
      for entry in root.elems:
        if entry.kind == JObject and entry.hasKey("include") and
           entry["include"].kind == JString:
          let incName = entry["include"].getStr
          if incName.startsWith("stepping:"):
            return incName["stepping:".len .. ^1]
  except CatchableError:
    discard
  "codetracer"

proc isBareModifierKey*(canonicalKey: string): bool =
  let k = canonicalKey.strip().toLowerAscii()
  k in ["ctrl", "control", "shift", "alt", "meta", "super", "cmd", "os", ""]

proc operationCategory*(opName: string): string =
  let dot = opName.find('.')
  if dot <= 0: return "General"
  let ns = opName[0 ..< dot]
  case ns
  of "debugger": "Debugger"
  of "editor": "Editor"
  of "layout": "Layout & Panes"
  of "navigation": "Navigation"
  of "find", "search": "Find & Search"
  of "build": "Build & Tasks"
  of "preferences": "Preferences"
  of "help": "Help"
  of "session": "Session"
  of "view": "View"
  of "flow": "Omniscient Flow"
  of "calltrace": "Call Trace"
  of "event-log": "Event Log"
  of "tests": "Tests"
  of "terminal": "Terminal"
  of "palette": "Command Palette"
  else: ns.capitalizeAscii()

const
  SteppingPresetOperations* = [
    "debugger.continue",
    "debugger.reverse-continue",
    "debugger.step-over",
    "debugger.reverse-step-over",
    "debugger.step-into",
    "debugger.reverse-step-into",
    "debugger.step-out",
    "debugger.reverse-step-out",
    "debugger.stop",
  ]

proc normalizedTable(t: string): string =
  ## Editing-core bindings carry `table == ""`, which belongs to `EditorTable`
  ## (never `GlobalTable`).
  if t.len == 0: EditorTable else: t

proc scopeCompatible(targetTable: string; targetCond: WhenExpr;
                     b: EditingBinding): bool =
  ## Two bindings conflict only when they live in the same keymap table
  ## (distinct pane/overlay/editor tables like `ChangesTable`, `ListTable`, and
  ## `EditorTable` never hold simultaneously) AND their `when` predicates can
  ## both be true.
  if targetTable.len > 0 and normalizedTable(b.table) != normalizedTable(targetTable):
    return false
  canBothHold(targetCond, b.scope.cond)

proc detectConflictsInRouter*(router: KeymapRouter; chords: seq[string];
                              whenText, excludeOperation: string): seq[ShortcutConflict] =
  ## Find all active bindings in `router` (user and base) that share `chords`
  ## in the same keymap table with a `when` clause compatible with `whenText`
  ## (`canBothHold`).
  result = @[]
  if chords.len == 0:
    return
  let targetTable =
    if excludeOperation.len > 0: tableOfOperation(excludeOperation)
    else: ""
  let parsedWhen = parseWhen(whenText)
  let cond = if parsedWhen.ok: parsedWhen.expr else: alwaysTrue()
  var seenOps: seq[string] = @[]

  for b in router.user.bindings:
    if b.chords == chords and b.operation != excludeOperation and
       scopeCompatible(targetTable, cond, b):
      if b.operation notin seenOps:
        seenOps.add b.operation
        result.add ShortcutConflict(
          chordText: b.spelling,
          operation: b.operation,
          label: operationLabelOf(b.operation),
          whenText: b.scope.whenText,
          source: "user")

  for b in router.effective.bindings:
    if b.chords == chords and b.operation != excludeOperation and
       scopeCompatible(targetTable, cond, b):
      if b.operation notin seenOps:
        seenOps.add b.operation
        result.add ShortcutConflict(
          chordText: (if b.spelling.len > 0: b.spelling else: b.chords.join(" ")),
          operation: b.operation,
          label: operationLabelOf(b.operation),
          whenText: b.scope.whenText,
          source: "base")

proc buildShortcutRows(router: KeymapRouter; query, recordingOp, highlightedOp: string): seq[ShortcutRowState] =
  ## Project every catalogued & bound operation into searchable shortcut rows
  ## with live router-resolved chords and conflict lists.
  var byOp = initTable[string, tuple[chord: string; chords: seq[string];
                                     whenText, source: string; isCustom: bool]]()

  # Seed from active base keymap first
  for b in router.effective.bindings:
    if b.chords.len > 0 and isPointerChord(b.chords[0]):
      continue
    if not byOp.hasKey(b.operation):
      let spell = if b.spelling.len > 0: b.spelling else: b.chords.join(" ")
      byOp[b.operation] = (spell, b.chords, b.scope.whenText, "base", false)

  # Overlay user rows (last-wins, matching VS Code & router precedence)
  for r in router.userKeymap.rows:
    if not r.appliesTo(router.base) or r.removal:
      continue
    if r.chords.len > 0 and isPointerChord(r.chords[0]):
      continue
    let src = if r.origin.len > 0: "preset" else: "user"
    byOp[r.operation] = (r.keyText, r.chords, r.whenText, src, r.origin.len == 0)

  # Collect curated + all catalogued operations (deduplicated)
  var ops: seq[tuple[op, label: string]] = @[]
  var seen = initTable[string, bool]()
  for entry in Catalogue:
    if not seen.hasKey(entry.name):
      seen[entry.name] = true
      ops.add (entry.name, if entry.label.len > 0: entry.label else: entry.name)
  for opName, _ in byOp:
    if not seen.hasKey(opName):
      seen[opName] = true
      let lbl = operationLabelOf(opName)
      ops.add (opName, if lbl.len > 0: lbl else: opName)

  let q = query.strip().toLowerAscii()
  result = @[]
  for item in ops:
    let info = byOp.getOrDefault(item.op, ("", @[], "", "unbound", false))
    let cat = operationCategory(item.op)
    if q.len > 0:
      let hay = (item.label & " " & item.op & " " & info.chord & " " & cat & " " & info.whenText).toLowerAscii()
      if q notin hay:
        continue
    let conflicts =
      if info.chords.len > 0:
        detectConflictsInRouter(router, info.chords, info.whenText, item.op)
      else: @[]
    result.add ShortcutRowState(
      operation: item.op,
      label: item.label,
      category: cat,
      chordText: info.chord,
      whenText: info.whenText,
      source: info.source,
      isCustom: info.isCustom,
      conflicts: conflicts,
      isRecording: recordingOp == item.op,
      isHighlighted: highlightedOp == item.op)

  # Prioritize bound & debugger/preferences/editor core operations first, then alphabetical
  result.sort proc(a, b: ShortcutRowState): int =
    let aBound = if a.chordText.len > 0: 0 else: 1
    let bBound = if b.chordText.len > 0: 0 else: 1
    result = cmp(aBound, bBound)
    if result == 0:
      result = cmp(a.category, b.category)
    if result == 0:
      result = cmp(a.label.toLowerAscii(), b.label.toLowerAscii())

# ---------------------------------------------------------------------------
# Actions
# ---------------------------------------------------------------------------

proc selectCategory*(vm: SettingsPageVM; cat: SettingsCategoryId) =
  vm.activeCategory.val = cat
  vm.lastSyncNotice.val = ""

proc setSearchQuery*(vm: SettingsPageVM; query: string) =
  vm.searchQuery.val = query

proc toggleModifiedOnly*(vm: SettingsPageVM) =
  vm.showModifiedOnly.val = not vm.showModifiedOnly.val

proc setModifiedOnly*(vm: SettingsPageVM; onlyModified: bool) =
  vm.showModifiedOnly.val = onlyModified

proc getSettingValue*(vm: SettingsPageVM; key: string): TomlValue =
  let vals = vm.values.val
  if vals.hasKey(key):
    return vals[key]
  let (found, desc) = descriptorByKey(key)
  if found: return desc.defaultVal
  tomlStr("")

proc applyModeOf*(vm: SettingsPageVM; key: string): SettingApplyMode =
  ## When a change of `key` takes effect in this front end (`setApplyModes`).
  if key in vm.unsupportedKeys.val: samUnsupported
  elif key in vm.liveKeys.val: samLive
  else: samRestart

proc setApplyModes*(vm: SettingsPageVM; live, unsupported: openArray[string]) =
  ## The host says which settings it applies at once and which it does not
  ## implement; every other setting takes effect on the next start.
  vm.liveKeys.val = @live
  vm.unsupportedKeys.val = @unsupported

proc clearWriteError*(vm: SettingsPageVM) =
  vm.writeError.val = ""

proc setSettingValue*(vm: SettingsPageVM; key: string; val: TomlValue): bool =
  ## Validate and apply `val` to `key`, updating live TOML text (preserving all
  ## comments), persisting it through the host (`onConfigWrite`), and then
  ## propagating it to the running app (`onRuntimeSettingChanged`).
  ##
  ## A write the host reports as failed is ROLLED BACK: the page keeps
  ## showing what the disk holds, `writeError` says why, and the running app
  ## is not changed. Returns whether the value was applied.
  let (found, desc) = descriptorByKey(key)
  if not found or desc.readOnly:
    return false
  let err = validateValue(desc, val)
  var errs = vm.validationErrors.val
  if err.len > 0:
    errs[key] = err
    vm.validationErrors.val = errs
    return false
  if errs.hasKey(key):
    errs.del(key)
    vm.validationErrors.val = errs

  let prevValues = vm.values.val
  let prevToml = vm.tomlText.val
  var vals = prevValues
  vals[key] = val
  vm.values.val = vals

  let nextToml = updateTomlKey(prevToml, key, val)
  vm.tomlText.val = nextToml
  vm.lastSyncNotice.val = ""
  vm.lastChangedKey.val = key

  if not vm.onConfigWrite.isNil:
    let failure = vm.onConfigWrite(key, val, nextToml)
    if failure.len > 0:
      vm.values.val = prevValues
      vm.tomlText.val = prevToml
      vm.writeError.val = "Not saved: " & key & " — " & failure
      vm.configRevision.val = vm.configRevision.val + 1
      return false
  vm.writeError.val = ""
  vm.configRevision.val = vm.configRevision.val + 1
  if not vm.onRuntimeSettingChanged.isNil:
    vm.onRuntimeSettingChanged(key, val)
  true

proc reportConfigWriteResult*(vm: SettingsPageVM; key: string; ok: bool;
                              error: string) =
  ## An asynchronous host's answer to an `onConfigWrite` it accepted (the
  ## desktop's main process). A failure is shown as `writeError`; the host
  ## then sends the file's text again (`reloadFromExternalToml`), which puts
  ## the page back on what the disk holds.
  if ok:
    if vm.writeError.val.len > 0 and (key.len == 0 or key in vm.writeError.val):
      vm.writeError.val = ""
  else:
    vm.writeError.val = "Not saved: " &
      (if key.len > 0: key & " — " else: "") & error

proc setBoolSetting*(vm: SettingsPageVM; key: string; v: bool): bool =
  vm.setSettingValue(key, tomlBool(v))

proc setIntSetting*(vm: SettingsPageVM; key: string; v: int): bool =
  vm.setSettingValue(key, tomlInt(v))

proc setStringSetting*(vm: SettingsPageVM; key: string; v: string): bool =
  vm.setSettingValue(key, tomlStr(v))

proc setStringListSetting*(vm: SettingsPageVM; key: string; items: openArray[string]): bool =
  vm.setSettingValue(key, tomlStringArray(items))

proc resetSetting*(vm: SettingsPageVM; key: string): bool =
  ## Reset a single setting back to its shipped default value.
  let (found, desc) = descriptorByKey(key)
  if not found or desc.readOnly:
    return false
  vm.setSettingValue(key, desc.defaultVal)

proc resetAllSettings*(vm: SettingsPageVM): int {.discardable.} =
  ## Reset every mutable setting back to its shipped default value, as one
  ## key update per changed setting (never a whole-file write, which would
  ## replace comments, unknown keys and edits made elsewhere with this page's
  ## copy). Returns how many settings could not be reset (`writeError` says
  ## why).
  for d in AllSettingDescriptors:
    if d.readOnly or d.kind == svkKeyValueMap: continue
    if vm.values.val.getOrDefault(d.key, d.defaultVal) != d.defaultVal:
      if not vm.setSettingValue(d.key, d.defaultVal):
        inc result
  vm.validationErrors.val = initTable[string, string]()

proc parseBaseKeymapName(s: string): BaseKeymap =
  case s.strip().toLowerAscii()
  of "vim": bkVim
  of "kakoune": bkKakoune
  of "emacs": bkEmacs
  else: bkCua

proc reloadFromExternalToml*(vm: SettingsPageVM; newText: string): bool =
  ## Live-reload an externally modified `config.toml` (`CFG-AREQ2`).
  ##
  ## Preserves `activeCategory`, `searchQuery`, and UI focus. If `newText` is
  ## malformed TOML, surfaces a non-destructive diagnostic in `tomlParseError`
  ## and leaves the last known good `values` untouched.
  let loaded = valuesFromToml(newText)
  if not loaded.ok:
    vm.tomlParseError.val = loaded.errorMsg
    return false
  let changed = newText != vm.tomlText.val
  vm.tomlParseError.val = ""
  vm.configProblems.val = loaded.problems
  vm.tomlText.val = newText
  vm.values.val = loaded.values
  vm.validationErrors.val = initTable[string, string]()
  if changed:
    vm.lastSyncNotice.val = "External file save detected — Settings & theme reloaded live"
  vm.configRevision.val = vm.configRevision.val + 1
  if loaded.values.hasKey("keymap"):
    let nextBase = parseBaseKeymapName(loaded.values["keymap"].asString("cua"))
    if nextBase != vm.baseKeymap.val:
      vm.router.switchBase(nextBase, ksStored)
      vm.baseKeymap.val = nextBase
      vm.keymapRevision.val = vm.keymapRevision.val + 1
      if not vm.onKeymapModeChanged.isNil:
        vm.onKeymapModeChanged(nextBase)
  if not vm.onRuntimeReload.isNil:
    vm.onRuntimeReload(loaded.values)
  true

proc importLegacyYaml*(vm: SettingsPageVM; yamlText: string): bool =
  ## Convert legacy `.config.yaml` text to TOML and load it cleanly.
  let converted = yamlConfigToToml(yamlText)
  vm.reloadFromExternalToml(converted)

# ---------------------------------------------------------------------------
# Keyboard Shortcuts & Modal Modes (`CFG-AREQ3`)
# ---------------------------------------------------------------------------

proc reloadKeybindingsJson*(vm: SettingsPageVM; jsonText: string;
                            exists = true) =
  ## Apply external or updated `keybindings.json` text to the live router.
  ## `exists`: whether the text came from an existing file.
  vm.keybindingsJsonText.val = jsonText
  vm.keybindingsFileExists.val = exists
  let uk = parseUserKeymap(jsonText)
  vm.router.applyUserKeymap(uk)
  var errs: seq[string] = @[]
  for e in vm.router.errors:
    errs.add e.describe()
  vm.keymapErrors.val = errs
  vm.activePreset.val = detectActivePresetFromJson(jsonText)
  vm.keymapRevision.val = vm.keymapRevision.val + 1

proc refreshKeybindingsFromHost(vm: SettingsPageVM) =
  ## Start a shortcut edit from what the file holds NOW (`onKeybindingsRefresh`),
  ## so an edit made outside CodeTracer since the page loaded is the base of
  ## this one rather than overwritten by it.
  if vm.onKeybindingsRefresh.isNil:
    return
  let cur = vm.onKeybindingsRefresh()
  if not cur.ok:
    return
  if cur.text != vm.keybindingsJsonText.val or
     cur.exists != vm.keybindingsFileExists.val:
    vm.reloadKeybindingsJson(cur.text, cur.exists)

proc commitKeybindingsEdit(vm: SettingsPageVM; edit: KbEdit;
                           presetId: string): bool =
  ## Persist an edit computed from `keybindingsJsonText`, or refuse it with
  ## the reason. On a failed write the router and page keep the file's text.
  if not edit.ok:
    vm.writeError.val = "Not saved: " & edit.error
    return false
  let baseText = vm.keybindingsJsonText.val
  let baseExists = vm.keybindingsFileExists.val
  if not vm.onKeybindingsChanged.isNil:
    let failure = vm.onKeybindingsChanged(edit.text, presetId, baseText,
                                          baseExists)
    if failure.len > 0:
      vm.writeError.val = "Not saved: keybindings.json — " & failure
      # The host may have reloaded the file meanwhile; refresh from it.
      vm.refreshKeybindingsFromHost()
      return false
  vm.writeError.val = ""
  vm.reloadKeybindingsJson(edit.text, true)
  true

proc selectBaseKeymap*(vm: SettingsPageVM; mode: BaseKeymap) =
  ## Instantly switch the active modal/base keymap (`CUA`, `Vim`, `Kakoune`,
  ## `Emacs`) without restarting (`CFG-AREQ3`), persisting `keymap` to
  ## `config.toml` — THE one place the mode is stored — while preserving
  ## comments. A mode that could not be saved is not switched to.
  if vm.getSettingValue("keymap").asString("cua") != $mode:
    if not vm.setSettingValue("keymap", tomlStr($mode)):
      return
  vm.router.switchBase(mode, ksCommand)
  vm.baseKeymap.val = mode
  vm.lastSyncNotice.val = ""
  vm.keymapRevision.val = vm.keymapRevision.val + 1
  if not vm.onKeymapModeChanged.isNil:
    vm.onKeymapModeChanged(mode)

proc applyKeymapPreset*(vm: SettingsPageVM; presetId: string): bool =
  ## Apply a named stepping preset (`codetracer`, `vscode`, `intellij`,
  ## `chorded`, `none`) via `keybindings.json` `include` sets (`CFG-AREQ3`),
  ## clearing stale manual stepping overrides so every stepping chord updates
  ## cleanly to the selected preset. Every other row and comment is kept.
  if bindingSetIndex("stepping:" & presetId) < 0:
    return false
  vm.refreshKeybindingsFromHost()
  var edit = KbEdit(ok: true, text: vm.keybindingsJsonText.val)
  for op in SteppingPresetOperations:
    edit = removeKeybindingRows(edit.text, op, anyScope = true)
    if not edit.ok: break
  if edit.ok:
    edit.text = withSteppingPreset(edit.text, presetId)
  vm.lastSyncNotice.val = ""
  if not vm.commitKeybindingsEdit(edit, presetId):
    return false
  vm.activePreset.val = presetId
  true

proc startRecordingShortcut*(vm: SettingsPageVM; operation: string) =
  ## Enter interactive chord-capture mode for `operation`.
  vm.recordingOperation.val = operation
  vm.recordedChords.val = @[]

proc cancelRecordingShortcut*(vm: SettingsPageVM) =
  vm.recordingOperation.val = ""
  vm.recordedChords.val = @[]

proc feedRecordedKey*(vm: SettingsPageVM; canonicalKey: string): bool =
  ## Feed one decoded canonical keystroke while recording (`CFG-AREQ3`).
  ## Returns `true` if the key was consumed by the recorder.
  if vm.recordingOperation.val.len == 0:
    return false
  let key = canonicalKey.strip()
  if key.toLowerAscii() in ["escape", "esc"]:
    vm.cancelRecordingShortcut()
    return true
  if isBareModifierKey(key):
    return true
  let norm = normalizeChordSequence(key)
  if norm.len == 0:
    return true
  var chords = vm.recordedChords.val
  if chords.len >= 2:
    chords = @[]
  chords.add norm
  vm.recordedChords.val = chords
  true

proc commitRecordedShortcut*(vm: SettingsPageVM; whenText = ""): bool =
  ## Persist the recorded chord sequence for `recordingOperation` into
  ## `keybindings.json` (one row replaced or added; the rest of the file is
  ## kept byte for byte), reload the live `KeymapRouter`, and bump
  ## `keymapRevision`.
  let op = vm.recordingOperation.val
  let chords = vm.recordedChords.val
  if op.len == 0 or chords.len == 0:
    return false
  let chordStr = chords.join(" ")
  vm.recordingOperation.val = ""
  vm.recordedChords.val = @[]
  vm.lastSyncNotice.val = ""
  vm.refreshKeybindingsFromHost()
  let edit = upsertKeybindingRow(vm.keybindingsJsonText.val, op, chordStr,
                                 whenText)
  vm.commitKeybindingsEdit(edit, vm.activePreset.val)

proc resetShortcut*(vm: SettingsPageVM; operation: string): bool {.discardable.} =
  ## Remove the user's override rows for `operation` (every scope) so it
  ## returns to base/preset. Other rows and comments are kept.
  vm.refreshKeybindingsFromHost()
  let edit = removeKeybindingRows(vm.keybindingsJsonText.val, operation,
                                  anyScope = true)
  vm.commitKeybindingsEdit(edit, vm.activePreset.val)

proc unbindShortcut*(vm: SettingsPageVM; operation: string): bool {.discardable.} =
  ## Explicitly unbind `operation` by emitting a `-operation` removal row.
  var currentChord = ""
  var currentWhen = ""
  for row in vm.shortcutRows.val:
    if row.operation == operation:
      currentChord = row.chordText
      currentWhen = row.whenText
      break
  vm.refreshKeybindingsFromHost()
  let edit = unbindKeybindingRow(vm.keybindingsJsonText.val, operation,
                                 currentChord, currentWhen)
  vm.commitKeybindingsEdit(edit, vm.activePreset.val)

proc jumpToConflict*(vm: SettingsPageVM; targetOperation: string) =
  ## Jump directly to a conflicting operation in the Keyboard Shortcuts view.
  vm.activeCategory.val = scKeyboardShortcuts
  vm.searchQuery.val = targetOperation
  vm.highlightedOperation.val = targetOperation

proc resolvedChordFor*(vm: SettingsPageVM; operation: string;
                       facts: SessionFacts; path: ScopePath;
                       navMode = nmNormal; argument = ""): string =
  ## Query the live resolved chord for `operation` (for toolbar tooltips &
  ## context-menu hints, `CFG-AREQ3`).
  vm.router.chordFor(operation, facts, path, navMode, argument)

proc currentWordWrapSetting*(vm: SettingsPageVM): WordWrapSetting =
  ## Derive the live `WordWrapSetting` from current `SettingsPageVM` values.
  let (ww, _) = wordWrapSettingOfConfigText(vm.tomlText.val)
  ww

proc currentEditorChromeSettings*(vm: SettingsPageVM): EditorChromeSettings =
  ## Derive the live `EditorChromeSettings` from current `SettingsPageVM` values.
  let (chrome, _) = editorChromeSettingsOfConfigText(vm.tomlText.val)
  chrome

# ---------------------------------------------------------------------------
# Factory
# ---------------------------------------------------------------------------

proc baseKeymapOfToml*(tomlText: string; fallback = bkCua): BaseKeymap =
  ## THE stored base keymap (`CFG-AREQ3`): `keymap` in `config.toml`, the one
  ## place every front end starts its router from. `fallback` when the file
  ## does not set it (or cannot be parsed).
  let parsed = parseTomlConfig(tomlText)
  if parsed.ok and parsed.values.hasKey("keymap"):
    let name = parsed.values["keymap"].asString().strip().toLowerAscii()
    case name
    of "cua": return bkCua
    of "vim": return bkVim
    of "kakoune": return bkKakoune
    of "emacs": return bkEmacs
    else: discard
  fallback

proc createSettingsPageVM*(
    initialToml = ShippedDefaultToml;
    configPath = "";
    initialBase = bkCua;
    initialKeybindingsJson = "";
    delivery = KeyDelivery(frontEnd: feDesktop, platform: pkLinux,
                           keyProtocol: kpNative);
    keybindingsFileExists = true): SettingsPageVM =
  ## Create a headless `SettingsPageVM` inside an IsoNim reactive root. The
  ## base keymap is the TOML's `keymap` when it sets one (`initialBase`
  ## otherwise), so the page never shows a mode other than the stored one.
  let initialBase = baseKeymapOfToml(initialToml, initialBase)
  withViewModel proc(dispose: proc()): SettingsPageVM =
    let parsed = valuesFromToml(initialToml)
    let startValues = if parsed.ok: parsed.values else: defaultValuesTable()
    let startError = if parsed.ok: "" else: parsed.errorMsg
    let writeError = createSignal("")
    let configProblems = createSignal(parsed.problems)
    let liveKeys = createSignal(newSeq[string]())
    let unsupportedKeys = createSignal(newSeq[string]())
    let kbFileExists = createSignal(keybindingsFileExists)

    let activeCategory = createSignal(scAppearance)
    let searchQuery = createSignal("")
    let showModifiedOnly = createSignal(false)
    let configFilePath = createSignal(configPath)
    let tomlText = createSignal(initialToml)
    let tomlParseError = createSignal(startError)
    let validationErrors = createSignal(initTable[string, string]())
    let values = createSignal(startValues)
    let configRevision = createSignal(0)
    let lastChangedKey = createSignal("")
    let lastSyncNotice = createSignal("")

    let uk = parseUserKeymap(initialKeybindingsJson)
    let router = initKeymapRouter(initialBase, delivery, ksDefault, uk)
    var initKbErrs: seq[string] = @[]
    for e in router.errors:
      initKbErrs.add e.describe()

    let baseKeymap = createSignal(initialBase)
    let activePreset = createSignal(detectActivePresetFromJson(initialKeybindingsJson))
    let keybindingsJsonText = createSignal(initialKeybindingsJson)
    let keymapRevision = createSignal(0)
    let keymapErrors = createSignal(initKbErrs)
    let recordingOperation = createSignal("")
    let recordedChords = createSignal(newSeq[string]())
    let highlightedOperation = createSignal("")

    var vm: SettingsPageVM

    let visibleItems = createMemo[seq[SettingItemState]] proc(): seq[SettingItemState] =
      let cat = activeCategory.val
      let q = searchQuery.val.strip().toLowerAscii()
      let modOnly = showModifiedOnly.val
      let curVals = values.val
      let curErrs = validationErrors.val
      let live = liveKeys.val
      let unsupported = unsupportedKeys.val
      result = @[]
      for d in AllSettingDescriptors:
        let v = curVals.getOrDefault(d.key, d.defaultVal)
        let isMod = (not d.readOnly) and (v != d.defaultVal)
        if modOnly and not isMod:
          continue
        if q.len > 0:
          let catLabel = AllSettingsCategories[d.category].label
          let hay = (d.key & " " & d.title & " " & d.description & " " & catLabel).toLowerAscii()
          if q notin hay:
            continue
        else:
          if d.category != cat:
            continue
        result.add SettingItemState(
          descriptor: d,
          value: v,
          displayValue: displayValueOf(d, v),
          isModified: isMod,
          validationError: curErrs.getOrDefault(d.key, ""),
          applyMode: (if d.key in unsupported: samUnsupported
                      elif d.key in live: samLive
                      else: samRestart))

    let modifiedCount = createMemo[int] proc(): int =
      let curVals = values.val
      for d in AllSettingDescriptors:
        if not d.readOnly and curVals.getOrDefault(d.key, d.defaultVal) != d.defaultVal:
          inc result

    let shortcutRows = createMemo[seq[ShortcutRowState]] proc(): seq[ShortcutRowState] =
      discard keymapRevision.val
      discard baseKeymap.val
      let q = searchQuery.val
      let recOp = recordingOperation.val
      let hiOp = highlightedOperation.val
      if vm.isNil:
        return buildShortcutRows(router, q, recOp, hiOp)
      buildShortcutRows(vm.router, q, recOp, hiOp)

    let categoryCounts = createMemo[Table[SettingsCategoryId, int]] proc(): Table[SettingsCategoryId, int] =
      let q = searchQuery.val.strip().toLowerAscii()
      let modOnly = showModifiedOnly.val
      let curVals = values.val
      result = initTable[SettingsCategoryId, int]()
      for cat in SettingsCategoryId:
        result[cat] = 0
      for d in AllSettingDescriptors:
        let v = curVals.getOrDefault(d.key, d.defaultVal)
        let isMod = (not d.readOnly) and (v != d.defaultVal)
        if modOnly and not isMod:
          continue
        if q.len > 0:
          let catLabel = AllSettingsCategories[d.category].label
          let hay = (d.key & " " & d.title & " " & d.description & " " & catLabel).toLowerAscii()
          if q notin hay:
            continue
        result[d.category] = result[d.category] + 1
      # Keyboard Shortcuts count tracks matched shortcut rows
      result[scKeyboardShortcuts] = shortcutRows.val.len

    let recordingConflicts = createMemo[seq[ShortcutConflict]] proc(): seq[ShortcutConflict] =
      discard keymapRevision.val
      let op = recordingOperation.val
      let chords = recordedChords.val
      if op.len == 0 or chords.len == 0 or vm.isNil:
        return @[]
      var opWhen = ""
      for b in vm.router.effective.bindings:
        if b.operation == op:
          opWhen = b.scope.whenText
          break
      detectConflictsInRouter(vm.router, chords, opWhen, op)

    vm = SettingsPageVM(
      activeCategory: activeCategory,
      searchQuery: searchQuery,
      showModifiedOnly: showModifiedOnly,
      configFilePath: configFilePath,
      tomlText: tomlText,
      tomlParseError: tomlParseError,
      validationErrors: validationErrors,
      values: values,
      configRevision: configRevision,
      lastChangedKey: lastChangedKey,
      lastSyncNotice: lastSyncNotice,
      writeError: writeError,
      configProblems: configProblems,
      liveKeys: liveKeys,
      unsupportedKeys: unsupportedKeys,
      visibleItems: visibleItems,
      modifiedCount: modifiedCount,
      categoryCounts: categoryCounts,
      router: router,
      baseKeymap: baseKeymap,
      activePreset: activePreset,
      keybindingsJsonText: keybindingsJsonText,
      keybindingsFileExists: kbFileExists,
      keymapRevision: keymapRevision,
      keymapErrors: keymapErrors,
      recordingOperation: recordingOperation,
      recordedChords: recordedChords,
      highlightedOperation: highlightedOperation,
      shortcutRows: shortcutRows,
      recordingConflicts: recordingConflicts,
      disposeProc: dispose,
    )
    vm

proc newSettingsPageVM*(
    initialToml = ShippedDefaultToml;
    baseKeymap = bkCua;
    userKeybindingsJson = "";
    configPath = "";
    delivery = KeyDelivery(frontEnd: feDesktop, platform: pkLinux,
                           keyProtocol: kpNative);
    keybindingsFileExists = true): SettingsPageVM =
  ## Convenience alias for `createSettingsPageVM` used by native front-ends.
  createSettingsPageVM(
    initialToml = initialToml,
    configPath = configPath,
    initialBase = baseKeymap,
    initialKeybindingsJson = userKeybindingsJson,
    delivery = delivery,
    keybindingsFileExists = keybindingsFileExists)

var sharedVm {.threadvar.}: SettingsPageVM

proc sharedSettingsPageVM*(): SettingsPageVM =
  ## The window's ONE Settings VM. Settings are the application's, not a
  ## replay session's: every session's `settingsVM` is this one, so every
  ## replay tab shows the user's values and edits the same state (a second
  ## tab never holds a copy of the defaults that a Reset All could save).
  if sharedVm.isNil:
    sharedVm = createSettingsPageVM()
  sharedVm

proc isSharedSettingsPageVM*(vm: SettingsPageVM): bool =
  ## Whether `vm` is the window's shared VM (which no session disposes).
  not vm.isNil and vm == sharedVm
