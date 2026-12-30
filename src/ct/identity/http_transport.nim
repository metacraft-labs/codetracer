## THE ONE MODULE IN `ct` THAT OPENS A SOCKET TO AN ISSUER.
##
## `viewmodel/identity/` is pure by design and says so in every header: it
## parses a discovery document, classifies a poll response and verifies a
## signature, and it must not be handed something that can fetch. `session.nim`
## gives the reason — *"a module that can await can be handed something that
## fetches, and this one must not be"* — and `device_grant.nim` repeats it for
## the polling loop. So the network lives here, outside that directory, and the
## pure modules are driven from `oidc.nim` next door.
##
## ## Why this is not in nim-everywhere
##
## `nim_everywhere/http.nim` already defines `HttpAsyncTransport`, implements
## it over `fetch` on the JS target, and on native returns a future that fails
## with *"native fetch transport is not attached"*. That sentence is an
## invitation, not a gap: the native arm is left to the consumer because the
## right client depends on the consumer's async backend, and nim-everywhere
## supports three (`asyncdispatch`, `chronos`, `none`). Attaching one there
## would decide chronos policy for every other consumer of that library.
##
## `ct` is `asyncdispatch`, so this attaches `bounded_http.boundedRequestAsync`,
## which is `std/asynchttpclient` with limits: it follows no redirect (a 3xx
## is the issuer's answer, returned as it is, so a request body such as a
## refresh token is never sent on to another URL), keeps at most
## `MaxIssuerAnswerBytes` of an answer, and gives the exchange one deadline,
## from connecting to the end of the answer.
##
## ## The CA file is a PARAMETER, and there is no environment variable
##
## A local issuer is served by a development CA that no system trust store
## carries, so a test run has to name that CA. It is a proc argument, threaded
## from the composition root, for the same reason `device_grant.selectFlow`
## takes a measurement and not a setting: an environment variable that changes
## which certificates are trusted is one line from one that trusts all of them,
## and the two are indistinguishable to a reviewer reading the call site.
## `ci/test/identity-no-escape-hatch.sh` asserts the identity modules read no
## environment; this module is held to the same rule by inspection, and
## `oidc_test.nim` asserts it mechanically.
##
## The issuer's certificate must chain to that CA (or the system's store)
## and name the issuer's host; `boundedRequestAsync` checks both during the
## handshake, before any of the request is sent, with one context per host and
## CA file in each thread.
##
## There is deliberately **no** "skip verification" argument. A caller that
## needs a private CA passes its certificate; a caller that wants no
## verification has to write that itself, in the open.

import std/[asyncdispatch, httpclient, strutils, uri]
import ../utilities/bounded_http
import nim_everywhere/http
import nim_everywhere/platform
import nim_everywhere/async_compat

const
  DefaultRequestTimeoutMs* = 20_000
    ## Long enough for a slow issuer, short enough that a device-grant poll
    ## cannot outlive its own interval. RFC 8628's default interval is 5s, so a
    ## request that hung for a minute would stack polls. It bounds the
    ## exchange from connecting to the end of the answer (resolving the
    ## issuer's name is a blocking call it does not bound).

  MaxIssuerAnswerBytes* = MaxSmallAnswerBytes
    ## The largest 2xx answer kept: a discovery document, a key set or a token
    ## grant is a few kilobytes. Of an error answer only the first
    ## `MaxErrorTextBytes` are kept.

  TransportFailureStatus* = 599
    ## What `fetchHttp`'s JS arm answers when the fetch itself fails, reused
    ## here so that a caller distinguishing "the issuer said no" from "the
    ## issuer was not reached" reads the same number on both backends. It is
    ## outside the HTTP status space on purpose.

func toStdMethod(m: platform.HttpMethod): httpclient.HttpMethod =
  ## nim-everywhere's four verbs onto `std/httpclient`'s enum. An exhaustive
  ## `case` rather than a name lookup, so adding a verb there is a compile
  ## error here rather than a runtime surprise.
  case m
  of hmGet: httpclient.HttpGet
  of hmPost: httpclient.HttpPost
  of hmPut: httpclient.HttpPut
  of hmDelete: httpclient.HttpDelete

func failureSentence*(url, error: string; timeoutMs: int): string =
  ## What went wrong and what to do, for the person who typed the command.
  ## `error` is the exception's text: an asynchronous one carries its
  ## traceback in the message, and only its first line is ever used.
  let u = parseUri(url)
  let address = u.scheme & "://" & u.hostname &
    (if u.port.len > 0: ":" & u.port else: "")
  var first = error.strip()
  let lineEnd = first.find({'\r', '\n'})
  if lineEnd >= 0: first.setLen lineEnd
  let e = first.toLowerAscii()
  func has(words: varargs[string]): bool =
    for w in words:
      if w in e: return true
    false
  if has("ssl/tls ca certificate"):
    # Raised before connecting: this computer's own list is the problem.
    address & " was not contacted: the certificates to check it against could " &
      "not be loaded. Check the CA file given with --licensing-ca-file, or " &
      "this computer's CA certificates"
  elif has("certificate"):
    address & " did not prove who it is: its certificate was not accepted, so " &
      "nothing was sent to it. Check this computer's date and whether a proxy " &
      "or network filter answers in its place"
  elif has("refused"):
    address & " could not be reached: connection refused. Check your network " &
      "connection and try again"
  elif has("name or service not known", "name resolution", "no address associated",
           "nodename nor servname", "no such host", "host not found", "not known"):
    address & " could not be reached: the name " & u.hostname & " was not found. " &
      "Check your network connection and try again"
  elif has("unanswered", "timed out", "timeout", "within", "deadline"):
    address & " did not answer within " & $((timeoutMs + 999) div 1000) &
      " seconds. Check your network connection and try again"
  else:
    address & " could not be reached: " & first

proc performRequest(request: HttpRequest; caFile: string;
                    timeoutMs: int): Future[HttpResponse] {.async.} =
  ## ONE REQUEST, AND IT NEVER RAISES.
  ##
  ## Every failure — DNS, TLS, refused connection, timeout — comes back as a
  ## `TransportFailureStatus` response whose body is a sentence
  ## (`failureSentence`). The
  ## callers are `oidc.nim`'s discovery and poll loops, and a raised exception
  ## there would have to be caught at every one of them or it would abort a
  ## polling loop that RFC 8628 requires to continue. `PlatformOutcome`'s
  ## header makes the same argument for the facade: errors cross a transport
  ## boundary as values.
  ##
  ## A redirect, and any other status a server sends, comes back as that
  ## status; an answer over its limit comes back as a `TransportFailureStatus`
  ## whose body names the limit.
  var headers = newHttpHeaders()
  for h in request.headers:
    headers[h.name] = h.value

  try:
    # The headers go with this one request, not with a client that could
    # carry them anywhere else.
    let reply = await boundedRequestAsync(request.url, MaxIssuerAnswerBytes,
      httpMethod = toStdMethod(request.httpMethod), body = request.body,
      headers = headers, deadlineMs = timeoutMs, caFile = caFile)
    var outHeaders: seq[HttpHeader]
    for name, value in reply.headers.pairs:
      outHeaders.add header(name, value)
    return response(reply.code, reply.body, outHeaders)
  except CatchableError as err:
    return response(TransportFailureStatus,
      failureSentence(request.url, err.msg, timeoutMs))

proc newIssuerHttpTransport*(caFile = ""; timeoutMs = DefaultRequestTimeoutMs
                            ): HttpAsyncTransport =
  ## The transport `oidc.nim` drives. `caFile` empty means the system trust
  ## store, which is what a production build passes.
  proc(request: HttpRequest): PlatformFuture[HttpResponse] =
    performRequest(request, caFile, timeoutMs)

func isTransportFailure*(reply: HttpResponse): bool =
  ## "The issuer was not reached", as distinct from "the issuer said no".
  ## `oidc.nim` reports the two differently, because a network fault during a
  ## device-grant poll is a reason to keep polling and a 400 is not.
  reply.status == TransportFailureStatus
