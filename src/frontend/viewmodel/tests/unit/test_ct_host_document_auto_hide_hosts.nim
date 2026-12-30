## test_ct_host_document_auto_hide_hosts.nim — **`ct host`'s entry document
## carries every auto-hide host the desktop's does.**
##
## Run:
##   nim c -r --path:src/frontend/viewmodel \
##     src/frontend/viewmodel/tests/unit/test_ct_host_document_auto_hide_hosts.nim
##   (and under `nim js -d:nodejs` for the vm-unit-js lane)
##
## The desktop loads `src/frontend/index.html`; a browser served by `ct host`
## gets `views/server_index.ejs`, a copy of it kept by hand. The auto-hide
## code (`ui/auto_hide.nim`) resolves its hosts by id on both — the docked
## panels' `#auto-hide-docked-<edge>` and their content and resize hosts, the
## overlay's resize handle. The copy had lost the docked hosts and the
## overlay's resize handle, so in a browser a strip tab's click docked
## nothing (`auto_hide: docked elements not found for edge Bottom`) on
## either layout renderer (codetracer-pm PLAT-104 S6).
##
## What it asserts: every `id="auto-hide-…"` the desktop document declares is
## declared by `ct host`'s document too. Not the reverse: the browser may
## carry more.
##
## No mocks: the two shipped documents, read as they are.

import std/[unittest, strutils, sets]

const
  DesktopDocument = staticRead("../../../index.html")
  CtHostDocument = staticRead("../../../../../views/server_index.ejs")

var CHECKS = 0
template ck(cond: untyped) =
  inc CHECKS
  check(cond)

proc autoHideIds(doc: string): HashSet[string] =
  ## The `id="auto-hide-…"` values in `doc`, single or double quoted.
  result = initHashSet[string]()
  for quote in ["\"", "'"]:
    let open = "id=" & quote & "auto-hide-"
    var at = doc.find(open)
    while at >= 0:
      let start = at + "id=".len + 1
      let stop = doc.find(quote, start)
      if stop < 0: break
      result.incl doc[start ..< stop]
      at = doc.find(open, stop)

suite "ct host's document and the desktop's":
  test "the desktop document declares the docked hosts (the comparison has a subject)":
    let desktop = autoHideIds(DesktopDocument)
    for id in ["auto-hide-docked-left", "auto-hide-docked-right",
               "auto-hide-docked-bottom", "auto-hide-docked-bottom-content",
               "auto-hide-overlay", "auto-hide-overlay-resize"]:
      ck id in desktop

  test "every auto-hide host of the desktop's is in ct host's":
    let missing = autoHideIds(DesktopDocument) - autoHideIds(CtHostDocument)
    if missing.len > 0:
      echo "missing from views/server_index.ejs: ", missing
    ck missing.len == 0

echo "CHECKS: ", CHECKS
