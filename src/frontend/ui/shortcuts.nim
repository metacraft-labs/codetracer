## shortcuts.nim — the desktop renderer's keyboard set-up and its shortcuts
## dialog.
##
## PLAT-68: every key goes through ONE capture-phase listener and the shared
## router (`ui/key_router`). What used to live here — the Mousetrap binding
## loop over the YAML table, the chords bound in code after it, the Monaco
## `commands` table and the config chords mirrored into Monaco — were three
## registries that disagreed with each other (one key running two actions by
## focus, `F2` swallowed, an F-key dispatched twice). They are gone; their
## behaviours are operations of the keymap now:
##
##   * `Alt+E` / `Alt+C` / `Alt+V` focus the event log, the call trace, the
##     editor (`layout.focus-pane`), in EVERY focus context — `Alt+E` no
##     longer toggles macro expansion when the caret is in Monaco;
##   * `Ctrl+1`…`9` (`layout.focus-pane-by-index`), `Ctrl+F5`
##     (`session.toggle-product-mode`), `Alt+F10` / `Alt+Shift+F10` (the
##     statement steps), `Ctrl+Shift+O` (`editor.jump-to-value-origin`, the
##     value-origin chain of the selection or the word at the caret);
##   * `Ctrl+B` toggles the side panels and `Ctrl+Shift+B` builds, as in
##     VS Code; re-recording is the palette's (`session.re-record`).
##
## What stays here: the mouse's back / forward buttons and the palette's
## press-to-activate, and the shortcuts dialog — which lists the chords the
## router RUNS (`key_router.chordForAction`), and whose stepping presets are
## `keybindings.json` include sets now.

from ../lib/electron_presence import inElectron

import
  jsffi,
  std/[strutils, options],
  isonim/core/signals,
  ui_imports, trace,
  # The toolbar's history, for the mouse's back and forward buttons.
  ./debug_toolbar,
  ../viewmodel/input/dom_pointer,
  ../viewmodel/viewmodels/history_cursor,
  ./shortcut_labels,
  ./shortcut_presets,
  ./shortcut_dialog,
  ./shortcut_preference,
  ./key_router,
  ../viewmodel/views/dismissals

export key_router

proc isMacPlatform*(): bool =
  ## Whether `Ctrl` reads as COMMAND on this machine (the dialog's chord
  ## spelling).
  ##
  ## Read from the browser rather than from a `when defined(...)` because the
  ## renderer is one bundle served to every platform — a compile-time answer
  ## would be the BUILDER's operating system, which is not the visitor's.
  when defined(js):
    var mac: bool = false
    {.emit: [mac, """ = /Mac|iPhone|iPad|iPod/.test(
      (typeof navigator !== 'undefined' &&
       (navigator.platform || navigator.userAgent)) || '');"""].}
    mac
  else:
    false

const ShortcutDialogHostId = "keyboard-shortcuts-dialog"

var dismissalRegistered = false

proc shortcutsDialogOpen*(): bool =
  not getElementById(ShortcutDialogHostId).isNil

proc closeShortcutsDialog*() =
  ## Remove the dialog if it is open. Idempotent, because both the close button
  ## and a second press of the opening chord land here.
  let existing = getElementById(ShortcutDialogHostId)
  if not existing.isNil and not existing.parentNode.isNil:
    existing.parentNode.removeChild(existing)

proc filterShortcuts(host: Element; query: string) =
  ## D-138: the search field narrows the lists to the rows whose name, keys
  ## or group hold what was typed; a group left empty hides with its heading,
  ## and when nothing matches one sentence says so.
  let q = query.strip.toLowerAscii
  let dialog = host.querySelector(".kb-dialog")
  if q.len > 0: dialog.classList.add("is-searching")
  else: dialog.classList.remove("is-searching")
  proc filterRows(container: Element): int =
    for node in container.querySelectorAll("[data-kb-search]"):
      let el = cast[Element](node)
      if el.classList.contains("kb-dup"):
        continue
      if q.len == 0 or q in $el.getAttribute("data-kb-search"):
        el.removeAttribute("hidden")
        inc result
      else:
        el.setAttribute("hidden", "")
  var total = 0
  let stepping = host.querySelector(".kb-stepping")
  if not stepping.isNil:
    let shown = filterRows(stepping)
    if q.len > 0 and shown == 0: stepping.setAttribute("hidden", "")
    else: stepping.removeAttribute("hidden")
    total += shown
  for node in host.querySelectorAll(".kb-group"):
    let group = cast[Element](node)
    let shown = filterRows(group)
    if shown == 0: group.setAttribute("hidden", "")
    else: group.removeAttribute("hidden")
    total += shown
  let none = host.querySelector(".kb-no-match")
  if not none.isNil:
    if q.len > 0 and total == 0:
      none.textContent = cstring("No shortcuts match “" & query.strip & "”.")
      none.removeAttribute("hidden")
    else:
      none.setAttribute("hidden", "")

proc openShortcutsDialog*(query = ""; focusPreset = false)

proc choosePreset(chosen: ShortcutPresetId; query: string) =
  ## A preset is a `keybindings.json` include set (`stepping:<id>`): choosing
  ## one asks the main process to write it into the file (replacing the
  ## previous one); the file's reload re-keys the window and
  ## `refreshShortcutsDialog` redraws the open dialog with its chords. The
  ## dialog stays open, the choice marked at once.
  storePreset(chosen)
  if not data.ipc.isNil:
    data.ipc.send(cstring"CODETRACER::keybindings-import",
                  js{preset: cstring($chosen), replace: true})
  openShortcutsDialog(query, focusPreset = true)

proc openShortcutsDialog*(query = ""; focusPreset = false) =
  ## Show what is bound, and offer the stepping presets (D-138: the design
  ## system's dialog — panel surface, 16px corners, a dimmed backdrop, the
  ## dialog ×, a search field, Close at the foot).
  ##
  ## The chords are the ones the router RUNS (`chordForAction`).
  closeShortcutsDialog()
  if not dismissalRegistered:
    dismissalRegistered = true
    registerDismissal(proc(): bool =
      if not shortcutsDialogOpen():
        return false
      closeShortcutsDialog()
      true)
  let mac = isMacPlatform()
  let active = activePreset()
  let (reference, scopeText) = shortcutReferenceHere()
  let tree = buildShortcutDialog(proc(action: ClientAction): string =
                                   $chordForAction(action),
                                 active, mac, keybindingsNotes,
                                 reference, scopeText,
                                 desktop = inElectron)
  let host = kdom.document.createElement("div")
  host.class = "kb-backdrop"
  host.setAttribute("id", ShortcutDialogHostId)
  host.appendChild(mountShortcutDialog(tree))

  # The preset buttons and the close buttons, wired by the attribute the
  # builder stamped rather than by position — so reordering the picker cannot
  # silently rewire it.
  let search = cast[InputElement](host.querySelector("[data-kb-search-field]"))
  let presetButtons = host.querySelectorAll("[data-kb-preset]")
  for index in 0 ..< presetButtons.len:
    closureScope:
      let button = cast[Element](presetButtons[index])
      let chosen = parsePresetId($button.getAttribute("data-kb-preset"))
      button.addEventListener("click", proc(ev: Event) =
        choosePreset(chosen, $search.value))
  for node in host.querySelectorAll("[data-kb-close]"):
    cast[Element](node).addEventListener("click", proc(ev: Event) =
      closeShortcutsDialog())
  search.addEventListener("input", proc(ev: Event) =
    filterShortcuts(host, $search.value))

  kdom.document.body.appendChild(host)
  if query.len > 0:
    search.value = cstring(query)
    filterShortcuts(host, query)
  if focusPreset:
    let picked = host.querySelector("[data-kb-selected]")
    if not picked.isNil: picked.focus()
  else:
    search.focus()

proc refreshShortcutsDialog*() =
  ## A `keybindings.json` (re)load changed the chords: redraw the dialog if it
  ## is open, keeping what was typed in its search field.
  let host = getElementById(ShortcutDialogHostId)
  if host.isNil:
    return
  let search = host.querySelector("[data-kb-search-field]")
  let query = if search.isNil: "" else: $cast[InputElement](search).value
  openShortcutsDialog(query, focusPreset = not search.isNil and
                      kdom.document.activeElement != search)

var pointerInstalled = false

proc configureShortcuts* =
  ## The keyboard (`installKeyRouter`), the procedures for the mouse's side
  ## buttons, and the command palette's press. Idempotent: the renderer's
  ## start-up paths (init, no trace, the welcome screen) all call it, and each
  ## used to add another `mousedown` listener.
  ##
  ## The side buttons are pointer rows (`BackClick` / `ForwardClick` →
  ## `navigation.back` / `navigation.forward`, `pointer_rows`), resolved by
  ## the window's one pointer listener (`dom_pointer`); what is here is the
  ## procedure each runs — the toolbar's history, as its buttons move it.
  installKeyRouter()
  if pointerInstalled:
    return
  pointerInstalled = true
  registerElementOperation("navigation.back", proc(p: ElementPress): bool =
    moveInDebugHistory(hdOlder)
    true)
  registerElementOperation("navigation.forward", proc(p: ElementPress): bool =
    moveInDebugHistory(hdNewer)
    true)
  # The command palette: a press inside it keeps it open and its input
  # focused (`search` refocuses the input and selects the first result); a
  # press outside closes it.
  kdom.document.addEventListener("mousedown", proc(e: Event) =  # ir1-gate: outside press
    let element = getElementById("command-view")
    if element != nil:
      let rect = element.getBoundingClientRect()
      let mouseEvent = MouseEvent(e)
      let inside = mouseEvent.clientX.float >= rect.left and mouseEvent.clientX.float <= rect.right and
                  mouseEvent.clientY.float >= rect.top and mouseEvent.clientY.float <= rect.bottom
      if inside:
        data.ui.commandPalette.active = true
        data.search(SearchFileRealTime, "".cstring)
      else:
        data.ui.commandPalette.active = false
        data.ui.commandPalette.inAgentMode = false
        if not data.ui.commandPalette.agent.isNil and not data.ui.commandPalette.agent.shell.isNil:
          data.ui.commandPalette.agent.shell.initialized = false
  )
