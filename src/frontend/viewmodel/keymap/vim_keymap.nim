## vim_keymap.nim — PLAT-31: THE VIM KEYMAP, as data over PLAT-30's names.
##
## Owns: one `KeymapDefinition` — the bindings a Vim user expects, and the
## explicit, reasoned list of published operations this model does NOT claim.
##
## Refuses to own: resolution (`editing_keymap.resolveLayers`, the one
## resolver), what an operation does (the editing core), the navigation layer
## the modal bases share outside the editor (`navigation_keymap`), and a
## user's own `.vimrc` (`vim_import`).
##
## =========================================================================
## OPERATOR-PENDING COMPOSITION, AND WHY ONE CHORD IS THREE ROWS
## =========================================================================
##
## `Editing-Operations-And-Keymaps.md` §2.1: *"in Vim, `dw` is verb-then-noun:
## `d` enters operator-pending state and `w` supplies the range."* That is a
## statement about SCOPE, and it is what lets this keymap bind the three
## generated forms of a motion to ONE key:
##
##   | editing mode      | `w` resolves to      |
##   |-------------------|----------------------|
##   | normal            | `move-group-right`   |
##   | visual            | `extend-group-right` |
##   | operator-pending  | `select-group-right` |
##
## Three rows, one chord, three of the 224 — and no fused name anywhere. The
## *editor's* `pendingOperator` (§3) is what turns the third row's result into
## `d`'s argument, and `editing_keymap.applyResolution` discharges it with the
## operator's own published name.
##
## **`i` AND `a` ARE THE SHARPEST DEMONSTRATION THAT THE MODE DIMENSION IS
## LOAD-BEARING.** In normal mode they are `enter-insert` and `enter-append`;
## in operator-pending and visual they are the INNER and AROUND object
## prefixes. Same two keys, four meanings, one scope rule — and if the editing
## mode were folded into the product mode the way
## `CodeTracer-TUI-Edit-Mode.md` §1.2 refuses, there would be nowhere to put
## the distinction.
##
## =========================================================================
## WHAT THIS MODEL DOES NOT CLAIM, AND WHY THAT LIST IS DATA
## =========================================================================
##
## §4.4 asks for the claim to be *"stated exactly"*. `VimFiled` is that
## statement: one row per declaration Vim has no key for, with the reason.
## `covered + filed == |operations|` is asserted as an equality with the two sets
## disjoint, so an operation whose binding was dropped becomes a GAP — neither
## bound nor filed — rather than quietly leaving the claim.
##
## Two of the rows are worth reading before the rest, because they are
## decisions rather than observations:
##
##   * **`delete-line`, `select-all` and the other fused shapes are FILED, not
##     bound.** Vim reaches `dd` as *operator + line object + operator*, which
##     is the composition §2.1 exists for. Giving the fused behaviour its own
##     key would put a `delete-word-forward`-shaped entry back into the
##     product through the keymap after the vocabulary refused it. Which line
##     object the doubled operator supplies is NOT uniform in Vim and this
##     table records both halves — see `LinewiseAroundOperatorKeys`, whose
##     header records the one-byte defect `DIFF-4` found in the first draft.
##   * **`0` IS `line-start` HERE AND IS NOT A COUNT DIGIT.** In Vim, `0` means
##     *line-start* with no count pending and *a zero* with one — which is a
##     binding scoped by whether `EditorState.count` is non-empty. §4.3
##     publishes FOUR scope dimensions and the model is the fifth; a sixth
##     would change the cardinality the laws sweep is asserted against. So the
##     divergence is FILED against `push-count-digit`'s row rather than taken
##     silently, and §6.4's rule is the precedent: *"a translated mapping that
##     behaves slightly differently from Vim's is a defect to be REPORTED"*.
##     **No number is claimed for what a sixth dimension would cost** — it was
##     not measured (§36b).

import std/strutils

import ./editing_keymap

export editing_keymap

const
  VisualModes* = {emVisual, emVisualLine, emVisualBlock}
    ## The three visual modes, which every `extend-` row is scoped to at once.
    ## Spelled as a set once rather than three times per row.

  RegisterLetters* = "abcdefghijklmnopqrstuvwxyz"
    ## `'a`, `"a`, `qa`, `@a`. The four register/mark families are GENERATED
    ## over this string rather than written out, which is 26 rows becoming one
    ## line and, more usefully, makes "every letter is bound" a property of the
    ## loop instead of a thing to check by eye.

  ReplaceCharKeys* = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ" &
                     "0123456789 !\"#$%&'()*+,-./:;<=>?@[\\]^_`{|}~"
    ## `r<c>` — the printable ASCII a replace can substitute, and the
    ## characters `f`, `t`, `F` and `T` can find. Generated for the
    ## same reason, and `test_editor_keymap_laws.nim` asserts it **against the
    ## `' '` … `'~'` RANGE rather than against a remembered count**: a family
    ## that silently lost half its members would leave `r` a prefix of a smaller
    ## alphabet and nothing would say so, and a family that kept its length
    ## while changing a member would defeat a length check alone.
    ##
    ## That case was written asserting 94 and the real answer is **95** — the
    ## printable ASCII range is `0x20 … 0x7E` inclusive. Recorded because the
    ## claim *"its cardinality is asserted by the suite"* stood in this header
    ## before any case asserted it, which is the campaign's own signature defect
    ## in a doc comment: a sentence about a check is not a check.

const
  VimStarMacro* = "base:vim-star"
  VimHashMacro* = "base:vim-hash"
  VimGStarMacro* = "base:vim-g-star"
  VimGHashMacro* = "base:vim-g-hash"
  VimVisualStarMacro* = "base:vim-visual-star"

  VimMacros*: seq[BaseMacro] = @[
    ## Find-And-Incremental-Search.md §4.3, row for row. `select-inner-word`
    ## takes the word at the caret (the text object), `search-selection-whole-
    ## word` makes it the pattern with Vim's `\<…\>` (when it is a word),
    ## `search-forward` / `search-backward` set the direction `n` continues
    ## in, `flip-selections` + `simplify-selection` collapse to the word's
    ## START (so the walk leaves the word itself behind in both directions),
    ## and `move-search-next` lands on the start of the next occurrence in
    ## that direction.
    BaseMacro(id: VimStarMacro, steps: @["select-inner-word",
      "search-selection-whole-word", "search-forward", "flip-selections",
      "simplify-selection",
      "move-search-next"]),
    BaseMacro(id: VimHashMacro, steps: @["select-inner-word",
      "search-selection-whole-word", "search-backward", "flip-selections",
      "simplify-selection",
      "move-search-next"]),
    BaseMacro(id: VimGStarMacro, steps: @["select-inner-word",
      "search-selection", "search-forward", "flip-selections",
      "simplify-selection",
      "move-search-next"]),
    BaseMacro(id: VimGHashMacro, steps: @["select-inner-word",
      "search-selection", "search-backward", "flip-selections",
      "simplify-selection",
      "move-search-next"]),
    BaseMacro(id: VimVisualStarMacro, steps: @["search-selection",
      "search-forward", "simplify-selection", "enter-normal",
      "move-search-next"]),
  ]

proc eb(chords: seq[string]; op: string; modes: set[EditingMode];
        args = OpArgs()): EditingBinding =
  EditingBinding(model: bkVim,
                 scope: BindingScope(modes: modes, products: {}, panes: {epEditor}),
                 chords: chords, operation: op, args: args,
                 spelling: chords.join(" "))

proc motionRows(r: var seq[EditingBinding]; chords: seq[string]; decl: string) =
  ## ONE MOTION, THREE FORMS, THREE SCOPES — the table in the header, executed.
  r.add eb(chords, "move-" & decl, {emNormal})
  r.add eb(chords, "extend-" & decl, VisualModes)
  r.add eb(chords, "select-" & decl, {emOperatorPending})

proc charMotionRows(r: var seq[EditingBinding]; key: string; decl: string) =
  ## `f<c>`, `t<c>`, `F<c>`, `T<c>`: the key typed after the prefix is the
  ## motion's character argument (`OpArgs.ch`), generated over the `r<c>`
  ## alphabet, in `motionRows`' three forms and scopes — so `dfx` is
  ## `begin-operator(delete-selection)` then `select-find-char-forward(x)`.
  for ch in ReplaceCharKeys:
    let args = OpArgs(ch: $ch)
    r.add eb(@[key, $ch], "move-" & decl, {emNormal}, args)
    r.add eb(@[key, $ch], "extend-" & decl, VisualModes, args)
    r.add eb(@[key, $ch], "select-" & decl, {emOperatorPending}, args)

proc objectRows(r: var seq[EditingBinding]; key: string; decl: string) =
  ## Vim's `i` / `a`, in the two modes an object means anything in.
  r.add eb(@["i", key], "select-inner-" & decl, VisualModes + {emOperatorPending})
  r.add eb(@["a", key], "select-around-" & decl, VisualModes + {emOperatorPending})

proc operatorRows(r: var seq[EditingBinding]; chords: seq[string]; op: string) =
  ## An operator is `begin-operator(op)` in NORMAL — the state the editor holds
  ## — and the operator ITSELF in visual, where the selection already exists.
  ## That asymmetry is Vim's model and is the whole of why `DIFF-4`'s two arms
  ## record different sequences for the same task.
  r.add eb(chords, "begin-operator", {emNormal}, OpArgs(operator: op))
  r.add eb(chords, op, VisualModes)

const
  LinewiseAroundOperatorKeys* = ["d", "y"]
    ## `dd` and `yy`, whose line **includes its terminator**, so they resolve to
    ## `select-around-line`.
    ##
    ## **THIS SPLIT IS A DEFECT `DIFF-4` FOUND, AND IT IS WORTH READING AS
    ## EVIDENCE RATHER THAN AS A TABLE.** Until 2026-09-19 all six keys below
    ## resolved to the published `select-line`, whose span is
    ## `lineStart … lineEnd` — the line's TEXT, terminator excluded
    ## (`operations.cSelectLine`). That makes `dd` leave an empty line behind,
    ## which is not what `dd` does in the editor this model is named after.
    ##
    ## Nothing in the Vim table could see it: the chord resolved, the operation
    ## was published, `covered + filed == |operations|` still held and the trie reported
    ## no conflict. What saw it was `DIFF-4`'s `delete-line` row — Vim's `dd`
    ## against Kakoune's `Ctrl+x` (`delete-line`, which deletes
    ## `lineStart … nextLineStart`) — disagreeing by exactly one byte **on all
    ## eighteen scenario documents**. That is the differential doing the job
    ## §8's table gives it, and it is why the compared artefact had to be a
    ## SECOND path to the same document rather than one path asserted against
    ## itself (§30).
    ##
    ## `y` is here with `d` because Vim's `yy` yanks the terminator too — a
    ## register pasted with `p` lands on a new line. **WHAT THAT DOES NOT BUY
    ## IS LINEWISE PASTE**, and this is said rather than left to be discovered:
    ## a register in `EditorState` carries text and not a linewise FLAG, so
    ## `yy` then `p` inserts at the caret rather than below the line. The
    ## yanked TEXT is Vim's; the paste PLACEMENT is not, and modelling register
    ## type is a change to `Register` that this milestone does not take.

  LinewiseInnerOperatorKeys* = ["c", ">", "<", "="]
    ## `cc`, `>>`, `<<`, `==`, whose line is its TEXT: `cc` leaves you on an
    ## empty line in insert mode rather than removing the line, and the three
    ## indent operators rewrite lines in place. They keep `select-line`.
    ##
    ## **THE NON-UNIFORMITY IS VIM'S, NOT THIS TABLE'S**, which is why it is two
    ## named lists and not one list with a comment. A single list would have to
    ## pick one of the two behaviours and be wrong about the other three keys.
    ##
    ## `select-line` and `select-inner-line` have the same span for a single
    ## caret, and the COMMAND is bound here rather than the object's inner form
    ## for §4.4's reason: `select-line` is a published operation that Vim would
    ## otherwise reach through no chord at all, and a filed row saying "Vim has
    ## no way to select a line" would be false about the editor that spells it
    ## `V`.
    ##
    ## **BOTH LISTS ARE LISTS AND NOT A LINE INSIDE `operatorRows`**, because
    ## the two-chord operators (`gc`, `gU`, `gu`, `g~`) have no linewise
    ## shorthand and deriving the key as *"the last chord"* would have bound
    ## `c`, `U`, `u` and `~` in operator-pending — of which `c` collides with
    ## `change-selection`'s own shorthand. That is a DUPLICATE the trie refuses
    ## at build time; it is named here so the next reader knows the lists are a
    ## decision rather than a transcription.

proc buildVimKeymap(): EditingKeymap =
  var r: seq[EditingBinding] = @[]

  # --- A. Motions -------------------------------------------------------
  motionRows(r, @["h"], "char-left")
  motionRows(r, @["Left"], "char-left")
  motionRows(r, @["l"], "char-right")
  motionRows(r, @["Right"], "char-right")
  motionRows(r, @["w"], "group-right")
  motionRows(r, @["b"], "group-left")
  # `ge` is VS Code's `cursorWordEndLeft`, which agrees with Vim's `ge`
  # except from a line's first column: Monaco steps to the end of the line
  # above before it looks, so the word ending there counts as the caret's own
  # and the landing is the word end before it (from an empty line under
  # `foo`, the start of `foo`), where Vim lands on that line's last word end.
  motionRows(r, @["g", "e"], "word-end-left")
  # The WORD motions: a run of non-blanks, so `W` steps over `foo.bar` where
  # `w` stops at the `.`.
  motionRows(r, @["W"], "long-word-start-right")
  motionRows(r, @["B"], "long-word-start-left")
  motionRows(r, @["E"], "long-word-end-right")
  motionRows(r, @["g", "E"], "long-word-end-left")
  charMotionRows(r, "f", "find-char-forward")
  charMotionRows(r, "F", "find-char-backward")
  charMotionRows(r, "t", "till-char-forward")
  charMotionRows(r, "T", "till-char-backward")
  motionRows(r, @["k"], "line-up")
  motionRows(r, @["Up"], "line-up")
  motionRows(r, @["j"], "line-down")
  motionRows(r, @["Down"], "line-down")
  motionRows(r, @["g", "k"], "display-line-up")
  motionRows(r, @["g", "j"], "display-line-down")
  motionRows(r, @["PageUp"], "page-up")
  motionRows(r, @["Ctrl+b"], "page-up")
  motionRows(r, @["PageDown"], "page-down")
  motionRows(r, @["Ctrl+f"], "page-down")
  motionRows(r, @["0"], "line-start")
  motionRows(r, @["$"], "line-end")
  motionRows(r, @["^"], "line-start-smart")
  motionRows(r, @["g", "0"], "display-line-start")
  motionRows(r, @["g", "$"], "display-line-end")
  motionRows(r, @["g", "g"], "doc-start")
  motionRows(r, @["G"], "doc-end")
  motionRows(r, @["%"], "matching-bracket")
  motionRows(r, @[")"], "sentence-forward")
  motionRows(r, @["("], "sentence-backward")
  motionRows(r, @["}"], "paragraph-forward")
  motionRows(r, @["{"], "paragraph-backward")
  motionRows(r, @["n"], "search-next")
  motionRows(r, @["N"], "search-prev")
  motionRows(r, @["Ctrl+o"], "jump-back")
  # `Ctrl+i` and `Tab` are ONE BYTE on the wire (0x09) and `keyName` spells it
  # `Tab`. Binding the spelling `Ctrl+i` would be binding a chord no real
  # terminal can deliver, which is exactly what the pty suite exists to catch.
  motionRows(r, @["Tab"], "jump-forward")
  for ch in RegisterLetters:
    r.add eb(@["'", $ch], "move-mark", {emNormal}, OpArgs(id: $ch))
    r.add eb(@["'", $ch], "extend-mark", VisualModes, OpArgs(id: $ch))
    r.add eb(@["'", $ch], "select-mark", {emOperatorPending}, OpArgs(id: $ch))

  # --- B. Text objects --------------------------------------------------
  objectRows(r, "w", "word")
  objectRows(r, "p", "paragraph")
  objectRows(r, "(", "parens")
  objectRows(r, "[", "brackets")
  objectRows(r, "{", "braces")
  objectRows(r, "<", "angle")
  objectRows(r, "'", "quote-single")
  objectRows(r, "\"", "quote-double")
  objectRows(r, "`", "quote-back")
  objectRows(r, "t", "tag")

  # --- C. Operators -----------------------------------------------------
  operatorRows(r, @["d"], "delete-selection")
  operatorRows(r, @["c"], "change-selection")
  operatorRows(r, @["y"], "yank-selection")
  operatorRows(r, @[">"], "indent-selection")
  operatorRows(r, @["<"], "dedent-selection")
  operatorRows(r, @["="], "reindent-selection")
  operatorRows(r, @["g", "c"], "toggle-comment")
  operatorRows(r, @["g", "U"], "upper-case")
  operatorRows(r, @["g", "u"], "lower-case")
  operatorRows(r, @["g", "~"], "swap-case")
  for key in LinewiseAroundOperatorKeys:
    r.add eb(@[key], "select-around-line", {emOperatorPending})
  for key in LinewiseInnerOperatorKeys:
    r.add eb(@[key], "select-line", {emOperatorPending})
  # Not operators in Vim: they act on the caret or the line, never on a range
  # the user has just produced.
  r.add eb(@["P"], "paste-before", {emNormal})
  r.add eb(@["p"], "paste-after", {emNormal})
  r.add eb(@["p"], "paste-replace", VisualModes)
  r.add eb(@["J"], "join-lines", {emNormal} + VisualModes)
  for ch in ReplaceCharKeys:
    r.add eb(@["r", $ch], "replace-char", {emNormal} + VisualModes,
             OpArgs(ch: $ch))

  # --- D. Commands ------------------------------------------------------
  r.add eb(@["i"], "enter-insert", {emNormal})
  r.add eb(@["I"], "enter-insert-line-start", {emNormal})
  r.add eb(@["a"], "enter-append", {emNormal})
  r.add eb(@["A"], "enter-append-line-end", {emNormal})
  r.add eb(@["v"], "enter-visual", {emNormal})
  r.add eb(@["V"], "enter-visual-line", {emNormal})
  r.add eb(@["Ctrl+v"], "enter-visual-block", {emNormal})
  r.add eb(@["R"], "enter-replace", {emNormal})
  r.add eb(@["Esc"], "enter-normal", {emInsert, emReplace} + VisualModes)
  r.add eb(@["Esc"], "cancel-operator", {emOperatorPending})
  # `o` / `O` OPEN a line and enter insert mode. They were bound to
  # `insert-blank-line-*` until 2026-09-23 — Kakoune's `Alt+o`, which stays in
  # normal mode — so typing after them ran commands; see `open-line-below`.
  r.add eb(@["o"], "open-line-below", {emNormal})
  r.add eb(@["O"], "open-line-above", {emNormal})
  r.add eb(@["x"], "delete-char-forward", {emNormal})
  r.add eb(@["X"], "delete-char-backward", {emNormal})
  r.add eb(@["D"], "delete-to-line-end", {emNormal})
  r.add eb(@["u"], "undo", {emNormal})
  r.add eb(@["Ctrl+r"], "redo", {emNormal})
  r.add eb(@["."], "repeat-last-change", {emNormal})
  # PLAT-70 Part C (Find-And-Incremental-Search.md §3, §4.3). `/` and `?`
  # open the find session — the global rows of §4.2 (`navigation_keymap`),
  # which this table no longer shadows with the bare direction setters; the
  # session sets the direction (`search-forward` / `search-backward` are
  # steps of the macros below). `*`, `#`, `g*`, `g#` are MACRO ROWS
  # (`VimMacros`): Vim's `:help star`, composed of the vocabulary's own
  # primitives. In visual mode `*` searches the selection literally (Neovim
  # 0.10's visual `*`).
  # Bound HERE too (not only in §4.2's navigation rows), so a `.vimrc`'s
  # `map <space> /` translates against this table (PLAT-36's importer
  # resolves right-hand sides through the editor's keymap).
  r.add eb(@["/"], "find.open", {emNormal})
  r.add eb(@["?"], "find.open-backward", {emNormal})
  r.add eb(@["*"], "replay-macro", {emNormal}, OpArgs(id: VimStarMacro))
  r.add eb(@["#"], "replay-macro", {emNormal}, OpArgs(id: VimHashMacro))
  r.add eb(@["g", "*"], "replay-macro", {emNormal}, OpArgs(id: VimGStarMacro))
  r.add eb(@["g", "#"], "replay-macro", {emNormal}, OpArgs(id: VimGHashMacro))
  r.add eb(@["*"], "replay-macro", VisualModes, OpArgs(id: VimVisualStarMacro))
  r.add eb(@["Ctrl+l"], "search-clear", {emNormal})
  r.add eb(@["Ctrl+s"], "save", {emNormal} + {emInsert})
  r.add eb(@["z", "c"], "fold", {emNormal})
  r.add eb(@["z", "o"], "unfold", {emNormal})
  r.add eb(@["z", "M"], "fold-all", {emNormal})
  r.add eb(@["z", "R"], "unfold-all", {emNormal})
  r.add eb(@["z", "a"], "toggle-fold", {emNormal})
  for ch in RegisterLetters:
    r.add eb(@["\"", $ch], "set-register", {emNormal}, OpArgs(id: $ch))
    r.add eb(@["q", $ch], "record-macro", {emNormal}, OpArgs(id: $ch))
    r.add eb(@["@", $ch], "replay-macro", {emNormal}, OpArgs(id: $ch))
  for d in 1 .. 9:
    r.add eb(@[$d], "push-count-digit", {emNormal, emOperatorPending},
             OpArgs(digit: d))
  # Insert mode. `Tab` and `Enter` are bound HERE and mean something else in
  # normal mode, which the scope keeps apart with no special case.
  r.add eb(@["Enter"], "insert-newline", {emInsert})
  r.add eb(@["Tab"], "insert-tab", {emInsert})
  r.add eb(@["Backspace"], "delete-char-backward", {emInsert, emReplace})
  r.add eb(@["Delete"], "delete-char-forward", {emInsert, emReplace})
  r.add eb(@["Ctrl+w"], "delete-group-backward", {emInsert})
  r.add eb(@["Ctrl+u"], "delete-to-line-start", {emInsert})

  newEditingKeymap(r)

const
  VimFiled*: seq[FiledDeclaration] = @[
    ## **WHAT THE VIM MODEL DOES NOT CLAIM.** One row per declaration, with the
    ## reason, and the reason is a fact about Vim or about this vocabulary
    ## rather than "not done yet".
    FiledDeclaration(decl: "char-forward", forms: {}, reason:
      "Vim's motions are visual; `h`/`l` are `char-left`/`char-right` and it " &
      "has no bidi-agnostic pair to bind"),
    FiledDeclaration(decl: "char-backward", forms: {}, reason:
      "as `char-forward`"),
    FiledDeclaration(decl: "group-forward", forms: {}, reason:
      "as `char-forward`: `w`/`b` are the visual pair"),
    FiledDeclaration(decl: "group-backward", forms: {}, reason:
      "as `group-forward`"),
    FiledDeclaration(decl: "subword-forward", forms: {}, reason:
      "Vim has no subword motion; `camelcasemotion` is a plugin, and §6.2 is " &
      "explicit that a plugin's mappings are not translatable"),
    FiledDeclaration(decl: "subword-backward", forms: {}, reason:
      "as `subword-forward`"),
    FiledDeclaration(decl: "word-start-left", forms: {}, reason:
      "VS Code's `Ctrl+Left` (`cursorWordLeft`), for the CUA base; Vim's " &
      "word motions are `w`/`b`, the `group-` pair"),
    FiledDeclaration(decl: "word-end-right", forms: {}, reason:
      "as `word-start-left`: VS Code's `Ctrl+Right` (`cursorWordEndRight`)"),
    FiledDeclaration(decl: "line-number", forms: {}, reason:
      "reached as `:42`, which is the COMMAND LINE — §4.3's text-entry scope, " &
      "where every printable key is a character and no chord resolves"),
    FiledDeclaration(decl: "syntax-left", forms: {}, reason:
      "Vim has no syntax-node motion, and §5.1 makes it refuse without a " &
      "parse the editor model does not yet have"),
    FiledDeclaration(decl: "syntax-right", forms: {}, reason:
      "as `syntax-left`"),
    FiledDeclaration(decl: "subword", forms: {}, reason:
      "no subword object in Vim, for `subword-forward`'s reason"),
    FiledDeclaration(decl: "line", forms: {ofInner}, reason:
      "**FILED PER FORM, AND THE NARROWING IS WHAT `DIFF-4` BOUGHT.** Vim has " &
      "no `il`, so `select-inner-line` is reached by no chord. `al` it DOES " &
      "have, under another spelling: the operator doubled (`dd`, `yy`) is " &
      "Vim's line-including-its-terminator, which is exactly " &
      "`select-around-line` — see `LinewiseAroundOperatorKeys` for the one-byte " &
      "disagreement on all eighteen documents that established it. This row " &
      "read `forms: {}` until then, which filed an operation the model " &
      "reaches"),
    FiledDeclaration(decl: "indent-block", forms: {}, reason:
      "`vim-indent-object` is a plugin"),
    FiledDeclaration(decl: "syntax-node", forms: {}, reason:
      "needs a parse (§5.1) and has no Vim key"),
    FiledDeclaration(decl: "function", forms: {}, reason: "as `syntax-node`"),
    FiledDeclaration(decl: "argument", forms: {}, reason: "as `syntax-node`"),
    FiledDeclaration(decl: "line-comment", forms: {}, reason:
      "Vim core has no comment command at all; `gc` is `vim-commentary`, and " &
      "this model binds the TOGGLE because that is the one shape every " &
      "comment plugin agrees on"),
    FiledDeclaration(decl: "line-uncomment", forms: {}, reason: "as `line-comment`"),
    FiledDeclaration(decl: "block-comment", forms: {}, reason: "as `line-comment`"),
    FiledDeclaration(decl: "block-uncomment", forms: {}, reason: "as `line-comment`"),
    FiledDeclaration(decl: "pipe-selection", forms: {}, reason:
      "Kakoune's `|`. Vim's `!` is a command-line construct, and §5.2 puts " &
      "the process on the HOST rather than in the operation"),
    FiledDeclaration(decl: "insert-blank-line-above", forms: {}, reason:
      "an empty line that leaves the caret where it was is vim-unimpaired's " &
      "`[<Space>`, not core Vim; core Vim's `O` OPENS a line and enters insert " &
      "mode, which is `open-line-above`"),
    FiledDeclaration(decl: "insert-blank-line-below", forms: {}, reason:
      "as `insert-blank-line-above` — unimpaired's `]<Space>`; `o` is " &
      "`open-line-below`"),
    FiledDeclaration(decl: "insert-newline-and-indent", forms: {}, reason:
      "Vim spells it `autoindent`, an OPTION — §6.1 lists `expandtab` and its " &
      "family among what a `.vimrc` import translates, and an option is not a " &
      "chord"),
    FiledDeclaration(decl: "delete-group-forward", forms: {}, reason:
      "no insert-mode key in Vim; `dw` is the operator composition"),
    FiledDeclaration(decl: "delete-line", forms: {}, reason:
      "**REACHED, AND DELIBERATELY NOT BOUND.** `dd` is " &
      "`begin-operator(delete-selection)` + `select-line` + the operator — the " &
      "composition §2.1 exists for. A key for the FUSED behaviour would put a " &
      "`delete-word-forward`-shaped entry back into the product through the " &
      "keymap after the vocabulary refused it"),
    FiledDeclaration(decl: "delete-trailing-whitespace", forms: {}, reason:
      "a `:%s///` idiom in Vim, not a chord"),
    FiledDeclaration(decl: "swap-line-up", forms: {}, reason:
      "`unimpaired`'s `[e`/`]e` is a plugin"),
    FiledDeclaration(decl: "swap-line-down", forms: {}, reason: "as `swap-line-up`"),
    FiledDeclaration(decl: "copy-line-up", forms: {}, reason:
      "Vim composes it as `yyP`, three operations"),
    FiledDeclaration(decl: "copy-line-down", forms: {}, reason: "as `copy-line-up`"),
    FiledDeclaration(decl: "split-line", forms: {}, reason:
      "Vim composes it as `i<CR><Esc>`"),
    FiledDeclaration(decl: "transpose-chars", forms: {}, reason:
      "Vim composes it as `xp`, two operations"),
    FiledDeclaration(decl: "select-all", forms: {}, reason:
      "Vim composes it as `ggVG`, four operations — `delete-line`'s reason"),
    FiledDeclaration(decl: "select-parent-syntax", forms: {}, reason:
      "needs a parse (§5.1)"),
    FiledDeclaration(decl: "simplify-selection", forms: {}, reason:
      "Kakoune's multi-selection vocabulary; Vim has ONE selection, so there " &
      "is nothing to simplify (a STEP of the `*` / `#` macro rows, " &
      "`VimMacros`, which no key reaches alone)"),
    FiledDeclaration(decl: "search-forward", forms: {}, reason:
      "PLAT-70 Part C: `/` opens the find session, which sets the direction " &
      "(Find-And-Incremental-Search.md §3.2); the bare setter is a step of " &
      "the `*` / `g*` macro rows (`VimMacros`), not a key of its own"),
    FiledDeclaration(decl: "search-backward", forms: {}, reason:
      "as `search-forward`: `?` and the `#` / `g#` macro rows"),
    FiledDeclaration(decl: "search-selection", forms: {}, reason:
      "a step of the `g*` / `g#` and visual `*` macro rows (`VimMacros`, " &
      "§4.3), which is how Vim reaches it"),
    FiledDeclaration(decl: "search-selection-whole-word", forms: {}, reason:
      "a step of the `*` / `#` macro rows (`VimMacros`, §4.3)"),
    FiledDeclaration(decl: "collapse-to-cursors", forms: {}, reason: "as `simplify-selection`"),
    FiledDeclaration(decl: "flip-selections", forms: {}, reason: "as `simplify-selection`"),
    FiledDeclaration(decl: "keep-primary-selection", forms: {}, reason: "as `simplify-selection`"),
    FiledDeclaration(decl: "add-cursor-above", forms: {}, reason:
      "multi-cursor is `vim-multiple-cursors`, a plugin"),
    FiledDeclaration(decl: "add-cursor-below", forms: {}, reason: "as `add-cursor-above`"),
    FiledDeclaration(decl: "add-cursor-at-next-match", forms: {}, reason: "as `add-cursor-above`"),
    FiledDeclaration(decl: "add-cursor-at-each-line-of-selection", forms: {}, reason:
      "as `add-cursor-above`"),
    FiledDeclaration(decl: "remove-primary-cursor", forms: {}, reason: "as `add-cursor-above`"),
    FiledDeclaration(decl: "rotate-primary-cursor", forms: {}, reason: "as `add-cursor-above`"),
    FiledDeclaration(decl: "undo-selection", forms: {}, reason:
      "Vim has no selection history; `gv` restores the LAST visual selection " &
      "and is not a stack"),
    FiledDeclaration(decl: "redo-selection", forms: {}, reason: "as `undo-selection`"),
    FiledDeclaration(decl: "save-as", forms: {}, reason:
      "`:w path` — the command line, as `line-number`"),
    FiledDeclaration(decl: "save-all", forms: {}, reason: "`:wa` — as `save-as`"),
    FiledDeclaration(decl: "reload-from-disk", forms: {}, reason: "`:e!` — as `save-as`"),
    FiledDeclaration(decl: "toggle-breakpoint", forms: {}, reason:
      "A DEBUGGER SURFACE. §4.4: *'the product's own bindings for the " &
      "debugger are not re-decided by them'* — `F9` is CodeTracer-TUI.md " &
      "§4.2's and a keymap model does not take it"),
    FiledDeclaration(decl: "toggle-tracepoint", forms: {}, reason: "as `toggle-breakpoint`"),
    FiledDeclaration(decl: "toggle-flow-overlay", forms: {}, reason: "as `toggle-breakpoint`"),
    FiledDeclaration(decl: "jump-to-value-origin", forms: {}, reason: "as `toggle-breakpoint`"),
    # --- PLAT-68: the CUA and Emacs additions (CUA-Keymap.md §7) ----------
    FiledDeclaration(decl: "toggle-block-comment", forms: {}, reason:
      "VS Code's `Shift+Alt+A`; Vim has no block-comment key"),
    FiledDeclaration(decl: "select-child-syntax", forms: {}, reason:
      "needs a parse (§5.1), as `select-parent-syntax`"),
    FiledDeclaration(decl: "expand-line-selection", forms: {}, reason:
      "VS Code's `Ctrl+L`; Vim composes it with the line object"),
    FiledDeclaration(decl: "select-all-matches", forms: {}, reason:
      "VS Code's `Ctrl+Shift+L`; Vim reaches it through search, a composition"),
    FiledDeclaration(decl: "move-last-cursor-to-next-match", forms: {}, reason:
      "VS Code's `Ctrl+K Ctrl+D`, a multi-cursor refinement Vim does not have"),
    FiledDeclaration(decl: "add-cursor-at-point", forms: {}, reason:
      "a POINTER gesture (Alt+click, Input-Routing §5.1), not a key in any base"),
    FiledDeclaration(decl: "select-word-at", forms: {}, reason:
      "a POINTER gesture (a double click, Input-Routing §5.1), not a key in any base"),
    FiledDeclaration(decl: "select-line-at", forms: {}, reason: "as `select-word-at`"),
    FiledDeclaration(decl: "extend-by-unit-to", forms: {}, reason: "as `select-word-at`"),
    FiledDeclaration(decl: "column-select-to", forms: {}, reason: "as `select-word-at`"),
    FiledDeclaration(decl: "toggle-inline-breakpoint", forms: {}, reason:
      "bound in the navigation table, as `toggle-breakpoint`"),
    FiledDeclaration(decl: "clipboard-cut", forms: {}, reason:
      "Vim reaches the system clipboard through the `+` REGISTER and its " &
      "own operators (`\"+d`), not through VS Code's empty-selection operation"),
    FiledDeclaration(decl: "clipboard-copy", forms: {}, reason: "as `clipboard-cut`"),
    FiledDeclaration(decl: "clipboard-paste", forms: {}, reason: "as `clipboard-cut`"),
    FiledDeclaration(decl: "fold-recursively", forms: {}, reason:
      "VS Code's `Ctrl+K Ctrl+[`; Vim's folds are the `z` family bound here"),
    FiledDeclaration(decl: "unfold-recursively", forms: {}, reason: "as `fold-recursively`"),
    FiledDeclaration(decl: "set-mark", forms: {}, reason:
      "EMACS'S MARK. Base-Keymaps §3.3: no base borrows another's rows, and " &
      "Vim's selection is its own visual mode"),
    FiledDeclaration(decl: "deactivate-mark", forms: {}, reason: "as `set-mark`, Emacs's mark"),
    FiledDeclaration(decl: "exchange-point-and-mark", forms: {}, reason: "as `set-mark`, Emacs's mark"),
    FiledDeclaration(decl: "kill-line", forms: {}, reason:
      "EMACS'S KILL RING; Vim's registers are its own (`\"a`, the unnamed register)"),
    FiledDeclaration(decl: "kill-region", forms: {}, reason: "as `kill-line`, Emacs's kill ring"),
    FiledDeclaration(decl: "copy-region", forms: {}, reason: "as `kill-line`, Emacs's kill ring"),
    FiledDeclaration(decl: "yank", forms: {}, reason: "as `kill-line`, Emacs's kill ring"),
    FiledDeclaration(decl: "yank-pop", forms: {}, reason: "as `kill-line`, Emacs's kill ring"),
  ]

let VimKeymapTable = buildVimKeymap()

proc vimKeymap*(): KeymapDefinition =
  ## **THE VIM MODEL.** Called by name, so a `DIFF-4` arm that made one side
  ## call the other is visible in the source as well as in the answer
  ## (Verification-Harness-Traps §30a).
  KeymapDefinition(model: bkVim, keymap: VimKeymapTable, filed: VimFiled,
                   macros: VimMacros)
