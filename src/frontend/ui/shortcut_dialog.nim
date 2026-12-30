## The keyboard-shortcuts dialog: what is bound right now, and how to change it.
##
## ## IT LISTS WHAT THE ROUTER RUNS, NOT THE PRESET
##
## Every chord below comes from the `ChordOf` the caller passes —
## `key_router.chordForAction`, the chord the ONE key router RUNS the action
## with (the base keymap, the user's `keybindings.json` over it, a chosen
## preset's `include` set among its rows). It is NOT read from the preset
## table.
##
## That distinction is the whole value of the dialog: a preset chord a user's
## own row removed, or that a row of theirs shadows, shows up as what it is —
## absent, or the user's chord — and what did not load is listed under it
## (`notes`). The dialog cannot flatter the preset.
##
## ## WHY A NODE TREE AND NOT AN HTML STRING
##
## `src/frontend/tests/htmlSinks.test.mjs` pins the renderer's ENTIRE
## `innerHTML` population — every write, each one triaged — so that a new one
## is a red run. This dialog carries a chord, an action name and a hazard
## sentence, all of which are constants today; "it is a literal today" is
## precisely the reasoning that arm S of that file caught missing four real
## sinks. So there is no markup here at all.
##
## `DialogNode` is a plain value: `buildShortcutDialog` produces one and is
## pure and fully testable, and `mountShortcutDialog` walks it with
## `createElement` / `setAttribute` / `textContent`. The mounter has no
## per-row logic — it cannot disagree with the tree — so asserting the tree
## asserts what a user sees.

import std/[strutils, options]

import ../types
import ./shortcut_labels
import ./shortcut_presets

type
  DialogNode* = object
    ## One element of the dialog, as a value.
    tag*: string
    attrs*: seq[(string, string)]
    text*: string
    children*: seq[DialogNode]

  ShortcutDialogRow* = object
    ## One binding, as the dialog states it.
    action*: ClientAction
    label*: string
      ## What the command is called, in the words the toolbar uses.
    chord*: string
      ## The chord as a user reads it — `describeChord` applied to the chord
      ## the CONFIG carries, so it is `Cmd` on a Mac and `Ctrl` elsewhere.
    hazard*: ChordHazard

const PresetActionLabels: array[9, tuple[action: ClientAction; label: string]] = [
  (ClientAction.forwardContinue, "Continue"),
  (ClientAction.reverseContinue, "Reverse continue"),
  (ClientAction.forwardNext, "Step over"),
  (ClientAction.reverseNext, "Step over, backwards"),
  (ClientAction.forwardStep, "Step into"),
  (ClientAction.reverseStep, "Step into, backwards"),
  (ClientAction.forwardStepOut, "Step out"),
  (ClientAction.reverseStepOut, "Step out, backwards"),
  (ClientAction.stop, "Stop"),
]
  ## The reading name of each governed command.
  ##
  ## `$action` would give `forwardStepOut`, which is an identifier and not a
  ## name. These are the toolbar's own words, and the order is the toolbar's
  ## paint order with each reverse move beside its forward one.

proc labelFor*(action: ClientAction): string =
  for entry in PresetActionLabels:
    if entry.action == action:
      return entry.label
  $action

type
  ReferenceLine* = object
    ## One line of the shortcut reference (Base-Keymaps-And-Layer-Stack.md
    ## §5.4, §5.6): a binding live where the focus is, in resolution order —
    ## `keymap_router.shortcutReference`'s `ReferenceEntry`, as the dialog
    ## states it.
    layer*: string
      ## `user:<table>` or `base:<table>` — the layer it resolves in.
    keyText*: string
    operation*: string
    label*: string
      ## The operation's reading name (`operationLabelOf`).
    shadowedBy*: string
      ## "" or the user row that takes this chord (`your row 3`).

type ChordOf = proc(action: ClientAction): string
  ## The chord that runs an action where the focus is — on the desktop,
  ## `ui/key_router.chordForAction` (PLAT-68: the router's, not the YAML's).

proc isLetterKey*(keyText: string): bool =
  ## A binding typed as plain characters, Shift at most: `n`, `r f`, `g g`,
  ## `Shift+G`, `/`, `{`. Such a key types text wherever text can be typed,
  ## so it only works while you are not typing (CUA-Keymap.md §4).
  var any = false
  for piece in keyText.splitWhitespace():
    var key = piece
    if key.startsWith("Shift+") and key.len > "Shift+".len:
      key = key["Shift+".len .. ^1]
    if key.len != 1:
      return false
    any = true
  any


proc dialogHazard*(chord: string; mac, desktop: bool): ChordHazard
  ## Defined with the hints, below.

proc shortcutDialogRows*(chordOf: ChordOf; mac: bool;
                         desktop = false): seq[ShortcutDialogRow] =
  ## The bindings in force, in reading order.
  ##
  ## An action with NO chord produces NO ROW. That is what makes the `None`
  ## preset's dialog honest, and it is also what would expose a chord the
  ## user's `keybindings.json` removed — the row would simply be missing,
  ## rather than present and lying.
  ##
  ## A one-key binding (`n`, `r c`) is no preset's: it works in read-only
  ## code whichever preset is chosen, and is listed under "Letter keys". Put
  ## here it showed `c`, `n`, `s` under "No stepping shortcuts are bound"
  ## when the code had the focus (Nikolay's review, 2026-12-29), so this list
  ## holds the preset's keys only.
  for entry in PresetActionLabels:
    let chord = chordOf(entry.action)
    if chord.len == 0 or isLetterKey(chord) or
       isLetterKey(describeChord(chord, mac)):
      continue
    result.add ShortcutDialogRow(
      action: entry.action,
      label: entry.label,
      chord: describeChord(chord, mac),
      hazard: dialogHazard(chord, mac, desktop))

# ---------------------------------------------------------------------------
# D-138: how the dialog reads.
#
# A header (title + the dialog ×, the only close button: Esc closes too), a
# search field with a line saying where "here" is, then the lists that scroll
# under it — Stepping with its preset switcher centred, then every shortcut
# live where the focus is, sorted into groups the way other editors sort
# theirs (Debugging, Navigation, Search, Editing, …). A chord is drawn
# as key caps; the "+" and the space between chords stay real text, so a
# row's `.kb-chord` still reads `Shift+F8` to a screen reader and a scenario.
# ---------------------------------------------------------------------------

proc chordCaps*(chord, cls: string): DialogNode =
  ## A chord as key caps: `Shift+F8` → [Shift] + [F8]; `Ctrl+K Ctrl+W` →
  ## two groups with a space between. The node's text, read whole, is the
  ## chord as given.
  result = DialogNode(tag: "kbd", attrs: @[("class", cls)])
  var first = true
  for single in chord.splitWhitespace():
    if not first:
      result.children.add DialogNode(tag: "span",
        attrs: @[("class", "kb-then")], text: " ")
    first = false
    # `Ctrl++` is Ctrl and the plus key: an empty piece is a "+".
    var keys: seq[string] = @[]
    let pieces = single.split('+')
    for i, piece in pieces:
      if piece.len == 0:
        if i == pieces.len - 1 or (i > 0 and pieces[i - 1].len == 0):
          keys.add "+"
        continue
      keys.add piece
    for i, key in keys:
      if i > 0:
        result.children.add DialogNode(tag: "span",
          attrs: @[("class", "kb-plus")], text: "+")
      result.children.add DialogNode(tag: "span",
        attrs: @[("class", "kb-key")], text: key)

proc humanName*(operation: string): string =
  ## A reading name for an operation that has none of its own:
  ## `editor.move-char-left` → `Move char left`.
  var name = operation
  let dot = name.rfind('.')
  if dot >= 0 and dot < name.high:
    name = name[dot + 1 .. ^1]
  # "re-record" is one word with its hyphen, not "re record".
  name = name.replace("re-record", "re\x01record")
  name = name.replace('-', ' ').replace('_', ' ').replace('\x01', '-')
  if name.len > 0:
    name[0] = name[0].toUpperAscii
  name

proc scopeSummary*(scopeText: string): string =
  ## Where the focus is, in words: the pane, and the file when one is named.
  ## `window:window / tab:tab:1 / pane:editor / editor:editor:/…/main.rb` →
  ## `Editor · main.rb`.
  var pane, file = ""
  for segment in scopeText.split(" / "):
    let s = segment.strip
    if s.startsWith("pane:"):
      pane = humanName(s["pane:".len .. ^1])
    let slash = s.rfind('/')
    if slash >= 0 and slash < s.high:
      file = s[slash + 1 .. ^1]
  if pane.len > 0 and file.len > 0: pane & " · " & file
  elif pane.len > 0: pane
  else: file

proc spellReferenceKey(keyText: string; mac: bool): string =
  ## The router's chord, as this machine's keyboard names its keys. Only
  ## `Alt` changes (Option on a Mac, the same key): the router's `Ctrl` IS
  ## the Control key on a Mac too, so it is not respelled `Cmd`.
  if not mac:
    return keyText
  var spelled: seq[string] = @[]
  for single in keyText.splitWhitespace():
    var parts = single.split('+')
    for i in 0 ..< parts.high:
      if parts[i].toUpperAscii == "ALT":
        parts[i] = "Option"
    spelled.add parts.join("+")
  spelled.join(" ")

proc searchText(parts: varargs[string]): string =
  for p in parts:
    if result.len > 0: result.add ' '
    result.add p.toLowerAscii

proc hazardNote*(h: ChordHazard): string =
  ## One sentence under the Stepping list for every kind of hint its rows
  ## carry, said once instead of beside each row.
  case h
  of chNone: ""
  of chBrowserReserved:
    "A browser takes these keys before CodeTracer can see them."
  of chMacFunctionRow:
    "To press F-keys without Fn, turn on “Use F1, F2, etc. keys as " &
      "standard function keys” in System Settings › Keyboard."
  of chShadowsBrowser:
    "This is also a browser's reload key; CodeTracer takes it here."

proc keyHint*(h: ChordHazard): string =
  ## The few quiet words beside a key the platform gets in the way of.
  ##
  ## D-138: words, not a warning sign. The sign read as "broken" on every
  ## stepping row of a Mac, and said nothing until the sentence under the
  ## list was found; "with Fn" says what to do, where the key is (Nikolay,
  ## 2026-12-29).
  case h
  of chNone: ""
  of chMacFunctionRow: "with Fn"
  of chBrowserReserved: "taken by the browser"
  of chShadowsBrowser: "replaces reload"

proc hasFunctionKey*(chord: string): bool =
  ## Is any step of this chord an F-key (`F8`, `Shift+F10`, `Ctrl+K F5`)?
  for single in chord.splitWhitespace():
    let key = chordKeyToken(single)
    if key.len >= 2 and key[0] == 'F' and key[1] in {'0' .. '9'}:
      return true

proc dialogHazard*(chord: string; mac, desktop: bool): ChordHazard =
  ## What gets in the way of this chord in the app the user is running.
  ##
  ## `hazardOf` speaks for a browser tab. In the desktop app nothing above
  ## the page takes F5, F11 or F12 (no browser reload, full screen or
  ## developer tools there), so the only thing left is the Mac's function
  ## row — which, on a Mac, every F-key passes through.
  if desktop:
    (if mac and hasFunctionKey(chord): chMacFunctionRow else: chNone)
  else:
    hazardOf(chord, mac)

const ShortcutCategories* = [
  "Debugging", "Letter keys", "Values in code", "General", "Navigation",
  "Search",
  "Editing", "Cursor and selection", "Multiple cursors", "Folding", "Tabs",
  "Panes and layout", "View", "Build and test", "Lists", "Other"]
  ## D-138: the groups the reference is sorted into, in this order — the
  ## debugger's own first, then as VS Code's and JetBrains' keyboard
  ## references group theirs (general, navigation, search, editing, …).
  ## "Letter keys" holds the one-key bindings (`n`, `g g`, `Shift+G`, `/`)
  ## that work only while you are not typing (CUA-Keymap.md §4, the
  ## navigation keymap's normal mode): listed apart, as editors list their
  ## Vim-style keys apart, so they do not crowd the F-key rows.

proc shortcutCategory*(operation: string): string =
  ## Which group an operation is listed under.
  let op = operation
  proc starts(prefixes: varargs[string]): bool =
    for p in prefixes:
      if op.startsWith(p): return true
    false
  if starts("debugger.", "editor.toggle-breakpoint",
            "editor.toggle-inline-breakpoint", "editor.toggle-tracepoint",
            "editor.trace-", "session.re-record", "session.toggle-product-mode"):
    "Debugging"
  elif starts("flow."): "Values in code"
  elif starts("build.", "tests."): "Build and test"
  elif starts("search.", "find."): "Search"
  elif starts("session-tabs."): "Tabs"
  elif starts("layout."): "Panes and layout"
  elif starts("view.", "window.zoom", "gaze.", "editor.toggle-word-wrap",
              "editor.center-on-pointer",
              "editor.toggle-tab-moves-focus", "editor.scroll-"):
    "View"
  elif starts("navigation.", "problems.", "process-switcher.", "inbox.",
              "palette.go-to-symbol", "editor.jump-to-value-origin",
              "move-matching-bracket"):
    "Navigation"
  elif starts("palette.", "help.", "preferences.", "menu.", "context-menu.",
              "session.open-file", "window.", "editor.toggle-read-only",
              "command-line."):
    "General"
  elif starts("list."): "Lists"
  elif starts("fold", "unfold", "toggle-fold"): "Folding"
  elif "cursor" in op or op.endsWith("-matches"): "Multiple cursors"
  elif starts("move-", "extend-", "select-", "expand-", "undo-selection"):
    "Cursor and selection"
  elif '.' notin op or starts("editor.", "clipboard"): "Editing"
  else: "Other"

proc referenceCategory*(operation, keyText: string): string =
  ## The group a reference line is listed under: "Letter keys" for a
  ## one-key binding, else its operation's group (`shortcutCategory`).
  if isLetterKey(keyText): "Letter keys" else: shortcutCategory(operation)

const LetterKeysPlace* = "when you aren't typing"
  ## Said beside the "Letter keys" heading.

proc layerPlace*(layer: string): string =
  ## Where a layer's shortcuts work, as the words beside a group's heading:
  ## "" for the window-wide layer (it needs no note), "in the editor",
  ## "yours · in the editor".
  let colon = layer.find(':')
  let source = if colon > 0: layer[0 ..< colon] else: ""
  let table = if colon >= 0: layer[colon + 1 .. ^1] else: layer
  var words = ""
  for i, c in table:
    if c.isUpperAscii and i > 0:
      words.add ' '
    words.add c.toLowerAscii
  words = words.replace('-', ' ').replace('_', ' ')
  let place = if words in ["global", "window", ""]: "" else: "in the " & words
  if source == "user":
    (if place.len > 0: "yours · " & place else: "yours")
  else: place

proc referenceNode*(reference: seq[ReferenceLine];
                    scopeText: string; mac = false;
                    alreadyShown: seq[string] = @[]): DialogNode =
  ## **THE SHORTCUT REFERENCE** (§5.4: *"the shortcut reference lists the
  ## active layers in order"*; §5.6: each user shadow *"is listed in the load
  ## report and in the shortcut reference"*): every binding live for the
  ## focused scope path, layer by layer in the order a key is resolved, a
  ## shadowed base row marked with the user row that takes its chord.
  ##
  ## D-138: inside each layer the rows are sorted into groups
  ## (`shortcutCategory`), each under its own heading; the layers keep their
  ## order and each appears once. A debugger row whose key the Stepping list
  ## above already shows (`alreadyShown`) is kept but not drawn twice.
  result = DialogNode(tag: "div", attrs: @[
    ("class", "kb-reference"), ("data-kb-reference", $reference.len),
    ("data-kb-scope", scopeText)])
  var at = 0
  while at < reference.len:
    let layer = reference[at].layer
    var stop = at
    while stop < reference.len and reference[stop].layer == layer:
      inc stop
    for category in ShortcutCategories:
      var group = DialogNode(tag: "div", attrs: @[
        ("class", "kb-group"), ("data-kb-ref-layer-title", layer),
        ("data-kb-category", category)])
      var head = @[DialogNode(tag: "h4", attrs: @[("class", "kb-group-title")],
                              text: category)]
      var place = layerPlace(layer)
      if category == "Letter keys":
        place = (if place.len > 0: place & " · " else: "") & LetterKeysPlace
      if place.len > 0:
        head.add DialogNode(tag: "span", attrs: @[("class", "kb-group-where")],
                            text: place)
      group.children.add DialogNode(tag: "div",
        attrs: @[("class", "kb-group-head")], children: head)
      var rows = 0
      var drawn = 0
      for line in reference[at ..< stop]:
        if referenceCategory(line.operation, line.keyText) != category:
          continue
        inc rows
        # An operation with no reading name of its own comes back as its id
        # (`move-char-left`): say it in words.
        let label = if line.label.len > 0 and line.label != line.operation and
                       '-' notin line.label and '.' notin line.label: line.label
                    else: humanName(line.operation)
        let shown = spellReferenceKey(line.keyText, mac)
        var cls = "kb-ref-row"
        if line.operation.startsWith("debugger.") and shown in alreadyShown:
          cls.add " kb-dup"
        else:
          inc drawn
        var attrs = @[("class", cls), ("data-kb-ref-layer", line.layer),
                      ("data-kb-ref-key", line.keyText),
                      ("data-kb-ref-operation", line.operation),
                      ("data-kb-search", searchText(label, shown,
                                                    line.operation, category))]
        var cells = @[
          DialogNode(tag: "span", attrs: @[("class", "kb-ref-label")],
                     text: label)]
        if line.shadowedBy.len > 0:
          attrs.add ("data-kb-ref-shadowed-by", line.shadowedBy)
          cells.add DialogNode(tag: "span", attrs: @[("class", "kb-ref-shadow")],
                               text: "shadowed by " & line.shadowedBy)
        # On a Mac every F-key is a media key first: "with Fn", as in the
        # Stepping list.
        if mac and hasFunctionKey(line.keyText):
          attrs.add ("data-kb-ref-hint", hazardMarker(chMacFunctionRow))
          cells.add DialogNode(tag: "span", attrs: @[("class", "kb-key-hint")],
                               text: keyHint(chMacFunctionRow))
        cells.add chordCaps(shown, "kb-ref-key")
        group.children.add DialogNode(tag: "div", attrs: attrs, children: cells)
      if rows > 0:
        # A group whose every row is a Stepping repeat would be a bare
        # heading: keep its rows (the reference stays whole), hide the group.
        if drawn == 0:
          group.attrs.add ("hidden", "")
        result.children.add group
    at = stop

proc buildShortcutDialog*(chordOf: ChordOf; active: ShortcutPresetId;
                          mac: bool; notes: seq[string] = @[];
                          reference: seq[ReferenceLine] = @[];
                          scopeText = ""; desktop = false): DialogNode =
  ## The whole dialog, as a value.
  ##
  ## `data-kb-rows` DECLARES THE COUNT IT DREW, and it is `$rows.len` rather
  ## than a constant on purpose: all three binding presets hold nine moves, so
  ## a mutation replacing the expression with the literal `"9"` is invisible to
  ## any test that only looks at a preset. `shortcut_dialog_test.nim` builds a
  ## config whose count is not nine for exactly that reason.
  let rows = shortcutDialogRows(chordOf, mac, desktop)

  var table = DialogNode(tag: "div", attrs: @[("class", "kb-rows"),
                                              ("data-kb-rows", $rows.len)])
  var hazardKinds: seq[ChordHazard] = @[]
  for row in rows:
    var attrs = @[("class", "kb-row"), ("data-kb-action", $row.action),
                  ("data-kb-search", searchText(row.label, row.chord))]
    var cells = @[
      DialogNode(tag: "span", attrs: @[("class", "kb-label")],
                 text: row.label)]
    if row.hazard != chNone:
      attrs.add ("data-kb-hazard", hazardMarker(row.hazard))
      # The words beside the key ("with Fn"); how to do without them is said
      # once, under the list.
      cells.add DialogNode(tag: "span", attrs: @[("class", "kb-key-hint")],
                           text: keyHint(row.hazard))
      if row.hazard notin hazardKinds:
        hazardKinds.add row.hazard
    cells.add chordCaps(row.chord, "kb-chord")
    table.children.add DialogNode(tag: "div", attrs: attrs, children: cells)

  # A SENTENCE, NEVER AN EMPTY TABLE. `None` is a choice a user can make, and
  # an empty table reads as a dialog that failed to load — the one thing a
  # settings surface must not look like. With no rows the Stepping list is
  # left out (below) and the chosen preset's own sentence, under the picker,
  # is the one that says so ("No stepping shortcuts are bound. …"): it was
  # said twice, once there and once in place of the list (Nikolay,
  # 2026-12-29).

  var hazardNotes = DialogNode(tag: "div", attrs: @[("class", "kb-hazard-notes")])
  for hazard in hazardKinds:
    hazardNotes.children.add DialogNode(tag: "p",
      attrs: @[("class", "kb-hazard-note"),
               ("data-kb-hazard-note", hazardMarker(hazard))],
      text: hazardNote(hazard))

  # The four presets as one tab-switcher track (D-132's look); a choice of
  # one, so a radio group to a screen reader, named "Stepping keys" there.
  # The name is not drawn: the sentence under the tabs and the Stepping box
  # below say what they choose (Nikolay, 2026-12-29: "remove the title").
  var picker = DialogNode(tag: "div", attrs: @[
    ("class", "kb-presets"), ("data-kb-active", $active),
    ("role", "radiogroup"), ("aria-label", "Stepping keys")])
  for id in ShortcutPresetId:
    var attrs = @[("class", "kb-preset"), ("data-kb-preset", $id),
                  ("type", "button"), ("role", "radio"),
                  ("aria-checked", (if id == active: "true" else: "false")),
                  ("tabindex", (if id == active: "0" else: "-1"))]
    if id == active:
      attrs.add ("data-kb-selected", "true")
    picker.children.add DialogNode(tag: "button", attrs: attrs, children: @[
      DialogNode(tag: "span", attrs: @[("class", "kb-preset-name")],
                 text: presetName(id))])

  var shownChords: seq[string] = @[]
  for row in rows:
    shownChords.add row.chord

  # D-138: the four presets centred, the chosen preset's sentence under them,
  # no box and no label; the stepping moves follow as a list group like the
  # others, headed "Stepping". A "Stepping" heading once sat above the tabs
  # and read as their title, and with `None` it headed nothing (Nikolay,
  # 2026-12-29: "What is this 'Stepping' title?").
  var steppingChildren = @[
    DialogNode(tag: "div", attrs: @[("class", "kb-chooser")],
      children: @[
        picker,
        DialogNode(tag: "p", attrs: @[("class", "kb-preset-why")],
                   text: presetWhy(active, desktop))])]
  if rows.len > 0:
    steppingChildren.add DialogNode(tag: "div",
      attrs: @[("class", "kb-stepping-list")],
      children: @[
        DialogNode(tag: "div", attrs: @[("class", "kb-group-head")], children: @[
          DialogNode(tag: "h4", attrs: @[("class", "kb-group-title"),
                                         ("id", "kb-stepping-title")],
                     text: "Stepping")]),
        table,
        hazardNotes])
  let stepping = DialogNode(tag: "section",
    attrs: @[("class", "kb-section kb-stepping"),
             ("aria-label", "Stepping")],
    children: steppingChildren)

  let scope = scopeSummary(scopeText)
  let everything = DialogNode(tag: "section",
    attrs: @[("class", "kb-section kb-all"),
             ("aria-label", "All shortcuts here")],
    children: @[referenceNode(reference, scopeText, mac, shownChords)])

  DialogNode(
    tag: "div",
    attrs: @[("class", "kb-dialog"), ("role", "dialog"),
             ("aria-modal", "true"), ("aria-labelledby", "kb-title")],
    children: @[
      DialogNode(tag: "div", attrs: @[("class", "kb-header")], children: @[
        DialogNode(tag: "h2", attrs: @[("class", "kb-title"), ("id", "kb-title")],
                   text: "Keyboard shortcuts"),
        DialogNode(tag: "button", attrs: @[
          ("class", "ct-button-image-sm-secondary ct-panel-close ct-dialog-close kb-x"),
          ("type", "button"), ("title", "Close"), ("aria-label", "Close"),
          ("data-kb-close", "true")])]),
      DialogNode(tag: "input", attrs: @[
        ("class", "ct-input-panel ct-input-search-image kb-search"),
        ("type", "search"), ("placeholder", "Search shortcuts"),
        ("aria-label", "Search shortcuts"), ("spellcheck", "false"),
        ("autocomplete", "off"), ("data-kb-search-field", "true")]),
      DialogNode(tag: "p", attrs: @[("class", "kb-scope")],
                 text: (if scope.len > 0: "Shortcuts that work here: " & scope
                        else: "")),
      DialogNode(tag: "div", attrs: @[("class", "kb-body")], children: @[
        # PLAT-68: what the last `keybindings.json` load said — a row that did
        # not load, a base row a user row shadows — never silent.
        DialogNode(tag: "div", attrs: @[("class", "kb-notes"),
                                        ("data-kb-notes", $notes.len)],
                   children: (block:
                     var lines: seq[DialogNode] = @[]
                     for n in notes:
                       lines.add DialogNode(tag: "div",
                                            attrs: @[("class", "kb-note")],
                                            text: n)
                     lines)),
        stepping,
        everything,
        DialogNode(tag: "p", attrs: @[("class", "kb-no-match"),
                                      ("hidden", "true"),
                                      ("aria-live", "polite")])]),
      # One way to close: the × in the title row (and Escape). The foot's
      # Close repeated it (Nikolay, 2026-12-29: "There are 2 close buttons,
      # why?").
    ])

when defined(js):
  import std/dom

  proc mountShortcutDialog*(node: DialogNode): dom.Element =
    ## The tree as DOM.
    ##
    ## Deliberately generic: it walks `DialogNode` and knows nothing about
    ## chords, presets or hazards, so it cannot disagree with the tree that
    ## `buildShortcutDialog` produced and the tests assert. `textContent` and
    ## `setAttribute` only — no markup enters the document here, which is what
    ## keeps `htmlSinks.test.mjs`'s pinned `innerHTML` population unchanged.
    result = dom.document.createElement(cstring(node.tag))
    for (name, value) in node.attrs:
      result.setAttribute(cstring(name), cstring(value))
    if node.text.len > 0:
      result.textContent = cstring(node.text)
    for child in node.children:
      result.appendChild(mountShortcutDialog(child))
