## test_editor_examples_motion.nim — what the cursor motions MEAN.
##
## Three parts:
##
## 1. **Chords, against the editor each base mirrors.** CUA's `Ctrl+Left` /
##    `Ctrl+Right` against VS Code's `cursorWordStartLeft` /
##    `cursorWordEndRight`; Emacs's `M-<`, `M->`, `M-{`, `M-}` against GNU
##    Emacs (`beginning-of-buffer`, `end-of-buffer`, `backward-paragraph`,
##    `forward-paragraph`); Vim's `G`, `gg`, `CTRL-O` and `CTRL-I` against
##    `:help jumplist`.
## 2. **Every form of every motion the coverage audit found unnamed**, through
##    `applyNamed`: one landing per motion, written down, and the three forms
##    it generates checked against it — `move-X` collapses to the
##    landing, `extend-X` keeps the anchor and moves the head there, `select-X`
##    spans from the OLD head to it.
## 3. **The jump list's own rules**: a far jump records where it left from,
##    the first step back records where it leaves from, and a line already in
##    the list is not recorded twice.
##
## Until 2026-12-10 the jump list never moved its cursor: after one jump
## `CTRL-O` refused, after two it skipped a place, and `CTRL-I` never worked.

import std/[strutils, tables, unittest]

import ../../../../common/assertion_tally
import ./editing_examples_support

const ExpectedAssertions = 150

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

proc headAt(d: EditingDocument): Sel = d.primarySel

# ---------------------------------------------------------------------------
# 1. Chords
# ---------------------------------------------------------------------------

suite "cursor motion — the chords, against the editor each base mirrors":
  test "CUA Ctrl+Right / Ctrl+Left are VS Code's cursorWordEndRight / cursorWordStartLeft":
    var d = docOf(bkCua, ["one two"])
    d.placeCaret(1, 1)
    ck d.press("Ctrl+Right").operations == @["move-word-end-right"]
    ck d.sels == @[(1, 4, 1, 4)]              # one|
    discard d.press("Ctrl+Right")
    ck d.sels == @[(1, 8, 1, 8)]              # two|
    ck d.press("Ctrl+Left").operations == @["move-word-start-left"]
    ck d.sels == @[(1, 5, 1, 5)]              # |two
    discard d.press("Ctrl+Left")
    ck d.sels == @[(1, 1, 1, 1)]              # |one
    # VS Code: a selection collapses to where the word motion lands, from its
    # active end.
    d.place([(1, 2, 1, 6)])
    discard d.press("Ctrl+Right")
    ck d.sels == @[(1, 8, 1, 8)]

  test "Emacs M-< and M-> are beginning-of-buffer and end-of-buffer":
    var d = docOf(bkEmacs, ["one", "two", "three"])
    d.placeCaret(2, 2)
    ck d.press("Alt+>").operations == @["move-doc-end"]
    ck d.sels == @[(3, 6, 3, 6)]
    ck d.press("Alt+<").operations == @["move-doc-start"]
    ck d.sels == @[(1, 1, 1, 1)]

  test "Emacs M-} and M-{ are forward-paragraph and backward-paragraph":
    # GNU Emacs, default `paragraph-start` / `paragraph-separate`: point stops
    # at the start of the blank line that ends (or precedes) a paragraph, and
    # at the buffer's ends past the last (first) one.
    var d = docOf(bkEmacs, ["one two", "", "three", "four", "", "five"])
    d.placeCaret(1, 1)
    ck d.press("Alt+}").operations == @["move-paragraph-forward"]
    ck d.sels == @[(2, 1, 2, 1)]
    discard d.press("Alt+}")
    ck d.sels == @[(5, 1, 5, 1)]
    discard d.press("Alt+}")
    ck d.sels == @[(6, 5, 6, 5)]              # end of buffer
    ck d.press("Alt+{").operations == @["move-paragraph-backward"]
    ck d.sels == @[(5, 1, 5, 1)]
    discard d.press("Alt+{")
    ck d.sels == @[(2, 1, 2, 1)]
    discard d.press("Alt+{")
    ck d.sels == @[(1, 1, 1, 1)]              # beginning of buffer

  test "Vim CTRL-O after one jump goes back, and CTRL-I returns":
    var d = docOf(bkVim, ["l1", "l2", "l3", "l4", "l5"])
    d.placeCaret(1, 1)
    discard d.press("Shift+g")             # `G`
    ck d.headAt.hLine == 5
    ck d.press("Ctrl+o").operations == @["move-jump-back"]
    ck d.headAt == (1, 1, 1, 1)
    # `Ctrl+i` is `Tab` on the wire (0x09); the Vim base binds it as `Tab`.
    ck d.press("Tab").operations == @["move-jump-forward"]
    ck d.headAt.hLine == 5
    # At the newest entry there is nothing to go forward to.
    let a = d.press("Tab")
    ck a.operations == @["move-jump-forward"]
    ck d.headAt.hLine == 5

  test "Vim G, gg, CTRL-O: back to line 5 once, since line 1 is recorded once":
    # `:help jumplist`: "If the same line was already in the jump list, it is
    # removed." After `G` (from line 1) and `gg` (from line 5) the list is
    # [1, 5]; the first CTRL-O records line 1 again, which removes the older
    # line-1 entry, and lands on line 5 — with nothing older left to visit.
    var d = docOf(bkVim, ["l1", "l2", "l3", "l4", "l5"])
    d.placeCaret(1, 1)
    discard d.press("Shift+g")             # `G`
    discard d.press("g g")
    ck d.headAt == (1, 1, 1, 1)
    discard d.press("Ctrl+o")
    ck d.headAt.hLine == 5
    discard d.press("Ctrl+o")
    ck d.headAt.hLine == 5                    # nothing older
    discard d.press("Tab")
    ck d.headAt == (1, 1, 1, 1)

# ---------------------------------------------------------------------------
# 2. Every form of every motion
# ---------------------------------------------------------------------------

const
  MotionDoc = ["alpha betaGamma (x)", "", "  delta alpha"]
    ## Byte offsets: `alpha` 0–4, `betaGamma` 6–14 (`Gamma` from 10), `(` 16,
    ## `x` 17, `)` 18, line 2 is empty at 20, `  delta alpha` starts at 21
    ## (`delta` 23–27, `alpha` 29–33); the document is 34 bytes.
  Anchor = 2
    ## Every row starts from a range anchored here, so `extend-X` (anchor
    ## kept) and `select-X` (anchor = the old head) are told apart.

type MotionRow = object
  forms: array[3, string]
    ## `move-X`, `extend-X`, `select-X`, written out in full so that a search
    ## for any one of the names finds the row that pins it.
  head, landing: int
  args: OpArgs
  pattern: string         ## the search pattern, for search-next / -prev
  mark: int               ## where mark `a` is, for `mark`
  jumps: seq[int]
  jumpIndex: int
  why: string

func row(forms: array[3, string]; head, landing: int; why: string): MotionRow =
  MotionRow(forms: forms, head: head, landing: landing, why: why, mark: -1)

func motion(r: MotionRow): string =
  ## The motion the row's three names are forms of.
  r.forms[0]["move-".len .. ^1]

let motionRows = @[
  row(["move-char-left", "extend-char-left", "select-char-left"],
      8, 7, "one cluster left"),
  row(["move-char-right", "extend-char-right", "select-char-right"],
      8, 9, "one cluster right"),
  row(["move-char-backward", "extend-char-backward", "select-char-backward"],
      8, 7, "one cluster back in logical order"),
  row(["move-char-forward", "extend-char-forward", "select-char-forward"],
      8, 9, "one cluster on in logical order"),
  row(["move-group-left", "extend-group-left", "select-group-left"],
      8, 6, "to the start of the run of word characters"),
  row(["move-group-backward", "extend-group-backward", "select-group-backward"],
      8, 6, "the same in logical order"),
  row(["move-group-forward", "extend-group-forward", "select-group-forward"],
      8, 15, "past the run of word characters"),
  row(["move-subword-backward", "extend-subword-backward", "select-subword-backward"],
      8, 6, "to the start of `beta`"),
  row(["move-subword-forward", "extend-subword-forward", "select-subword-forward"],
      8, 10, "to the start of `Gamma`"),
  row(["move-word-start-left", "extend-word-start-left", "select-word-start-left"],
      8, 6, "Monaco's moveWordLeft: the word's start"),
  row(["move-word-end-right", "extend-word-end-right", "select-word-end-right"],
      8, 15, "Monaco's moveWordRight: the word's end"),
  row(["move-line-start", "extend-line-start", "select-line-start"],
      8, 0, "column 0"),
  row(["move-line-end", "extend-line-end", "select-line-end"],
      8, 19, "after the last character"),
  row(["move-line-start-smart", "extend-line-start-smart", "select-line-start-smart"],
      26, 23, "Home: the first non-blank first"),
  row(["move-line-start-smart", "extend-line-start-smart", "select-line-start-smart"],
      23, 21, "Home again: then column 0"),
  row(["move-doc-start", "extend-doc-start", "select-doc-start"],
      8, 0, "the document's first byte"),
  row(["move-doc-end", "extend-doc-end", "select-doc-end"],
      8, 34, "past the document's last byte"),
  MotionRow(forms: ["move-line-number", "extend-line-number", "select-line-number"],
            head: 8, landing: 21, mark: -1,
            args: OpArgs(number: 3), why: "`:3` — the start of line 3"),
  row(["move-matching-bracket", "extend-matching-bracket", "select-matching-bracket"],
      16, 18, "Vim's `%`: from `(` onto its `)`"),
  row(["move-paragraph-forward", "extend-paragraph-forward", "select-paragraph-forward"],
      8, 20, "Vim's `}`: the blank line after"),
  row(["move-paragraph-backward", "extend-paragraph-backward", "select-paragraph-backward"],
      26, 20, "Vim's `{`: the blank line before"),
  MotionRow(forms: ["move-search-next", "extend-search-next", "select-search-next"],
            head: 8, landing: 29, mark: -1,
            pattern: "alpha", why: "the next `alpha` after the caret"),
  MotionRow(forms: ["move-search-prev", "extend-search-prev", "select-search-prev"],
            head: 26, landing: 0, mark: -1,
            pattern: "alpha", why: "the `alpha` before the caret"),
  MotionRow(forms: ["move-mark", "extend-mark", "select-mark"],
            head: 8, landing: 25, mark: 25,
            args: OpArgs(id: "a"), why: "Vim's `'a`"),
  MotionRow(forms: ["move-jump-back", "extend-jump-back", "select-jump-back"],
            head: 8, landing: 25, mark: -1,
            jumps: @[3, 25], jumpIndex: 2,
            why: "right after a jump: the place the jump left"),
  MotionRow(forms: ["move-jump-forward", "extend-jump-forward", "select-jump-forward"],
            head: 8, landing: 25, mark: -1,
            jumps: @[3, 25, 30], jumpIndex: 0,
            why: "after stepping back: the next newer place"),
]

for r in motionRows:
  # Spelled out, the three names must still be one motion's three forms.
  doAssert r.forms[0].startsWith("move-") and
           r.forms[1] == "extend-" & r.motion and
           r.forms[2] == "select-" & r.motion, $r.forms

proc startOf(row: MotionRow): EditingDocument =
  result = docOf(bkEmacs, MotionDoc)
  result.selectSpan(Anchor, row.head)
  if row.pattern.len > 0:
    result.state.search.pattern = row.pattern
    result.state.search.direction = sdForward
  if row.mark >= 0: result.state.marks["a"] = row.mark
  result.state.jumps = row.jumps
  result.state.jumpIndex = row.jumpIndex

suite "cursor motion — every form of every motion, from one landing":
  test "the document is the one the rows are written against":
    let d = docOf(bkEmacs, MotionDoc)
    ck d.text.len == 34
    ck d.text[16] == '(' and d.text[18] == ')' and d.text[29 ..< 34] == "alpha"

  for r in motionRows:
    test r.motion & " (" & r.why & "): move collapses, extend keeps the anchor, select starts at the old head":
      var m = startOf(r)
      discard m.runOp(r.forms[0], r.args)
      ck m.state.selection.rangeCount == 1
      ck m.state.selection.mainRange.isEmpty and
         m.state.selection.mainRange.head == r.landing
      var e = startOf(r)
      discard e.runOp(r.forms[1], r.args)
      ck e.state.selection.mainRange.anchor == Anchor and
         e.state.selection.mainRange.head == r.landing
      var s = startOf(r)
      discard s.runOp(r.forms[2], r.args)
      ck s.state.selection.mainRange.anchor == r.head and
         s.state.selection.mainRange.head == r.landing

# ---------------------------------------------------------------------------
# 3. The jump list's own rules
# ---------------------------------------------------------------------------

suite "cursor motion — the jump list":
  test "a far jump records where it left from, once per line":
    var d = docOf(bkEmacs, MotionDoc)
    d.selectSpan(8, 8)
    discard d.runOp("move-doc-end")
    ck d.state.jumps == @[8]
    ck d.state.jumpIndex == 1                 # past the newest entry
    d.selectSpan(9, 9)                        # same line as 8
    discard d.runOp("move-doc-end")
    ck d.state.jumps == @[9]                  # the older line-1 entry left
    ck d.state.jumpIndex == 1

  test "the first step back records where it leaves from, so forward returns":
    var d = docOf(bkEmacs, MotionDoc)
    d.selectSpan(8, 8)
    discard d.runOp("move-doc-end")           # list [8], at 34
    discard d.runOp("move-jump-back")
    ck d.state.selection.mainRange.head == 8
    ck d.state.jumps == @[8, 34]
    ck d.state.jumpIndex == 0
    discard d.runOp("move-jump-forward")
    ck d.state.selection.mainRange.head == 34
    ck d.state.jumpIndex == 1
    ck d.runOp("move-jump-forward") == eoIgnored   # refused: newest entry
    discard d.runOp("move-jump-back")
    ck d.state.selection.mainRange.head == 8
    ck d.runOp("move-jump-back") == eoIgnored      # refused: oldest entry

  test "the extend and select forms walk the list too":
    var d = docOf(bkEmacs, MotionDoc)
    d.selectSpan(8, 8)
    discard d.runOp("move-doc-end")
    discard d.runOp("extend-jump-back")
    ck d.state.selection.mainRange.anchor == 34 and
       d.state.selection.mainRange.head == 8
    discard d.runOp("select-jump-forward")
    ck d.state.selection.mainRange.anchor == 8 and
       d.state.selection.mainRange.head == 34

whenEveryTestRan "assertion count":
  echo "CHECKS: " & $countedAssertions
  check countedAssertions == ExpectedAssertions
