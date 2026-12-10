## viewmodel/host/window_ipc.nim — a desktop window's IPC to its Electron
## main process, as an interface, and the window's one instance of it.
##
## A window asks its main process for two things over IPC: the platform
## facade's main-process operations (`desktop_electron`: content ids, declared
## scopes, `fs.watch`) and the window's Agent Harbor feed
## (`agent_harbor_window_feed`, manager decision D92). Both need only "send on a
## channel" and "listen on one", which is all `RendererIpc` is.
##
## ## Why this is a module of its own
##
## The renderer bundle also runs where there is no main process: `ct host` and
## the dev server serve the build's own `ui.js` (compiled without `-d:ctWeb`)
## to a browser. `desktop_electron` is the Electron renderer's binding layer —
## it `require`s `fs`, `child_process` and `electron` — and in a browser
## `require` is not defined. A module that only talks to the main process
## takes this interface instead, so it imports nothing of Electron and a page
## with no main process can load it. `desktop_electron` re-exports it.
##
## ## The window's IPC
##
## `rendererIpc` is nil until the window's main process is known:
##
## * the renderer's Electron arm installs Electron's `ipcRenderer` there as it
##   loads (`desktop_electron.installElectronIpc`, called from `ui_js.nim`),
##   and only when the runtime says this page runs in an Electron renderer
##   (`lib/electron_presence.inElectron`);
## * a suite installs its own before the first call (a recorder, or a
##   loopback to the main process's modules running in the same node process).
##
## In a page that has no main process it stays nil, and what needs one is not
## started there: the Agent Harbor feed (`ui/agent_harbor_sessions`).
##
## ## Why not `renderer_ipc`
##
## Nim compares identifiers ignoring underscores and the case of every letter
## but the first, so a module named `renderer_ipc` and its variable
## `rendererIpc` would be one name, and `rendererIpc.isNil` would look `isNil`
## up in the module ("undeclared identifier").

when not defined(js):
  {.error: "viewmodel/host/window_ipc is the Electron renderer's IPC; a " &
           "native host has no Electron main process to talk to.".}

import std/jsffi

type
  RendererIpc* = ref object
    ## The renderer's half of Electron's IPC, reduced to what its users need:
    ## send on a channel, and listen on one. `ipcRenderer`'s listener receives
    ## `(event, payload)`; `listen`'s handler receives the payload.
    send*: proc(channel: cstring; payload: JsObject)
    listen*: proc(channel: cstring; handler: proc(payload: JsObject))

var rendererIpc*: RendererIpc = nil
  ## The window's IPC to its main process: nil while none is known, and
  ## always in a page that has none. See the module header for who installs
  ## it.
