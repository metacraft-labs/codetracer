## The page's side of `index/agent_harbor_calls`: one call to the configured
## Agent Harbor server, made by the desktop's main process.

import std/jsffi

proc mainProcessMakesHarborCalls*(): bool {.importjs: """(() => {
    try { return typeof require === 'function' && !!require('electron').ipcRenderer; }
    catch (e) { return false; } })(@)""".}
  ## False in a page `ct host` serves, which has no main process to ask.

proc callHarborThroughMain*(verb, path, body: cstring): JsObject {.importjs: """
  ((verb, path, body) => {
    try {
      var ipc = (typeof require === 'function') && require('electron').ipcRenderer;
      if (!ipc) throw new Error('this page has no main process to ask');
      return JSON.parse(ipc.sendSync(
        'CODETRACER::agent-harbor-call', { method: verb, path: path, body: body }));
    } catch (e) { return { status: 0, body: 'Agent Harbor: ' + (e && e.message || e) }; }
  })(#, #, #)""".}
  ## `{status, body}`; status 0 with the reason in `body` when there was no
  ## answer. Waits for it, as the callers are not asynchronous. A page with
  ## no `require` (a browser) gets that answer without the call, so the
  ## pattern carries its own guard and does not lean on the caller's
  ## `mainProcessMakesHarborCalls()`.
