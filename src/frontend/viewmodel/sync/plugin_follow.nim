## sync/plugin_follow.nim — whether a desktop tab's session is served to its
## plugins' process, decided by what that process reports.
##
## The desktop's renderer serves each tab as sync primary `desktop-<tab>` to
## the main process, which mirrors it for the tab's plugins
## (`ui/plugin_panes.hostSessionForPlugins`, `index/plugin_sessions`). It used
## to follow that channel from the moment the tab opened, so every write was
## encoded and sent whether or not a plugin would ever read it. In the Pascal
## sudoku scenario, with no plugin installed, that was 11.9 s of one 21.6 s
## main-thread task per flow load: the 9 MB flow window encoded, serialized
## and parsed again for the IPC message (codetracer-pm issue
## 2026-11-26-pascal-sudoku-flow-of-main-makes-the-renderer-unresponsive-on-
## both-renderers).
##
## The channel is followed only while the tab's plugins state
## (`CODETRACER::plugins-state`) names a plugin that runs or may still run.
## A plugin that is waiting for its activation event counts: the event comes
## from the session it sees, which is this mirror. When none can run, the
## channel is detached and the publisher encodes nothing, since it has no
## receiver (`SyncPublisher.flush`). When one can run again, it is attached
## again, and the attachment's snapshot brings the mirror up to date before
## any batch follows.
##
## Works on both the C and JS backends.

import std/[json, strutils]

const LiveStatePrefixes = ["running", "starting", "not started",
                           "not responding", "stopped (restarts"]
  ## `Supervisor.stateOf` for a plugin that runs, or will without anyone
  ## asking: started, waiting for its activation event, suspected, or
  ## stopped by its breaker with a restart scheduled. Off, disabled, failed
  ## to load and "stopped until re-enabled" are not.

proc pluginsWantSession*(state: JsonNode): bool =
  ## Whether a tab's plugins state names a plugin that runs or may still run.
  ## A tab with no state yet has none.
  if state.isNil or state.kind != JObject:
    return false
  if not state{"extensionsEnabled"}.getBool(true):
    return false
  for p in state{"plugins"}.getElems():
    let s = p{"state"}.getStr("")
    for prefix in LiveStatePrefixes:
      if s.startsWith(prefix):
        return true
  false

type
  PluginFollow* = ref object
    ## One tab's channel to its plugins' process: attached while
    ## `pluginsWantSession` holds for the last state reported.
    following: bool
    attach: proc()
    detach: proc()

proc newPluginFollow*(attach, detach: proc()): PluginFollow =
  ## Starts detached: nothing is served before the plugins' process says a
  ## plugin can run.
  PluginFollow(attach: attach, detach: detach)

proc following*(f: PluginFollow): bool = f.following

proc update*(f: PluginFollow; state: JsonNode) =
  ## Attach or detach for `state`, the tab's latest plugins state.
  let want = pluginsWantSession(state)
  if want and not f.following:
    f.following = true
    f.attach()
  elif not want and f.following:
    f.following = false
    f.detach()
