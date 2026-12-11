## find_dispatch.nim — the in-document find's OPERATIONS, as every native
## front-end runs them (Find-And-Incremental-Search.md §3, §4).
##
## `find_vm.FindVM` is the session; this module is the one place that turns a
## routed operation (`find.open`, `find.next`, a toggle, the field's own
## `input.*`) into calls on it, so GPUI's window and zgui's editor run the
## same rules: which seed each base opens with, when a committed search leaves
## the modal bases browsing (`n` / `N` keep walking it), what a closed session's
## `find.next` walks, what a toggle with no selection says, and when the find
## layer belongs on the router's stack.
##
## Owns: the operation switch, and the answer it gives back (`FindOutcome`):
## the line to reveal, the origin to restore on a cancel, whether the find
## layer is to be pushed or popped, the browsing state, and a message to show.
##
## Refuses to own:
##
## * **the session's rules** — `find_vm` (the seed's text, the walk, the
##   origin, the match set);
## * **the view.** Scrolling, focusing and drawing are the front-end's: it
##   applies the outcome in its own medium (`revealTop` for a reveal, its own
##   scroll call for `originTop` / `originLeft`);
## * **the clipboard and the clock.** The front-end passes what its clipboard
##   holds (`input.paste`) and the key's time (`nowMs`), so a suite drives
##   this with fake time and no window.

import std/strutils

import ../editing_core
import ./find_vm
import ../keymap/keymap_router
import ../keymap/layer_stack
import ../keymap/operation_catalogue

export find_vm

type
  FindBrowsingChange* = enum
    ## What an operation does to "browsing": a committed search under a modal
    ## base, which its `n` / `N` keep walking (the router's search mode) until
    ## the first key that is not one of its own.
    fbcKeep = "keep"     ## unchanged
    fbcStart = "start"   ## browsing from now on
    fbcEnd = "end"       ## not browsing

  FindLayerChange* = enum
    ## The router's find layer (`FindTable`), which belongs on the stack
    ## exactly while the session is open (Base-Keymaps §5.3).
    flcNone = "none"
    flcPush = "push"
    flcPop = "pop"

  FindCall* = object
    ## Where an operation runs: the base the router resolves under, the
    ## editor element the session belongs to, the view's first line and left
    ## column (the origin a cancel gives back), and the key's time.
    base*: BaseKeymap
    owner*: string
    top*, leftCol*: int
    nowMs*: int64

  FindOutcome* = object
    ## What the front-end must do after one operation.
    handled*: bool
      ## The operation is one of find's (`false`: not this module's; the
      ## front-end says so in its own words).
    open*: bool
      ## The session is open after it — the editor keeps the focus, the
      ## widget is drawn.
    reveal*: FindReveal
      ## The line to bring into view (`revealTop`), 0 for none.
    restoreOrigin*: bool
      ## A cancel: put the view back at `originTop` / `originLeft`.
    originTop*, originLeft*: int
    browsing*: FindBrowsingChange
    layer*: FindLayerChange
      ## The find layer's change, from whether the session was open before
      ## and is after.
    message*: string
      ## A line for the status (Vim's `E35`, a wrap, "no matches", Find in
      ## Selection with nothing selected), "" for none.

const
  FindOperations* = ["find.open", "find.open-backward",
                     "find.open-symbol-at-caret", "find.next", "find.previous",
                     "find.close", "find.accept", "find.cancel",
                     "find.toggle-case", "find.toggle-whole-word",
                     "find.toggle-regex", "find.toggle-in-selection",
                     "find.yank-word", "find.next-selection-match",
                     "find.previous-selection-match", "find.open-replace",
                     "find.replace-one", "find.replace-all",
                     "find.select-all-matches", "find.toggle-preserve-case"]
    ## The session's operations a front-end routes here, the replace row's
    ## included (Find-And-Incremental-Search §3.8).
  NoFindDocumentText* = "there is no document in the editor to search"

func seedFor*(base: BaseKeymap): FindSeed =
  ## §4.1: CUA seeds from the selection or the word at the caret; the other
  ## bases' prompts open empty.
  if base == bkCua: fsSelectionOrWord else: fsNone

func browsingAfterCommit(base: BaseKeymap): FindBrowsingChange =
  if isModal(base): fbcStart else: fbcEnd

func layerChange(wasOpen, isOpen: bool): FindLayerChange =
  if isOpen and not wasOpen: flcPush
  elif wasOpen and not isOpen: flcPop
  else: flcNone

func applyBrowsing*(browsing: var bool; change: FindBrowsingChange) =
  ## The front-end's browsing flag after an outcome.
  case change
  of fbcKeep: discard
  of fbcStart: browsing = true
  of fbcEnd: browsing = false

proc finish(o: var FindOutcome; f: FindVM; wasOpen: bool) =
  o.open = f.open
  o.layer = layerChange(wasOpen, f.open)

proc runFind*(f: var FindVM; d: var EditingDocument; operation: string;
              call: FindCall): FindOutcome =
  ## One of `FindOperations` on the session over `d`.
  let wasOpen = f.open
  result = FindOutcome(handled: true)
  case operation
  of "find.open", "find.open-backward", "find.open-replace":
    if f.open and operation == "find.open-replace":
      # VS Code's Ctrl+H on an open widget: the replace row shown, its field
      # taking the keyboard.
      f.replaceShown = true
      f.focusField(ffReplace)
    elif f.open and operation == "find.open" and f.focus == ffReplace:
      # And Ctrl+F gives the keyboard back to the find field.
      f.focusField(ffFind)
    else:
      result.browsing = fbcEnd
      result.reveal = f.openFind(d, call.base, call.owner,
                                 operation == "find.open-backward",
                                 seedFor(call.base), call.top, call.leftCol,
                                 replace = operation == "find.open-replace")
  of "find.replace-one":
    if f.open: result.reveal = f.replaceOne(d, call.nowMs)
  of "find.replace-all":
    if f.open: result.message = "replaced " & $f.replaceAll(d, call.nowMs)
  of "find.select-all-matches":
    if f.open: result.message = "selected " & $f.selectAllMatches(d)
  of "find.toggle-preserve-case":
    if f.open: f.togglePreserveCase()
  of "find.open-symbol-at-caret":
    result.reveal = f.openSymbolAtCaret(d, call.base, call.owner, call.top,
                                        call.leftCol)
  of "find.next", "find.previous":
    if f.open:
      result.reveal = f.step(d, operation == "find.next")
    else:
      let walked = walkClosed(d, call.base, operation == "find.next")
      result.reveal = walked.reveal
      result.message = walked.message
  of "find.close", "find.accept":
    if f.open:
      result.reveal = f.accept(d)
      result.browsing = browsingAfterCommit(call.base)
  of "find.cancel":
    result.browsing = fbcEnd
    if f.open:
      let (originTop, originLeft) = f.cancel(d)
      result.restoreOrigin = true
      result.originTop = originTop
      result.originLeft = originLeft
  of "find.toggle-case":
    if f.open: result.reveal = f.toggleCase(d)
  of "find.toggle-whole-word":
    if f.open: result.reveal = f.toggleWholeWord(d)
  of "find.toggle-regex":
    if f.open: result.reveal = f.toggleRegex(d)
  of "find.toggle-in-selection":
    if f.open:
      let scopedBefore = f.hasScope
      result.reveal = f.toggleInSelection(d)
      if not scopedBefore and not f.hasScope:
        result.message = NoSelectionScopeText
  of "find.yank-word":
    if f.open: result.reveal = f.yankWord(d)
  of "find.next-selection-match", "find.previous-selection-match":
    let ran = nextSelectionMatch(d,
                                 operation == "find.previous-selection-match",
                                 call.nowMs)
    result.reveal = ran.reveal
    result.message = ran.message
  else:
    result.handled = false
  result.finish(f, wasOpen)

proc typeFind*(f: var FindVM; d: var EditingDocument; text: string): FindOutcome =
  ## Characters typed into the open widget's field (§3.3).
  let wasOpen = f.open
  result = FindOutcome(handled: f.open)
  if f.open:
    result.reveal = f.typeText(d, text)
  result.finish(f, wasOpen)

proc runFindField*(f: var FindVM; d: var EditingDocument; operation: string;
                   base: BaseKeymap; clipboard = ""; nowMs = 0'i64): FindOutcome =
  ## The field's own editing operations (`input.*`), and its `Enter` /
  ## `Escape` where a base resolves them as the field's. `clipboard` is what
  ## the front-end's clipboard holds, read for `input.paste` only. `nowMs` is
  ## the key's time, read when `Enter` in the replace field edits the
  ## document (as `FindCall.nowMs` is for `find.replace-one`).
  let wasOpen = f.open
  result = FindOutcome(handled: true)
  case operation
  of "input.delete-backward": result.reveal = f.deleteBackward(d)
  of "input.delete-forward": result.reveal = f.deleteForward(d)
  of "input.move-left": f.moveFieldCursor(-1)
  of "input.move-right": f.moveFieldCursor(1)
  of "input.move-start": f.fieldHome()
  of "input.move-end": f.fieldEnd()
  of "input.history-previous": result.reveal = f.historyPrevious(d)
  of "input.history-next": result.reveal = f.historyNext(d)
  of "input.paste":
    # The first line only: the field holds one.
    let pasted = clipboard.splitLines()
    if pasted.len > 0 and pasted[0].len > 0:
      result.reveal = f.typeText(d, pasted[0])
  of "input.commit":
    if f.focus == ffReplace:
      # The replace field's own `Enter` is Replace (`find.replace-one`,
      # §3.8), as the desktop widget's is. CUA's find layer binds that key
      # to Replace itself; Emacs's binds `Enter` for the find field only
      # (isearch's exit, Emacs-Keymap §3.9), so under Emacs the key reaches
      # the field — where an accept closed the session and replaced nothing.
      result.reveal = f.replaceOne(d, nowMs)
    else:
      result.reveal = f.accept(d)
      result.browsing = browsingAfterCommit(base)
  of "input.cancel":
    # Under CUA the field's Escape closes and keeps the match, as VS Code's
    # does; under the other bases it is a cancel, the selection back at the
    # origin.
    if base == bkCua:
      result.reveal = f.accept(d)
    else:
      discard f.cancel(d)
      result.browsing = fbcEnd
  else:
    result.handled = false
  result.finish(f, wasOpen)

proc findScanFrame*(f: var FindVM; d: var EditingDocument): FindScanStep =
  ## One frame of the bounded scan (`continueScan`), for a front-end's frame
  ## tick while the session is open: its `reveal` is applied as a typed
  ## character's is, and `changed` asks for a redraw.
  if not f.open: return FindScanStep()
  f.continueScan(d)

proc syncFindLayer*(router: var KeymapRouter; f: FindVM): FindLayerChange =
  ## The find layer on the router's stack exactly while the session is open,
  ## owned by the editor it searches. Answers what it did.
  var at = -1
  for i, l in router.stack.layers:
    if l.table == FindTable: at = i
  if not f.open and at >= 0:
    discard router.popLayer(router.stack.layers[at].token)
    flcPop
  elif f.open and at < 0:
    discard router.pushLayer(FindTable, f.owner, "FIND")
    flcPush
  else:
    flcNone
