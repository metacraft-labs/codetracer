## editing_examples_support.nim — what the editing-operation example suites
## (`test_editor_examples_*.nim`) share.
##
## Each of those suites pins what a group of operations MEANS: a chord of a
## shipped base, pressed through `editing_core.applyKey` exactly as a front end
## sends it, and the resulting text and selection compared with what the
## editor the operation mirrors answers (VS Code for the CUA base, GNU Emacs
## for the Emacs base, Vim for the jump list). `test_editor_vocabulary_laws`
## runs every operation against a corpus, but a law can hold while an
## operation does the wrong thing; these suites say what the right thing is.
##
## Not a suite itself (no `test_` prefix), so the vm-unit lanes do not run it
## on its own; every example suite imports it.
##
## ## Coordinates are VS Code's
##
## A selection is written as VS Code's own tests write one,
## `new Selection(anchorLine, anchorColumn, activeLine, activeColumn)`, 1-based,
## so an expected value can be read against the VS Code test it mirrors. The
## columns are byte columns; every fixture here is ASCII, where the two agree.
##
## ## No mocks
##
## The documents are real `EditingDocument`s under the shipped bases' tables;
## the keys are the canonical names a front end's key decoder produces
## (`key_names.normalizeChord`, the function the base rows are normalised by).

import std/[strutils]

import ../../../../common/key_names
import ../../editing_core

export editing_core

type
  Sel* = tuple[aLine, aCol, hLine, hCol: int]
    ## One selection range in VS Code's notation: anchor line and column, then
    ## the active end's, all 1-based.

const
  DesktopKeys* = KeyDelivery(frontEnd: feDesktop, platform: pkLinux,
                             keyProtocol: kpKitty)
    ## The desktop on Linux: every chord arrives as itself, so a row that only
    ## a legacy terminal needs (`keyProtocol == legacy`) is not in play.
  LegacyTerminalKeys* = TerminalLegacyDelivery
    ## A terminal with no extended key reporting: the CUA base's `Ctrl+K …`
    ## fallback rows (`keyProtocol == legacy`) are the ones that resolve.

proc docOf*(model: BaseKeymap; lines: openArray[string];
            delivery = DesktopKeys; path = "example.nim";
            viewportRows = 20): EditingDocument =
  ## A document over `lines` joined by `\n` (no trailing terminator unless
  ## the last line is ""), caret at the top, under `model`.
  initEditingDocument(path, lines.join("\n"), model, terminalWrapSettings(),
                      viewportRows, delivery)

proc canonicalKeys*(chords: string): seq[string] =
  ## A written chord sequence (`Ctrl+K Ctrl+D`, `Alt+}`) as the keys a front
  ## end delivers, one per chord (`Ctrl+k`, `Ctrl+d`; `Shift+Alt+]`). Chords
  ## are KEY names, so a bare letter is its key whatever its case: Vim's `G`
  ## is written `Shift+g`.
  for c in chords.splitWhitespace():
    let k = normalizeChord(c)
    doAssert k.len > 0, "not a key: " & c
    result.add k

var exampleClock = 1_000'i64
  ## The keys' time. Each press is a second after the last, so no two edits
  ## of an example fall into one undo group by accident.

proc press*(d: var EditingDocument; chords: string): KeyApplication =
  ## Press a written chord sequence and return the answer to its last key.
  for k in canonicalKeys(chords):
    exampleClock += 1_000
    result = d.applyKey(editScopeOf(d), k, exampleClock)

proc pressAll*(d: var EditingDocument; chords: string): seq[string] =
  ## Press a written chord sequence and return every operation it ran.
  for k in canonicalKeys(chords):
    exampleClock += 1_000
    result.add d.applyKey(editScopeOf(d), k, exampleClock).operations

proc runOp*(d: var EditingDocument; operation: string;
            args = OpArgs()): EditingOutcome =
  ## One named operation with no key involved (`applyNamed`).
  exampleClock += 1_000
  d.applyNamed(operation, args, exampleClock)

proc textLines*(d: EditingDocument): seq[string] =
  ## The document split at `\n`, as VS Code's tests list a model's lines.
  d.text.split('\n')

proc offsetOf*(d: EditingDocument; line, column: int): int =
  ## The byte offset of a 1-based (line, column).
  d.lineStartOffset(line - 1) + column - 1

proc selOf(d: EditingDocument; r: SelectionRange): Sel =
  let a = d.posOfOffset(r.anchor)
  let h = d.posOfOffset(r.head)
  (a.line + 1, a.column + 1, h.line + 1, h.column + 1)

proc sels*(d: EditingDocument): seq[Sel] =
  ## Every range, in document order.
  for r in d.state.selection.ranges:
    result.add d.selOf(r)

proc primarySel*(d: EditingDocument): Sel =
  ## The primary range.
  d.selOf(d.state.selection.mainRange)

proc place*(d: var EditingDocument; ranges: openArray[Sel]; primary = 0) =
  ## Put the selection at `ranges` (VS Code's notation), `primary` naming the
  ## primary one by its index in `ranges`.
  var rs: seq[SelectionRange] = @[]
  for s in ranges:
    rs.add spanRange(d.offsetOf(s.aLine, s.aCol), d.offsetOf(s.hLine, s.hCol))
  d.state.selection = editorSelection(rs, primary)

proc placeCaret*(d: var EditingDocument; line, column: int) =
  ## A caret at the 1-based (line, column).
  d.place([(line, column, line, column)])
