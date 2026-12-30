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
      return JSON.parse(require('electron').ipcRenderer.sendSync(
        'CODETRACER::agent-harbor-call', { method: verb, path: path, body: body }));
    } catch (e) { return { status: 0, body: 'Agent Harbor: ' + (e && e.message || e) }; }
  })(#, #, #)""".}
  ## `{status, body}`; status 0 with the reason in `body` when there was no
  ## answer. Waits for it, as the callers are not asynchronous.
