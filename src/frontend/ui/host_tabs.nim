## A `ct host` PAGE'S REPLAY TABS ACROSS A RELOAD: its tab manifest.
##
## `ct host` keeps one replay, and a server session over it, per replay tab of
## a client's page (`index/host_clients`). A reload is a new page document of
## the same client (`ct_client` kept in `sessionStorage`, a new `ct_page`). The
## page lists the replay tabs it has in its tab manifest, kept in
## `sessionStorage` too (per browser tab, and it survives the reload), and the
## reloaded page sends it in its socket handshake as `ct_tabs`
## (`index/host_tab_manifest` holds the format). The server resumes every
## listed tab it still holds for the client, and releases the others.
##
## The reloaded page then rebuilds each resumed tab under the id it had, when
## the server's first message for it arrives (`takeListedTab`, which
## `tab_answer_routing.restoreListedTab` consults, and
## `session_switch.restoreSession`). Everything the page and the server say
## about a tab is named by that id, its mirror channel included
## (`socket_transport.sessionSyncEventFor`), so the rebuilt tab picks up where
## the old one was. A listed tab the server did not resume is sent nothing and
## never rebuilt.
##
## What the manifest lists, in the window's tab order: every top-level tab
## that holds a replay, with the recording it replays; then every tab the
## previous load listed that holds no replay on this page yet (`pending`):
## not rebuilt yet, or rebuilt and waiting for its replay selection, which
## the server sends after the tab's `init`. A manifest written meanwhile
## (another tab's replay changed) therefore keeps it. A pending tab leaves
## the list once it holds its replay (it is listed as an open tab from then
## on) or, rebuilt, is closed. One the server never resumes stays listed for
## the browser tab's life: the server ignores a listed tab its client does
## not hold, and the id stays reserved. A same-workspace sub-tab is not
## listed, and is released at a reload: the manifest names no parent to
## rebuild it under.
##
## When it is written: whenever a tab's replay changes or a tab closes
## (`types.tabReplaysChanged`). Only on a `ct host` page
## (`beginHostTabs`); nowhere else is anything stored.
##
## A DUPLICATED BROWSER TAB copies the original's storage, manifest
## included. Where the page can tell it is a duplicate (`ui_js`: another
## browser tab answers for the stored client id over a BroadcastChannel), it
## is another client: it holds none of those tabs, so it neither sends nor
## rebuilds them and starts a manifest of its own. Where it cannot (no
## BroadcastChannel), it presents the original's client id and manifest, as
## a reload does: it takes the client over with every listed tab, and the
## server tells the original's socket it is superseded.

import std/jsffi
import ../types
import ../index/host_tab_manifest

const FirstTab = 0
  ## The window's first tab (`types.allocateSessionId`): it exists from the
  ## start, so it is never rebuilt.

type PendingTab = object
  ## A tab the previous load listed that holds no replay on this page yet.
  entry: TabManifestEntry
  rebuilt: bool
    ## Rebuilt already (`takeListedTab`), and waiting for its replay.

var enabled = false
  ## Whether this page is a `ct host` page that keeps a manifest.
var pending: seq[PendingTab] = @[]
  ## The listed tabs that hold no replay on this page yet (module doc).
var lastWritten = ""
  ## The manifest written last: an unchanged one is not written again.

proc storedValue(key: cstring): cstring {.importjs: """(function (k) {
  try {
    var v = window.sessionStorage.getItem(k);
    return typeof v === 'string' ? v : '';
  } catch (e) { return ''; }
})(#)""".}
  ## `sessionStorage[key]`, or "" when there is none or storage refuses (a
  ## privacy mode): then the page lists no tabs, and a reload keeps its first
  ## tab alone, as before.

proc storeValue(key, value: cstring) {.importjs: """(function (k, v) {
  try { window.sessionStorage.setItem(k, v); } catch (e) { /* refused */ }
})(#, #)""".}

proc forgetValue(key: cstring) {.importjs: """(function (k) {
  try { window.sessionStorage.removeItem(k); } catch (e) { /* refused */ }
})(#)""".}

proc hasTab(data: Data; tab: int): bool =
  for session in data.sessions:
    if not session.isNil and int(session.id) == tab:
      return true
  false

proc listsItself(session: ReplaySession): bool =
  ## Whether `session` is a tab the manifest lists as an open tab: a
  ## top-level one that holds a replay.
  not session.isNil and session.parentSessionId < 0 and session.replayId >= 0

proc holdsReplay(data: Data; tab: int): bool =
  for session in data.sessions:
    if session.listsItself and int(session.id) == tab:
      return true
  false

proc beginHostTabs*(data: Data; resumed: bool): string =
  ## Start keeping this `ct host` page's tab manifest; call once, before its
  ## socket connects. `resumed`: the page presents the client id its browser
  ## tab presented before (a reload), not one it minted (a first visit, a
  ## duplicated browser tab).
  ##
  ## Answers the manifest to send in the handshake (`ct_tabs`): the stored
  ## one, re-encoded from what it parses to, or "" for none. The ids it lists
  ## are kept from every new tab (`types.reserveSessionId`), so a tab opened
  ## before the server's messages arrive cannot take a listed tab's id.
  enabled = true
  pending = @[]
  lastWritten = ""
  if not resumed:
    # None of the stored tabs are this client's.
    forgetValue(TabManifestStorageKey.cstring)
    return ""
  let manifest = parseTabManifest($storedValue(TabManifestStorageKey.cstring))
  if not manifest.present:
    return ""
  for entry in manifest.entries:
    discard data.reserveSessionId(entry.tab)
    if entry.tab != FirstTab and not data.hasTab(entry.tab):
      pending.add PendingTab(entry: entry)
  encodeTabManifest(manifest.entries)

proc takeListedTab*(tab: int): bool =
  ## Whether `tab` is a tab the previous load listed that is not rebuilt yet.
  ## Taken: the caller rebuilds it now, and it is not taken again.
  for p in pending.mitems:
    if p.entry.tab == tab and not p.rebuilt:
      p.rebuilt = true
      return true
  false

proc settlePending(data: Data) =
  ## Drop the pending tabs the manifest no longer lists as pending: one that
  ## holds its replay now (listed as an open tab), and one closed after it
  ## was rebuilt.
  var still: seq[PendingTab] = @[]
  for p in pending:
    if data.holdsReplay(p.entry.tab):
      continue
    if p.rebuilt and not data.hasTab(p.entry.tab):
      continue
    still.add p
  pending = still

proc manifestEntries(data: Data): seq[TabManifestEntry] =
  ## The tabs this page lists now (module doc).
  for session in data.sessions:
    if not session.listsItself:
      continue
    let recording =
      if session.recordingId.isNil: ""
      else: $session.recordingId
    result.add TabManifestEntry(
      tab: int(session.id),
      # A recording id the manifest cannot carry is left out, not the tab.
      recording: if isHostId(recording): recording else: "")
  for p in pending:
    result.add p.entry

proc writeHostTabManifest*(data: Data) =
  ## Store the tabs this page lists now, for its next load. Nothing on a page
  ## that is not a `ct host` page.
  if not enabled:
    return
  data.settlePending()
  let text = encodeTabManifest(manifestEntries(data))
  if text == lastWritten:
    return
  lastWritten = text
  storeValue(TabManifestStorageKey.cstring, text.cstring)
