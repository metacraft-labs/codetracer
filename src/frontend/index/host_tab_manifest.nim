## index/host_tab_manifest.nim — the replay tabs a `ct host` page lists in
## its socket handshake, which a reload of the page resumes.
##
## A reload of the page resumes every tab it lists. A page
## keeps its TAB MANIFEST — each replay tab's id and the recording it holds,
## in tab order — in `sessionStorage` (`TabManifestStorageKey`), and presents
## it as the `ct_tabs` parameter of its socket handshake: a JSON array of
## `{"tab", "recording"}` objects. A known client presenting another page
## document (`ct_page`) has reloaded: the server resumes every listed tab
## whose session is still the client's and releases the client's tabs the
## manifest leaves out, and a reload without `ct_tabs` is treated as a
## manifest of the first tab (`resumedTabs`). The same page document
## reconnecting keeps every tab, whatever its handshake lists: socket.io
## repeats the query the page was loaded with on every reconnect.
##
## Both halves read the manifest here, so they cannot disagree on its form:
## the page writes it (`encodeTabManifest`) and reads back what it stored
## (`parseTabManifest`), and the server (`host_clients.connect`) reads what a
## handshake presents and decides which tabs a reload keeps.
##
## BOUNDED, on both halves. The page presents at most `MaxManifestTabs` tabs
## and at most `MaxTabManifestQueryLength` characters once percent-encoded
## for the handshake (`encodeTabManifest` keeps the first entries that fit),
## so its handshake always fits the server's limit on a request's headers,
## and the server always reads what it sends. A handshake parameter is
## whatever the connecting page sends, so the server reads a value only up to
## `MaxTabManifestLength` characters and `MaxManifestTabs` tabs; a tab id and
## a recording id follow the client id's
## grammar (1 to 64 of `[A-Za-z0-9_-]`, `isHostId`), and a tab id is a
## non-negative integer besides, as the page's tab ids are
## (`types.allocateSessionId`); an entry that is not well-formed is ignored
## rather than failing the rest. A tab the presenting client does not hold —
## unknown, or another client's — is never resumed: the server looks the
## listed tabs up in that client's own table only (`resumedTabs`).
##
## Pure Nim with no JS bindings: it compiles into the page and the server
## (JS) and into its native unit test
## (`src/frontend/tests/host_tab_manifest_test.nim`).

import std/[json, strutils]

const
  TabManifestParameter* = "ct_tabs"
    ## The socket handshake query parameter that carries the manifest.
  TabManifestStorageKey* = "codetracer.hostTabManifest"
    ## Where the page keeps its manifest in `sessionStorage`, beside its
    ## client id (`codetracer.hostClientId`): per browser tab, and kept
    ## across a reload of it.
  MaxHostIdLength* = 64
    ## The longest client id, tab id or recording id read.
  MaxTabManifestLength* = 16384
    ## The longest manifest read, in characters; a longer one is read as no
    ## manifest. Twice what a page presents (`MaxTabManifestQueryLength`).
  MaxTabManifestQueryLength* = 8192
    ## The longest manifest a page presents, measured as its handshake sends
    ## it: percent-encoded (`encodeURIComponent`), where each `{`, `}`, `[`,
    ## `]`, `"`, `:` and `,` takes three characters (an entry naming a UUID
    ## recording is about 86). Node refuses a request whose request line and
    ## headers together pass 16 KiB (`--max-http-header-size`,
    ## https://nodejs.org/api/cli.html#--max-http-header-sizesize) with a 431,
    ## and socket.io retries with the same query, so a page whose manifest
    ## passed that would not connect at all. This is half of it, which leaves
    ## the rest of the handshake and the browser's headers room. A tab left
    ## out of the manifest is released at the reload instead.
  MaxManifestTabs* = 256
    ## The most tabs in one manifest: a page presents no more, and the server
    ## ignores later entries.
  MaxTabIdDigits = 9
    ## A tab id is at most 9 decimal digits, so it fits an `int` on every
    ## backend, the 32-bit JS integers included.

type
  TabManifestEntry* = object
    ## One replay tab of a page, as its manifest lists it.
    tab*: int
      ## The page's id for the tab (`DapApi.sessionId`, the `tab` of its
      ## loads).
    recording*: string
      ## The recording the tab holds (the trace's `recordingId`); "" when the
      ## page did not say.

  TabManifest* = object
    ## The replay tabs a page listed, in its tab order, each once.
    present*: bool
      ## Whether the page presented a manifest this module could read. A
      ## missing, oversized or malformed one is not present, and a reload
      ## then keeps the first tab alone.
    entries*: seq[TabManifestEntry]

func isHostId*(raw: string): bool =
  ## Whether `raw` is an id in the grammar a page's client id follows: 1 to
  ## `MaxHostIdLength` of `[A-Za-z0-9_-]`. An id is not a credential (every
  ## admitted client holds the session secret); the grammar keeps a hostile
  ## value out of the server's tables and logs.
  if raw.len == 0 or raw.len > MaxHostIdLength:
    return false
  for ch in raw:
    if ch notin {'A'..'Z', 'a'..'z', '0'..'9', '_', '-'}:
      return false
  true

func tabIdFrom(text: string): int =
  ## The tab id `text` spells, or -1 when it spells none: an id in the
  ## client id's grammar that is a non-negative decimal integer of at most
  ## `MaxTabIdDigits` digits.
  if not isHostId(text) or text.len > MaxTabIdDigits:
    return -1
  for ch in text:
    if ch notin Digits:
      return -1
  parseInt(text)

proc tabIdOf(node: JsonNode): int =
  ## The tab id an entry's `tab` names (a JSON integer, or a string of one),
  ## or -1 when it names none.
  if node.isNil:
    return -1
  case node.kind
  of JInt: tabIdFrom($node.getBiggestInt)
  of JString: tabIdFrom(node.getStr)
  else: -1

proc parsedJson(raw: string): JsonNode =
  ## `raw` parsed as JSON, or nil when it is not JSON.
  try:
    result = parseJson(raw)
  except:
    # Bare `except:`: on the JS backend `parseJson` is `JSON.parse`, which
    # throws V8's own `SyntaxError`, which no Nim exception type matches;
    # natively it raises `JsonParsingError` or `ValueError`.
    result = nil

proc parseTabManifest*(raw: string): TabManifest =
  ## The manifest `raw` (a `ct_tabs` value, or what the page stored) lists.
  ## An entry that is not an object with a valid `tab` — or whose
  ## `recording`, when it has one, is not a string in the id grammar — is
  ## ignored, and so is a second entry for a tab already listed.
  if raw.len == 0 or raw.len > MaxTabManifestLength:
    return
  let root = parsedJson(raw)
  if root.isNil or root.kind != JArray:
    return
  result.present = true
  for item in root.elems:
    if result.entries.len >= MaxManifestTabs:
      break
    if item.isNil or item.kind != JObject:
      continue
    let tab = tabIdOf(item{"tab"})
    if tab < 0:
      continue
    var recording = ""
    let recordingNode = item{"recording"}
    if not recordingNode.isNil and recordingNode.kind != JNull:
      if recordingNode.kind != JString:
        continue
      recording = recordingNode.getStr
      if recording.len > 0 and not isHostId(recording):
        continue
    var listed = false
    for entry in result.entries:
      if entry.tab == tab:
        listed = true
        break
    if not listed:
      result.entries.add TabManifestEntry(tab: tab, recording: recording)

func queryEncodedLength(text: string): int =
  ## The length of `text` percent-encoded by `encodeURIComponent`, as the
  ## page's handshake query carries it
  ## (https://tc39.es/ecma262/#sec-encodeuricomponent-uricomponent): an
  ## ASCII letter, digit or one of `-_.!~*'()` stays one character, and any
  ## other ASCII character becomes three (`%XX`). A manifest is ASCII: its
  ## ids follow `isHostId`.
  for ch in text:
    if ch in {'A'..'Z', 'a'..'z', '0'..'9', '-', '_', '.', '!', '~', '*',
              '\'', '(', ')'}:
      result += 1
    else:
      result += 3

proc encodeTabManifest*(entries: openArray[TabManifestEntry]): string =
  ## `entries` as the page stores and presents them: a JSON array of
  ## `{"tab", "recording"}` objects, in the given order. Entries that
  ## `parseTabManifest` would ignore are left out, so what is written is
  ## what is read back. So are the entries past `MaxManifestTabs`, and those
  ## past `MaxTabManifestQueryLength` once encoded: the first ones are kept.
  var root = newJArray()
  var written: seq[int] = @[]
  var encodedLength = queryEncodedLength("[]")
  for entry in entries:
    if root.len >= MaxManifestTabs:
      break
    if tabIdFrom($entry.tab) < 0 or entry.tab in written:
      continue
    if entry.recording.len > 0 and not isHostId(entry.recording):
      continue
    let item = %*{"tab": entry.tab, "recording": entry.recording}
    # `$` writes JSON without whitespace, the entry exactly as `$root` will;
    # every entry but the first is written after a comma.
    var added = queryEncodedLength($item)
    if root.len > 0:
      added += queryEncodedLength(",")
    if encodedLength + added > MaxTabManifestQueryLength:
      break
    encodedLength += added
    written.add entry.tab
    root.add item
  $root

proc listedTabs*(manifest: TabManifest; firstTab: int): seq[int] =
  ## The tab ids a reload with `manifest` keeps, in the page's order: the
  ## listed ones, or the first tab alone when the page listed none.
  if not manifest.present:
    return @[firstTab]
  for entry in manifest.entries:
    result.add entry.tab

proc resumedTabs*(manifest: TabManifest; held: openArray[int];
                  firstTab: int): seq[int] =
  ## The tabs of `held` (the reloading client's own tabs) that a reload with
  ## `manifest` resumes, in the page's order. A listed tab the client does
  ## not hold is ignored; every held tab not returned is released.
  for tab in manifest.listedTabs(firstTab):
    if tab in held and tab notin result:
      result.add tab
