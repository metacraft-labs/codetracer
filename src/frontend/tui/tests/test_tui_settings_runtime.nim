## test_tui_settings_runtime.nim — CTFEAT-M6: the TUI Settings tab driven
## through the REAL runtime's key routing (`TuiRuntime.handleToken`), against
## a real `config.toml` and `keybindings.json` in the test's private
## `CODETRACER_HOME` (`test_support/state_isolation`, force-imported by this
## directory's `config.nims`).
##
## Nothing here calls a Settings view procedure directly: every interaction
## is a terminal token (the bytes a terminal sends) handed to `handleToken`,
## every observation is the disk, the screen text `shellScreenOf` paints, or
## the runtime's own editor state.

import std/[os, strutils, unittest]

import codetracer_embed
import ../app/edit_binding
import ../app/runtime
import ../app/theme/capabilities
import ../settings_view
import ../../viewmodel/host/config_file
import ../../viewmodel/host/keybindings_file

const
  Cols = 140
  Rows = 40
  FileA = "src/alpha.nim"
  TextA = "proc alpha() =\n  echo 1\n"
  UserComment = "# my own comment: keep me"
  SecretKey = "sk-secret-123"
  KbComment = "// my keybindings comment: keep me"
  KbUserRow = """{ "key": "Ctrl+Alt+u", "command": "editor.save" }"""
  # Terminal tokens.
  TokEnter = "\r"
  TokEsc = "\x1b"
  TokTab = "\t"
  TokBackspace = "\x7f"
  TokF7 = "\x1b[18~"

proc caps(): TerminalCapabilities =
  resolveCapabilities(
    initTerminalEnv(term = "xterm-256color", colorterm = "truecolor",
                    lang = "en_US.UTF-8"),
    initCapabilityFlags())

proc seedFiles() =
  ## A user's `config.toml` (a comment of theirs, an API key) and
  ## `keybindings.json` (a comment and a row of theirs).
  let cfg = defaultTomlConfigPath()
  createDir(cfg.parentDir)
  var text = UserComment & "\n" & ShippedDefaultConfigToml
  text = updateTomlKey(text, "agentHarbor.apiKey", tomlStr(SecretKey))
  writeFile(cfg, text)
  let kb = keybindingsPath()
  createDir(kb.parentDir)
  writeFile(kb, KbComment & "\n[\n  " & KbUserRow & "\n]\n")

proc editingRuntime(): TuiRuntime =
  let app = newTuiApp()
  app.modes = initModeRegister(pmEdit)
  app.editSession = newEditSession()
  discard app.editSession.openFile(FileA, TextA)
  result = newTuiRuntime(app, caps(), Cols, Rows)
  # A host that persists (the shipped one installs its saver here).
  result.editServices.saveKeymap = proc(m: BaseKeymap): string = ""

proc key(rt: TuiRuntime; token: string) =
  discard rt.handleToken(token, 0)

proc typeText(rt: TuiRuntime; text: string) =
  for ch in text:
    rt.key($ch)

proc runPrompt(rt: TuiRuntime; line: string) =
  ## The command line: opened with the `:` KEY while Settings is open (the
  ## tab's own way to it), else opened as `test_plat43_keymap_selector`
  ## opens it (CUA's editor would type a `:`); the command typed as keys and
  ## submitted with a real `Enter` token.
  if rt.settingsOpen:
    rt.key(":")
  else:
    discard rt.prompt.open(pkCommand)
  check rt.prompt.open
  rt.typeText(line)
  rt.key(TokEnter)

proc screen(rt: TuiRuntime): string =
  rt.shellScreenOf().rows.join("\n")

proc buffer(rt: TuiRuntime): EditBuffer = rt.app.editSession.activeBuffer()

proc configText(): string = readFile(defaultTomlConfigPath())
proc keybindingsText(): string = readFile(keybindingsPath())

proc selectRow(rt: TuiRuntime; dottedKey: string) =
  ## Walk to `dottedKey` with `j` / `k`, as a user would.
  let items = rt.settingsVM.visibleItems.val
  var target = -1
  for i, it in items:
    if it.descriptor.key == dottedKey: target = i
  check target >= 0
  rt.key("g")
  for _ in 0 ..< target: rt.key("j")
  check rt.settingsState.selectedRow == target

proc gotoCategory(rt: TuiRuntime; cat: SettingsCategoryId) =
  ## `Tab` until `cat` is shown.
  for _ in 0 .. ord(SettingsCategoryId.high):
    if rt.settingsVM.activeCategory.val == cat: break
    rt.key(TokTab)
  check rt.settingsVM.activeCategory.val == cat

suite "CTFEAT-M6: the TUI Settings tab through the runtime's key routing":

  setup:
    seedFiles()

  test "open, navigate, edit, record, mask and close — all by keys":
    let rt = editingRuntime()
    rt.runPrompt("settings")
    check rt.settingsOpen
    var s = rt.screen
    check "⚙ Settings" in s
    check "Appearance" in s

    # A typed character while Settings is open never reaches the editor.
    rt.key("x")
    rt.key("Z")
    check rt.buffer.text == TextA

    # Categories: Tab forward (`input.complete`), Left back
    # (`input.move-left`), `]` forward (a typed character).
    rt.key(TokTab)
    check rt.settingsVM.activeCategory.val == scEditor
    rt.key("\x1b[D")      # Left
    check rt.settingsVM.activeCategory.val == scAppearance
    rt.key("]")
    check rt.settingsVM.activeCategory.val == scEditor
    check "Word Wrap" in rt.screen

    # A boolean: Space toggles it, saved to config.toml with the user's
    # comment kept, and applied to the running editor at once.
    check rt.app.editorSettings.insertSpaces
    rt.selectRow("editor.insertSpaces")
    rt.key(" ")
    check "insertSpaces = false" in configText()
    check UserComment in configText()
    check not rt.app.editorSettings.insertSpaces
    check rt.buffer.text == TextA

    # A number: Enter opens the field; a non-number is refused on screen.
    rt.selectRow("editor.tabSize")
    rt.key(TokEnter)
    check rt.settingsState.inputMode == timEditField
    rt.key(TokBackspace)
    rt.typeText("abc")
    rt.key(TokEnter)
    check "not a whole number" in rt.screen
    check rt.settingsState.inputMode == timEditField
    # Out of range: the VM's validation error, on screen.
    for _ in 0 ..< 5: rt.key(TokBackspace)
    rt.typeText("99")
    rt.key(TokEnter)
    check "must be between" in rt.screen
    for _ in 0 ..< 5: rt.key(TokBackspace)
    rt.typeText("8")
    rt.key(TokEnter)
    check rt.settingsState.inputMode == timBrowse
    check "tabSize = 8" in configText()
    check UserComment in configText()
    check rt.app.editorSettings.tabSize == 8
    check rt.buffer.doc.settings.policy.tabSize == 8
    check rt.buffer.text == TextA

    # Escape in a field cancels it and changes nothing.
    rt.key(TokEnter)
    rt.typeText("3")
    rt.key(TokEsc)
    check rt.settingsState.inputMode == timBrowse
    check rt.settingsOpen
    check "tabSize = 8" in configText()

    # The API key is masked on screen, and stays masked while typed.
    rt.gotoCategory(scAgentSharing)
    s = rt.screen
    check SecretKey notin s
    check MaskedSecret in s
    rt.selectRow("agentHarbor.apiKey")
    rt.key(TokEnter)
    rt.typeText("newkey")
    s = rt.screen
    check "newkey" notin s
    check "******" in s
    rt.key(TokEnter)
    check "apiKey = \"newkey\"" in configText()
    check "newkey" notin rt.screen

    # A string.
    rt.selectRow("agentHarbor.model")
    rt.key(TokEnter)
    for _ in 0 ..< 40: rt.key(TokBackspace)
    rt.typeText("model-x")
    rt.key(TokEnter)
    check "model = \"model-x\"" in configText()
    check UserComment in configText()

    # Search: `/` types into the query.
    rt.key("/")
    rt.typeText("tabsize")
    check rt.settingsVM.searchQuery.val == "tabsize"
    check "editor.tabSize" in rt.screen
    rt.key(TokEsc)
    check rt.settingsVM.searchQuery.val == ""
    check rt.settingsOpen

    # A shortcut: Enter records, F7 is pressed, Enter saves it.
    rt.gotoCategory(scKeyboardShortcuts)
    check rt.settingsVM.shortcutRows.val.len > 0
    rt.key("g")
    let op = rt.settingsVM.shortcutRows.val[0].operation
    rt.key(TokEnter)
    check rt.settingsVM.recordingOperation.val == op
    check "RECORDING" in rt.screen
    rt.key(TokF7)
    check rt.settingsVM.recordedChords.val == @["F7"]
    rt.key(TokEnter)
    check rt.settingsVM.recordingOperation.val == ""
    check rt.settingsVM.writeError.val == ""
    let kb = keybindingsText()
    check KbComment in kb
    check "Ctrl+Alt+u" in kb
    check "\"F7\"" in kb
    check op in kb
    # The runtime's own router took the new row.
    check rt.router.userKeymap.rows.len >= 2
    check rt.buffer.text == TextA

    # Escape while recording cancels the recording, not the tab.
    rt.key(TokEnter)
    rt.key(TokEsc)
    check rt.settingsVM.recordingOperation.val == ""
    check rt.settingsOpen

    # Close with Escape: the editor is back, untouched.
    rt.key(TokEsc)
    check not rt.settingsOpen
    s = rt.screen
    check "⚙ Settings" notin s
    check "proc alpha" in s
    check rt.buffer.text == TextA
    # Keys reach the editor again.
    rt.key("Z")
    check rt.buffer.text != TextA

  test "`q`, Ctrl+W and `:settings close` close the tab":
    let rt = editingRuntime()
    rt.runPrompt("settings")
    check rt.settingsOpen
    rt.key("q")
    check not rt.settingsOpen
    rt.runPrompt("settings shortcuts")
    check rt.settingsOpen
    check rt.settingsVM.activeCategory.val == scKeyboardShortcuts
    rt.runPrompt("settings close")
    check not rt.settingsOpen
    check rt.buffer.text == TextA
    # The close-a-tab operation (CUA's Ctrl+W) closes Settings, not the
    # session or the file under it.
    rt.runPrompt("settings")
    check rt.settingsOpen
    rt.key("\x17")
    check not rt.settingsOpen
    check rt.buffer.text == TextA

  test "the keymap mode cycles from the page, is stored in config.toml and keys the router":
    let rt = editingRuntime()
    rt.runPrompt("settings shortcuts")
    check rt.router.base == bkCua
    rt.key("m")
    check rt.settingsVM.baseKeymap.val == bkVim
    check rt.router.base == bkVim
    check "keymap = \"vim\"" in configText()
    check UserComment in configText()
    rt.key(TokEsc)
    check not rt.settingsOpen

  test "`:keymap` stores the base in config.toml":
    let rt = editingRuntime()
    rt.runPrompt("keymap kakoune")
    check rt.router.base == bkKakoune
    check "keymap = \"kakoune\"" in configText()
    check UserComment in configText()

  test "config.toml edited outside reloads live, with its errors shown":
    let rt = editingRuntime()
    rt.runPrompt("settings")
    var clock = 1_000_000'i64
    discard rt.tickSettings(clock)
    sleep(20)   # a different modification time
    writeFile(defaultTomlConfigPath(),
              updateTomlKey(configText(), "editor.tabSize", tomlInt(2)))
    clock += 10_000
    check rt.tickSettings(clock)
    check rt.app.editorSettings.tabSize == 2
    check rt.settingsVM.getSettingValue("editor.tabSize").asInt() == 2
    # A value out of range: listed as a problem, the default used.
    sleep(20)
    writeFile(defaultTomlConfigPath(),
              updateTomlKey(configText(), "editor.tabSize", tomlInt(999)))
    clock += 10_000
    check rt.tickSettings(clock)
    check "invalid value" in rt.screen
    # A file that does not parse: the banner, the last good values kept.
    sleep(20)
    writeFile(defaultTomlConfigPath(), UserComment & "\n[editor\ntabSize = ")
    clock += 10_000
    check rt.tickSettings(clock)
    check rt.settingsVM.tomlParseError.val.len > 0
    check "not loaded" in rt.screen

  test "a failed save is shown, never a saved state":
    let rt = editingRuntime()
    rt.runPrompt("settings")
    rt.key(TokTab)
    # The file becomes a directory: no write can succeed.
    removeFile(defaultTomlConfigPath())
    createDir(defaultTomlConfigPath())
    defer: removeDir(defaultTomlConfigPath())
    rt.selectRow("editor.insertSpaces")
    rt.key(" ")
    check rt.settingsVM.writeError.val.len > 0
    let s = rt.screen
    check "NOT SAVED" in s
    check "Live TOML synced" notin s
    # The page is rolled back to what the disk held.
    check rt.settingsVM.getSettingValue("editor.insertSpaces").asBool()

  test "setApplyModes: live, restart and not-in-terminal hints":
    let rt = editingRuntime()
    rt.runPrompt("settings")
    check rt.settingsVM.applyModeOf("editor.tabSize") == samLive
    check rt.settingsVM.applyModeOf("keymap") == samLive
    check rt.settingsVM.applyModeOf("showMinimap") == samUnsupported
    check rt.settingsVM.applyModeOf("editor.gutter.style") == samUnsupported
    check rt.settingsVM.applyModeOf("calltrace") == samRestart
    rt.key(TokTab)
    check ApplyUnsupportedHint in rt.screen   # showMinimap is on Editor
