## test_nested_tiling_socket.nim — the `NESTED_TILING_SOCKET` client
## (`viewmodel/host/nested_tiling_socket`, PLAT-98 deliverable 2) against a
## scripted host in ANOTHER PROCESS over a real Unix-domain socket. No
## stand-in: the host is a forked child listening on a socket in a scratch
## directory, writing and reading frames with the shared codec; the app side
## is the real client and endpoint.
##
## The script, as the host sees it:
##
##   1. `hello` arrives (app, window, ops); the host sends `welcome` (50 ms);
##   2. `gesture` focus-left for the app's leftmost pane: the answer is
##      `at-edge`, inside the budget;
##   3. `gesture` focus-right: `handled`, inside the budget;
##   4. a hung app: the host sends `gesture` and waits its budget, the app
##      does not read for 150 ms — the host counts it `at-edge` (no answer in
##      time); when the app does read, its late answer is `at-edge` too and
##      it does not act;
##   5. `enter` from the left; the app focuses its leftmost pane;
##   6. the app's own chord at its edge: `pass` arrives at the host;
##   7. `bye` from the host closes the client.
##
## Also: with no variable, or a path nobody listens on, there is no client.
##
## The child reports what it saw in a result file the parent checks.

import std/[json, monotimes, nativesockets, net, options, os, posix, strutils, tempfiles,
            times, unittest]
import ../../../../common/assertion_tally

import ct_docking_layout/[layout_model, layout_gestures]
import ../../host/nested_tiling_socket

const ExpectedAssertions = 27

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

let a = paneId("a")
let b = paneId("b")
let layout0 = initLayout(row([leaf(a, weight = 50.0), leaf(b, weight = 50.0)]))
let settings = GestureSettings(stepPercent: 5.0, dockShare: 21,
                               vocabulary: anyPaneVocabulary())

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
    ## The next message within `timeoutMs`, or none.
    let deadline = ms() + timeoutMs
    while true:
      let f = reader.next
      if f.kind == frMessage: return some(f.message)
      if f.kind == frClose: return none(NtMessage)
      let left = deadline - ms()
      if left <= 0: return none(NtMessage)
      var fds = @[conn.getFd]
      if selectRead(fds, int(left)) <= 0: return none(NtMessage)
      # One read of what is there (`Socket.recv(size)` waits for all of
      # `size`).
      var chunk = newString(4096)
      let n = posix.recv(conn.getFd, addr chunk[0], chunk.len.cint, 0'i32)
      if n <= 0: return none(NtMessage)
      reader.feed(chunk[0 ..< n])
  let hello = nextMessage(2000)
  log["hello"] = %(hello.isSome and hello.get.kind == nmHello and
                   hello.get.app == "codetracer" and hello.get.windows.len == 1)
  conn.send encode(NtMessage(kind: nmWelcome, welcomeVersion: 1, budgetMs: 50))
  for (key, id, d) in [("left", 1'u64, ntdLeft), ("right", 2'u64, ntdRight)]:
    let sent = ms()
    conn.send encode(NtMessage(kind: nmGesture, gestureId: id, gestureWindow: "w1",
                               gestureOp: ntoFocus, gestureDirection: d))
    let ans = nextMessage(50)
    log[key] = %(if ans.isSome and ans.get.kind == nmAnswer and
                    ans.get.answerId == id: $ans.get.result else: "none")
    log[key & "Ms"] = %(ms() - sent)
  # The hung app: no answer within the budget is at-edge, for the host.
  conn.send encode(NtMessage(kind: nmGesture, gestureId: 3, gestureWindow: "w1",
                             gestureOp: ntoFocus, gestureDirection: ntdRight))
  let inTime = nextMessage(50)
  log["hungInTime"] = %inTime.isSome
  let late = nextMessage(2000)
  log["hungLate"] = %(if late.isSome and late.get.kind == nmAnswer:
                        $late.get.result else: "none")
  conn.send encode(NtMessage(kind: nmEnter, enterWindow: "w1", fromSide: ntdLeft,
                             enterAlong: 32768))
  let pass = nextMessage(2000)
  log["pass"] = %(pass.isSome and pass.get.kind == nmPass and
                  pass.get.passOp == ntoFocus and pass.get.passDirection == ntdLeft)
  conn.send encode(NtMessage(kind: nmBye))
  writeFile(report, $log)
  conn.close()

# ---------------------------------------------------------------------------
# The app (the parent process)
# ---------------------------------------------------------------------------

var pending: seq[NestedEvent] = @[]
  ## Events a poll completed beyond the ones asked for: several frames can
  ## arrive in one read.

proc waitEvents(c: NestedTilingClient; want: int; timeoutMs = 2000): seq[NestedEvent] =
  ## The next `want` events, polling every 2 ms as a front end's loop does.
  let deadline = ms() + timeoutMs
  while pending.len < want and ms() < deadline and c.isOpen:
    pending.add c.poll(ms())
    if pending.len < want: sleep(2)
  let n = min(want, pending.len)
  result = pending[0 ..< n]
  pending = pending[n .. ^1]

proc drainHost(conn: Socket): tuple[messages: seq[NtMessage]; ended: bool] =
  ## The host's side: every message the app has written so far, read without
  ## waiting, and whether the app has closed its end.
  conn.getFd.setBlocking(false)
  var reader: FrameReader
  while true:
    var chunk = newString(4096)
    let n = posix.recv(conn.getFd, addr chunk[0], chunk.len.cint, 0'i32)
    if n > 0:
      reader.feed(chunk[0 ..< n])
    elif n == 0:
      result.ended = true
      break
    elif errno != EINTR:
      break    # EAGAIN: the app has written nothing more yet
  var f = reader.next
  while f.kind in {frMessage, frSkipped, frMalformed}:
    if f.kind == frMessage:
      result.messages.add f.message
    f = reader.next

suite "PLAT-98: the NESTED_TILING_SOCKET client over a real socket":

  test "no variable, or nobody listening, is no client":
    ck connectNestedTiling("codetracer", @[], path = "").isNone
    ck connectNestedTiling("codetracer", @[],
                           path = getTempDir() / "no-such-nested-tiling.sock").isNone

  test "a scripted host in another process drives every message":
    let dir = createTempDir("nested-tiling-", "")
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
    let client = connectNestedTiling("codetracer",
      @[NtWindow(handle: "w1", kind: hkXdgForeign)], path = path)
    ck client.isSome
    let c = client.get
    let welcome = c.waitEvents(1)
    ck welcome.len == 1 and welcome[0].kind == neWelcome and
       c.endpoint.budgetMs == 50
    # Two gestures, answered at once from the layout, focus on `a`.
    var acted: seq[bool] = @[]
    for _ in 0 .. 1:
      let g = c.waitEvents(1)
      doAssert g.len == 1 and g[0].kind == neGesture
      acted.add c.answer(g[0], decideGesture(layout0, a, g[0].message, settings), ms())
    ck acted == @[false, true]
    # The hung app: not reading for three budgets, then answering.
    sleep(150)
    let hung = c.waitEvents(1)
    doAssert hung.len == 1 and hung[0].kind == neGesture
    # The poll stamps it with the previous poll, before the 150 ms: the
    # gesture is late, its answer is at-edge, and the app does not act.
    ck not c.answer(hung[0], decideGesture(layout0, a, hung[0].message,
                                           settings), ms())
    let enter = c.waitEvents(1)
    ck enter.len == 1 and enter[0].kind == neEnter and
       enterTargetOf(layout0, enter[0].message, 21) == some(a)
    # The app's own focus-left from `a` is at its edge: pass it outwards.
    ck c.pass("w1", noFocus, some(dirLeft))
    let bye = c.waitEvents(1)
    ck bye.len == 1 and bye[0].kind == neBye and not c.isOpen
    var status: cint
    discard waitpid(pid, status, 0)
    let log = parseJson(readFile(report))
    checkpoint($log)
    ck log{"hello"}.getBool and log{"pass"}.getBool
    ck log{"left"}.getStr == "at-edge" and log{"right"}.getStr == "handled" and
       log{"leftMs"}.getInt <= 50 and log{"rightMs"}.getInt <= 50
    ck not log{"hungInTime"}.getBool and log{"hungLate"}.getStr == "at-edge"
    removeDir(dir)

  test "the terminal's window: the multiplexer's pane, else the X11 window, else none":
    # `terminalWindowsFromEnv`'s doc comment: a multiplexer's pane
    # (`$TMUX_PANE`) when one tiles the terminal, else the terminal
    # emulator's X11 window (`$WINDOWID`); empty when neither is known.
    let saved = [("TMUX_PANE", existsEnv("TMUX_PANE"), getEnv("TMUX_PANE")),
                 ("WINDOWID", existsEnv("WINDOWID"), getEnv("WINDOWID"))]
    putEnv("TMUX_PANE", "%7")
    putEnv("WINDOWID", "94371843")
    ck terminalWindowsFromEnv() == @[NtWindow(handle: "%7", kind: hkMuxPane)]
    delEnv("TMUX_PANE")
    ck terminalWindowsFromEnv() == @[NtWindow(handle: "94371843", kind: hkX11)]
    delEnv("WINDOWID")
    ck terminalWindowsFromEnv().len == 0
    for (name, had, value) in saved:
      if had: putEnv(name, value) else: delEnv(name)

  test "the host closing its end without bye closes the client":
    # `poll`'s doc comment: the host closing the socket is `neClosed`. From
    # then on the client is closed: later polls report nothing, and an op the
    # app would pass outwards is not sent - `pass` answers false, so the app
    # does what it does without a host.
    let dir = createTempDir("nested-tiling-eof-", "")
    let path = dir / "host.sock"
    let server = newSocket(Domain.AF_UNIX, SockType.SOCK_STREAM,
                           Protocol.IPPROTO_IP, buffered = false)
    server.bindUnix(path)
    server.listen()
    let client = connectNestedTiling("codetracer",
      @[NtWindow(handle: "w1", kind: hkXdgForeign)], path = path)
    ck client.isSome
    let c = client.get
    var conn: Socket
    server.accept(conn)
    # The host reads the app's `hello` first, so closing is an orderly end
    # of stream: closing with unread bytes resets the connection instead,
    # which `poll` reports through its read-error branch, not this one.
    let hello = drainHost(conn)
    ck hello.messages.len == 1 and hello.messages[0].kind == nmHello and
       not hello.ended
    # The host welcomes the app, then goes away without `bye`.
    conn.send encode(NtMessage(kind: nmWelcome, welcomeVersion: 1, budgetMs: 50))
    conn.close()
    let events = c.poll(1_000)
    ck events.len == 2 and events[0].kind == neWelcome and
       events[1].kind == neClosed
    ck not c.isOpen
    ck c.poll(2_000).len == 0
    # Asked only of a client that says it is closed: one that wrongly stays
    # open would wait for an answer from a host that is gone, and the case
    # has already failed on `isOpen` above.
    if not c.isOpen:
      ck not c.pass("w1", noFocus, some(dirLeft))
    server.close()
    removeDir(dir)

  test "close says bye to the host, then the client is closed":
    # `close`'s doc comment: say `bye` and close. The host reads `bye`, then
    # the end of the stream; the closed client sends and reads nothing more.
    let dir = createTempDir("nested-tiling-bye-", "")
    let path = dir / "host.sock"
    let server = newSocket(Domain.AF_UNIX, SockType.SOCK_STREAM,
                           Protocol.IPPROTO_IP, buffered = false)
    server.bindUnix(path)
    server.listen()
    let client = connectNestedTiling("codetracer",
      @[NtWindow(handle: "w1", kind: hkXdgForeign)], path = path)
    ck client.isSome
    let c = client.get
    var conn: Socket
    server.accept(conn)
    ck drainHost(conn).messages.len == 1          # the app's `hello`
    conn.send encode(NtMessage(kind: nmWelcome, welcomeVersion: 1, budgetMs: 50))
    let welcome = c.poll(1_000)
    ck welcome.len == 1 and welcome[0].kind == neWelcome and c.endpoint.isReady
    c.close()
    ck not c.isOpen
    let after = drainHost(conn)
    ck after.ended and after.messages.len == 1 and
       after.messages[0].kind == nmBye
    ck not c.pass("w1", noFocus, some(dirLeft)) and c.poll(2_000).len == 0
    conn.close()
    server.close()
    removeDir(dir)

whenEveryTestRan "assertion count":
  echo "CHECKS: ", countedAssertions
  check countedAssertions == ExpectedAssertions
