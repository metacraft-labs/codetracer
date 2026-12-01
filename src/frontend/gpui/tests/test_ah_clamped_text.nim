## Prose clamped to a number of lines, as the web clamps it with
## `-webkit-line-clamp` (https://developer.mozilla.org/en-US/docs/Web/CSS/line-clamp):
## `ah_theme.clampedLines` and the views that draw with `clampedText`.
##
## The web keeps an initiative's executive summary to four lines, in the
## Initiative Progress panel (`.ah-progress-summary`) and in the initiative
## bar's progress popup (`.ah-popup-summary`), with "…" at the end of the
## fourth. GPUI drew both unclamped: at the sidebar's width (360px) the
## panel's summary took six 24px lines, which put every milestone row 48px
## lower than the web's, and the popup's took seven 16px lines, which made
## the popup 48px taller. So:
##
## * `clampedLines` keeps at most the lines it is asked for, the first of
##   them as the unclamped wrap breaks them, the last carrying every word
##   past it (so the one-line text drawing it is cut with "…" rather than
##   losing them silently); text that fits is left alone;
## * the progress panel and the popup draw their summaries on exactly four
##   lines at the sidebar size, and the drawn lines read back, joined, as
##   the whole summary.
##
## No mocks: the helper is called as the views call it, and the views are
## the stories' own viewmodels drawn through the real isonim-gpui shim.

import std/[strutils, unittest]

import isonim_gpui/renderer
from isonim_gpui/bindings import gpui_reset_tree

import ../agent_harbor/ah_theme
import ../agent_harbor/ah_stories
from ../agent_harbor/ah_initiative_panels import ProgressSummaryLines

const
  Summary = "Telemetry uploads that fail are retried with exponential backoff " &
            "and jitter instead of being dropped on the first collector error, " &
            "and the queue survives a restart. The specification is agreed; the " &
            "persisted queue's data model is being written, and the retry budget " &
            "waits on it."
  SidebarSummaryPx = 360 - 2 * 4 - 2 * InsetPx
    ## The progress panel's summary at the sidebar size, 336px: the window's
    ## 360px less the panel frame's 4px a side (the panel is 352px wide, as
    ## the web record has it) and the summary block's own 8px inset a side.

let r = GpuiRenderer()

proc collect(node: GpuiElement; name: string; into: var seq[GpuiElement]) =
  if node.isNil: return
  if getAttribute(node, name).len > 0: into.add node
  for i in 0 ..< childCount(node): collect(nthChild(node, i), name, into)

proc tagged(root: GpuiElement; fact: string): seq[GpuiElement] =
  collect(root, "data-ah-" & fact, result)

proc drawnLines(e: GpuiElement): seq[string] =
  ## The texts of `e`'s lines: one child per line.
  for i in 0 ..< childCount(e): result.add textContent(nthChild(e, i))

suite "clampedLines: a text kept to a number of lines":
  test "a text longer than the clamp keeps its first lines and carries the rest on the last":
    let whole = clampedLines(Summary, BodyPx, SidebarSummaryPx, 0)
    # The precondition the clamp is about: unclamped, the summary wraps to
    # more than four lines at the sidebar's width.
    check whole.len > ProgressSummaryLines
    let clamped = clampedLines(Summary, BodyPx, SidebarSummaryPx, ProgressSummaryLines)
    check clamped.len == ProgressSummaryLines
    for i in 0 ..< ProgressSummaryLines - 1:
      check clamped[i] == whole[i]
    check clamped[^1] == whole[ProgressSummaryLines - 1 .. ^1].join(" ")
    check clamped.join(" ").splitWhitespace == Summary.splitWhitespace

  test "a text that fits is left alone, and no clamp clamps nothing":
    let whole = clampedLines(Summary, BodyPx, SidebarSummaryPx, 0)
    check clampedLines(Summary, BodyPx, SidebarSummaryPx, whole.len) == whole
    check clampedLines(Summary, BodyPx, SidebarSummaryPx, whole.len + 3) == whole
    check clampedLines("Two words", BodyPx, SidebarSummaryPx, 4) == @["Two words"]
    check clampedLines("", BodyPx, SidebarSummaryPx, 4) == @[""]

  test "a clamp of one line carries the whole text on it":
    check clampedLines(Summary, CaptionPx, 120, 1) ==
      @[clampedLines(Summary, CaptionPx, 120, 0).join(" ")]

suite "the executive summary is kept to four lines, as the web keeps it":
  test "the Initiative Progress panel at the sidebar size":
    for fixture in ["current", "blocked", "progress-event", "long-names"]:
      gpui_reset_tree()
      let m = r.mountAgentHarborStoryGpui("agent-harbor-initiative-progress", fixture,
                                          360, 900, frameTitle = "Initiative Progress")
      let summaries = m.root.tagged("executive-summary")
      check summaries.len == 1
      if summaries.len == 1:
        let e = summaries[0]
        let lines = e.drawnLines
        checkpoint fixture & ": " & $lines
        check lines.len in 1 .. ProgressSummaryLines
        let summary = getAttribute(e, "data-ah-executive-summary")
        check lines.join("") == summary
        # A summary that wraps past four lines is drawn on exactly four.
        if clampedLines(summary, BodyPx, SidebarSummaryPx, 0).len > ProgressSummaryLines:
          check lines.len == ProgressSummaryLines
      m.dispose()

  test "the initiative bar's progress popup at the sidebar size":
    for fixture in ["popup", "popup-over-panel"]:
      gpui_reset_tree()
      let m = r.mountAgentHarborStoryGpui("agent-harbor-initiative-tabs", fixture, 360, 900)
      let summaries = m.root.tagged("executive-summary")
      check summaries.len == 1
      if summaries.len == 1:
        let e = summaries[0]
        let lines = e.drawnLines
        checkpoint fixture & ": " & $lines
        let summary = getAttribute(e, "data-ah-executive-summary")
        # The fixture's summary wraps past four lines in the popup's 262px
        # (288px, less its 12px padding and 1px border a side).
        check clampedLines(summary, CaptionPx, 262, 0).len > ProgressSummaryLines
        check lines.len == ProgressSummaryLines
        check lines.join("") == summary
      m.dispose()
