## view_vocabulary/editor_find_classes.nim — the in-document find's matches
## as the desktop's editor decorates them.
##
## The desktop's shared editor paints the open find session's matches on the
## drawn lines with Monaco's classes, `findMatch` for every match and
## `currentFindMatch` for the current one (`ui/shared_editor`, the stylesheet
## rules in `editor_frame_view`). A front end that draws the shared editor's
## frame through decorations (zgui's `ZguiEditorFrame`) asks for the same
## classes here, so the two draw the same marks from the same session.
##
## Like the desktop, it reads the session's spans over the drawn lines only
## (`FindVM.spansIn`: the session's set once its bounded scan has finished,
## the lines' own matches while it runs), each cut at its first line's end,
## and nothing while the session is closed.

import ../viewmodel/editing_core
import ../viewmodel/viewmodels/find_vm
import ./editor_dom_frame

const
  FindMatchClass* = "findMatch"
    ## Monaco's class on every match of the find widget's query.
  CurrentFindMatchClass* = "currentFindMatch"
    ## Monaco's class on the current match.
  FindDecorationLayer* = "find"
    ## The decoration layer a front end keeps the requests in.

proc findMatchRequests*(f: var FindVM; d: EditingDocument; ix: LineIndex;
                        firstLine0, lastLine0: int): seq[DecoRequest] =
  ## The decorations of the open session's matches on the 0-based lines
  ## `firstLine0 .. lastLine0`: one inline range per match, the current one
  ## in `CurrentFindMatchClass`.
  result = @[]
  if not f.open or d.state.search.pattern.len == 0: return
  if ix.lineCount == 0 or lastLine0 < firstLine0: return
  let first = clamp(firstLine0, 0, ix.lineCount - 1)
  let last = clamp(lastLine0, 0, ix.lineCount - 1)
  let winB = if last + 1 < ix.lineCount: ix.lineStart(last + 1)
             else: d.state.doc.len
  for m in f.spansIn(d, ix.lineStart(first), winB):
    let l0 = ix.lineOfOffset(m.a)
    if l0 < first: continue
    if l0 > last: break
    let b = min(m.b, ix.lineEnd(l0))
    if b <= m.a: continue
    let current = m.a == f.current.a and m.b == f.current.b
    result.add DecoRequest(fromOffset: m.a, toOffset: b,
      options: DecoOptions(inlineClassName:
        (if current: CurrentFindMatchClass else: FindMatchClass)))
