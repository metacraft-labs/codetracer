## `ct login`'s own half of the browser sign-in: what a browser gets back when it
## returns with the token.
##
## No mocks: a real listener in a thread, and this test as the browser, which
## keeps its connection open until it has the answer, as browsers do.
##
## Run with:
##   LD_LIBRARY_PATH="$CT_LD_LIBRARY_PATH:$LD_LIBRARY_PATH" \
##     nim r --hints:off --warnings:off --mm:refc --threads:on -d:ssl -d:useOpenssl3 \
##       src/ct/online_sharing/authenticate_test.nim

import std/[net, os, strutils, unittest]
import ./authenticate, ./remote_config

const Base = "http://127.0.0.1:9"

let scratch = getTempDir() / ("ct-login-test-" & $getCurrentProcessId())
removeDir(scratch)
createDir(scratch)

var ports: Channel[int]
var ended: Channel[string]
ports.open()
ended.open()

proc signIn(configFile: string) {.thread.} =
  {.cast(gcsafe).}:
    try:
      let server = newSocket()
      defer: server.close()
      server.bindAddr(Port(0), "127.0.0.1")
      server.listen()
      ports.send(server.getLocalAddr()[1].int)
      server.awaitToken(initRemoteConfig(configFile), Base)
      ended.send("")
    except CatchableError as e:
      ended.send(e.msg)

proc connected(port: int): Socket =
  result = newSocket()
  result.connect("127.0.0.1", Port(port), timeout = 5_000)

proc answerTo(browser: Socket, path: string): string =
  ## Asks and reads until the listener closes, or "" when nothing comes.
  browser.send("GET " & path & " HTTP/1.1\r\nHost: 127.0.0.1\r\nAccept: */*\r\n\r\n")
  try:
    while true:
      let piece = browser.recv(1, timeout = 6_000)
      if piece.len == 0: break
      result.add piece
  except TimeoutError: discard

proc redirect(status: string): string =
  "HTTP/1.1 302 Found\r\nLocation: " & Base & "/auth/desktop/result?status=" & status &
    "\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"

template signingIn(name: string, body: untyped) =
  let config {.inject.} = scratch / name
  var thread: Thread[string]
  createThread(thread, signIn, config)
  let port {.inject.} = ports.recv()
  body
  joinThread(thread)
  let error {.inject.} = ended.recv()

suite "ct login — the browser's return":
  test "a browser that waits for the answer is sent to the success page":
    signingIn("token"):
      let browser = connected(port)
      let answer = browser.answerTo("/?desktop-cli-token=a%2Bb")
      browser.close()
    check answer == redirect("success")
    check error == ""
    check initRemoteConfig(config).getBearerToken() == "a+b"

  test "a spare connection that says nothing doesn't end the sign-in":
    signingIn("spare"):
      let spare = connected(port)
      let closed = connected(port)
      closed.close()
      let browser = connected(port)
      let answer = browser.answerTo("/?desktop-cli-token=t")
      browser.close()
      spare.close()
    check answer == redirect("success")
    check error == ""
    check initRemoteConfig(config).getBearerToken() == "t"

  test "a return without a token goes to the error page and saves nothing":
    signingIn("none"):
      let browser = connected(port)
      let answer = browser.answerTo("/?other=t")
      browser.close()
    check answer == redirect("error")
    check "no token" in error
    check not fileExists(config)

removeDir(scratch)
