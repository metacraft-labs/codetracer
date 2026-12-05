## test_ctf_m13_inbox_handoff_view.nim -- an agent's approval request on an
## inbox item's page, as the desktop draws it (`isonim_agent_harbor_inbox_view`).
##
## An approval request (`asRequest`) is decided only with Agent Harbor's
## person credential, which CodeTracer does not hold, so its card shows the
## request and hands it off: the link to the session's page in Agent
## Harbor and, when the host can open it, `Open in Agent Harbor` in place
## of Approve and Deny. Pressed as the page's pointer listener routes a
## press, the button asks the host to open the session (the host's action
## is `ShellFacade.openAgentHarborTask`, tested in
## `test_agent_harbor_task_link`). A sudo approval on the same page is still
## decided here.
##
## Mocks: IsoNim's mock renderer (the view's DOM) and a recording data
## source, which answers the page's detail with the approvals under test
## and records what is sent; the viewmodel over it is the real one. A live
## Agent Harbor server's approval request is the viewmodel's own test
## (nim-agents-isonim-viewmodels `test_inbox_item_vm`).

import std/[sequtils, strutils, tables, unittest]
import isonim/core/[owner, signals]
import isonim/testing/mock_dom
import nim_agents_isonim_viewmodels
import ../../views/isonim_agent_harbor_inbox_view
import ../../views/agent_harbor_changes_inbox_words
import ../../keymap/[base_keymaps, context_keys, keymap_router, scope_path, editing_keymap]
import ../../../../common/key_names
import ../../input/[element_press, element_operations]

const Session = "s-approval"

type RecordingSource = ref object of AgentHarborDataSource
  detail: InboxItemDetail
  sent: seq[OperatorAction]

method loadInboxItemDetail(source: RecordingSource; item: InboxItemRef;
                           done: ItemDetailCallback) =
  done(success(source.detail))

method submitAction(source: RecordingSource; action: OperatorAction;
                    done: ActionCallback) =
  source.sent.add action
  done(success(ActionReceipt(action: action, message: "recorded")))

let router = initKeymapRouter(bkCua, KeyDelivery(frontEnd: feDesktop,
  platform: pkLinux, keyProtocol: kpNative))
let r = MockRenderer()

proc collect(n: MockNode; name: string; into: var seq[MockNode]) =
  if n.attributes.hasKey(name): into.add n
  for ch in n.children: collect(ch, name, into)

proc all(n: MockNode; name: string): seq[MockNode] = collect(n, name, result)

proc attr(n: MockNode; name: string): string = n.attributes.getOrDefault(name, "")

proc textOf(n: MockNode): string =
  result = n.text
  for ch in n.children: result.add textOf(ch)

proc labels(n: MockNode): seq[string] =
  n.all("data-ah-action").mapIt(it.attr("data-ah-action"))

proc press(node: MockNode): string =
  ## A primary press on `node`, routed as the page's pointer listener routes
  ## it; the operation it ran ("" for none).
  let outcome = resolveElementPress(routerResolver(router, SessionFacts()),
    @[element(ekWindow, "window"), pane(InboxPanelScope)], ButtonElementKind,
    node.attr(OperationAttribute), {}, "Click")
  if outcome.operation.len > 0 and
      runBoundOperation(node, outcome.operation, PressInfo()):
    outcome.operation
  else: ""

proc approvalPage(): (RecordingSource, InboxItemVM) =
  let detail = InboxItemDetail(itemId: "item-approval", sessionId: Session,
    kind: ikPermissionGate, approvals: @[
      ApprovalRequest(requestId: "12", scope: asRequest,
        category: "publication.approve", summary: "Send the release note",
        status: "pending"),
      ApprovalRequest(requestId: "sudo-1", scope: asSudo,
        command: "systemctl restart relay", reason: "load the new limit")])
  let source = RecordingSource(label: "recording", detail: detail)
  let page = newInboxItemVM(source, InboxItemRef(id: "item-approval"), Session)
  page.load()
  (source, page)

proc cards(root: MockNode): seq[MockNode] = root.all("data-ah-approval")

suite "an agent's approval request on the item's page":
  test "is handed off: its link and Open in Agent Harbor, no decisions":
    createRoot proc(disposeRoot: proc()) =
      let (source, page) = approvalPage()
      var opened: seq[string]
      let ctx = AgentHarborInboxItemContext(
        onOpenInAgentHarbor: proc(sessionId: string) = opened.add sessionId)
      let root = renderAgentHarborInboxItemPage[MockRenderer, MockNode](r, page, ctx)
      let cs = root.cards
      check cs.len == 2
      let request = cs[0]
      check request.attr("data-ah-approval") == $asRequest
      check "Send the release note" in request.textOf
      check request.all("data-ah-approval-handoff").mapIt(it.attr("data-ah-approval-handoff")) ==
        @["agent-harbor://task/" & Session]
      check HandoffLinkPrefix & "agent-harbor://task/" & Session in request.textOf
      check request.labels == @[OpenInAgentHarborLabel]
      check request.all("data-ah-action")[0].press == InboxItemActionOperation
      check opened == @[Session]
      check source.sent.len == 0            # nothing decided here
      # The sudo approval beside it is still decided on this page.
      check cs[1].labels == @[agent_harbor_changes_inbox_words.ApproveLabel,
                              ApproveForSessionLabel, DenyLabel]
      check cs[1].all("data-ah-approval-handoff").len == 0
      page.dispose()
      disposeRoot()

  test "without a host that can open it, the link alone":
    createRoot proc(disposeRoot: proc()) =
      let (source, page) = approvalPage()
      let root = renderAgentHarborInboxItemPage[MockRenderer, MockNode](r, page)
      let request = root.cards[0]
      check request.labels.len == 0
      check HandoffLinkPrefix & "agent-harbor://task/" & Session in request.textOf
      check source.sent.len == 0
      page.dispose()
      disposeRoot()
