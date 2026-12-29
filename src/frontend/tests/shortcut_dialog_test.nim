## The dialog states the bindings in force, and the preference resolves.
##
## LANE: `frontend-js` (listed in `ci/lib/test-lane-files.sh`).
##
## Compile and run:
##   nim js -r src/frontend/tests/shortcut_dialog_test.nim
##
## ## The two failures this file is written against
##
## 1. A DIALOG THAT FLATTERS THE PRESET. The dialog must print the chord that
##    RUNS each move, not the one a preset table asked for. PLAT-68: a preset
##    is a `keybindings.json` include set (`binding_sets`, `stepping:<id>`)
##    laid over the CUA base, and the dialog reads each move's chord from the
##    router that resolves keys (`keymap_router.chordFor`, the desktop's
##    `chordForAction`). Every assertion below builds that router.
##
## 2. A RENDERER THAT IGNORES ITS ARGUMENT. "The dialog lists the bindings" is
##    satisfied perfectly by a renderer that always draws the same nine rows.
##    So every claim here has a negative: a different preset must draw
##    different chords, and `None` must draw none.
##
## The count assertion has its own trap and its own answer. All three binding
## presets hold exactly nine moves, so `$rows.len` and the literal `"9"` render
## identically and a mutation swapping one for the other survives any test that
## only looks at a preset. The `None` preset and a user keymap that removes
## four moves are what make the count discriminating.
##
## No mocks: the shipped base rows, binding sets and router.

import std/[strutils, unittest, options, sets]
import ../../common/assertion_tally

import ../types
import ../ui/shortcut_dialog
import ../ui/shortcut_presets
import ../ui/shortcut_preference
import ../viewmodel/keymap/[keymap_router, client_actions, user_keymap,
                            operation_catalogue, scope_path, context_keys,
                            editing_keymap]

const Desktop = KeyDelivery(frontEnd: feDesktop, platform: pkLinux,
                            keyProtocol: kpNative)

type ChordOf = proc(action: ClientAction): string
  ## `buildShortcutDialog`'s lookup, spelled here.

proc chordOfUser(userText: string): ChordOf =
  ## The desktop's `chordForAction` over a CUA router with `userText` as the
  ## user's `keybindings.json`, at the window.
  let router = initKeymapRouter(bkCua, Desktop,
                                user = parseUserKeymap(userText))
  result = proc(action: ClientAction): string =
    let op = operationOfClientAction($action)
    if op.len == 0:
      return ""
    let (name, arg) = splitOperation(op)
    router.chordFor(name, SessionFacts(product: pmDebug,
                                       editor: sourceViewFacts()),
                    @[element(ekWindow, "window")], nmNormal, arg)

proc chordOfPreset(id: ShortcutPresetId): ChordOf =
  ## A preset IS its include set; CUA's own stepping (`codetracer`) is none.
  chordOfUser(if id == spCodeTracer: ""
              else: """[{"include": "stepping:""" & $id & """"}]""")

var countedAssertions = 0

template counted(condition: untyped) =
  inc countedAssertions
  check condition

const ExpectedAssertions = 1536
  ## D-138 no label, no box: 1561 → 1536 — the "Stepping keys" label and the
  ## row that held it are gone from the no-markup walk (fewer nodes, text
  ## and attributes); the screen-reader name test adds 3.
  ## D-138 "with Fn": 1583 → 1561 — a platform hint is one text node where
  ## the warning sign was a span with a role and a label, and each note under
  ## the list is one line where it was a sign, the keys and the sentence (the
  ## no-markup walk visits fewer nodes); the hint, desktop and full-list
  ## tests add theirs.
  ## D-138 stepping box: 1556 → 1583 — the "Stepping keys" box and the
  ## Stepping list as a group in the no-markup walk, the None sentence said
  ## once, and letter keys kept out of the Stepping list.
  ## D-138 regrouping: 1538 → 1556 — the groups (the reference's rows sit in
  ## ShortcutCategories' order), Letter keys, the one ×, layerPlace in place of
  ## layerHeading, and the footer Close gone from the no-markup walk.
  ## D-138: 871 → 1538 — the no-markup walk counts every node and attribute,
  ## and the redesigned dialog has more of both (header, search field, key
  ## caps, sections, notes): 652; its own suite (key caps read whole, names in
  ## words, each platform note once): 15.
  ## PLAT-68: 809 → 825 — the rows are read from the router, per preset's
  ## include set, and the whole-run check after the last test asserts every move of a bound preset has
  ## a chord there. 825 → 871: the shortcut reference's own case (10), and
  ## its section in every dialog the no-markup walk visits (4 dialogs × 9:
  ## the section and its heading, their text, tags and attributes).

const boundPresets = [spCodeTracer, spVsCode, spChorded]

proc walk(node: DialogNode; visit: proc(n: DialogNode)) =
  visit(node)
  for child in node.children:
    walk(child, visit)

proc nodesWithAttr(node: DialogNode; name: string): seq[DialogNode] =
  var acc: seq[DialogNode] = @[]
  walk(node, proc(n: DialogNode) =
    for (attr, _) in n.attrs:
      if attr == name:
        acc.add n)
  acc

proc attrValue(node: DialogNode; name: string): string =
  for (attr, value) in node.attrs:
    if attr == name:
      return value
  ""

proc attrValues(node: DialogNode; name: string): seq[string] =
  for found in nodesWithAttr(node, name):
    result.add found.attrValue(name)

proc kbdText(n: DialogNode): string =
  ## A chord element's text, read whole: D-138 draws a chord as key caps
  ## (`[Shift]+[F8]`), the "+" and the space between chords real text, so
  ## the caps joined are the chord.
  result = n.text
  for c in n.children: result.add kbdText(c)

proc allText(node: DialogNode): string =
  var acc = ""
  walk(node, proc(n: DialogNode) =
    if n.text.len > 0:
      acc.add n.text & "\n")
  acc

suite "the keyboard shortcuts dialog":

  test "the dialog lists EXACTLY the bindings, and declares the count it drew":
    for id in boundPresets:
      let config = chordOfPreset(id)
      let dialog = buildShortcutDialog(config, id, mac = false)
      let rows = nodesWithAttr(dialog, "data-kb-action")
      counted rows.len == PresetActions.len
      counted attrValue(nodesWithAttr(dialog, "data-kb-rows")[0],
                        "data-kb-rows") == $rows.len
      # And each row names its action and spells the chord the CONFIG carries.
      for action in PresetActions:
        let matching = block:
          var acc: seq[DialogNode] = @[]
          for row in rows:
            if row.attrValue("data-kb-action") == $action:
              acc.add row
          acc
        checkpoint($id & " row for " & $action)
        counted matching.len == 1
        var chordText = ""
        for cell in matching[0].children:
          if cell.tag == "kbd":
            chordText = kbdText(cell)
        counted chordText == describeChord(config(action), mac = false)
        counted chordText.len > 0

  test "the count is DECLARED, not assumed — a config with fewer rows says so":
    ## THE MUTATION THIS EXISTS FOR. All three presets bind nine moves, so
    ## `$rows.len` and `"9"` are the same string for every preset. `None` binds
    ## none, and a partial config binds some, and only those distinguish them.
    let emptyDialog = buildShortcutDialog(chordOfPreset(spNone), spNone,
                                          mac = false)
    counted nodesWithAttr(emptyDialog, "data-kb-action").len == 0
    counted nodesWithAttr(emptyDialog, "data-kb-rows").len == 0

    # A keymap that binds SOME of the family: CUA's own, with the four
    # reverse moves' chords removed by the user — five rows, a number no
    # preset produces.
    let partial = chordOfUser("""[
      { "key": "shift+f8", "command": "-debugger.reverse-continue" },
      { "key": "shift+f10", "command": "-debugger.reverse-step-over" },
      { "key": "shift+f11", "command": "-debugger.reverse-step-into" },
      { "key": "shift+f12", "command": "-debugger.reverse-step-out" }
    ]""")

    let partialDialog = buildShortcutDialog(partial, spCodeTracer, mac = false)
    let partialRows = nodesWithAttr(partialDialog, "data-kb-action")
    counted partialRows.len == 5
    counted attrValue(nodesWithAttr(partialDialog, "data-kb-rows")[0],
                      "data-kb-rows") == "5"
    counted attrValue(nodesWithAttr(partialDialog, "data-kb-rows")[0],
                      "data-kb-rows") != "9"
    # And the rows drawn are the five still bound, not the first five of a
    # table the builder looked up for itself.
    var drawn: HashSet[string]
    for row in partialRows:
      drawn.incl row.attrValue("data-kb-action")
    for action in [ClientAction.forwardContinue, ClientAction.forwardNext,
                   ClientAction.forwardStep, ClientAction.forwardStepOut,
                   ClientAction.stop]:
      counted $action in drawn
    for action in [ClientAction.reverseContinue, ClientAction.reverseNext,
                   ClientAction.reverseStep, ClientAction.reverseStepOut]:
      counted $action notin drawn

  test "a DIFFERENT preset draws DIFFERENT chords under the same labels":
    ## The negative that a renderer ignoring its config would fail.
    var rendered: seq[string] = @[]
    for id in boundPresets:
      let dialog = buildShortcutDialog(chordOfPreset(id), id,
                                       mac = false)
      var chords: seq[string] = @[]
      walk(dialog, proc(n: DialogNode) =
        if n.tag == "kbd":
          chords.add kbdText(n))
      counted chords.len == PresetActions.len
      rendered.add chords.join(",")
      # The LABELS are the same across presets; only the chords move.
      counted "Step over" in allText(dialog)
      counted "Reverse continue" in allText(dialog)
    counted rendered.len == boundPresets.len
    counted rendered.toHashSet.len == boundPresets.len

  test "the empty preset renders a sentence, never an empty table":
    ## `None` is a choice a user can make. An empty table reads as a dialog
    ## that failed to load, which is the one thing a settings surface must not
    ## look like.
    let dialog = buildShortcutDialog(chordOfPreset(spNone), spNone,
                                     mac = false)
    counted nodesWithAttr(dialog, "data-kb-action").len == 0
    let text = allText(dialog)
    counted "No stepping shortcuts are bound" in text
    counted "toolbar buttons" in text and "still work" in text
    # Said once: under the presets, not again in place of the list (D-138).
    counted text.count("No stepping shortcuts are bound") == 1
    # It still offers every preset, so the choice is reversible from inside it.
    let offered = dialog.attrValues("data-kb-preset").toHashSet
    counted offered.len == 4
    for id in ShortcutPresetId:
      counted $id in offered

  test "the dialog marks which preset is active, and exactly one":
    for id in ShortcutPresetId:
      let dialog = buildShortcutDialog(chordOfPreset(id), id,
                                       mac = false)
      let selected = nodesWithAttr(dialog, "data-kb-selected")
      counted selected.len == 1
      counted selected[0].attrValue("data-kb-preset") == $id
      counted attrValue(nodesWithAttr(dialog, "data-kb-active")[0],
                        "data-kb-active") == $id
      # Every preset is offered with the sentence saying who it is for.
      counted presetWhy(id) in allText(dialog)

  test "hazards are drawn exactly where `hazardOf` finds one":
    ## Counted against the function rather than a number, on both platforms and
    ## every preset — so a builder that dropped the hazard, or printed it on
    ## every row, fails.
    for id in boundPresets:
      let config = chordOfPreset(id)
      for mac in [false, true]:
        var expected = 0
        for action in PresetActions:
          let chord = config(action)
          if chord.len > 0 and hazardOf(chord, mac) != chNone:
            inc expected
        let dialog = buildShortcutDialog(config, id, mac)
        checkpoint($id & " mac=" & $mac & " expecting " & $expected)
        counted nodesWithAttr(dialog, "data-kb-hazard").len == expected

  test "the same preset draws a DIFFERENT dialog on a Mac":
    ## `hazardOf` is a function of the chord and the platform, never a field.
    ## The proof that this is real is that one preset yields two dialogs.
    let config = chordOfPreset(spCodeTracer)
    let onMac = buildShortcutDialog(config, spCodeTracer, mac = true)
    let notMac = buildShortcutDialog(config, spCodeTracer, mac = false)
    counted allText(onMac) != allText(notMac)
    counted nodesWithAttr(onMac, "data-kb-hazard").len >
            nodesWithAttr(notMac, "data-kb-hazard").len
    # The browser-reserved count does NOT move between platforms: F11 and F12
    # are taken above the page everywhere.
    var reservedOnMac = 0
    var reservedOffMac = 0
    for n in nodesWithAttr(onMac, "data-kb-hazard"):
      if n.attrValue("data-kb-hazard") == "reserved": inc reservedOnMac
    for n in nodesWithAttr(notMac, "data-kb-hazard"):
      if n.attrValue("data-kb-hazard") == "reserved": inc reservedOffMac
    counted reservedOnMac == reservedOffMac
    counted reservedOnMac > 0

  test "the browser-safe preset draws no hazard at all, on either platform":
    for mac in [false, true]:
      let dialog = buildShortcutDialog(chordOfPreset(spChorded),
                                       spChorded, mac)
      counted nodesWithAttr(dialog, "data-kb-hazard").len == 0
    # THE NEGATIVE: the same code path DOES draw hazards for another preset.
    counted nodesWithAttr(
      buildShortcutDialog(chordOfPreset(spCodeTracer), spCodeTracer,
                          mac = true), "data-kb-hazard").len > 0

  test "a Mac reads Cmd where a PC reads Ctrl, in the chord the dialog draws":
    ## The modifier decision, asserted on the text a user actually sees rather
    ## than on `describeChord` alone.
    let config = chordOfPreset(spChorded)
    var macChords: seq[string] = @[]
    var pcChords: seq[string] = @[]
    walk(buildShortcutDialog(config, spChorded, mac = true),
         proc(n: DialogNode) = (if n.tag == "kbd": macChords.add kbdText(n)))
    walk(buildShortcutDialog(config, spChorded, mac = false),
         proc(n: DialogNode) = (if n.tag == "kbd": pcChords.add kbdText(n)))
    counted macChords.len == PresetActions.len
    counted pcChords.len == PresetActions.len
    for chord in macChords:
      counted chord.startsWith("Cmd+")
      counted not chord.contains("Ctrl")
    for chord in pcChords:
      counted chord.startsWith("Ctrl+")
      counted not chord.contains("Cmd")
    # And the literal, so both sides being wrong together is still caught.
    counted "Ctrl+Alt+O" in pcChords
    counted "Cmd+Option+O" in macChords

  test "the dialog carries no markup — every string is a text node":
    ## `htmlSinks.test.mjs` pins the renderer's whole `innerHTML` population.
    ## This dialog adds none, and the way that is kept true is that the builder
    ## produces text and attributes only. A `<` appearing in either would mean
    ## somebody had started assembling markup.
    for id in ShortcutPresetId:
      let dialog = buildShortcutDialog(chordOfPreset(id), id,
                                       mac = false)
      walk(dialog, proc(n: DialogNode) =
        counted not n.text.contains('<')
        counted not n.tag.contains('<')
        for (_, value) in n.attrs:
          counted not value.contains('<'))

suite "D-138: how the dialog reads":

  test "key caps still read as the whole chord":
    for chord in ["F8", "Shift+F8", "Ctrl+K Ctrl+W", "Ctrl+Shift+Left", "Ctrl++"]:
      checkpoint(chord)
      counted kbdText(chordCaps(chord, "kb-chord")) == chord

  test "an operation with no reading name is said in words":
    counted humanName("editor.move-char-left") == "Move char left"
    counted humanName("debugger.step-over") == "Step over"
    counted humanName("session.re-record") == "Re-record"
    counted layerPlace("base:global") == ""
    counted layerPlace("base:editor") == "in the editor"
    counted layerPlace("user:editor") == "yours · in the editor"
    counted scopeSummary("window:window / tab:tab:1 / pane:editor / editor:editor:/a/b/main.rb") == "Editor · main.rb"

  test "shortcuts are sorted into groups, the debugger's first":
    counted shortcutCategory("debugger.step-over") == "Debugging"
    counted shortcutCategory("editor.toggle-breakpoint") == "Debugging"
    counted shortcutCategory("flow.set-inline") == "Values in code"
    counted shortcutCategory("palette.quick-open-file") == "General"
    counted shortcutCategory("navigation.back") == "Navigation"
    counted shortcutCategory("search.find-in-files") == "Search"
    counted shortcutCategory("move-word-start-left") == "Cursor and selection"
    counted shortcutCategory("add-cursor-below") == "Multiple cursors"
    counted shortcutCategory("fold-all") == "Folding"
    counted shortcutCategory("session-tabs.close") == "Tabs"
    counted shortcutCategory("layout.zoom") == "Panes and layout"
    counted shortcutCategory("window.zoom-in") == "View"
    counted shortcutCategory("build.run") == "Build and test"
    counted ShortcutCategories[0] == "Debugging"
    for op in ["debugger.step-over", "flow.set-inline", "layout.zoom",
               "clipboard-copy", "something.unknown"]:
      counted shortcutCategory(op) in ShortcutCategories

  test "a one-key binding is listed under Letter keys":
    for key in ["n", "r f", "g g", "Shift+G", "/", "{"]:
      checkpoint(key)
      counted isLetterKey(key)
      counted referenceCategory("debugger.step-over", key) == "Letter keys"
    for key in ["F10", "Ctrl+F10", "Shift+F8", "Enter", "Ctrl+K Ctrl+W", ""]:
      checkpoint(key)
      counted not isLetterKey(key)
    counted referenceCategory("debugger.step-over", "F10") == "Debugging"
    counted "Letter keys" in ShortcutCategories

  test "the Stepping list holds the preset's keys, never a letter key":
    ## With None and the code focused, the router's chord for Step over is
    ## the letter `n`: it belongs to no preset and is listed under Letter
    ## keys, so the Stepping list leaves it out.
    let letters = proc(a: ClientAction): string = "n"
    counted shortcutDialogRows(letters, mac = false).len == 0
    let fkeys = proc(a: ClientAction): string = "F10"
    counted shortcutDialogRows(fkeys, mac = false).len == PresetActions.len

  test "one way to close it with the mouse: the ×":
    let dialog = buildShortcutDialog(chordOfPreset(spCodeTracer), spCodeTracer,
                                     mac = false)
    counted nodesWithAttr(dialog, "data-kb-close").len == 1
    counted nodesWithAttr(dialog, "data-kb-close")[0].attrValue("aria-label") == "Close"

  test "each platform note is said once, under the list":
    let dialog = buildShortcutDialog(chordOfPreset(spCodeTracer), spCodeTracer,
                                     mac = true)
    var seen: seq[string] = @[]
    for n in nodesWithAttr(dialog, "data-kb-hazard-note"):
      let kind = n.attrValue("data-kb-hazard-note")
      counted kind notin seen
      seen.add kind
    counted seen.len > 0

  test "a key the platform gets in the way of says so in words, not a sign":
    ## D-138 (Nikolay, 2026-12-29): the warning sign beside a Mac F-key is
    ## now "with Fn", and the note under the list carries no sign either.
    let dialog = buildShortcutDialog(chordOfPreset(spCodeTracer), spCodeTracer,
                                     mac = true, desktop = true)
    var hints = 0
    var signs = 0
    walk(dialog, proc(n: DialogNode) =
      if n.attrValue("class") == "kb-key-hint":
        inc hints
        check n.text == "with Fn"
      if n.attrValue("class") == "kb-hazard": inc signs)
    counted hints == nodesWithAttr(dialog, "data-kb-hazard").len
    counted hints > 0
    counted signs == 0
    counted "System Settings" in allText(dialog)

  test "the desktop app warns of no browser: only the Mac's Fn is left":
    ## F5, F11 and F12 reach the desktop app (no browser reload, full screen
    ## or developer tools above it), so it never says "browser".
    for id in boundPresets:
      for mac in [false, true]:
        let dialog = buildShortcutDialog(chordOfPreset(id), id, mac,
                                         desktop = true)
        counted "browser" notin allText(dialog)
        counted presetWhy(id, desktop = true) in allText(dialog)
        for kind in attrValues(dialog, "data-kb-hazard"):
          counted mac and kind == hazardMarker(chMacFunctionRow)
    # On a Mac EVERY F-key passes through the function row, F5 and F11 too.
    counted dialogHazard("F11", mac = true, desktop = true) == chMacFunctionRow
    counted dialogHazard("F5", mac = true, desktop = true) == chMacFunctionRow
    counted dialogHazard("Shift+F8", mac = false, desktop = true) == chNone
    counted dialogHazard("Ctrl+P", mac = true, desktop = true) == chNone
    # The browser build keeps its own warnings.
    counted dialogHazard("F11", mac = false, desktop = false) == chBrowserReserved

  test "an F-key in the full list says “with Fn” on a Mac, and only there":
    let lines = @[
      ReferenceLine(layer: "base:global", keyText: "F3",
                    operation: "search.find-next", label: "Find next"),
      ReferenceLine(layer: "base:global", keyText: "Ctrl+P",
                    operation: "go-to-file", label: "Go to file")]
    for mac in [false, true]:
      let dialog = buildShortcutDialog(chordOfPreset(spChorded), spChorded,
                                       mac, reference = lines)
      let hinted = nodesWithAttr(dialog, "data-kb-ref-hint")
      counted hinted.len == (if mac: 1 else: 0)
      if mac:
        counted hinted[0].attrValue("data-kb-ref-key") == "F3"

  test "the presets are named for a screen reader, not on screen":
    ## Nikolay, 2026-12-29: "remove the title 'Stepping keys'". The tabs keep
    ## the name where a screen reader needs it.
    let dialog = buildShortcutDialog(chordOfPreset(spCodeTracer), spCodeTracer,
                                     mac = false)
    let groups = nodesWithAttr(dialog, "role")
    var named = 0
    for n in groups:
      if n.attrValue("role") == "radiogroup":
        inc named
        counted n.attrValue("aria-label") == "Stepping keys"
    counted named == 1
    counted "Stepping keys" notin allText(dialog)

suite "which preset is in force, and why":

  test "nobody has chosen — the default, reported as the default":
    let resolved = resolvePreference(account = none(string),
                                     local = none(string))
    counted resolved.id == DefaultShortcutPresetId
    counted resolved.source == psDefault

  test "an anonymous choice is this browser's, and says so":
    for id in ShortcutPresetId:
      let resolved = resolvePreference(account = none(string),
                                       local = some($id))
      counted resolved.id == id
      counted resolved.source == psLocal

  test "an account choice OUTRANKS the browser's":
    ## A signed-in user who set their keymap elsewhere should get it on a
    ## borrowed laptop, not the laptop's leftover value.
    let resolved = resolvePreference(account = some($spChorded),
                                     local = some($spVsCode))
    counted resolved.id == spChorded
    counted resolved.source == psAccount
    # THE NEGATIVE: with no account value, the same local value wins.
    let anonymous = resolvePreference(account = none(string),
                                      local = some($spVsCode))
    counted anonymous.id == spVsCode
    counted anonymous.source == psLocal

  test "an unreadable value at either tier yields the default, not an error":
    let badAccount = resolvePreference(account = some("from-a-newer-build"),
                                       local = some($spVsCode))
    counted badAccount.id == DefaultShortcutPresetId
    # REPORTED AS `psAccount`, because the user DID choose — this build simply
    # does not know the spelling. Falling through to `local` would silently
    # reinstate a choice they had replaced.
    counted badAccount.source == psAccount
    let badLocal = resolvePreference(account = none(string),
                                     local = some("nonsense"))
    counted badLocal.id == DefaultShortcutPresetId
    counted badLocal.source == psLocal
    # And "none" is a real choice at either tier, not an absence.
    counted resolvePreference(account = none(string),
                              local = some("none")).id == spNone

  test "signing up ADOPTS the anonymous choice; signing in never overwrites":
    ## The migration rule, both halves, and the third case that is neither.
    #
    # A new account with a local choice adopts it — signing up must not throw
    # away the configuration that made the user want an account.
    let adopted = migrationOnSignIn(account = none(string),
                                    local = some($spChorded))
    counted adopted.isSome
    counted adopted.get == $spChorded

    # An established account is never overwritten by a borrowed browser's
    # leftover value.
    let untouched = migrationOnSignIn(account = some($spVsCode),
                                      local = some($spChorded))
    counted untouched.isNone

    # Nothing local, nothing to write — and therefore no request at all.
    counted migrationOnSignIn(account = none(string),
                              local = none(string)).isNone
    counted migrationOnSignIn(account = some($spVsCode),
                              local = none(string)).isNone

    # An unrecognised local value is NORMALISED on the way up, never promoted
    # verbatim: a value no build understands would otherwise be delivered to
    # every device, each falling back to the default while reporting
    # `psAccount` — an account setting that does nothing and cannot be seen to
    # be doing nothing.
    let normalised = migrationOnSignIn(account = none(string),
                                       local = some("from-a-newer-build"))
    counted normalised.isSome
    counted normalised.get == $DefaultShortcutPresetId
    counted normalised.get != "from-a-newer-build"
    # `none` survives the trip, because it is a real choice.
    counted migrationOnSignIn(account = none(string),
                              local = some("none")).get == "none"

  test "the resolved preset is the one the keyboard runs":
    ## Ties the preference layer to the binding layer: whatever
    ## `resolvePreference` answers is the include set the router lays over the
    ## base, so a user's stored choice reaches their keyboard.
    for id in boundPresets:
      let resolved = resolvePreference(account = none(string), local = some($id))
      let chordOf = chordOfPreset(resolved.id)
      for b in presetOf(id).bindings:
        checkpoint($id & " " & $b.action)
        counted chordOf(b.action).len > 0

  test "the shortcut reference: the router's lines for the focused path, the shadow marked":
    ## Base-Keymaps §5.4 / §5.6: the dialog lists the bindings live where the
    ## focus is, layer by layer in resolution order, and a base row a user
    ## row shadows says by which row. The lines are the router's
    ## `shortcutReference` for the call trace — the same function every
    ## front-end's reference reads — under a user `Enter` with no `when`.
    let router = initKeymapRouter(bkCua, Desktop, user = parseUserKeymap(
      """[{ "key": "enter", "command": "debugger.step-over" }]"""))
    let path = @[element(ekWindow, "window"), pane("calltrace")]
    var lines: seq[ReferenceLine] = @[]
    for e in router.shortcutReference(SessionFacts(product: pmDebug,
                                                   editor: sourceViewFacts()),
                                      path, nmNormal):
      lines.add ReferenceLine(layer: e.layer, keyText: e.keyText,
                              operation: e.operation,
                              label: operationLabelOf(e.operation),
                              shadowedBy: e.shadowedBy)
    let dialog = buildShortcutDialog(chordOfPreset(spCodeTracer),
                                     spCodeTracer, mac = false,
                                     reference = lines, scopeText = $path)
    let rows = nodesWithAttr(dialog, "data-kb-ref-key")
    counted rows.len == lines.len
    counted attrValue(nodesWithAttr(dialog, "data-kb-reference")[0],
                      "data-kb-reference") == $lines.len
    counted attrValue(nodesWithAttr(dialog, "data-kb-scope")[0],
                      "data-kb-scope") == $path
    # The user's row leads (the user pass precedes the base pass, §5.1).
    counted rows[0].attrValue("data-kb-ref-layer").startsWith("user:")
    counted rows[0].attrValue("data-kb-ref-operation") == "debugger.step-over"
    # The list's base Enter is still listed, and marked as shadowed.
    var shadowed: seq[DialogNode] = @[]
    for r in rows:
      if r.attrValue("data-kb-ref-key") == "Enter" and
         r.attrValue("data-kb-ref-operation") == "list.activate":
        shadowed.add r
    counted shadowed.len == 1
    counted shadowed[0].attrValue("data-kb-ref-shadowed-by") == "your row 1"
    counted "shadowed by your row 1" in allText(shadowed[0])
    # Inside the reference every row sits in a group with a heading, and the
    # groups follow ShortcutCategories' order within each layer.
    let groups = nodesWithAttr(dialog, "data-kb-category")
    counted groups.len > 0
    var lastLayer = ""
    var lastAt = -1
    for g in groups:
      let at = ShortcutCategories.find(g.attrValue("data-kb-category"))
      counted at >= 0
      if g.attrValue("data-kb-ref-layer-title") == lastLayer:
        counted at > lastAt
      lastLayer = g.attrValue("data-kb-ref-layer-title")
      lastAt = at
    # The layers appear in resolution order, each once.
    var order: seq[string] = @[]
    for r in rows:
      let l = r.attrValue("data-kb-ref-layer")
      if order.len == 0 or order[^1] != l: order.add l
    counted order.toHashSet.len == order.len
    # No user file: nothing is shadowed.
    let plain = initKeymapRouter(bkCua, Desktop)
    var anyShadow = false
    for e in plain.shortcutReference(SessionFacts(product: pmDebug,
                                                  editor: sourceViewFacts()),
                                     path, nmNormal):
      if e.shadowedBy.len > 0: anyShadow = true
    counted not anyShadow

  whenEveryTestRan "shortcut_dialog_assertion_count_is_measured":
    checkpoint("counted assertions: " & $countedAssertions)
    check countedAssertions == ExpectedAssertions
