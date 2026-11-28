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
## things. The session's activity is not drawn here yet.
##
## Every element a test or a capture reads carries a `data-ah-*` fact:
## `surface` and `mode` on the root, `session-title`, `session-fact` (the
## label) with `session-value`, and `session-note`.

import ../../headless_app/agent_session_model
import ./ah_theme

export agent_session_model, ah_theme

const
  LabelColumnPx = 120
    ## The facts' label column, wide enough for the longest label
    ## ("Initiative", "Started in") at the caption size.
  FactGapPx = 6       ## between two facts' lines
  SectionGapPx = 16   ## between the title, the facts and the note

proc drawAgentSessionTab*(r: GpuiRenderer; host: GpuiElement;
                          v: AgentSessionView; p: AhPalette) =
  ## Draws `v` into `host`, replacing whatever `host` held. Draws nothing
  ## when `v` is not shown.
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
