## host/native_agent_harbor_link.nim -- opening an Agent Harbor session from
## a native front-end: the GPUI window and the terminal.
##
## The cards that hand an approval request to Agent Harbor offer `Open in
## Agent Harbor` where the platform can open Agent Harbor's link
## `agent-harbor://task/<id>` (`capOpenAgentHarborTask`). The Electron desktop
## hands it to `shell.openExternal`. A native front-end hands it to the
## operating system's opener, `xdg-open` on Linux and `open` on macOS, which
## starts whatever application registered the `agent-harbor` scheme (Agent
## Harbor's desktop app, when it is installed).
##
## It is offered only where that can work:
##
## - the operating system has a handler for the scheme. On Linux that is what
##   `xdg-mime query default x-scheme-handler/agent-harbor` names
##   (https://specifications.freedesktop.org/shared-mime-info-spec/ and the
##   `x-scheme-handler/*` convention of
##   https://specifications.freedesktop.org/mime-apps-spec/); on macOS what
##   Launch Services answers for the scheme
##   (`NSWorkspace.URLForApplicationToOpenURL:`, asked through `osascript`,
##   which every macOS has, so no framework is linked for one question);
## - there is a graphical session to start it in. A window of CodeTracer's
##   own (GPUI) is one by being a window. A terminal is one only in a local
##   graphical session (`localGraphicalSession`): on Linux with `DISPLAY` or
##   `WAYLAND_DISPLAY`, on macOS when not reached over ssh. A terminal over
##   ssh without a display keeps the link alone, which the operator can open
##   where Agent Harbor runs.
##
## What is opened is only ever `agentHarborTaskUrl(id)`: an id outside Agent
## Harbor's session id grammar opens nothing. The link is the opener's one
## argument, started with `posix_spawn` and never through a shell, with its
## standard streams on `/dev/null` (in the terminal, nothing the opener or
## the application writes reaches the screen) and in a process group of its
## own (a key the terminal turns into a signal never reaches it).
##
## Native, POSIX. Elsewhere nothing is offered.

when defined(js):
  {.error: "native_agent_harbor_link.nim is for native front-ends".}

import std/[os, osproc, streams, strutils]
when defined(posix):
  import std/posix
import ../platform/shell

type
  NativeSurface* = enum
    ## What the native process shows itself on.
    nsWindowless  ## nothing: the headless session, `ct host`. Never offered.
    nsWindow      ## a window of its own (GPUI): a graphical session.
    nsTerminal    ## a terminal: offered only in a local graphical session.

  LinkEnv* = proc(name: string): string {.closure.}
    ## Reads an environment variable ("" when unset). Injected so a test can
    ## give the session it describes; the front-ends pass `getEnv`.

  AgentHarborLinkOpener* = ref object
    ## How this process opens Agent Harbor's link, or why it cannot.
    opener*: string      ## `xdg-open` / `open`, as found; "" when not offered
    why*: string         ## why it is not offered; "" when it is
    pending: seq[int32]  ## openers started and not yet reaped

proc processEnv*(): LinkEnv =
  ## This process's environment.
  result = proc(name: string): string = getEnv(name)

proc localGraphicalSession*(env: LinkEnv; os = hostOS): bool =
  ## Whether a terminal front-end runs in a local graphical session, where an
  ## application the opener starts can show a window to the person at the
  ## terminal. Linux: an X or Wayland display is named. macOS: the session is
  ## not one reached over ssh (a terminal on the Mac's console session has no
  ## variable of its own to look for). Nowhere else.
  case os
  of "linux", "freebsd", "openbsd", "netbsd":
    env("DISPLAY").len > 0 or env("WAYLAND_DISPLAY").len > 0
  of "macosx":
    env("SSH_CONNECTION").len == 0 and env("SSH_CLIENT").len == 0 and
      env("SSH_TTY").len == 0
  else: false

proc onPath(name: string; env: LinkEnv): string =
  ## `name` in a directory of `env`'s `PATH` that holds it as an executable
  ## file; "" when none does.
  for dir in env("PATH").split(PathSep):
    if dir.len == 0: continue
    let candidate = dir / name
    if fileExists(candidate) and
        fpUserExec in getFilePermissions(candidate):
      return candidate
  ""

proc answerOf(exe: string; args: openArray[string]; withinMs = 3_000): string =
  ## What `exe args` wrote on stdout, stripped, when it exited 0 within
  ## `withinMs`; "" otherwise. A query that hangs must not hold up the
  ## front-end that asked.
  var p: Process
  try:
    p = startProcess(exe, args = @args, options = {poStdErrToStdOut})
  except OSError:
    return ""
  defer: p.close()
  p.inputStream.close()
  var waited = 0
  while p.running and waited < withinMs:
    sleep 10
    waited += 10
  if p.running:
    p.terminate()
    discard p.waitForExit()
    return ""
  # The answer is one line, so it fits the pipe while the query runs.
  let output = p.outputStream.readAll()
  if p.waitForExit() != 0: "" else: output.strip

const
  SchemeMimeType = "x-scheme-handler/agent-harbor"
  MacHandlerQuery =
    "ObjC.import('AppKit'); " &
    "var u = $.NSWorkspace.sharedWorkspace.URLForApplicationToOpenURL(" &
    "$.NSURL.URLWithString('agent-harbor://task/probe')); " &
    "u.isNil() ? '' : ObjC.unwrap(u.path)"
    ## Launch Services' application for the scheme, through JavaScript for
    ## Automation. A constant: nothing of CodeTracer's reaches it.

proc schemeHandler(env: LinkEnv; os: string): tuple[opener, handler, why: string] =
  ## The opener and the scheme's handler, or why there is none.
  case os
  of "linux", "freebsd", "openbsd", "netbsd":
    let query = onPath("xdg-mime", env)
    let opener = onPath("xdg-open", env)
    if query.len == 0 or opener.len == 0:
      return ("", "", "xdg-mime and xdg-open are not installed, so no " &
        "handler for agent-harbor:// can be found; the link is shown instead")
    let handler = answerOf(query, ["query", "default", SchemeMimeType])
    if handler.len == 0:
      return ("", "", "no handler for agent-harbor:// is registered (Agent " &
        "Harbor's desktop app registers one); the link is shown instead")
    (opener, handler, "")
  of "macosx":
    let opener = "/usr/bin/open"
    let osascript = "/usr/bin/osascript"
    if not fileExists(opener) or not fileExists(osascript):
      return ("", "", "open is not available; the link is shown instead")
    let handler = answerOf(osascript, ["-l", "JavaScript", "-e", MacHandlerQuery])
    if handler.len == 0:
      return ("", "", "no handler for agent-harbor:// is registered (Agent " &
        "Harbor's desktop app registers one); the link is shown instead")
    (opener, handler, "")
  else:
    ("", "", "opening another application's link is not implemented on " &
      "this operating system; the link is shown instead")

proc newAgentHarborLinkOpener*(surface: NativeSurface; env = processEnv();
                               os = hostOS): AgentHarborLinkOpener =
  ## How a native process shown on `surface` opens Agent Harbor's link.
  ## Asks the operating system for the scheme's handler once, here.
  result = AgentHarborLinkOpener()
  case surface
  of nsWindowless:
    result.why = "a native process with no window and no terminal has no " &
      "graphical session to start Agent Harbor in; the link is shown instead"
    return
  of nsTerminal:
    if not localGraphicalSession(env, os):
      result.why = "this terminal is not in a local graphical session (no " &
        "DISPLAY or WAYLAND_DISPLAY; over ssh, say), so Agent Harbor could " &
        "not show a window here; the link is shown instead"
      return
  of nsWindow:
    discard
  when not defined(posix):
    result.why = "opening another application's link is not implemented on " &
      "this operating system; the link is shown instead"
  else:
    let found = schemeHandler(env, os)
    result.opener = found.opener
    result.why = found.why

proc offered*(o: AgentHarborLinkOpener): bool =
  ## Whether `Open in Agent Harbor` is offered.
  not o.isNil and o.opener.len > 0

proc reap(o: AgentHarborLinkOpener) =
  ## Collects the openers that have exited.
  when defined(posix):
    var still: seq[int32]
    for pid in o.pending:
      var status: cint
      if waitpid(Pid(pid), status, WNOHANG) == 0: still.add pid
    o.pending = still

proc open*(o: AgentHarborLinkOpener; sessionId: string): string =
  ## Hands `agent-harbor://task/<sessionId>` to the opener. Returns why it
  ## did not ("" when it did).
  if not o.offered: return "Agent Harbor cannot be opened from here"
  let url = agentHarborTaskUrl(sessionId)
  if url.len == 0: return "not an Agent Harbor session id"
  when not defined(posix):
    return "Agent Harbor cannot be opened from here"
  else:
    o.reap()
    var actions: Tposix_spawn_file_actions
    var attrs: Tposix_spawnattr
    if posix_spawn_file_actions_init(actions) != 0 or
        posix_spawnattr_init(attrs) != 0:
      return "could not start " & o.opener
    defer:
      discard posix_spawn_file_actions_destroy(actions)
      discard posix_spawnattr_destroy(attrs)
    for fd in [0.cint, 1, 2]:
      let flags = if fd == 0: O_RDONLY else: O_WRONLY
      discard posix_spawn_file_actions_addopen(actions, fd, "/dev/null", flags, 0)
    discard posix_spawnattr_setflags(attrs, POSIX_SPAWN_SETPGROUP)
    discard posix_spawnattr_setpgroup(attrs, 0)
    let argv = allocCStringArray([o.opener, url])
    defer: deallocCStringArray(argv)
    # This process's environment, as the opener needs it (the display, the
    # session bus, XDG_* and PATH for the handler it starts).
    var vars: seq[string]
    for name, value in envPairs(): vars.add name & "=" & value
    let envp = allocCStringArray(vars)
    defer: deallocCStringArray(envp)
    var pid: Pid
    let rc = posix_spawn(pid, o.opener.cstring, actions, attrs, argv, envp)
    if rc != 0:
      return "could not start " & o.opener & ": " & $strerror(rc)
    o.pending.add int32(pid)
    ""
