## test_agent_harbor_task_link_native.nim
##
## `ShellFacade.openAgentHarborTask` on the native desktop
## (`host/desktop_native`, opening through `host/native_agent_harbor_link`).
##
## What is pinned:
##
## - a native process with no window and no terminal (the headless session,
##   `ct host`) cannot open an Agent Harbor link, says so through
##   `capOpenAgentHarborTask`, and its shell refuses the verb;
## - the GPUI window and the terminal can, where the operating system has a
##   handler for `agent-harbor://` (on Linux what `xdg-mime query default
##   x-scheme-handler/agent-harbor` names); the GPUI window is a graphical
##   session by being a window, and the terminal only when it runs in a local
##   graphical session (`DISPLAY` or `WAYLAND_DISPLAY`), so a terminal over
##   ssh without a display keeps the link alone;
## - what is opened is `agent-harbor://task/<id>` built by
##   `agentHarborTaskUrl` and nothing else, as the one argument of the
##   opener (`xdg-open`), never through a shell; an id outside Agent
##   Harbor's grammar opens nothing;
## - where it cannot open, the profile says why (`undeclaredDegradations`
##   is empty), and where it can, it carries no stale rule.
##
## Stand-ins, and why: a real `xdg-open` with a real handler would start
## Agent Harbor's desktop app on the machine running the suite. So the
## suite's `PATH` names a directory holding a stand-in `xdg-mime` (answers
## the query as the real one does: the handler's desktop file, or nothing)
## and a stand-in `xdg-open` that records its arguments. Both are real
## executables started as the real ones are; nothing in the process is
## replaced.
##
## Falsifying mutations: open through `sh -c` with the link in the command
## string (the argument check fails: one argument, the link, is expected);
## drop the graphical-session condition for the terminal (the ssh case
## fails); offer the button without asking for a handler (the no-handler
## case fails).
##
## A suite of its own because its subject is the C-backend host: it spawns
## processes, which a wasm32 module cannot do, and it is a hard error under
## `nim js`. The portable cases are `test_agent_harbor_task_link.nim`, which
## runs on all three backends.

import std/[os, strutils, tables, tempfiles, times, unittest]

import ../../platform/platform
import ../../host/desktop_native
import ../../host/native_agent_harbor_link

proc awaitOutcome[T](future: PlatformFuture[PlatformOutcome[T]]
                    ): PlatformOutcome[T] =
  ## Settle a facade future.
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

proc lookup(vars: openArray[(string, string)]): LinkEnv =
  let table = vars.toTable
  result = proc(name: string): string = table.getOrDefault(name, "")

proc script(dir, name, body: string) =
  writeFile(dir / name, "#!/bin/sh\n" & body)
  setFilePermissions(dir / name, {fpUserRead, fpUserWrite, fpUserExec})

proc standIns(handler: string): string =
  ## A directory with a stand-in `xdg-mime` answering `handler` for the
  ## scheme (nothing when ""), and a stand-in `xdg-open` that writes each
  ## argument on a line of `opened` beside it.
  result = createTempDir("ct_ah_link_", "")
  script(result, "xdg-mime",
    "[ \"$1 $2 $3\" = \"query default x-scheme-handler/agent-harbor\" ] || exit 2\n" &
    (if handler.len > 0: "echo " & handler.quoteShell & "\n" else: ""))
  script(result, "xdg-open",
    "for a in \"$@\"; do printf '%s\\n' \"$a\"; done >> \"$(dirname \"$0\")/opened.part\"\n" &
    "mv \"$(dirname \"$0\")/opened.part\" \"$(dirname \"$0\")/opened\"\n")

proc opened(dir: string; withinMs = 5_000): seq[string] =
  ## What the stand-in `xdg-open` was given, once it has run.
  let deadline = epochTime() + withinMs / 1000
  while not fileExists(dir / "opened") and epochTime() < deadline:
    sleep 20
  if fileExists(dir / "opened"): readFile(dir / "opened").strip.splitLines
  else: @[]

const Display = {"DISPLAY": ":0"}
const OverSsh = {"SSH_CONNECTION": "10.0.0.2 50000 10.0.0.1 22",
                 "SSH_TTY": "/dev/pts/3"}

suite "agent-harbor task link on the native desktop":
  test "a process with no window and no terminal lacks it and says what happens instead":
    let native = newDesktopNativePlatform()
    check not native.can(capOpenAgentHarborTask)
    check undeclaredDegradations(native.profile).len == 0
    let outcome = awaitOutcome(native.shell.openAgentHarborTask("abcdef"))
    check outcome.error.kind == pkNotSupported

  test "the GPUI window with a registered handler opens the session's link, as one argument":
    let dir = standIns("agent-harbor.desktop")
    defer: removeDir(dir)
    # No DISPLAY in the environment given: the window is the graphical session.
    let native = newDesktopNativePlatform(nsWindow, env = lookup({"PATH": dir}))
    check native.can(capOpenAgentHarborTask)
    check undeclaredDegradations(native.profile).len == 0
    check staleDegradations(native.profile).len == 0
    let outcome = awaitOutcome(native.shell.openAgentHarborTask("ses_123-abc"))
    check outcome.ok
    check dir.opened == @["agent-harbor://task/ses_123-abc"]

  test "an id outside Agent Harbor's grammar opens nothing":
    let dir = standIns("agent-harbor.desktop")
    defer: removeDir(dir)
    let native = newDesktopNativePlatform(nsWindow, env = lookup({"PATH": dir}))
    for hostile in ["", "abc12", "s-1/../../etc", "session?tui=1", "sess:ion",
                    "session 1", "a;touch x", "$(id)abcdef", "`id`abcdef"]:
      let outcome = awaitOutcome(native.shell.openAgentHarborTask(hostile))
      check not outcome.ok
      check outcome.error.kind == pkInvalidArgument
    check dir.opened(withinMs = 300).len == 0

  test "without a registered handler: not offered, and the profile says why":
    let dir = standIns("")
    defer: removeDir(dir)
    let native = newDesktopNativePlatform(nsWindow, env = lookup({"PATH": dir}))
    check not native.can(capOpenAgentHarborTask)
    check undeclaredDegradations(native.profile).len == 0
    var said = ""
    for rule in native.profile.degradations:
      if rule.capability == capOpenAgentHarborTask: said = rule.behaviour
    check "handler" in said
    let outcome = awaitOutcome(native.shell.openAgentHarborTask("abcdef"))
    check outcome.error.kind == pkNotSupported
    check dir.opened(withinMs = 300).len == 0

  test "without xdg-mime or xdg-open: not offered":
    let empty = createTempDir("ct_ah_link_", "")
    defer: removeDir(empty)
    let native = newDesktopNativePlatform(nsWindow, env = lookup({"PATH": empty}))
    check not native.can(capOpenAgentHarborTask)
    check undeclaredDegradations(native.profile).len == 0

  test "a terminal in a local graphical session opens it":
    let dir = standIns("agent-harbor.desktop")
    defer: removeDir(dir)
    for display in [("DISPLAY", ":0"), ("WAYLAND_DISPLAY", "wayland-0")]:
      let native = newDesktopNativePlatform(nsTerminal,
        env = lookup({"PATH": dir, display[0]: display[1]}))
      check native.can(capOpenAgentHarborTask)
    let native = newDesktopNativePlatform(nsTerminal,
      env = lookup(@{"PATH": dir} & @Display))
    check awaitOutcome(native.shell.openAgentHarborTask("abcdef")).ok
    check dir.opened == @["agent-harbor://task/abcdef"]

  test "a terminal over ssh without a display keeps the link only":
    let dir = standIns("agent-harbor.desktop")
    defer: removeDir(dir)
    let native = newDesktopNativePlatform(nsTerminal,
      env = lookup(@{"PATH": dir} & @OverSsh))
    check not native.can(capOpenAgentHarborTask)
    check undeclaredDegradations(native.profile).len == 0
    var said = ""
    for rule in native.profile.degradations:
      if rule.capability == capOpenAgentHarborTask: said = rule.behaviour
    check "graphical session" in said
    check awaitOutcome(native.shell.openAgentHarborTask("abcdef")).error.kind ==
      pkNotSupported
    check dir.opened(withinMs = 300).len == 0
    # The action the cards take from the platform is nil, so they draw the
    # link alone.
    check openAgentHarborAction(native).isNil

  test "where it can, the cards' action opens through the platform":
    let dir = standIns("agent-harbor.desktop")
    defer: removeDir(dir)
    let native = newDesktopNativePlatform(nsWindow, env = lookup({"PATH": dir}))
    let open = openAgentHarborAction(native)
    check not open.isNil
    if not open.isNil:
      open("abcdef")
      check dir.opened == @["agent-harbor://task/abcdef"]

suite "a local graphical session":
  test "Linux: a display, X or Wayland; ssh alone is not one":
    check localGraphicalSession(lookup(Display), "linux")
    check localGraphicalSession(lookup({"WAYLAND_DISPLAY": "wayland-0"}), "linux")
    check not localGraphicalSession(lookup(OverSsh), "linux")
    check not localGraphicalSession(lookup({"DISPLAY": ""}), "linux")

  test "macOS: the console's session, not one reached over ssh":
    check localGraphicalSession(lookup({"TERM": "xterm-256color"}), "macosx")
    check not localGraphicalSession(lookup(OverSsh), "macosx")
    check not localGraphicalSession(lookup({"SSH_CLIENT": "10.0.0.2 50000 22"}), "macosx")

  test "nowhere else":
    check not localGraphicalSession(lookup(Display), "windows")
