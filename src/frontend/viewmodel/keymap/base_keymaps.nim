## base_keymaps.nim — THE FOUR SHIPPED BASES, by name.
##
## Owns: `keymapOf(base)` — each base's whole definition, every table:
## CUA's and Emacs's data (`cua_keymap`, `emacs_keymap`), and Vim's and
## Kakoune's editor tables (PLAT-31's `vim_keymap`, `kakoune_keymap`) joined by
## the navigation table they share (`navigation_keymap`, CodeTracer-TUI.md
## §4.2).
##
## Refuses to own: any row, and resolution.
##
## Each definition is built ONCE, the first time it is asked for — at
## start-up only the selected base is, which is the front-end's cold start
## (CTUI-11's first-frame budget); a row the builder cannot read RAISES there,
## by name — a base with a bad row does not load (`base_rows.definitionOf`),
## and the base-keymap suites load all four.

import ./base_rows
import ./cua_keymap
import ./editing_keymap
import ./emacs_keymap
import ./kakoune_keymap
import ./navigation_keymap
import ./overlay_rows
import ./pointer_rows
import ./vim_keymap

proc withNavigation(def: KeymapDefinition): KeymapDefinition =
  ## A modal base's editor table, joined by §4.2's navigation table. The
  ## navigation rows are checked as a base of their own first, so a conflict
  ## among them refuses the base exactly as a data base's would.
  result = def
  let nav = definitionOf(def.model, NavigationRows & ModalSurfaceRows & OverlayRows & PointerRows)
  result.keymap = newEditingKeymap(def.keymap.bindings & nav.keymap.bindings)

proc buildBase(model: BaseKeymap): KeymapDefinition =
  ## **ONE `case`, total over the enum**, so a fifth base does not compile
  ## rather than resolving to the default and looking like it works.
  case model
  of bkCua: definitionOf(bkCua, CuaRows & OverlayRows & PointerRows)
  of bkEmacs: definitionOf(bkEmacs, EmacsRows & OverlayRows & PointerRows, EmacsMacros)
  of bkVim: withNavigation(vimKeymap())
  of bkKakoune: withNavigation(kakouneKeymap())

var
  definitions: array[BaseKeymap, KeymapDefinition]
  built: array[BaseKeymap, bool]

var baseBuilds*: array[BaseKeymap, int]
  ## How many times each base was built: once per process. Every document
  ## under a base reads the one definition; a document's own bindings (an
  ## imported configuration) are its own keymap, layered over it.

proc keymapOf*(model: BaseKeymap): lent KeymapDefinition =
  ## The four shipped bases, by name, each built on its first request.
  ## Lent, not copied: every key looks its base up, and a copy of a whole
  ## base's rows per key was ~0.1 ms of a JavaScript keystroke (PLAT-95).
  if not built[model]:
    inc baseBuilds[model]
    definitions[model] = buildBase(model)
    built[model] = true
  definitions[model]
