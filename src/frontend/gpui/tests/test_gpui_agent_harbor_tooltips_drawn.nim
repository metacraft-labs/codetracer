## test_gpui_agent_harbor_tooltips_drawn.nim — THE TOOLTIP AN AGENT HARBOR
## VIEW GIVES AN ELEMENT IS SHOWN WHEN THE POINTER IS ON IT.
##
## Every GPUI Agent Harbor view records the tooltip of the elements it draws
## as a `data-ah-tooltip` fact (`ah_theme.tag`): the Code tab's `C`, `U`,
## `C+U`, `key` and `binary` marks and a file row's title
## (`ah_changes_panel.nim`), an initiative tab, a recording button, a gaze
## mark, a playback control. The web draws the same words as the element's
## `title`, which a browser shows when the pointer rests on the element. A
## fact alone reaches only a test; this suite asks for what the reader sees:
## the window's hover label (`gpui/hover_label.nim`, the element the
## desktop's other controls show their tooltips with) carrying those words.
##
## What is asserted, for one story of every surface that tags a tooltip (the
## one tagging the most distinct tooltips), and for every mark of the Code
## tab, in Dark and in Light:
##
## * **A move onto a tagged element shows its tooltip after the hover
##   delay**: no label 1 ms before `HoverDelayMs` (the desktop's tooltip rest,
##   500 ms), then exactly one hover label (`HoverLabelAttribute`) in the
##   window, carrying the element's own tooltip word for word.
## * **The innermost tooltip wins**, as the web's `title` does (HTML: "the
##   title attribute of the nearest ancestor ... with a set title attribute
##   is relevant", https://html.spec.whatwg.org/multipage/dom.html#the-title-attribute):
##   a mark inside a file row shows the mark's words, not the row's.
## * **The label is inside the window and can be read**: absolutely placed
##   within the viewport, its words at least 4.5:1 against its ground (WCAG
##   2.2 SC 1.4.3, https://www.w3.org/TR/WCAG22/#contrast-minimum) in both
##   colour modes.
## * **A move onto an element with no tooltip hides it.**
## * **A tooltip of several lines keeps them**: the label draws the
##   tooltip's own lines, each wrapped at a desktop tooltip's width
##   (`hoverLabelLinesKeepingBreaks`), one row each.
##
## HOW THE POINTER IS MOVED. As the window delivers a move: the story is
## mounted through the story host's own proc (`mountAgentHarborStoryWindow`,
## which `ah_story_window.buildStory` calls), and the move (`mousemove`, a `gekPointerMove` at a window
## point) is dispatched at the hovered element and then at each of its
## ancestors, innermost first. That is the order GPUI calls the move
## listeners of every hitbox under the pointer (its bubble phase, the shim's
## `wire_pointer_listeners` over `on_mouse_move`); the shim's test dispatch
## reaches only the node it is given, so the walk up is this suite's. No
## layout runs here, so the point is the same for every element; a drawing
## that places the label by the element's laid-out box has no box to read in
## this suite and must still place it inside the window (below the pointer).
##
## THE CLOCK. The hover label's clock is injected (`nowMs`): the suite sets
## the time and calls the label's `tick`, as the story host's window tick
## does, instead of sleeping.
##
## No mocks: the stories' own viewmodels drawn by the real views into the
## real isonim-gpui shim's element tree, read back as its render plan.
##
## Run (the `gpui-shell` lane's flags):
##   nim c -r <gpui-shell flags> src/frontend/gpui/tests/test_gpui_agent_harbor_tooltips_drawn.nim

import std/[json, sets, strutils, tables, unittest]

import isonim/core/clock
import isonim_gpui/renderer
from isonim_gpui/bindings import gpui_reset_tree

import ../../stories/codetracer_stories
import ../../../../tools/stories/emit_storybook_stories
import ../agent_harbor/ah_stories
import ../hover_label
from ../chrome import contrastRatio
from ../../viewmodel/viewmodels/table_overflow import HoverDelayMs

const
  SectionTitle = "CodeTracer/Agent Harbor"
  ViewW = 1440
  ViewH = 900
  Pointer = (x: 200, y: 120)
    ## Where every move is reported, in window pixels (no layout runs here).
  PerStory = 8
    ## The distinct tooltips tried per story, in document order: enough to
    ## reach a story's nested tooltips, few enough to keep the suite quick.
  MinContrast = 4.5
  TooltipAttr = "data-ah-tooltip"

let r = GpuiRenderer()
var now: int64 = 1_000_000
  ## The hover label's clock, in milliseconds (`Mounted.hover.nowMs`).

proc section(): CodeTracerStorySection =
  for s in codeTracerStorySections():
    if s.title == SectionTitle: return s
  raise newException(ValueError, "no StoryBook section " & SectionTitle)

# ---------------------------------------------------------------------------
# Mounting as the story host does
# ---------------------------------------------------------------------------

type Mounted = object
  window: GpuiElement   ## the window's root, as the story host builds it
  mount: AhStoryMount
  hover: AhHoverLabel
  mode: DesignMode

proc mountStory(story: CodeTracerStory; mode: DesignMode): Mounted =
  ## `ah_story_window.buildStory` without the window: the story host's own
  ## proc over a fresh root, a panel framed, the hover label on this suite's
  ## clock. A playback story runs on a test clock, so nothing moves while the
  ## suite looks at a label.
  gpui_reset_tree()
  let root = r.createElement("div")
  let frameTitle = if story.kind == "panel": frameTitleOf(story) else: ""
  let clock: ClockBase =
    if isPlaybackStory(story.surface, story.fixture): ClockBase(newTestClock()) else: nil
  let shown = r.mountAgentHarborStoryWindow(root, story.surface, story.fixture,
                                            ViewW, ViewH, mode, frameTitle,
                                            clock = clock,
                                            nowMs = proc(): int64 = now)
  Mounted(window: root, mount: shown.mount, hover: shown.hover, mode: mode)

proc dispose(m: Mounted) =
  if m.mount.dispose != nil: m.mount.dispose()

# ---------------------------------------------------------------------------
# Reading the tree
# ---------------------------------------------------------------------------

proc tagged(node: GpuiElement; into: var seq[GpuiElement]) =
  ## Every element carrying a non-empty tooltip, in document order.
  if node.isNil: return
  if getAttribute(node, TooltipAttr).len > 0: into.add node
  for i in 0 ..< childCount(node): tagged(nthChild(node, i), into)

proc tagged(node: GpuiElement): seq[GpuiElement] = tagged(node, result)

proc distinctTooltips(node: GpuiElement; limit: int): seq[GpuiElement] =
  ## The first element of each distinct tooltip, at most `limit` of them.
  var seen: HashSet[string]
  for el in node.tagged:
    let t = getAttribute(el, TooltipAttr)
    if t notin seen:
      seen.incl t
      result.add el
      if result.len >= limit: break

type Label = object
  text: string
  styles: JsonNode
  ink: string   ## the words' colour: the label's own, or what it inherits
  lines: seq[string]   ## a wrapped label's rows (`HoverLabelLineAttribute`)

proc labels(n: JsonNode; inherited: string; into: var seq[Label]) =
  ## Every hover label in the render plan `n`, with the ink its words are
  ## drawn in: the first `text_color` inside the label, else the nearest
  ## one above it.
  let here = n{"styles"}{"text_color"}.getStr
  let ink = if here.len > 0: here else: inherited
  let text = n{"attributes"}{HoverLabelAttribute}.getStr
  if text.len > 0:
    var own = ""
    proc firstInk(c: JsonNode) =
      if own.len > 0: return
      let t = c{"styles"}{"text_color"}.getStr
      if t.len > 0:
        own = t
        return
      for k in c{"children"}.getElems: firstInk(k)
    for k in n{"children"}.getElems: firstInk(k)
    var rows: seq[string]
    for k in n{"children"}.getElems:
      let line = k{"attributes"}{HoverLabelLineAttribute}.getStr
      if line.len > 0: rows.add line
    into.add Label(text: text, styles: n{"styles"},
                   ink: if own.len > 0: own else: ink, lines: rows)
  for c in n{"children"}.getElems: labels(c, ink, into)

proc labels(m: Mounted): seq[Label] =
  labels(parseJson(renderPlanJson(r, m.window)), "", result)

proc px(styles: JsonNode; name: string): int =
  ## A `<n>px` style as an integer; -1 when absent or not in pixels.
  let v = styles{name}.getStr
  if not v.endsWith("px"): return -1
  try: int(parseFloat(v[0 ..< ^2])) except ValueError: -1

# ---------------------------------------------------------------------------
# Moving the pointer as the window does
# ---------------------------------------------------------------------------

proc moveOnto(el: GpuiElement) =
  ## A pointer move over `el`: dispatched at `el`, then at each ancestor,
  ## innermost first (GPUI's bubble phase over every hitbox under the
  ## pointer).
  let ev = GpuiEvent(kind: gekPointerMove, key: $Pointer.x & "," & $Pointer.y)
  var n = el
  while not n.isNil:
    discard fireEvent(n, "mousemove", ev)
    n = r.parentNode(n)

proc rest(m: Mounted; ms: int64) =
  ## The pointer rests `ms` more: the clock moves, the window ticks.
  now += ms
  discard m.hover.tick()

proc hoverProblems(m: Mounted; el: GpuiElement; where: string): seq[string] =
  ## What is wrong with the label a move onto `el` shows ([] for nothing).
  let want = getAttribute(el, TooltipAttr)
  moveOnto(el)
  m.rest(HoverDelayMs - 1)
  if m.labels.len > 0:
    result.add where & ": a label is drawn " & $(HoverDelayMs - 1) &
               " ms after the pointer reached \"" & want & "\", before the hover delay"
  m.rest(1)
  var shown = false
  let ls = m.labels
  for l in ls:
    if l.text == want: shown = true
  if not shown:
    var drawn: seq[string]
    for l in ls: drawn.add l.text
    return result & @[where & ": the pointer on an element whose tooltip is \"" & want &
             "\" draws no hover label saying it (labels drawn: " & $drawn & ")"]
  if ls.len != 1:
    result.add where & ": " & $ls.len & " hover labels drawn, not one"
  for l in ls:
    if l.text != want: continue
    let x = l.styles.px("left")
    let y = l.styles.px("top")
    let w = l.styles.px("w")
    let h = l.styles.px("h")
    if l.styles{"position"}.getStr != "absolute":
      result.add where & ": the label is not placed over the window"
    if x < 0 or y < 0 or w <= 0 or h <= 0 or x + w > ViewW or y + h > ViewH:
      result.add where & ": the label at (" & $x & "," & $y & ") " & $w & "x" & $h &
                 " is not inside the " & $ViewW & "x" & $ViewH & " window"
    let rows = hoverLabelLinesKeepingBreaks(want, HoverLabelWrapChars)
    if rows.len > 1 and l.lines != rows:
      result.add where & ": the label's rows are " & $l.lines & ", not the tooltip's own lines " &
                 $rows
    let ground = l.styles{"bg"}.getStr
    if ground.len == 0 or l.ink.len == 0:
      result.add where & ": the label has no ground or no ink (" & ground & ", " &
                 l.ink & ")"
    else:
      let c = contrastRatio(l.ink, ground)
      if c < MinContrast:
        result.add where & ": the label's words, " & l.ink & " on " & ground &
                   ", are " & formatFloat(c, ffDecimal, 2) & ":1, below " &
                   $MinContrast & ":1"

proc hideProblems(m: Mounted; where: string): seq[string] =
  ## A move onto the window's own ground, outside every view (its root, which
  ## carries no tooltip; a bare view story's root can be a tooltip itself,
  ## such as the gaze mark), must leave no label drawn.
  if getAttribute(m.window, TooltipAttr).len > 0:
    return @[where & ": the window's root carries a tooltip"]
  moveOnto(m.window)
  if m.labels.len != 0:
    result.add where & ": the pointer moved off every tooltip, and " &
               $m.labels.len & " hover label(s) are still drawn"

# ---------------------------------------------------------------------------
# The stories
# ---------------------------------------------------------------------------

proc storiesWithTooltips(): seq[CodeTracerStory] =
  ## Of each surface, the story tagging the most distinct tooltips (the
  ## first such, in the section's order).
  let s = section()
  var best = initOrderedTable[string, (int, CodeTracerStory)]()
  for story in s.stories:
    if not hasGpuiRendering(story.surface): continue
    let m = mountStory(story, dmDark)
    var texts: HashSet[string]
    for el in m.mount.root.tagged: texts.incl getAttribute(el, TooltipAttr)
    m.dispose()
    if texts.len == 0: continue
    if story.surface notin best or texts.len > best[story.surface][0]:
      best[story.surface] = (texts.len, story)
  for _, entry in best: result.add entry[1]

proc findStory(surface, fixture: string): CodeTracerStory =
  for story in section().stories:
    if story.surface == surface and story.fixture == fixture: return story
  raise newException(ValueError, "no story " & surface & " / " & fixture)

suite "GPUI Agent Harbor: a tagged tooltip is drawn on hover":
  test "the Code tab's marks show their tooltips":
    # The marks are short words (`C`, `U`, `C+U`, `key`, `binary`) whose
    # meaning only the tooltip and the legend give.
    let story = findStory("agent-harbor-changes", "code")
    for mode in [dmDark, dmLight]:
      let m = mountStory(story, mode)
      var marks: seq[GpuiElement]
      for el in m.mount.root.tagged:
        if getAttribute(el, "data-ah-mark-word").len > 0: marks.add el
      check marks.len > 0
      var words: HashSet[string]
      var problems: seq[string]
      for el in marks:
        let word = getAttribute(el, "data-ah-mark-word")
        if word in words: continue
        words.incl word
        problems.add m.hoverProblems(el, storybookId(section(), story) & " " &
                                     $mode & " mark " & word)
        if problems.len > 0: break
      if problems.len == 0:
        problems.add m.hideProblems(storybookId(section(), story) & " " & $mode)
      m.dispose()
      checkpoint problems.join("\n")
      check problems.len == 0

  test "a tooltip of several lines is drawn on several lines":
    # A session tab's tooltip: its title, its state, where it was started
    # from, its initiative and its last message, one a line.
    let story = findStory("agent-harbor-session-tabs", "multi-line")
    for mode in [dmDark, dmLight]:
      let m = mountStory(story, mode)
      var target: GpuiElement
      for el in m.mount.root.tagged:
        if '\n' in getAttribute(el, TooltipAttr):
          target = el
          break
      check not target.isNil
      if not target.isNil:
        let want = getAttribute(target, TooltipAttr)
        let problems = m.hoverProblems(target, storybookId(section(), story) & " " & $mode)
        checkpoint problems.join("\n")
        check problems.len == 0
        let ls = m.labels
        check ls.len == 1
        if ls.len == 1:
          # At least one row per line of the tooltip, none spanning two.
          check ls[0].lines.len >= want.splitLines.len
          for row in ls[0].lines: check '\n' notin row
      m.dispose()

  test "every surface's tooltips are shown, the innermost one winning":
    let stories = storiesWithTooltips()
    # The views named in the header, at least, must be among them.
    var surfaces: HashSet[string]
    for s in stories: surfaces.incl s.surface
    for want in ["agent-harbor-changes", "agent-harbor-initiative-tabs",
                 "agent-harbor-initiatives", "agent-harbor-status-gaze"]:
      check want in surfaces
    var problems: seq[string]
    for story in stories:
      for mode in [dmDark, dmLight]:
        let m = mountStory(story, mode)
        let where = storybookId(section(), story) & " " & $mode
        let before = problems.len
        for el in m.mount.root.distinctTooltips(PerStory):
          problems.add m.hoverProblems(el, where)
          if problems.len > before: break
        if problems.len == before:
          problems.add m.hideProblems(where)
        m.dispose()
    checkpoint problems.join("\n")
    check problems.len == 0
