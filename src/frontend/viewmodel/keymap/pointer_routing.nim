## pointer_routing.nim — a pointer gesture to its operation, without a
## keyboard.
##
## Owns: Input-Routing §5.1's resolution of a gesture on an element through one
## table, the pointer rows, user's before base's. `resolvePointer` is that
## resolution; `keymap_router.routePointer` calls it with the user's rows and
## its base's. `routeBasePointer` is the same resolution over the shipped rows
## alone, for a page that has no keymap of its own: a VS Code webview, a story,
## a site that embeds the panes. Such a page used to build a `KeymapRouter` to
## route a click, and a router holds a whole keyboard base: every key row, and
## the editor's operation vocabulary to check them against, with its regular
## expressions and character-width tables. Nothing here may reach those
## (`tests/unit/test_pointer_routing.nim` compares the two routes; the desktop
## checks the rows' operation names when it loads its base).
##
## Refuses to own: the pointer rows themselves (`pointer_rows`), the key rows
## and the router that holds them (`keymap_router`), hit-testing (a
## front-end's own geometry, §5.3) and what an operation does (each
## front-end's operation tables).

import ./base_rows
import ./context_keys
import ./editing_keymap
import ./pointer_rows
import ./scope_path

type
  PointerSource* = tuple[source: LayerSource; rows: EditingKeymap]

proc editingScopeOf*(base: BaseKeymap; delivery: KeyDelivery;
                     facts: SessionFacts; path: ScopePath;
                     navMode: NavigationMode;
                     chordPending: bool): EditingScope =
  ## The scope a row's `when` is read in, for the element `path` ends in. The
  ## two facts that belong to whoever routes (is the base modal, is a prefix
  ## pending) are filled in here, so no front-end spells them.
  var f = facts
  f.modalBase = base.isModal
  f.chordPending = chordPending
  let ctx = contextKeysOf(f, path, delivery)
  var onEditor = false
  for e in path:
    if e.kind == ekEditor: onEditor = true
  EditingScope(model: base, product: f.product,
               pane: (if onEditor: epEditor else: epOtherPane),
               mode: f.editor.mode, navMode: navMode,
               textEntry: ctx.values[ckTextInputFocus] == "true",
               context: ctx)

proc resolvePointer*(sources: openArray[PointerSource]; scope: EditingScope;
                     gesture: string): EditingResolution =
  ## `gesture` through `sources` in order. A gesture has no pending prefix and
  ## types no text.
  var layers: seq[ResolutionLayer] = @[]
  for (source, km) in sources:
    if km.bindingCount == 0: continue
    let trie = trieFor(km, scope, PointerTable, laterFirst = source == lsUser)
    if trie.nodeCount > 1:
      layers.add ResolutionLayer(name: $source & ":" & PointerTable,
                                 source: source, trie: trie, atFocus: true)
  resolveLayers(layers, PendingChords(), 0, false, gesture, 0)

var
  basePointerRows: EditingKeymap
  basePointerRowsBuilt = false

proc basePointerKeymap(): EditingKeymap =
  ## `PointerRows` as bindings, built on the first gesture and kept.
  if not basePointerRowsBuilt:
    var bindings: seq[EditingBinding] = @[]
    for row in PointerRows:
      bindings.add rowBinding(bkCua, row, row.operation, argument = "")
    basePointerRows = newEditingKeymap(bindings)
    basePointerRowsBuilt = true
  basePointerRows

proc routeBasePointer*(delivery: KeyDelivery; facts: SessionFacts;
                       path: ScopePath; gesture: string): EditingResolution =
  ## `gesture` on the element `path` ends in, through the shipped pointer rows.
  resolvePointer([(lsBase, basePointerKeymap())],
                 editingScopeOf(bkCua, delivery, facts, path, nmNormal,
                                chordPending = false),
                 gesture)
