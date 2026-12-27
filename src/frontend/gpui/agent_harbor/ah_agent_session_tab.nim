## gpui/agent_harbor/ah_agent_session_tab.nim -- CTF-M3 slice 3b, the
## window: what an opened Agent Harbor session's tab shows.
##
## An opened Agent Harbor session is a tab of the one strip with no
## recording behind it (manager decision D88), so its tab takes the whole
## body, as a new tab's Welcome Screen does: the session's title, then one
## line per fact the session list knows about it, label and value, then a
## muted note. The host fills `AgentSessionView`
## (`headless_app/agent_harbor_host.viewOf`); the terminal draws the same
## value (`tui/app/views/agent_session_view`), so the two say the same
## things. Below them, given the session's timeline, the session's activity,
## live (`ah_session_activity`), in the rows the facts leave.
##
## Given `onShowPart`, a switch line under the facts names the tab's two
## parts, Activity and Changes, and the tab shows one of them
## (`agent_harbor_session_parts`): the activity, or the session's
## Changes panel (`ah_changes_panel`) in the same place.
##
## Every element a test or a capture reads carries a `data-ah-*` fact:
## `surface` and `mode` on the root, `session-title`, `session-fact` (the
## label) with `session-value`, `session-note`, and `session-part` (a part's
## name in the switch line) with `active`.

import std/math
import ../../headless_app/agent_session_model
import nim_agents_isonim_viewmodels/agent_harbor/session_timeline_vm
import ./[ah_theme, ah_session_activity]
from nim_agents_isonim_viewmodels/agent_harbor/session_composer_vm import SessionComposerVM
from nim_agents_isonim_viewmodels/agent_harbor/inbox_item_vm import InboxItemVM
from ../../viewmodel/views/agent_harbor_changes_inbox_words import AgentHarborInboxItemContext
from ./ah_session_composer import sessionFootPx, drawHeldCard, drawSessionComposer
from ./ah_changes_inbox_parts import PanelPress, P3Scroll, drawingWith, panelPresses, pressable
from ./ah_changes_panel import drawChangesPanel
from nim_agents_isonim_viewmodels/agent_harbor/changes_vm import ChangesVM
from ../../viewmodel/views/agent_harbor_changes_inbox_words import AgentHarborChangesContext
import ../../headless_app/agent_harbor_session_parts
from ../../viewmodel/keymap/scope_path import SessionActivityScope, ChangesPanelScope

export agent_session_model, ah_theme

const
  LabelColumnPx = 120
    ## The facts' label column, wide enough for the longest label
    ## ("Initiative", "Started in") at the caption size.
  FactGapPx = 6       ## between two facts' lines
  SectionGapPx = 16   ## between the title, the facts and the note
  LineRatio = 1.5
    ## A text line's height for its size, rounded up: an estimate on the
    ## generous side, so the activity is never given rows the facts take.
  MinActivityPx = 60
    ## Below this the activity is not drawn.
  PartSwitchPx* = 24
    ## The switch line's height, over `SectionGapPx`.

proc lineHeightPx(sizePx: int): int = int(ceil(sizePx.float * LineRatio))

proc headerHeightPx*(v: AgentSessionView): int =
  ## The height the title, the facts and the note take, with the gaps and the
  ## padding above them and the gap below: where the activity starts.
  var facts = 0
  for f in v.facts:
    if f.value.len > 0: inc facts
  result = SectionGapPx + lineHeightPx(BodyLargePx) + SectionGapPx
  if facts > 0:
    result += facts * lineHeightPx(BodyPx) + (facts - 1) * FactGapPx +
              SectionGapPx
  if v.note.len > 0:
    result += lineHeightPx(CaptionPx) + SectionGapPx

proc activitySizeOf*(v: AgentSessionView; bodyWidthPx, bodyHeightPx: int;
                     footPx = 0; switchPx = 0): tuple[widthPx, heightPx: int] =
  ## The size the session's activity is drawn at in a body of
  ## `bodyWidthPx` x `bodyHeightPx`: the width inside the padding, the height
  ## the facts leave, less `footPx` drawn under the activity and `switchPx`
  ## over it (each with its gap).
  ## (0, 0) when that is too small to draw it.
  let widthPx = bodyWidthPx - 4 * SectionGapPx
  let heightPx = bodyHeightPx - v.headerHeightPx - SectionGapPx -
                 (if footPx > 0: footPx + SectionGapPx else: 0) -
                 (if switchPx > 0: switchPx + SectionGapPx else: 0)
  if widthPx > 0 and heightPx >= MinActivityPx: (widthPx, heightPx)
  else: (0, 0)

proc footPxOf*(p: AhPalette; bodyWidthPx: int; composer: SessionComposerVM;
               held: InboxItemVM; heldCtx = AgentHarborInboxItemContext()): int =
  ## How tall the tab's foot (the held card over the composer) draws in a
  ## body `bodyWidthPx` wide; the activity is given the rest.
  sessionFootPx(p, composer, held, bodyWidthPx - 4 * SectionGapPx, SectionGapPx, heldCtx)

proc drawPartSwitch(r: GpuiRenderer; root: GpuiElement; p: AhPalette;
                    shown: SessionPart; onShowPart: proc(part: SessionPart)) =
  ## The switch line: the two parts' names, the one shown in the body colour
  ## and underlined, a press on the other showing it. The press is resolved
  ## in the shown part's scope, as its key is.
  let line = r.box(pairs = [("height", $PartSwitchPx & "px"), ("flex-shrink", "0"),
                            ("align-items", "center"), ("gap", $SectionGapPx & "px")])
  r.tag(line, "session-parts", $shown)
  r.appendChild(root, line)
  drawingWith(panelPresses(if shown == spChanges: ChangesPanelScope
                           else: SessionActivityScope)):
    for part in SessionPart:
      let name = r.text($part, BodyPx, if part == shown: p.textBody else: p.textLabel,
                        bold = part == shown, shrink = false)
      r.tag(name, "session-part", $part)
      r.tag(name, "active", $(part == shown))
      if part == shown:
        r.rule(name, p.borderAction)
      else:
        let other = part   # a copy: the loop's `part` is borrowed
        r.pressable(name, showOperation(part), proc() = onShowPart(other))
      r.appendChild(line, name)

proc drawAgentSessionTab*(r: GpuiRenderer; host: GpuiElement;
                          v: AgentSessionView; p: AhPalette;
                          timeline: SessionTimelineVM = nil;
                          bodyWidthPx = 0; bodyHeightPx = 0;
                          press: ActivityPress = nil;
                          composer: SessionComposerVM = nil;
                          held: InboxItemVM = nil;
                          heldCtx = AgentHarborInboxItemContext();
                          footPress: PanelPress = nil;
                          composerCaret = -1; answerCaret = -1;
                          onComposerFieldPress: proc() = nil;
                          onAnswerPress: proc() = nil;
                          onShowPart: proc(part: SessionPart) = nil;
                          changes: ChangesVM = nil;
                          changesCtx = AgentHarborChangesContext();
                          changesScroll: P3Scroll = nil;
                          changesPress: PanelPress = nil) =
  ## Draws `v` into `host`, replacing whatever `host` held, and below it
  ## `timeline` (the session's activity) in the body's `bodyWidthPx` x
  ## `bodyHeightPx` the facts leave, a press on its elements reported to
  ## `press` (which routes it). At the foot, the card of `held` (the inbox
  ## item that holds the session) over `composer` (the session's composer,
  ## `ah_session_composer`, CTF-M13), their presses through `footPress` (each
  ## part's base route when nil). The field with the keys draws its caret
  ## (`composerCaret`, `answerCaret`; -1 for a field without them), and a
  ## press on a field runs its `on…Press`. Given `onShowPart`, the switch line
  ## is drawn and a press on a part's name runs it; given `changes`, the
  ## session's Changes panel is drawn in place of the activity, its presses
  ## through `changesPress` and its scroll kept in `changesScroll`. Draws nothing when `v` is not
  ## shown.
  r.clearChildren(host)
  if not v.shown: return
  let root = r.box(column = true, [
    ("flex-grow", "1"), ("width", "100%"), ("height", "100%"),
    ("background-color", p.panel),
    # One side at a time: isonim-gpui's shadow tree takes no two-value
    # `padding` shorthand (measured 2026-11-27: the title drew at the
    # body's edge).
    ("padding-top", $SectionGapPx & "px"),
    ("padding-bottom", $SectionGapPx & "px"),
    ("padding-left", $(2 * SectionGapPx) & "px"),
    ("padding-right", $(2 * SectionGapPx) & "px"),
    ("gap", $SectionGapPx & "px"), ("overflow", "hidden")])
  r.tag(root, "surface", "agent-harbor-session-tab")
  r.tag(root, "mode", if p.mode == dmLight: "light" else: "dark")
  r.appendChild(host, root)

  let title = r.text(v.title, BodyLargePx, p.textBody, bold = true)
  r.tag(title, "session-title", "true")
  r.appendChild(root, title)

  let facts = r.box(column = true, [("gap", $FactGapPx & "px")])
  r.appendChild(root, facts)
  for f in v.facts:
    if f.value.len == 0: continue
    let line = r.box(pairs = [("align-items", "baseline"), ("min-width", "0")])
    r.tag(line, "session-fact", f.label)
    r.tag(line, "session-value", f.value)
    r.appendChild(line, r.text(f.label, CaptionPx, p.textLabel, shrink = false,
      pairs = [("width", $LabelColumnPx & "px")]))
    r.appendChild(line, r.text(f.value, BodyPx, p.textBody))
    r.appendChild(facts, line)

  if v.note.len > 0:
    let note = r.text(v.note, CaptionPx, p.textCaption)
    r.setStyle(note, "font-style", "italic")
    r.tag(note, "session-note", "true")
    r.appendChild(root, note)

  # The foot: the held card over the composer, as tall as they draw.
  let footWidthPx = bodyWidthPx - 4 * SectionGapPx
  let footPx = footPxOf(p, bodyWidthPx, composer, held, heldCtx)

  let switchPx = if onShowPart.isNil: 0 else: PartSwitchPx
  if switchPx > 0:
    r.drawPartSwitch(root, p, if changes.isNil: spActivity else: spChanges, onShowPart)

  let (widthPx, heightPx) = v.activitySizeOf(bodyWidthPx, bodyHeightPx, footPx, switchPx)
  if not changes.isNil:
    if widthPx > 0:
      let panel = r.box(column = true, [("height", $heightPx & "px"), ("min-height", "0"),
                                        ("overflow", "hidden")])
      r.tag(panel, "session-changes", "true")
      r.appendChild(root, panel)
      let host = r.box(column = true)
      r.appendChild(panel, host)
      r.drawChangesPanel(host, changes, p, widthPx, changesCtx, heightPx, changesScroll,
                         changesPress)
  elif not timeline.isNil:
    if widthPx > 0:
      let activity = r.box(column = true, [("flex-grow", "1"), ("min-height", "0"),
                                           ("overflow", "hidden")])
      r.tag(activity, "session-activity", "true")
      r.appendChild(root, activity)
      r.drawSessionActivity(activity, timeline, p, widthPx, heightPx, press)

  if footPx > 0:
    let foot = r.box(column = true, [("gap", $SectionGapPx & "px"),
                                     ("flex-shrink", "0"), ("min-width", "0")])
    r.tag(foot, "session-foot", "true")
    r.appendChild(root, foot)
    r.drawHeldCard(foot, held, p, footWidthPx, heldCtx, footPress,
                   answerCaret, onAnswerPress)
    r.drawSessionComposer(foot, composer, p, footWidthPx, footPress,
                          composerCaret, onComposerFieldPress)
