## zgui/app/zgui_sessions.nim — the window's session strip: one tab per open
## recording, the one the window shows in front.
##
## The sessions are the shell's (`HeadlessApp`'s slots, through the host);
## this module draws them and reports a press on a tab. The strip is drawn
## for one session too, so a reader always finds the window's sessions in
## the same place, under the top bar.

import isonim_zgui/renderer

const
  ZguiSessionsCss* = """
.ct-sessions { display: flex; flex-direction: row; flex-shrink: 0;
  height: 26px; align-items: center; gap: 4px; padding: 0 6px;
  background-color: #181818; border-bottom: 1px solid #3c3c3c; }
.ct-session-tab { height: 20px; line-height: 20px; padding: 0 12px;
  border-radius: 3px; background-color: #2b2b2b; color: #9d9d9d;
  white-space: nowrap; }
.ct-session-tab-active { background-color: #3f3f46; color: #ffffff; }
"""
    ## The strip's look: its ground, a tab's and the tab in front's, three
    ## levels a reader tells apart.

  SessionTabAttribute* = "data-ct-session"

type
  SessionTab* = object
    id*: int
    title*: string
    active*: bool

  ZguiSessionStrip* = ref object
    renderer*: ZguiRenderer
    el*: ZguiNode
    tabs*: seq[SessionTab]
    tabEls*: seq[ZguiNode]
    onSelect*: proc(id: int) {.closure.}
      ## A press on a tab: the host shows that session.

proc onTabPress(s: ZguiSessionStrip; id: int): ZguiHandler =
  ## Made outside the loop that installs it, so each tab answers for itself.
  result = proc(ev: ZguiEvent): uint32 =
    if not s.onSelect.isNil: s.onSelect(id)
    1'u32

proc setSessions*(s: ZguiSessionStrip; tabs: openArray[SessionTab]) =
  ## Draw `tabs`, in order; nothing is written when they are unchanged.
  if @tabs == s.tabs: return
  let r = s.renderer
  for el in s.tabEls: el.release()
  s.tabEls = @[]
  for t in tabs:
    let el = r.createElement("span")
    r.setAttribute(el, "class",
      if t.active: "ct-session-tab ct-session-tab-active" else: "ct-session-tab")
    r.setAttribute(el, SessionTabAttribute, $t.id)
    r.setAttribute(el, "data-ct-active", $t.active)
    r.appendChild(el, r.createTextNode(t.title))
    addListener(el, "click", s.onTabPress(t.id))
    r.appendChild(s.el, el)
    s.tabEls.add el
  s.tabs = @tabs

proc renderSessionStrip*(r: ZguiRenderer;
                         tabs: openArray[SessionTab]): ZguiSessionStrip =
  result = ZguiSessionStrip(renderer: r)
  result.el = r.createElement("div")
  r.setAttribute(result.el, "class", "ct-sessions")
  r.setAttribute(result.el, "role", "tablist")
  result.setSessions(tabs)
