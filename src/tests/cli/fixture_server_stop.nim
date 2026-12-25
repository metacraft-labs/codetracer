## src/tests/cli/fixture_server_stop.nim
##
## Stops a test's HTTP fixture server thread without ever waiting forever.
##
## The fixture servers run `std/asynchttpserver` in a background thread whose
## loop calls `poll(20)` while a stop flag is false. A test asks the server to
## stop with a request to its `/_shutdown` route; the route answers first and
## sets the flag after the answer is written. `stopFixtureServer` sends that
## request with a finite timeout, sets the flag itself only once the request
## is over (answered or not), so that no request is left waiting for an
## answer, and joins the thread only after it has ended.

import std/[atomics, httpclient, os, strutils, typedthreads]

proc stopFixtureServer*[T](thr: var Thread[T], stop: var Atomic[bool],
                           shutdownUrl: string,
                           timeoutMs = 5000): bool =
  ## True when the server answered `shutdownUrl` with "ok" and its thread
  ## ended within `timeoutMs`; false otherwise, with the reason on stdout.
  ## A thread that has not ended is not joined, so the caller's check fails
  ## instead of hanging.
  var answered = false
  try:
    let client = newHttpClient(timeout = timeoutMs)
    try:
      let body = client.getContent(shutdownUrl)
      answered = body == "ok"
      if not answered:
        echo "the fixture server answered the shutdown request with ", body.escape
    finally:
      client.close()
  except CatchableError as e:
    echo "the shutdown request got no answer: ", e.msg
  stop.store(true)
  var waited = 0
  while running(thr) and waited < timeoutMs:
    sleep(10)
    waited += 10
  if running(thr):
    echo "the fixture server thread did not end within ", timeoutMs, " ms"
    return false
  joinThread(thr)
  answered
