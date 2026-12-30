## The moments the full-window layout stories show
## (`codetracer_stories.agenticWindows`, the `agentic-window` surface), and
## where each window draws its sessions: the story's fixture names its
## moment, and the moment says whether the sessions are a bar or a pane,
## and how the bar handles the tabs that do not fit.
##
## A moment whose sessions are a bar is drawn twice: with the bar in the
## status line, the `sessionsBar:` setting's default, and with it in the top
## bar (the moment's fixture with `LayoutTopBarSuffix`). A moment whose
## sessions are a pane (`panel`) has one story: in neither bar is there a
## tab to move.
##
## Plain data with no dependency beyond the setting's type, so the story
## declarations (`codetracer_stories.nim`, compiled natively for the
## StoryBook generator) and the story host read one list. The project the
## moments tell is `layout_story_data.nim`'s, which re-exports this module.

import std/strutils
import ../../common/view_vocabulary/sessions_bar_setting

export sessions_bar_setting

const
  LayoutScenarios* = [
    "debug-failing-test", "review-agent-change", "needs-input",
    "harbor-arrangement", "remote-test-runs", "initiatives-popup",
    "control-center", "agent-delivers-review", "session-sidebar",
    "top-bar-one-row", "top-bar-rows", "omnibox-routing", "inbox-next",
    "remote-test-triage"]
    ## Every moment a layout story names (its fixture).

  LayoutPanelMoments* = ["harbor-arrangement", "control-center", "session-sidebar"]
    ## The moments whose sessions are a pane of the window, not a bar: the
    ## Initiatives panel docked on the left, the control center's window,
    ## the sessions as a sidebar list. Neither the top bar nor the status
    ## line draws an Agent Harbor tab in them (`panel`), so they have no
    ## top-bar variant: it would show the same window.

  LayoutPopupMoments* = ["review-agent-change", "agent-delivers-review",
                         "top-bar-one-row", "omnibox-routing"]
    ## The moments whose session tabs keep one line and list the tabs that
    ## do not fit behind the bar's `+N` chip (`popup`): L2, L8, L10 and
    ## L12, whose sessions are tabs on one row. Every other moment with a
    ## bar wraps them onto extra rows, the default (`rows`).

  LayoutTopBarSuffix* = "+top"
    ## The suffix of a top-bar variant's fixture: `debug-failing-test+top`
    ## is the moment `debug-failing-test` with its sessions bar in the top
    ## bar.

func layoutHasTopBar*(moment: string): bool =
  ## Whether `moment` has a top-bar variant: it is a layout moment whose
  ## sessions are a bar, not a pane.
  moment in LayoutScenarios and moment notin LayoutPanelMoments

func layoutFixtureOf*(moment: string; top: bool): string =
  ## The fixture of `moment`'s story with its sessions bar at the default
  ## placement, or in the top bar.
  if top: moment & LayoutTopBarSuffix else: moment

func layoutMomentOf*(fixture: string): tuple[moment: string; top: bool] =
  ## The moment a layout story's fixture names, and whether its sessions bar
  ## is in the top bar. An unknown moment, or a top-bar variant of a moment
  ## without a bar, raises rather than showing some other window under the
  ## story's name.
  result = (moment: fixture, top: false)
  if fixture.endsWith(LayoutTopBarSuffix):
    result = (moment: fixture[0 ..< fixture.len - LayoutTopBarSuffix.len], top: true)
  if result.moment notin LayoutScenarios:
    raise newException(ValueError, "no layout story moment named " & result.moment)
  if result.top and not layoutHasTopBar(result.moment):
    raise newException(ValueError, "the layout moment " & result.moment &
                       " has no sessions bar to put in the top bar")

func layoutSessionsBarOf*(fixture: string): SessionsBarSetting =
  ## Where the window of `fixture` draws its sessions, as the
  ## `sessionsBar:` and `sessionsBarOverflow:` settings would say it: a pane
  ## (`panel`) for the moments that show the sessions as one; otherwise the
  ## status line (the default) or, in a top-bar variant, the top bar, with
  ## the tabs that do not fit on extra rows (the default) or, for the
  ## popup moments, behind the `+N` chip.
  let (moment, top) = layoutMomentOf(fixture)
  result = DefaultSessionsBarSetting
  if moment in LayoutPanelMoments:
    result.placement = sbpPanel
    return
  if top: result.placement = sbpTop
  if moment in LayoutPopupMoments: result.overflow = sboPopup
