## ui/execution_line_reveal.nim — where a jump to a stop leaves the editor once
## its content stops growing.
##
## ## THE DEFECT (`PLAT35-PD4`)
##
## A jump to a stop near the end of a file (`continued-event-log`: line 113 of
## 117) asks for a scroll position past the last one the editor can reach, so
## the editor clamps it to the bottom: content height minus view height. The
## content then grows after the jump: the horizontal scrollbar appears, and the
## flow's view zone is added. Nothing moved the view again, so it rested at
## whichever bottom the content had at the moment of the jump. Ten captures of
## the same scenario showed three resting positions (first visible line 73,
## 74 or 75), one per content-height stage, on Monaco and on the shared editor
## alike (codetracer-pm Cross-Renderer-Visual-Alignment.md §4.1b).
##
## ## THE RULE
##
## A jump the editor had to clamp to its bottom stays at the bottom while the
## content grows: each time the editor reports a new content size or layout
## (`onDidContentSizeChange`, `onDidLayoutChange`, which Monaco and the shared
## editor both fire after the layout that changed it), the view is moved to
## the new bottom. A jump that was not clamped is applied again instead, which
## leaves a line already in view where it is. Either way it happens only while
## the scroll position is still the one the jump left: a scroll by the user,
## or by anything else, ends it, and so does showing another document
## (`onDidChangeModel`).

import std/jsffi

import ../lib/monaco_lib

proc bottomTop(ed: JsObject): float =
  ## The largest scroll position the editor allows now.
  ed.getScrollHeight().to(float) - ed.getLayoutInfo().height.to(float)

proc keepLineRevealed*(ed: JsObject; line: int; center: bool;
                       scrollType = Immediate) =
  ## Reveal `line` — centred (`revealLineInCenter`, a jump) or only when it is
  ## outside the view (`revealLineInCenterIfOutsideViewport`, a step) — and
  ## keep that result while the content height settles. `ed` is a Monaco
  ## editor or the shared editor's facade.
  if ed.isNil or ed.isUndefined or line <= 0:
    return
  ed.ctRevealing = true
  if center:
    discard ed.revealLineInCenter(line, ord(scrollType))
  else:
    discard ed.revealLineInCenterIfOutsideViewport(line, ord(scrollType))
  ed.ctRevealing = false
  # An editor without the events (a test's stand-in) is revealed once.
  if ed.getScrollTop.isUndefined or ed.onDidContentSizeChange.isUndefined or
     ed.getScrollHeight.isUndefined:
    return
  ed.ctRevealLine = line
  ed.ctRevealCenter = center
  ed.ctRevealTop = ed.getScrollTop()
  ed.ctRevealAtBottom = ed.getScrollTop().to(float) >= bottomTop(ed) - 0.5
  if not ed.ctRevealHooked.isUndefined:
    return
  ed.ctRevealHooked = true
  let settle = proc(ev: JsObject) =
    let l = ed.ctRevealLine.to(int)
    if l <= 0 or ed.getScrollTop().to(float) != ed.ctRevealTop.to(float):
      return
    ed.ctRevealing = true
    if ed.ctRevealAtBottom.to(bool):
      discard ed.setScrollTop(max(0.0, bottomTop(ed)), ord(Immediate))
    elif ed.ctRevealCenter.to(bool):
      discard ed.revealLineInCenter(l, ord(Immediate))
    else:
      discard ed.revealLineInCenterIfOutsideViewport(l, ord(Immediate))
    ed.ctRevealing = false
    ed.ctRevealTop = ed.getScrollTop()
  discard ed.onDidContentSizeChange(settle)
  if not ed.onDidLayoutChange.isUndefined:
    discard ed.onDidLayoutChange(settle)
  # Any other scroll ends the record: the user's, or another reveal's.
  discard ed.onDidScrollChange(proc(ev: JsObject) =
    if ed.ctRevealing.to(bool): return
    if ed.getScrollTop().to(float) != ed.ctRevealTop.to(float):
      ed.ctRevealLine = 0)
  if not ed.onDidChangeModel.isUndefined:
    discard ed.onDidChangeModel(proc(ev: JsObject) =
      ed.ctRevealLine = 0)
