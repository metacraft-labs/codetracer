## indent_detect.nim — what indentation a document already uses: tabs or
## spaces, and how many spaces make one level.
##
## The editing core's half of `editor.detectIndentation`
## (codetracer-pm `GUI/Editor-Configuration-Options.md` #9): a pure function
## of the text, so every consumer — the desktop's shared editor, the
## terminal, the GPUI window — decides it the same way. The policy (whether
## to detect at all, and what to fall back to) is the ViewModel's
## (`viewmodels/editor_settings`).
##
## THE RULE, after Monaco's `guessIndentation` (`indentationGuesser.ts`),
## simplified and stated here so a test can pin it:
##
## * Only a line's LEADING whitespace is read; blank lines are skipped, and
##   at most `MaxLinesScanned` lines are.
## * A line indented with a tab votes for tabs, one indented with spaces for
##   spaces. The majority decides `insertSpaces`; a tie, or no indented line
##   at all, keeps the default.
## * When spaces win, the indent SIZE is the change in leading spaces
##   between consecutive non-blank, space-indented lines that occurs most
##   often among 2..8. A tie goes to the default size, then to the smaller
##   size. No change at all keeps the default.
## * When tabs win, the size is the default (a tab is one level whatever its
##   width).
##
## Monaco then uses the size as the TAB SIZE too, so a two-space file draws
## its tabs two columns wide; `editor_settings` does the same, so the
## desktop's Monaco editor and the shared editors agree.
##
## Pure. C and JavaScript backends.

const
  MaxLinesScanned* = 10_000
    ## Monaco's own bound.
  MinIndentSize = 2
  MaxIndentSize = 8

type
  DetectedIndentation* = object
    insertSpaces*: bool
    size*: int
      ## Spaces per level when `insertSpaces`; the tab size otherwise.
    detected*: bool
      ## Whether the text decided anything (false: the defaults stand).

func leadingOf(line: string): tuple[tabs, spaces: int; blank: bool] =
  var i = 0
  while i < line.len and line[i] in {' ', '\t'}:
    if line[i] == '\t': inc result.tabs else: inc result.spaces
    inc i
  result.blank = i == line.len or (i == line.len - 1 and line[i] == '\r')

func detectIndentation*(lines: openArray[string]; defaultSize: int;
                        defaultInsertSpaces: bool): DetectedIndentation =
  result = DetectedIndentation(insertSpaces: defaultInsertSpaces,
                               size: defaultSize, detected: false)
  var tabLines, spaceLines = 0
  var votes: array[MinIndentSize .. MaxIndentSize, int]
  var prev = -1
  for idx, line in lines:
    if idx >= MaxLinesScanned: break
    let l = leadingOf(line)
    if l.blank: continue
    if l.tabs > 0 and l.spaces == 0: inc tabLines
    elif l.spaces > 0 and l.tabs == 0: inc spaceLines
    if l.tabs == 0:
      if prev >= 0:
        let d = abs(l.spaces - prev)
        if d >= MinIndentSize and d <= MaxIndentSize: inc votes[d]
      prev = l.spaces
    else:
      prev = -1
  if tabLines == spaceLines:
    return
  result.detected = true
  result.insertSpaces = spaceLines > tabLines
  if not result.insertSpaces:
    return
  var best = 0
  var bestSize = defaultSize
  for size in MinIndentSize .. MaxIndentSize:
    let v = votes[size]
    if v > best or (v == best and v > 0 and size == defaultSize):
      best = v
      bestSize = size
  if best > 0 and votes[defaultSize.clamp(MinIndentSize, MaxIndentSize)] == best and
     defaultSize in MinIndentSize .. MaxIndentSize:
    bestSize = defaultSize
  result.size = bestSize
