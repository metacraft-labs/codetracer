## test_agent_harbor_task_link.nim
##
## `ShellFacade.openAgentHarborTask`: the one handler-scheme link the front
## end may open, `agent-harbor://task/<id>`, and everything it refuses.
##
## The verb takes a session id and builds the link itself
## (`agentHarborTaskUrl`), so what is tested here is the id check: every id
## outside Agent Harbor's session id grammar (`^[A-Za-z0-9_-]{6,128}$`, the
## grammar of its own link parser) is refused, which is what keeps another
## scheme, another command, a path, a query or a fragment out of the link.
## And the platforms that cannot open it say so (`capOpenAgentHarborTask`).
##
## The Electron arm (`desktop_electron.nim`) runs only in the renderer; it
## opens nothing but `agentHarborTaskUrl(id)` and refuses with
## `refuseAgentHarborTask`, both asserted here.
##
## Mocks: the browser tab bridge below is a recording fake, the same kind
## `test_container_boot.nim` uses. Its subject is that the tab's shell never
## hands this verb to the tab's opener at all; a real browser tab cannot be
## driven from a unit test.
##
## `openAgentHarborAction` is what the cards' `Open in Agent Harbor` is
## given (the desktop's held card and inbox popover, the GPUI window, the
## terminal): nil where the platform cannot open the link, so the card draws
## the link alone, and otherwise the platform's verb.
##
## Every case here is portable and runs on all three backends. The native
## desktop's case is `test_agent_harbor_task_link_native.nim`: it needs
## `desktop_native`, a C-backend host that spawns processes.

import std/[strutils, unittest]

import ../../platform/platform
import ../../platform/browser_facades

proc awaitOutcome[T](future: PlatformFuture[PlatformOutcome[T]]
                    ): PlatformOutcome[T] =
  ## Settle a facade future (drained, so the JS backend asserts too).
  var captured: PlatformOutcome[T]
  var settled = false
  proc onValue(value: PlatformOutcome[T]) =
    captured = value
    settled = true
  proc onFailure(message: string) =
    captured = failed[T](pkTransport, "the future failed", message)
    settled = true
  future.onComplete(onValue, onFailure)
  drainPlatformCallbacks()
  doAssert settled, "a facade future never settled"
  captured

const
  Hostile = [
    "",                                   # missing id
    "abc12",                              # one short of six
    "a".repeat(129),                      # one past 128
    "s-1/../../etc",                      # a path
    "ses_123/approve",                    # an extra segment
    "session?tui=1",                      # a query
    "session#frag",                       # a fragment
    "session%2F1",                        # percent-encoding
    "sess:ion",                           # a chat-history id, never ours
    "sess.ion",                           # a dot
    "session 1",                          # whitespace
    "session\n1",                         # a control character
    "session\x001",                       # a NUL
    "séssion1",                           # non-ASCII
    "https://evil.example/x",             # a URL instead of an id
    "javascript:alert(1)",                # another scheme
    "agent-harbor://task/abcdef",         # a whole link instead of an id
    "abcdef;rm -rf ~",                    # a shell command
  ]
  Valid = ["abcdef", "ses_01-HX9", "01JABCDEFGHJKMNPQRSTVWXYZ0", "a".repeat(128)]

suite "agent-harbor task link":
  test "a session id makes exactly agent-harbor://task/<id>":
    for id in Valid:
      check validAgentHarborSessionId(id)
      check agentHarborTaskUrl(id) == "agent-harbor://task/" & id

  test "every id outside the grammar is refused and makes no link":
    for id in Hostile:
      check not validAgentHarborSessionId(id)
      check agentHarborTaskUrl(id) == ""

  test "the shared refusal is an invalid argument naming the id":
    let outcome = awaitOutcome(refuseAgentHarborTask("bad/id"))
    check not outcome.ok
    check outcome.error.kind == pkInvalidArgument
    check outcome.error.detail == "bad/id"

  test "openExternalUrl still refuses the scheme":
    check not allowedExternalUrlScheme("agent-harbor://task/abcdef")

  test "only the Electron desktop profile can open it":
    check desktopProfile.has(capOpenAgentHarborTask)
    for profile in [webProfile, containerProfile, headlessProfile]:
      check not profile.has(capOpenAgentHarborTask)
      check undeclaredDegradations(profile).len == 0
      check "no degradation declared" notin
        profile.degradedBehaviour(capOpenAgentHarborTask)

  test "a platform without it refuses, valid id or not":
    let shell = unavailableShell(webProfile)
    for id in ["abcdef", "bad/id"]:
      let outcome = awaitOutcome(shell.openAgentHarborTask(id))
      check not outcome.ok
      check outcome.error.kind == pkNotSupported

  test "a browser tab's shell never hands it to the tab's opener":
    var opened: seq[string]
    let tab = BrowserTabBridge(
      writeClipboardText: proc(text: string): auto = resolvedOk(),
      writeClipboardHtml: proc(html, plainText: string): auto = resolvedOk(),
      offerDownload: proc(suggestedName: string; content: seq[byte];
                          mimeType: string): auto = resolvedOk(),
      pickFiles: proc(options: OpenDialogOptions): auto = resolvedOk(@["a"]),
      pickDirectory: proc(options: OpenDialogOptions): auto = resolvedOk("d"),
      suggestSaveName: proc(options: SaveDialogOptions): auto =
        resolvedOk(options.suggestedName),
      openExternalUrl: proc(url: string): auto =
        opened.add(url)
        resolvedOk(),
      setFullscreen: proc(fullscreen: bool): auto = resolvedOk(),
      windowState: proc(): auto = resolvedOk(WindowState(
        maximized: false, minimized: false, fullscreen: false, focused: true)),
      onWindowStateChanged: proc(handler: proc(state: WindowState)) = discard)
    let shell = buildBrowserShell(tab, webProfile)
    for id in ["abcdef", "bad/id"]:
      check awaitOutcome(shell.openAgentHarborTask(id)).error.kind == pkNotSupported
    check opened.len == 0

suite "the cards' Open in Agent Harbor action":
  test "nil where the platform cannot open it":
    check openAgentHarborAction(nil).isNil
    for profile in [webProfile, containerProfile, headlessProfile]:
      check openAgentHarborAction(newPlatform(profile)).isNil

  test "where it can, the platform's verb with the session id":
    var asked: seq[string]
    let desktop = newPlatform(desktopProfile)
    desktop.shell.openAgentHarborTask = proc(sessionId: string): auto =
      asked.add sessionId
      resolvedOk()
    let open = openAgentHarborAction(desktop)
    check not open.isNil
    if not open.isNil:
      open("abcdef")
    check asked == @["abcdef"]
