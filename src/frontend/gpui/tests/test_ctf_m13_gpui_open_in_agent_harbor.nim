## test_ctf_m13_gpui_open_in_agent_harbor.nim -- the GPUI window's `Open in
## Agent Harbor` on an agent's approval request (the inbox's item page,
## `gpui/agent_harbor/ah_inbox_panel.nim`), drawn into a real isonim-gpui
## shadow tree (the shim loaded in process; no window) and read back through
## its `data-ah-*` facts.
##
## What is pinned: the window gives its cards the action of the native
## platform for a window (`windowOpenInAgentHarbor`, over `desktop_native`'s
## `nsWindow`). A window is a graphical session, so with a handler for
## `agent-harbor://` registered the request draws its link and `Open in
## Agent Harbor` even with no `DISPLAY` in the environment the platform was
## given, and a press hands the session's link to the opener; the page's
## measured height is the drawn one (`checkItemPage`). Without a handler the
## request keeps the link alone. Which sessions and handlers count is
## `test_agent_harbor_task_link_native`.
##
## Stand-ins, and why: a real `xdg-open` with a real handler would start
## Agent Harbor's desktop app on the machine running the suite, so `PATH`
## names a stand-in `xdg-mime` and a stand-in `xdg-open` (records its
## arguments), both real executables. The data source is a recording one
## that answers the page's detail; the viewmodel, the renderer and the
## platform are the real ones.

import std/[os, strutils, tables, tempfiles, times, unittest]
import isonim/core/owner
import isonim_gpui/renderer
from isonim_gpui/bindings import gpui_reset_tree
import nim_agents_isonim_viewmodels
import ../agent_harbor/ah_inbox_panel
import ../host/agent_harbor_window
import ../../styles/agent_harbor_palette
import ../../viewmodel/views/agent_harbor_changes_inbox_words
import ./ctf_p3_gpui_cover

const Session = "s-approval"

type RecordingSource = ref object of AgentHarborDataSource
  detail: InboxItemDetail

method loadInboxItemDetail(source: RecordingSource; item: InboxItemRef;
                           done: ItemDetailCallback) =
  done(success(source.detail))

proc lookup(vars: openArray[(string, string)]): LinkEnv =
  let table = vars.toTable
  result = proc(name: string): string = table.getOrDefault(name, "")

proc standIns(handler: string): string =
  result = createTempDir("ct_gpui_ah_link_", "")
  writeFile(result / "xdg-mime", "#!/bin/sh\n" &
    (if handler.len > 0: "echo " & handler & "\n" else: ""))
  writeFile(result / "xdg-open",
    "#!/bin/sh\nprintf '%s\\n' \"$@\" > \"$(dirname \"$0\")/opened.part\"\n" &
    "mv \"$(dirname \"$0\")/opened.part\" \"$(dirname \"$0\")/opened\"\n")
  for name in ["xdg-mime", "xdg-open"]:
    setFilePermissions(result / name, {fpUserRead, fpUserWrite, fpUserExec})

proc opened(dir: string; withinMs = 5_000): seq[string] =
  let deadline = epochTime() + withinMs / 1000
  while not fileExists(dir / "opened") and epochTime() < deadline:
    sleep 20
  if fileExists(dir / "opened"): readFile(dir / "opened").strip.splitLines
  else: @[]

let r = GpuiRenderer()

proc drawn(ctx: AgentHarborInboxItemContext): tuple[view: GpuiElement, page: InboxItemVM] =
  let s = RecordingSource(label: "recording",
    detail: InboxItemDetail(itemId: "item-approval", sessionId: Session,
      kind: ikPermissionGate, approvals: @[
        ApprovalRequest(requestId: "12", scope: asRequest,
          category: "publication.approve", summary: "Send the release note",
          status: "pending")]))
  let page = newInboxItemVM(s, InboxItemRef(id: "item-approval"), Session)
  page.load()
  gpui_reset_tree()
  let h = r.createElement("div")
  # The press route runs what was pressed, as the window's route does.
  r.drawInboxItemPage(h, page, ahPalette(dmDark), 752, ctx,
                      press = proc(operation: string; run: proc()) = run())
  (h, page)

suite "GPUI: Open in Agent Harbor on an approval request":
  test "a handler registered: the button, measured as drawn, opens the session's link":
    let dir = standIns("agent-harbor.desktop")
    defer: removeDir(dir)
    # No DISPLAY: the window is the graphical session.
    let open = windowOpenInAgentHarbor(lookup({"PATH": dir}))
    check not open.isNil
    let ctx = AgentHarborInboxItemContext(onOpenInAgentHarbor: open)
    createRoot proc(disposeRoot: proc()) =
      let (view, page) = drawn(ctx)
      check view.values("button") == @[OpenInAgentHarborLabel]
      check (HandoffLinkPrefix & "agent-harbor://task/" & Session) in
        view.values("approval-handoff").join
      check checkItemPage(view, page, ctx, 752).len == 0
      for b in view.all("button"):
        if b.fact("button") == OpenInAgentHarborLabel:
          fireEvent(b, "mousedown")
      page.dispose()
      disposeRoot()
    check dir.opened == @["agent-harbor://task/" & Session]

  test "no handler registered: the link alone":
    let dir = standIns("")
    defer: removeDir(dir)
    let open = windowOpenInAgentHarbor(lookup({"PATH": dir, "DISPLAY": ":0"}))
    check open.isNil
    let ctx = AgentHarborInboxItemContext(onOpenInAgentHarbor: open)
    createRoot proc(disposeRoot: proc()) =
      let (view, page) = drawn(ctx)
      check view.values("button").len == 0
      check (HandoffLinkPrefix & "agent-harbor://task/" & Session) in
        view.values("approval-handoff").join
      check checkItemPage(view, page, ctx, 752).len == 0
      page.dispose()
      disposeRoot()
    check dir.opened(withinMs = 300).len == 0
