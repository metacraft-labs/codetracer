## test_editing_core_product_rows.nim — a key that resolves, through a
## document's own keymap, to an operation of the PRODUCT is handed back to
## the caller instead of being executed by the document.
##
## The CUA base's editor table carries the product's editor rows beside the
## editing vocabulary's: Ctrl+Up / Ctrl+Down scroll the pane, Alt+PageUp /
## Alt+PageDown scroll it a page, F9 toggles a breakpoint, Ctrl+F opens find,
## Alt+Z toggles word wrap. A front end that sends a key straight to the
## document (`editing_core.applyKey`) — the GPUI Edit window does — used to
## have the document execute those names, and the vocabulary raised
## `OperationError` ("no operation named 'editor.scroll-line-up'") out of the
## key handler. Now the answer carries the operation in `productOperation`
## and leaves the document untouched.
##
## No mocks: the keymap is the shipped CUA base, the document is a real
## `EditingDocument`, and every row swept is a row of `cua_keymap.CuaRows`.

import std/[strutils, unittest]

import ../../editing_core
import ../../keymap/[base_rows, context_keys, cua_keymap, operation_catalogue]

const Text = "alpha beta\ngamma delta\nepsilon\n"

proc docFor(delivery: KeyDelivery): EditingDocument =
  initEditingDocument("demo.nim", Text, bkCua, terminalWrapSettings(), 20,
                      delivery)

const
  Desktop = KeyDelivery(frontEnd: feDesktop, platform: pkLinux,
                        keyProtocol: kpKitty)
  Window = KeyDelivery(frontEnd: feGpui, platform: pkLinux,
                       keyProtocol: kpKitty)

func canonicalChord(chord: string): string =
  ## A specification chord as a front end delivers it: a letter key is
  ## lower case (`Ctrl+A` arrives as `Ctrl+a`).
  let parts = chord.split('+')
  var last = parts[^1]
  if last.len == 1 and last[0] in {'A' .. 'Z'}:
    last = $chr(ord(last[0]) + 32)
  (parts[0 ..< parts.len - 1] & @[last]).join("+")

suite "product rows reached through a document's own keymap":
  test "the chords that raised before are handed back, document untouched":
    for delivery in [Desktop, Window]:
      for (key, op) in [("Ctrl+Up", "editor.scroll-line-up"),
                        ("Ctrl+Down", "editor.scroll-line-down"),
                        ("Alt+PageUp", "editor.scroll-page-up"),
                        ("Alt+PageDown", "editor.scroll-page-down"),
                        ("F9", "editor.toggle-breakpoint"),
                        ("Alt+z", "editor.toggle-word-wrap"),
                        ("Ctrl+f", "find.open"),
                        ("F3", "find.next")]:
        var d = docFor(delivery)
        d.moveCaretTo(1, 2)
        let before = d.state
        let r = d.applyKey(editScopeOf(d), key, 1_000)
        checkpoint $delivery.frontEnd & " " & key
        check r.outcome == eoIgnored
        check r.productOperation == op
        check r.operations.len == 0
        check d.state.doc == before.doc
        check d.state.selection == before.selection

  test "a vocabulary key still runs in the document":
    var d = docFor(Desktop)
    let r = d.applyKey(editScopeOf(d), "Shift+End", 1_000)
    check r.productOperation == ""
    check r.operations == @["extend-line-end"]
    check d.hasSelection

  test "no CUA editor row raises, and every handed-back name is catalogued":
    var handedBack = 0
    for row in CuaRows:
      if row.table.len != 0: continue
      if row.platforms.len > 0 and pkLinux notin row.platforms: continue
      var d = docFor(Desktop)
      d.moveCaretTo(1, 2)
      var last: KeyApplication
      for chord in row.chords.split(' '):
        last = d.applyKey(editScopeOf(d), canonicalChord(chord), 1_000)
      checkpoint row.chords & " -> " & row.operation
      if last.productOperation.len > 0:
        inc handedBack
        check isCatalogued(splitOperation(last.productOperation).name)
        check last.outcome == eoIgnored
    # Ctrl+Up, Ctrl+Down, Alt+PageUp, Alt+PageDown, Alt+Z, Ctrl+M, Ctrl+F,
    # Ctrl+H, F3, Shift+F3, Ctrl+F3, Ctrl+Shift+F3 at least.
    check handedBack >= 12
