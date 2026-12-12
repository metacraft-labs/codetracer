## test_nested_tiling_terminal.nim — the terminal front end as a
## nested-tiling app (Nested-Tiling-Protocol §6; PLAT-98 deliverable 3),
## against a scripted host in ANOTHER PROCESS over a real Unix socket.
##
## The app side is the product's: the `TuiRuntime` `main.nim` builds, with
## the layout binding on (`app_layout_gestures.newBoundRuntime`), connected by
## `startNestedTiling` and pumped by `pumpNestedTiling`, the two calls the
## replay and edit loops make; its own chords go through `handleToken`. The
## host is a forked child writing and reading frames with the shared codec.
##
## The script:
##
##   1. `hello` registers the terminal's window by the handle it was given
##      (an X11 window id here; `$TMUX_PANE` under a multiplexer);
##   2. `gesture` focus-left from the Files pane (the layout's leftmost):
##      `at-edge`, and the focus stays;
##   3. `gesture` focus-right: `handled`, and the focus moves right;
##   4. `enter` from the left: the leftmost pane takes the focus;
##   5. the terminal's own `Ctrl+K Ctrl+Left` from there is at its edge: a
##      `pass` for focus-left reaches the host;
##   6. `bye` ends it; the terminal's own keys go on working.

import std/[json, monotimes, nativesockets, net, options, os, posix,
            tempfiles, unittest]
import ../../../common/assertion_tally

import ct_docking_layout/[layout_model, layout_gestures]
import headless_app/codetracer_panes

import ../app/runtime
import ../../viewmodel/host/nested_tiling_socket
import ../host/nested_tiling_host
import ./apps/app_layout_gestures as gestureApp

const ExpectedAssertions = 10

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

proc ms(): int64 = getMonoTime().ticks div 1_000_000

# ---------------------------------------------------------------------------
# The scripted host (the child process)
# ---------------------------------------------------------------------------

proc hostScript(server: Socket; report: string) =
  var log = newJObject()
  var conn: Socket
  server.accept(conn)
  var reader: FrameReader
  proc nextMessage(timeoutMs: int): Option[NtMessage] =
    let deadline = ms() + timeoutMs
    while true:
      let f = reader.next
      if f.kind == frMessage: return some(f.message)
      if f.kind == frClose: return none(NtMessage)
      let left = deadline - ms()
      if left <= 0: return none(NtMessage)
      var fds = @[conn.getFd]
      if selectRead(fds, int(left)) <= 0: return none(NtMessage)
      var chunk = newString(4096)
      let n = posix.recv(conn.getFd, addr chunk[0], chunk.len.cint, 0'i32)
      if n <= 0: return none(NtMessage)
      reader.feed(chunk[0 ..< n])
  let hello = nextMessage(5000)
  log["hello"] = %(hello.isSome and hello.get.kind == nmHello and
                   hello.get.windows.len == 1 and
                   hello.get.windows[0] == NtWindow(handle: "0x5a00003", kind: hkX11))
  conn.send encode(NtMessage(kind: nmWelcome, welcomeVersion: 1, budgetMs: 1000))
  for (key, id, d) in [("left", 1'u64, ntdLeft), ("right", 2'u64, ntdRight)]:
    conn.send encode(NtMessage(kind: nmGesture, gestureId: id,
                               gestureWindow: "0x5a00003",
                               gestureOp: ntoFocus, gestureDirection: d))
    let ans = nextMessage(5000)
    log[key] = %(if ans.isSome and ans.get.kind == nmAnswer and
                    ans.get.answerId == id: $ans.get.result else: "none")
  # Time for the terminal to show the move before focus comes back in.
  sleep(300)
  conn.send encode(NtMessage(kind: nmEnter, enterWindow: "0x5a00003",
                             fromSide: ntdLeft, enterAlong: 16000))
  let pass = nextMessage(5000)
  log["pass"] = %(pass.isSome and pass.get.kind == nmPass and
                  pass.get.passOp == ntoFocus and
                  pass.get.passDirection == ntdLeft and
                  pass.get.passWindow == "0x5a00003")
  conn.send encode(NtMessage(kind: nmBye))
  writeFile(report, $log)
  conn.close()

# ---------------------------------------------------------------------------
# The terminal (the parent process)
# ---------------------------------------------------------------------------

proc focused(rt: TuiRuntime): PaneKind =
  let (had, p) = rt.focus.focusedPane()
  doAssert had
  p

proc pumpUntil(rt: TuiRuntime; client: NestedTilingClient;
               done: proc(): bool; timeoutMs = 5000) =
  let deadline = ms() + timeoutMs
  while not done() and ms() < deadline:
    discard rt.pumpNestedTiling(client, ms())
    sleep(2)

suite "PLAT-98: the terminal front end answers a window manager":

  test "a scripted host in another process: gestures, enter, pass, bye":
    let dir = createTempDir("nested-tiling-tui-", "")
    let path = dir / "host.sock"
    let report = dir / "host.json"
    let server = newSocket(Domain.AF_UNIX, SockType.SOCK_STREAM,
                           Protocol.IPPROTO_IP, buffered = false)
    server.bindUnix(path)
    server.listen()
    let pid = fork()
    if pid == 0:
      try:
        hostScript(server, report)
        quit(0)
      except CatchableError as e:
        writeFile(report, $(%*{"error": e.msg}))
        quit(1)
    server.close()

    let rt = gestureApp.newBoundRuntime(gestureApp.Cols, gestureApp.Rows)
    ck rt.focused == paneFileTree
    let client = rt.startNestedTiling(path = path,
      windows = @[NtWindow(handle: "0x5a00003", kind: hkX11)])
    ck not client.isNil and not rt.nestedPass.isNil
    rt.pumpUntil(client, proc(): bool = client.endpoint.isReady)
    # Focus-left from the leftmost pane is answered at-edge (the host acts);
    # focus-right is handled here and moves the terminal's focus.
    rt.pumpUntil(client, proc(): bool = rt.focused != paneFileTree, 1500)
    let afterGestures = rt.focused
    ck afterGestures != paneFileTree
    # Enter from the left: the leftmost pane again.
    rt.pumpUntil(client, proc(): bool = rt.focused == paneFileTree)
    ck rt.focused == paneFileTree
    # The terminal's own focus-left at its edge goes out as `pass`.
    discard rt.handleToken("\x0b", 0'i64)        # Ctrl+K
    discard rt.handleToken("\x1b[1;5D", 0'i64)   # Ctrl+Left
    ck rt.focused == paneFileTree
    rt.pumpUntil(client, proc(): bool = not client.isOpen)
    ck not client.isOpen and rt.nestedPass.isNil

    var status: cint
    discard waitpid(pid, status, 0)
    let log = parseJson(readFile(report))
    checkpoint($log)
    ck log{"hello"}.getBool
    ck log{"left"}.getStr == "at-edge" and log{"right"}.getStr == "handled"
    ck log{"pass"}.getBool
    # The terminal's own keys still work without the host.
    discard rt.handleToken("\x0b", 0'i64)
    discard rt.handleToken("\x1b[1;5C", 0'i64)   # Ctrl+K Ctrl+Right
    ck rt.focused != paneFileTree
    removeDir(dir)

whenEveryTestRan "assertion count":
  echo "CHECKS: ", countedAssertions
  check countedAssertions == ExpectedAssertions
