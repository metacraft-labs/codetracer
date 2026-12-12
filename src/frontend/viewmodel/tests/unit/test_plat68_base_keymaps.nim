## test_plat68_base_keymaps.nim — PLAT-68 Phase A: the four base keymaps, the
## CUA and Emacs editor layers as data, a binding's `when`, and the laws the
## milestone names for them.
##
## What is asserted, by the milestone's own names:
##
##   * **KL-1, the base partition** — four members, derived from the enum,
##     both directions; the retired `default` refused by every typed surface
##     and read as `cua`, once, by the stored-preference decoder only.
##   * **KL-2, coverage per base** — for CUA and Emacs, `covered + filed ==
##     operations`, disjoint, and nothing keymap-private.
##   * **Base conflicts are reported, never resolved by order** (§5.6) — two
##     rows of one base with one chord sequence whose `when`s can both hold, or
##     a row that is a prefix of another under conditions that can both hold,
##     decided EXACTLY by enumeration over the closed context-key domains; with
##     a planted duplicate and a planted prefix proving the check can fail.
##   * **`when` exactness** — the grammar, the closed key catalogue (an unknown
##     key is a load error, never `false`), and `canBothHold` over planted
##     pairs.
##   * **The pending-prefix timeout is the base's** (§3.7) — CUA and Emacs wait
##     for the next key; Vim and Kakoune time out at 1000 ms.
##   * **The product-default superset law** — each of the fourteen rows the
##     retired product default shipped has a CUA row with the same chord and
##     the same operation, or one of the three named refinements.
##   * **Editing through the bases**, through the one resolver: the CUA
##     sequence the milestone's terminal test types, the legacy fallback under
##     `keyProtocol == legacy` and its absence under Kitty, Emacs's mark and
##     kill ring, and one keystroke sequence giving four documents under the
##     four bases.
##   * **The Emacs base's shift-selection and editing keys** — every motion
##     GNU Emacs shift-selects with (PageUp / PageDown, C-Home / C-End and
##     C-Left / C-Right, not only the arrows and Home / End) extends the
##     selection with Shift held; GNU's editing keys over operations the
##     vocabulary already has (`C-x C-t`, `M-^`, `M-m`, `C-x C-;`,
##     `C-S-<backspace>`); `M-u` / `M-l` as macro rows, each equal to its
##     steps; and a macro row and its macro that do not hold together
##     refuse the base at load.
##
## ## No mocks
## The shipped tables (`cua_keymap`, `emacs_keymap`, `vim_keymap`,
## `kakoune_keymap`), the shipped builder and the shipped resolver, over real
## documents. The context keys are `context_keys.editorContextKeys`'s, the
## function the front-ends call.

import std/[strutils, tables, unittest]
import ../../../../common/assertion_tally

import ../../editing_core
import ../../keymap/[overlay_rows, pointer_rows]

const ExpectedAssertions = 1481
  ## +7 on 2026-12-12, measured: a replayed macro's edit joins no edit
  ## around it, and the control that three fast `x` are one undo step.
  ## +124 on 2026-12-12, measured: the Emacs suite's new and widened cases —
  ## M-u / M-l from twelve caret positions, pressed three times, with the mark
  ## active, undone and redone, and before typing; every shift row with the
  ## mark active and read-only; every writable row read-only and writable;
  ## C-x C-t on the first line — less the step-by-step comparison they
  ## replace.
  ## +93 on 2026-12-10, measured: the Emacs base's fourteen new rows —
  ## +14, one `when` assertion per shipped row; +75, the suite of the Emacs
  ## base's shift-selection and editing keys; +12, the macro-row load checks;
  ## −8, the coverage suite's two facts per FILED declaration, four fewer filed entries
  ## (`swap-line-up`, `join-lines`, `delete-line` and `replay-macro` are now
  ## bound, and `line-start-smart`'s one entry is now its unbound `select-`
  ## form).
  ## +2 on 2026-12-07, measured: the arrange mode's entry rows, CUA's
  ## `Ctrl+K A` and Emacs's `Ctrl+X W A` — one `when` assertion per shipped row;
  ## +17: Layout-Gestures §5.4's eight CUA and nine Emacs rows.
  ## +1 on 2026-11-29, measured: CUA's editor `Insert` row
  ## (`input.toggle-overwrite` while the editor is writable) — one `when`
  ## assertion per shipped row.
  ## +8 on 2026-11-08, measured: CUA's four `Ctrl+K T` rows and the four
  ## catalogued `editor.trace-*` operations they bind.
  ## +5 on 2026-10-30 (PLAT-70 Part E): CUA's `Menu`, `Ctrl+K Shift+F10` and
  ## `Ctrl+Shift+O` (`variables.show-value-origin`), Emacs's `Menu` and
  ## `Ctrl+Shift+O` — one `when` assertion per shipped row.
  ## +1 on 2026-10-28: CUA's `Ctrl+Enter`, `list.activate-redirected`
  ## (Test-Results-Pane.md §9.3; one `when` assertion per shipped row).
  ## +6 on 2026-10-24 (PLAT-70 Part C): one more vocabulary operation
  ## (`search-selection-whole-word`) in the per-base coverage sweep.
  ## 1178 → 1180 with PLAT-70 Part B's `list.show-detail` rows (CUA
  ## `Ctrl+K Ctrl+I`, Emacs `Ctrl+H .`; one `when` assertion per shipped row).
  ## 1149 → 1160 with the program-menu rows (10 CUA, 1 Emacs; one `when`
  ## assertion per shipped row) → 1162 with the web Run and Export rows →
  ## 1163 with `Alt+1` → 1164 with Emacs's `Enter` in the read-only Debug
  ## editor (the tracepoint editor) → 1168 with PLAT-57's result walk
  ## (`F4` / `Shift+F4` under CUA, `Alt+G N` / `Alt+G P` under Emacs) → 1174
  ## with Find in Files' field toggles (`Alt+C` / `Alt+W` / `Alt+R`, three
  ## rows under each of CUA and Emacs) → 1178 with PLAT-70's output-pane view
  ## rows (CUA `Left` / `Right`, Emacs `Ctrl+X <` / `Ctrl+X >`).
  ## Re-measured 2026-10-12 (PLAT-68 Phase B): KL-2 asserts two facts per
  ## FILED declaration, so the count moves with the filed set, and the `when`
  ## case asserts once per shipped row — CUA's and Emacs's tables now cover
  ## every scope (CUA 303 rows, Emacs 179).

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  KittyDelivery = KeyDelivery(frontEnd: feTerminal, platform: pkLinux,
                              keyProtocol: kpKitty)
  LegacyDelivery = KeyDelivery(frontEnd: feTerminal, platform: pkLinux,
                               keyProtocol: kpLegacy)

proc docUnder(base: BaseKeymap; text: string;
              delivery = KittyDelivery): EditingDocument =
  initEditingDocument("t.txt", text, base, delivery = delivery)

proc press(d: var EditingDocument; keys: openArray[string];
           startMs = 1_000'i64): seq[string] =
  ## Every key through `editing_core.applyKey` under the document's own scope
  ## — the call both front-ends make. Returns the operations that ran.
  var now = startMs
  for k in keys:
    let a = d.applyKey(editScopeOf(d), k, now)
    result.add a.operations
    now += 600   # past the undo-grouping delay, so each key is one undo step

proc rowsOf(base: BaseKeymap): seq[BaseRow] =
  case base
  of bkCua: CuaRows
  of bkEmacs: EmacsRows
  else: @[]

proc macrosOf(base: BaseKeymap): seq[BaseMacro] =
  ## The bodies of a data base's macro rows, which its loader is handed with
  ## the rows (`base_keymaps.buildBase`).
  case base
  of bkEmacs: EmacsMacros
  else: @[]

# ===========================================================================

suite "PLAT-68 KL-1: four bases, derived from the enum, the retired name read once":
  test "the closed set is cua, emacs, vim, kakoune — CUA first, the default":
    var names: seq[string] = @[]
    for b in BaseKeymap: names.add $b
    ck names == @["cua", "emacs", "vim", "kakoune"]
    ck BaseKeymap.low == bkCua
    ck selectableKeymapNames() == names
    for n in names:
      let s = selectKeymap(n)
      ck s.ok
      ck $s.model == n
      ck not s.migrated
  test "the retired `default` is refused by name on every typed surface":
    let typed = selectKeymap("default")
    ck not typed.ok
    ck "default" in typed.refusal
    ck "cua, emacs, vim, kakoune" in typed.refusal
    ck not selectKeymap("default", "--keymap").ok
    ck not parseBaseKeymapCommand("baseKeymap:default").ok
  test "…and read as `cua`, MIGRATED, by the stored-preference decoder alone":
    let stored = decodeKeymapPreference("default\n")
    ck stored.ok
    ck stored.model == bkCua
    ck stored.migrated
    let plain = decodeKeymapPreference("emacs\n")
    ck plain.ok and plain.model == bkEmacs and not plain.migrated
    let bad = decodeKeymapPreference("vi\n")
    ck not bad.ok
    ck not bad.migrated
  test "the palette's command names every base, and its target reads back":
    for b in BaseKeymap:
      let parsed = parseBaseKeymapCommand(baseKeymapCommandTarget(b))
      ck parsed.ok
      ck parsed.model == b
    ck SelectBaseKeymapLabel == "Preferences: Select Base Keymap"
  test "the opening mode and the timeout are the base's":
    ck initialModeFor(bkCua) == emInsert
    ck initialModeFor(bkEmacs) == emInsert
    ck initialModeFor(bkVim) == emNormal
    ck initialModeFor(bkKakoune) == emNormal
    ck pendingTimeoutOf(bkCua) == NoPendingTimeout
    ck pendingTimeoutOf(bkEmacs) == NoPendingTimeout
    ck pendingTimeoutOf(bkVim) == 1000
    ck pendingTimeoutOf(bkKakoune) == 1000

suite "PLAT-68 KL-2: the data bases cover the vocabulary, filed or bound":
  for base in [bkCua, bkEmacs]:
    test "covered + filed == operations, disjoint, nothing private: " & $base:
      let def = keymapOf(base)
      ck def.model == base
      ck def.keymap.bindings.len == rowsOf(base).len + OverlayRows.len + PointerRows.len
      ck coverageGaps(def).len == 0
      ck coverageOverlaps(def).len == 0
      ck unpublishedOperations(def.keymap, base).len == 0
      let reach = reachableOperations(def.keymap, base)
      let filed = filedOperations(def)
      ck reach.len + filed.len == operations().len
      for f in def.filed:
        ck f.reason.len >= 20
        var exists = false
        for d in vocabulary():
          if d.name == f.decl: exists = true
        ck exists

proc baseConflicts(base: BaseKeymap; rows: seq[BaseRow];
                   macros = macrosOf(base)): seq[string] =
  ## The conflicts the LOADER reports for `rows` — `definitionOf` refuses a
  ## base that has any (§5.6), so this asks it rather than re-deriving the
  ## check, and splits its one message back into the findings, one per line.
  ## The base's macros go with its rows, as `base_keymaps` hands them over.
  try:
    discard definitionOf(base, rows, macros)
    @[]
  except BaseRowError as e:
    e.msg[($base & ": ").len .. ^1].split("\n")

suite "PLAT-68: base conflicts are found exactly, and the shipped bases have none":
  for base in [bkCua, bkEmacs]:
    test "no duplicate and no prefix that can both hold: " & $base:
      let found = baseConflicts(base, rowsOf(base))
      for f in found: checkpoint(f)
      ck found.len == 0
  test "a planted duplicate is found — and a `when`-split pair is not one":
    var planted = CuaRows
    planted.add BaseRow(chords: "Ctrl+S", operation: "editor.save-all",
                        whenText: "")
    let found = baseConflicts(bkCua, planted)
    ck found.len == 1
    ck found[0].startsWith("duplicate Ctrl+s")
    # `Tab` is bound twice in the shipped table — insert or indent by the
    # selection — and is NOT a conflict, because the two `when`s cannot both
    # hold. That is the exactness the enumeration buys.
    var tabs = 0
    for r in CuaRows:
      if r.chords == "Tab" and r.table.len == 0: inc tabs
    ck tabs == 2
  test "a planted prefix is found":
    var planted = CuaRows
    planted.add BaseRow(chords: "Ctrl+K", operation: "editor.delete-line",
                        whenText: "editorTextFocus")
    let found = baseConflicts(bkCua, planted)
    ck found.len > 0
    for f in found: ck f.startsWith("prefix Ctrl+k (delete-line)")

  test "a base that conflicts does not LOAD; tables are judged apart":
    # The check is the loader's, not this suite's: `definitionOf` — the call
    # `base_keymaps` makes for the shipped bases — refuses the shape.
    var planted = CuaRows
    planted.add BaseRow(chords: "Ctrl+S", operation: "editor.save-all",
                        whenText: "")
    var refused = ""
    try:
      discard definitionOf(bkCua, planted)
    except BaseRowError as e:
      refused = e.msg
    ck refused.contains("duplicate Ctrl+s")
    # PLAT-68 Phase B: the same chord in ANOTHER table is not a conflict —
    # the inner table on the scope path is asked first, by rule.
    var otherTable = CuaRows
    otherTable.add BaseRow(chords: "Ctrl+S", operation: "debugger.step-over",
                           whenText: "", table: GlobalTable)
    ck baseConflicts(bkCua, otherTable).len == 0
    # …and an operation that names nothing is refused at load.
    var unknown = CuaRows
    unknown.add BaseRow(chords: "Ctrl+Alt+Q", operation: "debugger.stepover",
                        table: GlobalTable)
    var named = ""
    try:
      discard definitionOf(bkCua, unknown)
    except BaseRowError as e:
      named = e.msg
    ck named.contains("'debugger.stepover' is not an operation")

  test "a macro row and the macro it replays load together, or the base does not load":
    # A key that is two operations in a row binds `replay-macro` of a macro
    # the base installs (the Emacs base's `M-u` / `M-l`). The loader judges
    # the rows and the macros together, so a key that would replay nothing,
    # or a step `replay-macro` cannot run, refuses the base by name.
    const
      Writable = "editorTextFocus && !editorReadOnly"
      Planted = "base:emacs-planted"
    proc replay(id: string): BaseRow =
      BaseRow(chords: "Alt+Z", operation: "editor.replay-macro(" & id & ")",
              whenText: Writable)
    proc refusedWith(rows: seq[BaseRow]; macros: seq[BaseMacro];
                     expected: seq[string]) =
      let found = baseConflicts(bkEmacs, rows, macros)
      for f in found: checkpoint(f)
      ck found == expected
    let shipped = macrosOf(bkEmacs)
    ck shipped.len > 0
    # One more row and the macro it replays hold together: the base loads.
    refusedWith(EmacsRows & replay(Planted),
                shipped & BaseMacro(id: Planted, steps: @["upper-case"]), @[])
    # The row replays a macro the base does not define.
    refusedWith(EmacsRows & replay(Planted), shipped,
                @["the macro row Alt+Z replays '" & Planted &
                  "', which the base does not define"])
    # The row names no macro at all.
    refusedWith(EmacsRows & BaseRow(chords: "Alt+Z",
                                    operation: "editor.replay-macro",
                                    whenText: Writable), shipped,
                @["the macro row Alt+Z names no macro: " &
                  "'editor.replay-macro(<id>)'"])
    # A macro no row replays.
    refusedWith(EmacsRows, shipped & BaseMacro(id: Planted, steps: @["upper-case"]),
                @["macro '" & Planted & "' is replayed by no row"])
    # A macro outside the base's namespace — another base's, or a bare prefix.
    for id in ["base:vim-planted", "base:emacs-"]:
      refusedWith(EmacsRows & replay(id),
                  shipped & BaseMacro(id: id, steps: @["upper-case"]),
                  @["macro '" & id &
                    "' is outside the base's namespace 'base:emacs-<name>'"])
    # A macro defined twice.
    refusedWith(EmacsRows, shipped & shipped[0],
                @["macro '" & shipped[0].id & "' is defined twice"])
    # A macro with no steps, a step that is no operation, and a step that
    # takes an argument: `replay-macro` runs each step with empty `OpArgs`.
    refusedWith(EmacsRows & replay(Planted),
                shipped & BaseMacro(id: Planted, steps: @[]),
                @["macro '" & Planted & "' has no steps"])
    refusedWith(EmacsRows & replay(Planted),
                shipped & BaseMacro(id: Planted, steps: @["upcase-word"]),
                @["macro '" & Planted & "': 'upcase-word' is not an operation"])
    for step in ["insert-text", "replay-macro"]:
      refusedWith(EmacsRows & replay(Planted),
                  shipped & BaseMacro(id: Planted,
                                      steps: @["select-inner-word", step]),
                  @["macro '" & Planted & "': '" & step &
                    "' takes an argument, which a macro step cannot carry"])

suite "PLAT-68: a binding's `when` — the grammar, the closed keys, exactness":
  proc holds(text: string; c: ContextKeys): bool =
    let p = parseWhen(text)
    doAssert p.ok, text & ": " & p.message
    evalWhen(p.expr, c)

  test "precedence, parentheses, negation and comparison":
    var c = defaultContextKeys()
    c.values[ckEditorTextFocus] = "true"
    c.values[ckProductMode] = "edit"
    ck holds("editorTextFocus", c)
    ck not holds("!editorTextFocus", c)
    ck holds("editorTextFocus && productMode == edit", c)
    ck not holds("editorTextFocus && productMode == debug", c)
    ck holds("productMode == debug || editorTextFocus", c)
    ck holds("!(editorReadOnly || listFocus)", c)
    ck not holds("editorReadOnly || listFocus && editorTextFocus", c)
    ck holds("productMode != debug", c)
    ck holds("", c)
  test "an unknown key, a value outside the domain and a bare enum are LOAD ERRORS":
    for bad in ["editorTxtFocus", "productMode == release", "productMode",
                "editorTextFocus &&", "(editorTextFocus", "a b"]:
      let p = parseWhen(bad)
      checkpoint(bad & " -> " & p.message)
      ck not p.ok
      ck p.message.len > 0
  test "canBothHold decides overlap exactly, by enumeration":
    proc both(a, b: string): bool =
      canBothHold(parseWhen(a).expr, parseWhen(b).expr)
    ck not both("editorHasMultipleSelections",
                "editorHasSelection && !editorHasMultipleSelections")
    ck not both("editorMode == visual", "editorMode != visual")
    ck not both("keyProtocol == legacy", "keyProtocol == kitty")
    ck both("editorTextFocus && !editorReadOnly", "keyProtocol == legacy")
    ck both("", "productMode == edit")
    ck not both("productMode == edit && productMode == debug", "")
  test "every shipped row's `when` parses, and every key it reads is in the catalogue":
    for base in [bkCua, bkEmacs]:
      for r in rowsOf(base):
        let p = parseWhen(r.whenText)
        if not p.ok: checkpoint($base & " " & r.chords & ": " & p.message)
        ck p.ok

suite "PLAT-68: the pending prefix waits under CUA and Emacs, and times out under Vim":
  test "CUA's Ctrl+K waits past any timeout, and Escape-free completion runs":
    var d = docUnder(bkCua, "alpha\nbeta\n")
    let ops = d.press(["Ctrl+k"], 1_000)
    ck ops.len == 0
    ck d.state.pending.chords == @["Ctrl+k"]
    # Five minutes later the prefix is still pending, as in VS Code.
    let a = d.applyKey(editScopeOf(d), "Ctrl+c", 301_000)
    ck not a.timedOut
    ck "line-comment" in a.operations
  test "Vim's `g` times out at 1000 ms":
    var d = docUnder(bkVim, "alpha\nbeta\n")
    discard d.applyKey(editScopeOf(d), "g", 1_000)
    ck d.state.pending.chords == @["g"]
    let a = d.applyKey(editScopeOf(d), "g", 2_001)
    ck a.timedOut

suite "PLAT-68: the product-default superset law":
  test "each of the fourteen retired rows has a CUA row, same chord, same operation or a named refinement":
    const Retired = [
      ("Left", "move-char-left"), ("Right", "move-char-right"),
      ("Up", "move-line-up"), ("Down", "move-line-down"),
      ("Home", "move-line-start"), ("End", "move-line-end"),
      ("Backspace", "delete-char-backward"), ("Delete", "delete-char-forward"),
      ("Enter", "insert-newline"), ("Tab", "indent-selection"),
      ("Shift+Tab", "dedent-selection"), ("Ctrl+z", "undo"),
      ("Ctrl+y", "redo")]
    const Refinements = {
      "move-line-start": "move-line-start-smart",
      "insert-newline": "insert-newline-and-indent"}.toTable
    ck Retired.len == 13      # …and the fourteenth was the character arm
    var refined = 0
    for (chord, op) in Retired:
      var sameChord: seq[string] = @[]
      for b in keymapOf(bkCua).keymap.bindings:
        if b.chords == @[chord]: sameChord.add b.operation
      checkpoint(chord & " -> " & $sameChord)
      ck sameChord.len > 0
      if op in sameChord:
        continue
      inc refined
      ck Refinements.getOrDefault(op, "") in sameChord or
         (chord == "Tab" and "insert-tab" in sameChord)
    # `Tab` binds `indent-selection` still (with a multi-line selection), so
    # it is not counted as refined: exactly the two named refinements are.
    ck refined == 2
    # The character arm is the resolver's, under every base.
    ck "insert-text" in LayerReachedOperations

suite "PLAT-68: editing through the CUA base, one resolver":
  test "the milestone's terminal sequence, in process":
    var d = docUnder(bkCua, "")
    for c in "hello world": discard d.press([if c == ' ': "Space" else: $c])
    ck d.text == "hello world"
    discard d.press(["Home", "Shift+Right", "Shift+Right", "Shift+Right"])
    ck d.hasSelection
    discard d.press(["Ctrl+c", "End", "Ctrl+v"])
    ck d.text == "hello worldhel"
    discard d.press(["Ctrl+z"])
    ck d.text == "hello world"
    discard d.press(["Ctrl+y"])
    ck d.text == "hello worldhel"
    let ops = d.press(["Ctrl+Shift+k"])
    ck "delete-line" in ops
    ck d.text == ""
  test "the legacy fallback holds only under keyProtocol == legacy":
    var legacy = docUnder(bkCua, "one\ntwo\n", LegacyDelivery)
    ck "delete-line" in legacy.press(["Ctrl+k", "Ctrl+k"])
    ck legacy.text == "two\n"
    var kitty = docUnder(bkCua, "one\ntwo\n", KittyDelivery)
    ck "delete-line" notin kitty.press(["Ctrl+k", "Ctrl+k"])
    ck kitty.text == "one\ntwo\n"
  test "Enter after typed text puts the caret on the new line":
    # The newline goes in at the caret and the caret goes past it, whatever
    # way the caret leans (its association). A caret left by typing leaned
    # back towards its text, and `insert-newline-and-indent` mapped it with
    # that lean, so it stayed in front of the newline: in a tracepoint
    # editor, "fn", Enter and "x" read "fnx" over an empty line
    # (keymaps/plat68b-tracepoint-editor-keys).
    var d = docUnder(bkCua, "")
    discard d.press(["f", "n", "Enter"])
    ck d.text == "fn\n"
    ck d.caretLine == 2 and d.caretColumn == 0
    discard d.press(["x"])
    ck d.text == "fn\nx"
    var e = docUnder(bkCua, "")
    discard e.press(["Enter"])
    ck e.caretLine == 2
    var i = docUnder(bkCua, "  ab")
    discard i.press(["End", "Enter"])
    ck i.text == "  ab\n  " and i.caretLine == 2 and i.caretColumn == 2
  test "Home is two-stage, as VS Code's":
    var d = docUnder(bkCua, "    indented\n")
    discard d.press(["End", "Home"])
    ck d.caretColumn == 4
    discard d.press(["Home"])
    ck d.caretColumn == 0
  test "Tab inserts at a caret and indents a multi-line selection":
    var d = docUnder(bkCua, "a\nb\n")
    discard d.press(["Tab"])
    ck d.text == "    a\nb\n"
    var m = docUnder(bkCua, "a\nb\n")
    discard m.press(["Shift+Down", "Shift+Right", "Tab"])
    ck m.text == "    a\n    b\n"
  test "Escape collapses a selection to its head, and keeps the primary of several":
    var d = docUnder(bkCua, "abcdef\n")
    discard d.press(["Shift+Right", "Shift+Right", "Esc"])
    ck not d.hasSelection
    ck d.caretColumn == 2
  test "copy with no selection copies the line, and paste puts it above":
    var d = docUnder(bkCua, "one\ntwo\n")
    discard d.press(["Ctrl+c", "Down", "Ctrl+v"])
    ck d.text == "one\none\ntwo\n"
  test "Ctrl+S names the host's `save`; in Debug mode it is not the editor's":
    var d = docUnder(bkCua, "x\n")
    ck "save" in d.press(["Ctrl+s"])
    var sc = editScopeOf(d)
    sc.product = pmDebug
    sc.context.values[ckProductMode] = "debug"
    ck resolveKey(d.state, keymapOf(bkCua).keymap, sc, "Ctrl+s", 0).kind ==
       erNothing

suite "PLAT-68: editing through the Emacs base — the mark and the kill ring":
  test "C-SPC, C-f ×3, M-w, C-e, C-y copies through the kill ring":
    var d = docUnder(bkEmacs, "hello world\n")
    discard d.press(["Ctrl+Space", "Ctrl+f", "Ctrl+f", "Ctrl+f"])
    ck d.state.mode == emVisual
    ck d.hasSelection
    discard d.press(["Alt+w", "Ctrl+e", "Ctrl+y"])
    ck d.text == "hello worldhel\n"
    ck d.state.mode == emInsert
  test "C-k twice from one place appends to one kill, and C-y yanks it back":
    var d = docUnder(bkEmacs, "one\ntwo\nthree\n")
    discard d.press(["Ctrl+k", "Ctrl+k"])
    ck d.text == "two\nthree\n"
    discard d.press(["Ctrl+e", "Ctrl+y"])
    ck d.text == "twoone\n\nthree\n"
  test "M-y after C-y rotates in the older kill":
    var d = docUnder(bkEmacs, "aa bb\n")
    discard d.press(["Ctrl+Space", "Ctrl+f", "Ctrl+f", "Alt+w"])       # kill "aa"
    discard d.press(["Ctrl+f", "Ctrl+Space", "Ctrl+e", "Alt+w"])      # kill "bb"
    discard d.press(["Ctrl+e", "Ctrl+y"])
    ck d.text == "aa bbbb\n"
    discard d.press(["Alt+y"])
    ck d.text == "aa bbaa\n"
  test "typing ends an active region, and C-g deactivates it":
    var d = docUnder(bkEmacs, "abc\n")
    discard d.press(["Ctrl+Space", "Ctrl+f"])
    ck d.state.mode == emVisual
    discard d.press(["Z"])
    ck d.state.mode == emInsert
    discard d.press(["Ctrl+Space", "Ctrl+f", "Ctrl+g"])
    ck d.state.mode == emInsert
    ck not d.hasSelection
  test "C-x C-s names the host's `save`":
    var d = docUnder(bkEmacs, "x\n")
    ck "save" in d.press(["Ctrl+x", "Ctrl+s"])

# ===========================================================================
# The Emacs base: shift-selection on the paging, buffer and word keys, and
# GNU's editing keys
# ===========================================================================

const
  UpcaseWordMacro = "base:emacs-upcase-word"
    ## The macro the Emacs base's `M-u` row replays, spelled here apart from
    ## the base's own constant, so a renamed or missing macro is a failed
    ## case.
  DowncaseWordMacro = "base:emacs-downcase-word"
    ## …and `M-l`'s.

proc pressSpec(d: var EditingDocument; spec: string): seq[string] =
  ## `spec`, a chord sequence as the base's rows write it (`Ctrl+X Ctrl+T`,
  ## `Alt+^`), pressed as the canonical key names a front end's decoder
  ## produces (`key_names.normalizeChordSequence`).
  d.press(normalizeChordSequence(spec).splitWhitespace())

proc resolvedUnder(d: EditingDocument; spec: string): EditingResolution =
  ## What `spec` resolves to in `d`'s own scope through its base, before
  ## anything runs: the resolver's answer, the pending prefix carried from key
  ## to key as a front end carries it.
  var st = d.state
  var now = 1_000'i64
  for k in normalizeChordSequence(spec).splitWhitespace():
    result = resolveKey(st, keymapOf(d.model).keymap, editScopeOf(d), k, now)
    if result.kind != erPending: return
    st.pending = result.pending
    now += 1

proc selected(d: EditingDocument): string =
  ## The primary range's text.
  let r = d.state.selection.mainRange
  d.text[r.rangeFrom ..< r.rangeTo]

const
  EmacsShiftRows = [
    ## The shift rows this suite adds to the arrows and Home / End, each with
    ## the operation it binds whatever the mark and the read-only flag say.
    ("Shift+PageDown", "extend-page-down"),
    ("Shift+PageUp", "extend-page-up"),
    ("Ctrl+Shift+Home", "extend-doc-start"),
    ("Ctrl+Shift+End", "extend-doc-end"),
    ("Ctrl+Shift+Left", "extend-group-backward"),
    ("Ctrl+Shift+Right", "extend-group-forward")]
  EmacsWritableRows = [
    ## The editing rows this suite adds, each bound only while the editor is
    ## writable.
    "Ctrl+X Ctrl+T", "Alt+^", "Ctrl+X Ctrl+;", "Ctrl+Shift+Backspace",
    "Alt+U", "Alt+L"]

suite "The Emacs base: shift-selection on the paging, buffer and word keys, and GNU's editing keys":
  # GNU Emacs's `shift-select-mode`, on by default, applies to every command
  # whose `interactive` spec begins with `^` (the GNU Emacs Manual, "Shift
  # Selection"): among them `scroll-up-command` / `scroll-down-command` on
  # PageDown / PageUp, `beginning-of-buffer` / `end-of-buffer` on C-Home /
  # C-End and `right-word` / `left-word` on C-Right / C-Left, not only the
  # arrows and Home / End. And GNU binds editing keys whose operations the
  # vocabulary already has.

  test "each new chord resolves to its operation, the mark inactive":
    const Rows = [
      ("Shift+PageDown", "extend-page-down"),
      ("Shift+PageUp", "extend-page-up"),
      ("Ctrl+Shift+Home", "extend-doc-start"),
      ("Ctrl+Shift+End", "extend-doc-end"),
      ("Ctrl+Shift+Left", "extend-group-backward"),
      ("Ctrl+Shift+Right", "extend-group-forward"),
      ("Ctrl+X Ctrl+T", "swap-line-up"),
      ("Alt+^", "join-lines"),
      ("Alt+M", "move-line-start-smart"),
      ("Ctrl+X Ctrl+;", "toggle-comment"),
      ("Ctrl+Shift+Backspace", "delete-line")]
    let d = docUnder(bkEmacs, "one\ntwo\n")
    ck d.state.mode == emInsert
    for (chords, op) in Rows:
      let r = d.resolvedUnder(chords)
      checkpoint(chords & " -> " & $r.kind & " " & r.operation)
      ck r.kind == erOperation and r.operation == op

  test "…and with the mark active: M-m extends, as every motion does, and the shift rows hold":
    var d = docUnder(bkEmacs, "one\ntwo\n")
    discard d.press(["Ctrl+Space"])
    ck d.state.mode == emVisual
    for (chords, op) in @[("Alt+M", "extend-line-start-smart")] & @EmacsShiftRows:
      let r = d.resolvedUnder(chords)
      checkpoint(chords & " -> " & $r.kind & " " & r.operation)
      ck r.kind == erOperation and r.operation == op

  test "M-u and M-l are macro rows: `replay-macro` of a macro the base installs":
    let d = docUnder(bkEmacs, "one\n")
    for (chords, id) in [("Alt+U", UpcaseWordMacro), ("Alt+L", DowncaseWordMacro)]:
      let r = d.resolvedUnder(chords)
      checkpoint(chords & " -> " & $r.kind & " " & r.operation & "(" & r.args.id & ")")
      ck r.kind == erOperation and r.operation == "replay-macro" and r.args.id == id
      # The body is in the document, installed when it opened under Emacs.
      ck d.state.macros.getOrDefault(id).len > 0

  test "Shift+PageDown / Shift+PageUp extend by a page; an unshifted PageDown drops the selection":
    var text = ""
    for i in 1 .. 60: text.add "line " & $i & "\n"
    var d = docUnder(bkEmacs, text)
    ck "extend-page-down" in d.pressSpec("Shift+PageDown")
    ck d.hasSelection
    ck d.state.selection.mainRange.anchor == 0
    let paged = d.caretLine
    ck paged > 1
    ck "extend-page-up" in d.pressSpec("Shift+PageUp")
    ck d.caretLine < paged
    ck d.state.selection.mainRange.anchor == 0
    discard d.pressSpec("Shift+PageDown")
    ck "move-page-down" in d.pressSpec("PageDown")
    ck not d.hasSelection

  test "Ctrl+Shift+End / Ctrl+Shift+Home extend to the end and the start of the buffer":
    var d = docUnder(bkEmacs, "one\ntwo\nthree\n")
    discard d.press(["Ctrl+n"])
    ck "extend-doc-end" in d.pressSpec("Ctrl+Shift+End")
    ck d.selected == "two\nthree\n"
    ck "extend-doc-start" in d.pressSpec("Ctrl+Shift+Home")
    ck d.selected == "one\n"
    ck d.state.selection.mainRange.head == 0

  test "Ctrl+Shift+Right / Ctrl+Shift+Left extend by a word, landing where M-f / M-b do":
    const Text = "alpha beta gamma\n"
    var shifted = docUnder(bkEmacs, Text)
    ck "extend-group-forward" in shifted.pressSpec("Ctrl+Shift+Right")
    ck shifted.selected == "alpha"
    discard shifted.pressSpec("Ctrl+Shift+Right")
    var marked = docUnder(bkEmacs, Text)
    discard marked.press(["Ctrl+Space", "Alt+f", "Alt+f"])
    ck shifted.state.selection.mainRange.anchor == marked.state.selection.mainRange.anchor
    ck shifted.state.selection.mainRange.head == marked.state.selection.mainRange.head
    ck "extend-group-backward" in shifted.pressSpec("Ctrl+Shift+Left")
    discard marked.press(["Alt+b"])
    ck shifted.state.selection.mainRange.head == marked.state.selection.mainRange.head

  test "C-x C-t moves the caret's line above the one before it; on the first line it does nothing":
    var d = docUnder(bkEmacs, "one\ntwo\nthree\n")
    discard d.press(["Ctrl+n"])
    ck "swap-line-up" in d.pressSpec("Ctrl+X Ctrl+T")
    ck d.text == "two\none\nthree\n"
    # GNU's `transpose-lines` swaps the first two lines from the first line;
    # `swap-line-up` has no line above it to swap with (`emacs_keymap`).
    var first = docUnder(bkEmacs, "one\ntwo\n")
    discard first.pressSpec("Ctrl+X Ctrl+T")
    ck first.text == "one\ntwo\n"

  test "M-^ joins two lines with one space, the indentation dropped":
    var d = docUnder(bkEmacs, "one\n    two\n")
    ck "join-lines" in d.pressSpec("Alt+^")
    ck d.text == "one two\n"

  test "M-m goes back to the indentation; with the mark active it extends there":
    var d = docUnder(bkEmacs, "    indented\n")
    discard d.press(["Ctrl+e"])
    ck "move-line-start-smart" in d.pressSpec("Alt+M")
    ck d.caretColumn == 4
    ck not d.hasSelection
    var m = docUnder(bkEmacs, "    indented\n")
    discard m.press(["Ctrl+e", "Ctrl+Space"])
    ck "extend-line-start-smart" in m.pressSpec("Alt+M")
    ck m.state.mode == emVisual
    ck m.selected == "indented"

  test "C-x C-; comments the caret's line, and again uncomments it":
    var d = docUnder(bkEmacs, "x = 1\n")
    ck "toggle-comment" in d.pressSpec("Ctrl+X Ctrl+;")
    ck d.text == "# x = 1\n"
    discard d.pressSpec("Ctrl+X Ctrl+;")
    ck d.text == "x = 1\n"

  test "C-S-<backspace> deletes the whole line, wherever the caret is in it":
    var d = docUnder(bkEmacs, "one\ntwo\n")
    discard d.press(["Ctrl+f"])
    ck "delete-line" in d.pressSpec("Ctrl+Shift+Backspace")
    ck d.text == "two\n"

  test "M-u / M-l change the case of the run at the caret, and leave the caret after it":
    # What each key does from each kind of place, the caret given and the
    # caret after as byte offsets. GNU's `upcase-word` / `downcase-word`
    # change from the point to the end of the NEXT word (the GNU Emacs
    # Manual, "Case Conversion Commands"); where the base's bodies differ, the
    # comment is GNU's text (`emacs_keymap.EmacsMacros` lists the
    # differences).
    const Cases = [
      # (text, caret, chords, text after, caret after)
      ("hello world\n", 0, "Alt+U", "HELLO world\n", 5),
      ("hello world\n", 2, "Alt+U", "HELLO world\n", 5),      # heLLO world
      ("hello world\n", 4, "Alt+U", "HELLO world\n", 5),      # hellO world
      ("hello world\n", 5, "Alt+U", "hello world\n", 6),      # hello WORLD
      ("hello world\nfoo\n", 11, "Alt+U", "hello world\nfoo\n", 12),
                                                              # hello world\nFOO\n
      ("foo(bar)\n", 3, "Alt+U", "foo(bar)\n", 4),            # foo(BAR)
      ("hello", 5, "Alt+U", "HELLO", 5),                      # hello
      ("snake_case x\n", 0, "Alt+U", "SNAKE_CASE x\n", 10),   # SNAKE_case x
      ("HELLO WORLD\n", 0, "Alt+L", "hello WORLD\n", 5),
      ("HELLO WORLD\n", 3, "Alt+L", "hello WORLD\n", 5),      # HELlo WORLD
      ("HELLO WORLD\n", 5, "Alt+L", "HELLO WORLD\n", 6),      # HELLO world
      ("Foo-Bar\n", 0, "Alt+L", "foo-Bar\n", 3)]
    for (text, caret, chords, after, caretAfter) in Cases:
      var d = docUnder(bkEmacs, text)
      for _ in 0 ..< caret: discard d.press(["Right"])
      ck d.state.selection.mainRange.head == caret
      discard d.pressSpec(chords)
      checkpoint(chords & " at " & $caret & " in " & text.escape & " -> " &
                 d.text.escape & ", caret " &
                 $d.state.selection.mainRange.head)
      ck d.text == after
      ck d.state.selection.mainRange.head == caretAfter
      # Nothing is left selected for the next key to replace.
      ck not d.hasSelection
      ck d.state.mode == emInsert

  test "M-u pressed again from a word's end selects the space, so it takes three presses for two words":
    # GNU's `M-u M-u M-u` upper-cases three words; from the end of a word the
    # base's body selects the whitespace after it and changes nothing.
    var d = docUnder(bkEmacs, "one two three\n")
    for _ in 1 .. 3: discard d.pressSpec("Alt+U")
    ck d.text == "ONE TWO three\n"
    ck d.state.selection.mainRange.head == 7

  test "M-u / M-l with the mark active change the word and deactivate the mark":
    # GNU deactivates the mark after any change to the buffer, so the next
    # motion moves the caret instead of extending a region.
    for (chords, text, changed) in [("Alt+U", "hello world\n", "HELLO world\n"),
                                    ("Alt+L", "HELLO WORLD\n", "hello WORLD\n")]:
      var d = docUnder(bkEmacs, text)
      discard d.press(["Ctrl+Space", "Ctrl+f", "Ctrl+f"])
      ck d.state.mode == emVisual
      discard d.pressSpec(chords)
      ck d.text == changed
      ck d.state.mode == emInsert
      ck not d.hasSelection
      ck d.caretColumn == 5
      discard d.press(["Ctrl+f"])
      ck not d.hasSelection
      ck d.caretColumn == 6

  test "undo after M-u / M-l gives back the caret, not the selected word; redo gives back the caret after it":
    # The macro's first step selects the word, and the history used to
    # record the edit as starting there: undo gave back the selected word in
    # insert mode, and the next typed key replaced it.
    for (chords, text, changed) in [("Alt+U", "hello world\n", "HELLO world\n"),
                                    ("Alt+L", "HELLO WORLD\n", "hello WORLD\n")]:
      # From inside the word, and from its start with the mark active (GNU's
      # undo restores the point and leaves the mark inactive).
      for marked in [false, true]:
        var d = docUnder(bkEmacs, text)
        let keys = if marked: @["Ctrl+Space", "Ctrl+f", "Ctrl+f"]
                   else: @["Ctrl+f", "Ctrl+f"]
        discard d.press(keys)
        discard d.pressSpec(chords)
        ck d.text == changed
        ck "undo" in d.pressSpec("Ctrl+/")
        checkpoint(chords & (if marked: " (marked)" else: "") & ": after undo " &
                   d.text.escape & ", selection " &
                   $d.state.selection.mainRange.anchor & ".." &
                   $d.state.selection.mainRange.head)
        ck d.text == text
        ck not d.hasSelection
        ck d.caretColumn == 2
        discard d.press(["x"])
        ck d.text == text[0 ..< 2] & "x" & text[2 .. ^1]
      var r = docUnder(bkEmacs, text)
      discard r.pressSpec(chords)
      discard r.pressSpec("Ctrl+/")
      ck "redo" in r.pressSpec("Ctrl+Shift+/")
      ck r.text == changed
      ck not r.hasSelection
      ck r.caretColumn == 5
      discard r.press(["x"])
      ck r.text == changed[0 ..< 5] & "x" & changed[5 .. ^1]

  test "M-u / M-l are one undo step of their own, apart from the typing after them":
    var d = docUnder(bkEmacs, "hello world\n")
    discard d.pressSpec("Alt+U")
    discard d.press(["x"])
    ck d.text == "HELLOx world\n"
    discard d.pressSpec("Ctrl+/")
    ck d.text == "HELLO world\n"
    discard d.pressSpec("Ctrl+/")
    ck d.text == "hello world\n"

  test "a replayed macro's edit joins no edit around it, however fast the keys come":
    # `replay-macro` isolates the history before its first step and after
    # its last edit (`operations.replayMacro`). M-u / M-l cannot show it:
    # they select before their edit and deactivate the mark after it, and a
    # selection already ends an undo group. A recorded Vim macro of a bare
    # `x` can. Each key below comes 10 ms after the one before, well inside
    # the history's grouping delay.
    #
    # The control first: three `x` typed that fast are ONE undo step, so the
    # three steps after the replay are the replay's doing.
    var c = docUnder(bkVim, "bcdefgh\n")
    var t = 10_000'i64
    for k in ["x", "x", "x"]:
      discard c.applyKey(editScopeOf(c), k, t)
      t += 10
    ck c.text == "efgh\n"
    discard c.press(["u"], startMs = 20_000)
    ck c.text == "bcdefgh\n"
    var d = docUnder(bkVim, "abcdefgh\n")
    discard d.press(["q", "a", "x", "q", "a"])
    ck d.text == "bcdefgh\n"
    var now = 10_000'i64
    for k in ["x", "@", "a", "x"]:
      discard d.applyKey(editScopeOf(d), k, now)
      now += 10
    ck d.text == "efgh\n"
    discard d.press(["u"], startMs = 20_000)
    ck d.text == "defgh\n"    # the last `x` alone: the replay's event did not take it in
    discard d.press(["u"], startMs = 21_000)
    ck d.text == "cdefgh\n"   # the replay's `x` alone: it did not join the `x` before it
    discard d.press(["u"], startMs = 22_000)
    ck d.text == "bcdefgh\n"

  test "read-only: the shift rows still select; the writable rows resolve to nothing and leave the text":
    var d = docUnder(bkEmacs, "one\ntwo\n")
    discard d.press(["Ctrl+n"])
    d.setReadOnly(true)
    for (chords, op) in EmacsShiftRows:
      let r = d.resolvedUnder(chords)
      checkpoint(chords & " (read-only) -> " & $r.kind & " " & r.operation)
      ck r.kind == erOperation and r.operation == op
    for spec in EmacsWritableRows:
      let r = d.resolvedUnder(spec)
      checkpoint(spec & " (read-only) -> " & $r.kind & " " & r.operation)
      ck r.kind == erNothing
      var pressed = d
      discard pressed.pressSpec(spec)
      ck pressed.text == "one\ntwo\n"
    var w = docUnder(bkEmacs, "one\ntwo\n")
    discard w.press(["Ctrl+n"])
    for spec in EmacsWritableRows:
      let r = w.resolvedUnder(spec)
      checkpoint(spec & " (writable) -> " & $r.kind & " " & r.operation)
      ck r.kind == erOperation
    ck "extend-doc-end" in d.pressSpec("Ctrl+Shift+End")
    ck d.selected == "two\n"

suite "PLAT-68: one keystroke sequence, four bases, four documents":
  test "the same keys give a different document under each base":
    const Keys = ["d", "d", "x", "Ctrl+k"]
    var docs: seq[string] = @[]
    for base in BaseKeymap:
      var d = docUnder(base, "first\nsecond\n")
      discard d.press(Keys)
      checkpoint($base & ": " & d.text.escape)
      docs.add d.text
    for i in 0 ..< docs.len:
      for j in i + 1 ..< docs.len:
        ck docs[i] != docs[j]

  whenEveryTestRan "assertion count":
    echo "CHECKS: " & $countedAssertions
    checkpoint("counted assertions: " & $countedAssertions)
    check countedAssertions == ExpectedAssertions
