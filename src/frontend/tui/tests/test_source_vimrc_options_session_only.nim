## test_source_vimrc_options_session_only.nim — a `:source`d vimrc's editor
## options last for the session, as in Vim; only a menu item or a `:set`
## line writes a setting to the configuration file.
##
## The runtime is the shipped one, its `readConfig` wired to the shipped
## reader (`host/edit_host.readUserConfigFile`) as `main.wireEditServices`
## wires it, over a real vimrc in a real temporary directory. The saver is
## the seam `main` fills with the configuration writer; here it records the
## keys it is handed, so "nothing was written" is a fact the case reads.

import std/[os, tempfiles, unittest]

import codetracer_embed
import ../app/edit_binding
import ../app/runtime
import ../app/theme/capabilities
import ../../host/edit_host
import ../../host/native_host

proc caps(): TerminalCapabilities =
  resolveCapabilities(
    initTerminalEnv(term = "xterm-256color", colorterm = "truecolor",
                    lang = "en_US.UTF-8"),
    initCapabilityFlags())

proc runPrompt(rt: TuiRuntime; line: string) =
  discard rt.prompt.open(pkCommand)
  for ch in line:
    discard rt.prompt.applyKey($ch, @[])
  discard rt.handleToken("\r", 0)

suite "a sourced vimrc's options are this session's":
  test ":source applies tabstop and writes nothing; :set writes":
    let root = createTempDir("ct-source-options-", "")
    defer: removeDir(root)
    writeFile(root / "vimrc", "set tabstop=8\nset noexpandtab\n")
    let app = newTuiApp()
    app.modes = initModeRegister(pmEdit)
    app.editSession = newEditSession()
    discard app.editSession.openFile("src/a.nim", "first\n")
    let rt = newTuiRuntime(app, caps(), 120, 40)
    rt.editServices.readConfig = proc(spelled: string): EditReadResult =
      try:
        EditReadResult(ok: true, text: readUserConfigFile(root, spelled))
      except TuiHostError as e:
        EditReadResult(ok: false, message: e.msg)
    var saved: seq[string] = @[]
    rt.editorSettingsSaver = proc(key, value: string): string =
      saved.add key & "=" & value
      ""
    rt.runPrompt(":source vimrc")
    checkpoint(rt.app.notification)
    check rt.app.editorSettings.tabSize == 8
    check not rt.app.editorSettings.insertSpaces
    check saved.len == 0
    rt.runPrompt(":set ts=2")
    checkpoint(rt.app.notification)
    check rt.app.editorSettings.tabSize == 2
    check saved == @["tabSize=2"]
