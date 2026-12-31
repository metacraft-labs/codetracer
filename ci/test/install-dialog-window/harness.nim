## The main process's installation dialog as a node module, for `main.cjs`.
import std/jsffi
import ../../../src/frontend/index/[electron_vars, install, window_routing]

var module {.importc.}: JsObject
module.exports.openAtStart = proc() =
  # `ipc_utils.ready`'s call; before there was one, it opened the window itself.
  when declared(openInstallDialog): openInstallDialog()
  else: discard createInstallSubwindow()
module.exports.register = proc(window: JsObject; id, contentsId: int) =
  # As `index/window.registerDesktopWindow` and `ipc_utils.ready` do it.
  let app = registerAppWindow(id, contentsId, window,
    proc(channel: cstring; payload: JsObject) = discard)
  window.on(cstring"closed", proc() = discard closeAppWindow(app))
  mainWindow = windowRouter()
module.exports.installAsked = proc(event: JsObject) =
  runForSender(event, proc() = discard onInstallCt(event, js{}))
module.exports.dismissed = proc(event: JsObject; dontAskAgain: bool) =
  runForSender(event, proc() = discard onDismissCtFrontend(event, dontAskAgain))
