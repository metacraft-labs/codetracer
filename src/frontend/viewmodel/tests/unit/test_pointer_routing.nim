## `keymap/pointer_routing.routeBasePointer`, the route of a page with no keymap
## of its own, against `KeymapRouter.routePointer` with no user file: over every
## pane kind and element kind a pointer row names, and every gesture one binds,
## the two answer the same. The second is the desktop's, so a page that embeds
## the panes gives a press the desktop's meaning.
##
## Compile + run:
##   nim c -r src/frontend/viewmodel/tests/unit/test_pointer_routing.nim

import std/[sets, strutils, unittest]
import ../../keymap/[base_keymaps, base_rows, context_keys, editing_keymap,
                     keymap_router, pointer_routing, pointer_rows, scope_path]
import ../../viewmodels/product_mode
from ../../../../common/key_names import kpNative

const Delivery = KeyDelivery(frontEnd: feDesktop, platform: pkLinux,
                             keyProtocol: kpNative)

proc gestures(): seq[string] =
  ## Every gesture a row binds, and one that none does.
  var seen: HashSet[string]
  for row in PointerRows: seen.incl row.chords
  for g in seen: result.add g
  result.add "Alt+MiddleClick"

proc paneKinds(): seq[string] =
  ## Every pane kind a row's `when` names, and one that none does.
  var seen: HashSet[string]
  for row in PointerRows:
    let words = row.whenText.splitWhitespace()
    for i in 0 ..< words.len - 2:
      if words[i] == "paneKind": seen.incl words[i + 2]
  for p in seen: result.add p
  result.add "aPaneNobodyKnows"

suite "a pointer gesture without a keyboard":
  test "routing one builds no keyboard base":
    # First, because a base is built once per process: after a test that
    # builds one, a route that asked for it would leave the counts as they are.
    let routed = routeBasePointer(
      Delivery, SessionFacts(product: pmDebug, replayLoaded: true),
      @[element(ekWindow, "window"), pane("calltrace"), element(ekRow, "e")],
      "Click")
    check routed.operation.len > 0
    for base in BaseKeymap: check baseBuilds[base] == 0

  test "routes as the desktop's router does, over every row's pane and gesture":
    let router = initKeymapRouter(bkCua, Delivery)
    let facts = SessionFacts(product: pmDebug, replayLoaded: true)
    var compared, routed = 0
    for paneKind in paneKinds():
      for kind in ElementKind:
        let path = @[element(ekWindow, "window"), pane(paneKind),
                     element(kind, "e")]
        for gesture in gestures():
          let want = router.routePointer(facts, path, nmNormal, gesture)
          let got = routeBasePointer(Delivery, facts, path, gesture)
          checkpoint paneKind & " " & $kind & " " & gesture
          check got.kind == want.kind
          check got.operation == want.operation
          check got.argument == want.argument
          inc compared
          if got.operation.len > 0: inc routed
    # A comparison of two routes that both answer nothing would pass.
    check routed > PointerRows.len
    check compared > routed
