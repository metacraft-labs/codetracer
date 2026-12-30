## dap_hosted_launch_test.nim
##
## Under `ct host` a page's frame goes to its tab's replay only as a request
## of that replay (`dap.hostedFrame`, applied by `onDapRawMessage` on the
## server's routing):
## - a `launch` replays the recording the server hosts for the tab and reads
##   no source on the host (`hostSourceReads` false), with nothing else the
##   page sent but `restoreLocation`; a tab with no hosted recording has its
##   `launch` dropped;
## - a request of the Backend Manager itself (`ct/start-replay`,
##   `ct/open-trace`, `ct/exec-script`, ...) is dropped, as is a frame that
##   is not a request with a string command;
## - an argument naming another replay, trace or session is removed.
## On the desktop (no server routing) every request is passed on as it is.
##
## REAL: the main process's router (`onDapRawMessage`) writing to a stand-in
## Backend Manager socket that records the frames it is given.

import std/[unittest, jsffi]

import ../index/ipc_subsystems/dap
import ../index/electron_vars
import ../index/window_routing

var checks = 0
proc counted(cond: bool) =
  inc checks
  check cond

proc jsonParse(text: cstring): JsObject {.importjs: "JSON.parse(#)".}
proc jsHas(obj: JsObject; key: cstring): bool {.importjs: "#.hasOwnProperty(#)".}
proc jsIsInteger(value: JsObject): bool {.importjs: "Number.isInteger(#)".}

var written: seq[JsObject] = @[]
var delivered: seq[JsObject] = @[]
  ## What the server routing handed to a page (`deliver`).
var backendData: proc(data: cstring) = nil
  ## The handler `setupProxyForDap` registered for the Backend Manager's data.

proc frameBody(frame: cstring): JsObject =
  let text = $frame
  var i = 0
  while i + 3 < text.len and text[i ..< i + 4] != "\r\n\r\n":
    inc i
  doAssert i + 3 < text.len, "a frame without a Content-Length header: " & text
  jsonParse(cstring(text[i + 4 .. ^1]))

let socket = newJsObject()
socket["write"] = proc(frame: cstring) =
  written.add frameBody(frame)
socket["on"] = proc(event: cstring; handler: proc(data: cstring)) =
  if event == cstring"data":
    backendData = handler
backendManagerSocket = socket
setupProxyForDap(socket)

const HostedFolder = cstring"/store/0190000000007000800000000hosted"

proc hostRouting(): ServerSessionRouting =
  ServerSessionRouting(
    requestSession: proc(pageSessionId: int): int =
      case pageSessionId
      of 1: 7
      of 2: 8
      else: -1,
    deliver: proc(sessionId: int; channel: cstring; body: JsObject) =
      delivered.add(body),
    hostedTraceFolder: proc(pageSessionId: int): cstring =
      if pageSessionId == 1: HostedFolder else: cstring"")

proc send(tab: int; command: string; arguments: JsObject) =
  let packet = newJsObject()
  packet["seq"] = 1
  packet["type"] = cstring"request"
  packet["command"] = cstring(command)
  if not arguments.isNil:
    packet["arguments"] = arguments
  packet["sessionId"] = tab
  packet["replayId"] = tab
  discard onDapRawMessage(nil, packet)

proc answer(wireSeq: int; command: string) =
  ## The Backend Manager's answer to the request it got as `wireSeq`.
  let body = newJsObject()
  body["seq"] = 1
  body["type"] = cstring"response"
  body["request_seq"] = wireSeq
  body["success"] = true
  body["command"] = cstring(command)
  doAssert not backendData.isNil, "setupProxyForDap registered no data handler"
  backendData(wrapJsonForSending(body))

proc forwarded(command: string): seq[JsObject] =
  for f in written:
    if f["command"].to(cstring) == cstring(command):
      result.add f

proc pageLaunchArguments(): JsObject =
  result = newJsObject()
  result["traceFolder"] = cstring"/srv/someone/.ssh"
  result["hostSourceReads"] = true
  result["traceFile"] = cstring"../0190000000007000800000000other/trace.ct"
  result["ctRRWorkerExe"] = cstring"/bin/sh"
  result["renameList"] = cstring"/srv/someone/renames.toml"
  result["rawDiffIndex"] = cstring"/srv/someone/diff.json"
  let location = newJsObject()
  location["line"] = 3
  result["restoreLocation"] = location

suite "a page's launch under ct host":
  setup:
    written = @[]
    installServerSessionRouting(hostRouting())

  test "replays the hosted recording, with no host reads":
    send(1, "launch", pageLaunchArguments())
    let launches = forwarded("launch")
    counted launches.len == 1
    if launches.len == 1:
      let args = launches[0]["arguments"]
      counted args["traceFolder"].to(cstring) == HostedFolder
      counted args["hostSourceReads"].to(bool) == false
      for field in ["traceFile", "ctRRWorkerExe", "renameList", "rawDiffIndex"]:
        counted not jsHas(args, cstring(field))
      counted args["restoreLocation"]["line"].to(int) == 3

  test "a launch with no arguments gets the two":
    send(1, "launch", nil)
    let launches = forwarded("launch")
    counted launches.len == 1
    if launches.len == 1:
      counted launches[0]["arguments"]["traceFolder"].to(cstring) == HostedFolder
      counted launches[0]["arguments"]["hostSourceReads"].to(bool) == false

  test "a tab with no hosted recording has its launch dropped":
    send(2, "launch", pageLaunchArguments())
    counted forwarded("launch").len == 0

  test "control: a request of the replay is passed on with its arguments":
    let args = newJsObject()
    args["depth"] = 2
    send(1, "ct/load-locals", args)
    let sent = forwarded("ct/load-locals")
    counted sent.len == 1
    if sent.len == 1:
      counted sent[0]["arguments"]["depth"].to(int) == 2
      counted sent[0]["type"].to(cstring) == cstring"request"

  test "an argument naming another replay, trace or session is removed":
    let args = newJsObject()
    args["replay-id"] = 3
    args["replayId"] = 3
    args["tracePath"] = cstring"/srv/someone/other"
    args["sessionPath"] = cstring"/srv/someone/session.toml"
    args["hostSourceReads"] = true
    args["depth"] = 2
    send(1, "ct/event-load", args)
    let sent = forwarded("ct/event-load")
    counted sent.len == 1
    if sent.len == 1:
      for field in ["replay-id", "replayId", "tracePath", "sessionPath", "hostSourceReads"]:
        counted not jsHas(sent[0]["arguments"], cstring(field))
      counted sent[0]["arguments"]["depth"].to(int) == 2

  test "a request of the Backend Manager itself is dropped":
    for command in ["ct/start-replay", "ct/stop-replay", "ct/select-replay",
                    "ct/open-trace", "ct/close-trace", "ct/trace-info",
                    "ct/exec-script", "ct/py-read-source", "ct/daemon-shutdown",
                    "ct/daemon-status", "ct/ping", "ct/install-source-view"]:
      let args = newJsObject()
      args["traceFolder"] = cstring"/srv/someone"
      send(1, command, args)
      counted forwarded(command).len == 0

  test "a frame that is not a request with a string command is dropped":
    let before = written.len
    # Sent from tab 1, which has a replay and a hosted recording, so only
    # the frame's own shape drops it.
    let noCommand = newJsObject()
    noCommand["type"] = cstring"request"
    noCommand["sessionId"] = 1
    discard onDapRawMessage(nil, noCommand)
    let numeric = newJsObject()
    numeric["type"] = cstring"request"
    numeric["command"] = 5
    numeric["sessionId"] = 1
    discard onDapRawMessage(nil, numeric)
    counted written.len == before
    # Control: the same tab's request of the replay goes.
    send(1, "ct/load-locals", nil)
    counted forwarded("ct/load-locals").len == 1

  test "an event or response from a page goes as a request, or not at all":
    let packet = newJsObject()
    packet["seq"] = 1
    packet["type"] = cstring"event"
    packet["command"] = cstring"ct/load-locals"
    packet["sessionId"] = 1
    discard onDapRawMessage(nil, packet)
    let sent = forwarded("ct/load-locals")
    counted sent.len == 1
    if sent.len == 1:
      counted sent[0]["type"].to(cstring) == cstring"request"

  test "only a number goes on as the frame's seq":
    let packet = newJsObject()
    packet["seq"] = cstring"1; other"
    packet["type"] = cstring"request"
    packet["command"] = cstring"ct/load-locals"
    packet["sessionId"] = 1
    discard onDapRawMessage(nil, packet)
    let sent = forwarded("ct/load-locals")
    counted sent.len == 1
    if sent.len == 1:
      counted not jsHas(sent[0], cstring"seq")
    # Nor a number that is not a whole one, or below zero.
    for bad in [1.5, -1.0]:
      let odd = newJsObject()
      odd["seq"] = bad
      odd["type"] = cstring"request"
      odd["command"] = cstring"ct/load-step-lines"
      odd["sessionId"] = 1
      discard onDapRawMessage(nil, odd)
    let oddSent = forwarded("ct/load-step-lines")
    counted oddSent.len == 2
    for f in oddSent:
      counted not jsHas(f, cstring"seq")
    # Control: a numeric seq goes on, as the wire seq this process gives
    # every forwarded request (a whole number, unique across sessions), and
    # the answer to that wire seq reaches the page under the seq it sent.
    send(1, "ct/load-flow", nil)
    let numbered = forwarded("ct/load-flow")
    counted numbered.len == 1
    if numbered.len == 1:
      counted jsHas(numbered[0], cstring"seq")
      counted jsIsInteger(numbered[0]["seq"])
      delivered = @[]
      answer(numbered[0]["seq"].to(int), "ct/load-flow")
      counted delivered.len == 1
      if delivered.len == 1:
        counted delivered[0]["request_seq"].to(int) == 1
        counted delivered[0]["command"].to(cstring) == cstring"ct/load-flow"

suite "the desktop":
  test "control: a launch is passed on as the desktop sent it":
    written = @[]
    installServerSessionRouting(nil)
    send(1, "launch", pageLaunchArguments())
    let launches = forwarded("launch")
    counted launches.len == 1
    if launches.len == 1:
      counted launches[0]["arguments"]["traceFolder"].to(cstring) ==
        cstring"/srv/someone/.ssh"

suite "anti-vacuity":
  test "the checks above ran":
    # Each `counted` above once, the loops by their lists' lengths, test by
    # test: 8 + 3 + 1 + 3 + 7 + 12 (the Backend Manager's commands) + 2 + 2
    # + 11 + 2.
    check checks == 51
