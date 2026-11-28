## The desktop caption bar's inbox group record
## (`headless_app/agent_harbor_tab_records.inboxGroupRecord`, CTF-M7 4b): the
## record the Electron renderer draws is the shared group state and words
## (`agent_harbor_sessions_bar_words`), read from the window's `InboxVM`, as
## the GPUI window's `inboxGroup` reads them:
##   * no inbox, or one not read yet: the group is not shown;
##   * items waiting: shown, the count as the badge in its ink, Previous and
##     Next enabled, the bell's words and the steps' words naming the
##     window's chords (a window always receives them);
##   * an empty inbox: shown, muted, no count, Next disabled;
##   * auto-switch on: the record carries the mark.
##
## Test doubles, and why each is justified: the inbox is read from
## nim-agents-isonim-viewmodels' `inboxFixture` (`synthetic_inbox`), the
## scripted source the Agent Harbor stories run on, which keeps the
## server's cursor rules; a unit test may not reach a server. The viewmodel,
## the words and the record are the production ones. Checks sit outside the
## reactive roots.

import std/[strutils, unittest]
import isonim/core/owner
import nim_agents_isonim_viewmodels
import nim_agents_isonim_viewmodels/agent_harbor/synthetic_inbox
import ../../views/[isonim_session_tabs_view, agent_harbor_sessions_bar_words]
import ../../../headless_app/agent_harbor_tab_records

proc recordOf(fixture: string; autoOn = false; load = true): InboxGroupRecord =
  var got: InboxGroupRecord
  createRoot proc(disposeRoot: proc()) =
    let vm = newInboxVM(inboxFixture(fixture), cursorName = "default",
                        showPages = false)
    if load: vm.load()
    if autoOn: vm.setAutoSwitch(true)
    got = inboxGroupRecord(vm)
    vm.dispose()
    disposeRoot()
  got

suite "CTF-M7: the caption bar's inbox group record":
  test "no inbox, or one not read yet: not shown":
    check not inboxGroupRecord(nil).shown
    check not recordOf("populated", load = false).shown

  test "items waiting: the count, both steps, and the window's chords":
    let r = recordOf("populated")
    check r.shown
    check not r.muted
    check r.badge == "5"
    check r.badgeRole in ["warning", "info", "quiet"]
    check r.prevEnabled
    check r.nextEnabled
    check not r.autoOn
    check InboxNextChord in r.bellTitle
    check InboxPreviousChord in r.bellTitle
    check r.prevTitle == InboxPreviousLabel & " (" & InboxPreviousChord & ")"
    check r.nextTitle == InboxNextLabel & " (" & InboxNextChord & ")"

  test "an empty inbox: shown, muted, no count, Next disabled":
    let r = recordOf("empty")
    check r.shown
    check r.muted
    check r.badge == ""
    check not r.nextEnabled

  test "auto-switch on: the record carries the mark":
    check recordOf("populated", autoOn = true).autoOn
