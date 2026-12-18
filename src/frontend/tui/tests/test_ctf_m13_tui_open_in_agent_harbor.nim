## test_ctf_m13_tui_open_in_agent_harbor.nim -- the terminal's `Open in Agent
## Harbor` on an agent's approval request (the inbox's item page, as the
## inbox popover draws it: `ah_tui_inbox_panel`).
##
## What is pinned: the terminal gives its cards the action of the native
## platform for a terminal (`terminalOpenInAgentHarbor`, over
## `desktop_native`'s `nsTerminal`). In a local graphical session with a
## handler for `agent-harbor://` registered, the request's band draws its
## link and `Open in Agent Harbor`, and a press hands the session's link to
## the opener. Over ssh without a display the band keeps the link alone, no
## button, and nothing is opened. Which sessions and handlers count is
## `test_agent_harbor_task_link_native`; this suite is the card and the
## terminal's choice of platform.
##
## Stand-ins, and why: a real `xdg-open` with a real handler would start
## Agent Harbor's desktop app on the machine running the suite, so `PATH`
## names a stand-in `xdg-mime` (answers the handler's desktop file) and a
## stand-in `xdg-open` (records its arguments), both real executables. The
## data source is a recording one that answers the page's detail; the
## viewmodel, the canvas and the platform are the real ones.
##
## Falsifying mutation: give the terminal's cards the window's platform
## (`nsWindow`) instead of the terminal's; the ssh case fails (the button is
## drawn).

import std/[os, strutils, tables, tempfiles, times, unittest]
import isonim/core/owner
import nim_agents_isonim_viewmodels
import ../agent_harbor/[ah_tui_canvas, ah_tui_inbox_panel]
import ../host/agent_harbor_source
import ../../styles/agent_harbor_palette
import ../../viewmodel/views/agent_harbor_changes_inbox_words

const Session = "s-approval"

type RecordingSource = ref object of AgentHarborDataSource
  detail: InboxItemDetail

method loadInboxItemDetail(source: RecordingSource; item: InboxItemRef;
                           done: ItemDetailCallback) =
  done(success(source.detail))

proc lookup(vars: openArray[(string, string)]): LinkEnv =
  let table = vars.toTable
  result = proc(name: string): string = table.getOrDefault(name, "")

proc standIns(): string =
  result = createTempDir("ct_tui_ah_link_", "")
  writeFile(result / "xdg-mime", "#!/bin/sh\necho agent-harbor.desktop\n")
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

proc approvalPage(): InboxItemVM =
  let s = RecordingSource(label: "recording",
    detail: InboxItemDetail(itemId: "item-approval", sessionId: Session,
      kind: ikPermissionGate, approvals: @[
        ApprovalRequest(requestId: "12", scope: asRequest,
          category: "publication.approve", summary: "Send the release note",
          status: "pending")]))
  result = newInboxItemVM(s, InboxItemRef(id: "item-approval"), Session)
  result.load()

proc draw(page: InboxItemVM; open: proc(sessionId: string)): AhCanvas =
  result = newAhCanvas(60, 30, ahPalette(dmDark))
  result.drawInboxItemPage(page, 0, 0, 60, 30,
    AgentHarborInboxItemContext(onOpenInAgentHarbor: open))

proc buttons(c: AhCanvas): seq[string] =
  for b in c.root.all("button"): result.add b.attr("button")

proc pressButton(c: AhCanvas; label: string): bool =
  for b in c.root.all("button"):
    if b.attr("button") == label: return c.press(b.row, b.col)

proc text(c: AhCanvas): string =
  for n in c.root.all("approval-handoff"): result.add n.attr("approval-handoff")

suite "the terminal: Open in Agent Harbor on an approval request":
  test "in a local graphical session with a handler: the button opens the session's link":
    let dir = standIns()
    defer: removeDir(dir)
    let open = terminalOpenInAgentHarbor(lookup({"PATH": dir, "DISPLAY": ":0"}))
    check not open.isNil
    createRoot proc(disposeRoot: proc()) =
      let page = approvalPage()
      let c = page.draw(open)
      check c.buttons == @[OpenInAgentHarborLabel]
      check (HandoffLinkPrefix & "agent-harbor://task/" & Session) in c.text
      check c.pressButton(OpenInAgentHarborLabel)
      page.dispose()
      disposeRoot()
    check dir.opened == @["agent-harbor://task/" & Session]

  test "over ssh without a display: the link only, nothing opened":
    let dir = standIns()
    defer: removeDir(dir)
    let open = terminalOpenInAgentHarbor(lookup({"PATH": dir,
      "SSH_CONNECTION": "10.0.0.2 50000 10.0.0.1 22", "SSH_TTY": "/dev/pts/3"}))
    check open.isNil
    createRoot proc(disposeRoot: proc()) =
      let page = approvalPage()
      let c = page.draw(open)
      check c.buttons.len == 0
      check (HandoffLinkPrefix & "agent-harbor://task/" & Session) in c.text
      page.dispose()
      disposeRoot()
    check dir.opened(withinMs = 300).len == 0
