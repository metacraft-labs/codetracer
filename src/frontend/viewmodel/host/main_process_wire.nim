## What the Electron renderer's facade asks the main process, on the wire.
##
## Two facade operations are served by the main process: the certificate
## facts (content ids and declared scopes) and `fs.watch`. This module is the
## one spelling of their channels and messages, shared by the renderer
## (`desktop_electron.nim`), the main process (`index/content_id_service.nim`,
## `index/renderer_fs_watch.nim`) and the content-id worker
## (`index/content_id_worker.nim`), so the ends cannot disagree.
##
## ## The certificate facts
##
## The status bar's certificate indicator asks for three content ids (W, H
## and S) and the repository's declared scopes on every refresh. Computing
## them reads every tracked file through git, so the desktop computes them in
## a node worker thread of the MAIN process (`index/content_id_service.nim`,
## `index/content_id_worker.nim`): neither the renderer's thread, which is
## the UI, nor main's event loop, which answers every other IPC request,
## waits for git. This module's half below is what crosses those two hops.
##
## A request names what to compute; an answer is a `PlatformOutcome` in JSON,
## its value in `endpoint_codec`'s encoding (the encoding `ct host`'s
## `vcs.contentId` already uses), and carries the request's `id` back.
##
## Failures are values on every hop. An answer that cannot be decoded is a
## `pkTransport` outcome, never a raise, so a caller always settles.

import std/json

import ../platform/outcome
import ../platform/vcs
import ../platform/endpoint_codec
import ../platform/endpoint_protocol

const
  ContentIdChannel* = "CODETRACER::content-id"
    ## Renderer -> main: `{id, request}`, `request` being `encodeRequest`'s
    ## JSON text for an `OpContentId` request.
  ContentIdReceivedChannel* = "CODETRACER::content-id-received"
    ## Main -> the renderer that asked: `{id, outcome}`, `outcome` being the
    ## outcome's JSON text.
  DeclaredScopesChannel* = "CODETRACER::declared-scopes"
    ## Renderer -> main: `{id, request}`, for an `OpDeclaredScopes` request.
  DeclaredScopesReceivedChannel* = "CODETRACER::declared-scopes-received"
    ## Main -> the renderer that asked: `{id, outcome}`.

  FsWatchChannel* = "CODETRACER::fs-watch"
    ## Renderer -> main: `{handle, path, recursive}`.
  FsUnwatchChannel* = "CODETRACER::fs-unwatch"
    ## Renderer -> main: `{handle}`.
  FsWatchEventChannel* = "CODETRACER::fs-watch-event"
    ## Main -> the renderer that asked: `{handle, kind, path}`, `kind` an
    ## `FsWatchEventKind` by name.

  # The session list's Agent Harbor feed (manager decision D92): the main
  # process follows the server once for every window
  # (`index/agent_harbor_follower.nim`), and each window's
  # `HostFedDataSource` is fed what it subscribed to.
  AgentHarborSubscribeChannel* = "CODETRACER::agent-harbor-subscribe"
    ## Renderer -> main: `{}`. The window follows the feed from now on; main
    ## answers on `AgentHarborServerChannel`.
  AgentHarborLoadChannel* = "CODETRACER::agent-harbor-load"
    ## Renderer -> main: `{loadId, pageSize}`, the window's own load id.
  AgentHarborUnsubscribeChannel* = "CODETRACER::agent-harbor-unsubscribe"
    ## Renderer -> main: `{}`. The window stops following.
  AgentHarborServerChannel* = "CODETRACER::agent-harbor-server"
    ## Main -> the window that subscribed: `{found, label, reason}`, which
    ## server the app follows, or why there is none.
  AgentHarborMessageChannel* = "CODETRACER::agent-harbor-message"
    ## Main -> each subscribed window: `{text}`, one `HostMessage` as
    ## `encodeHostMessage` writes it.
  AgentHarborFollowChannel* = "CODETRACER::agent-harbor-session-follow"
    ## Renderer -> main: `{sessionId, follow, alreadyRead}`. The window
    ## follows one session's activity (an opened Agent Harbor tab), under
    ## its own follow id; the session's messages come to it alone, on
    ## `AgentHarborMessageChannel`.
  AgentHarborUnfollowChannel* = "CODETRACER::agent-harbor-session-unfollow"
    ## Renderer -> main: `{sessionId, follow}`. The window stops that follow.
  # The inbox (CTF-M7) over the same follower: one walk per user, so a
  # step taken in one window is followed by every other through the inbox
  # stream; reads and presses are answered on `AgentHarborMessageChannel`
  # to the window that asked, under its own id.
  AgentHarborInboxFollowChannel* = "CODETRACER::agent-harbor-inbox-follow"
    ## Renderer -> main: `{}`. The follower follows the inbox stream (once
    ## for the app); its messages reach every subscribed window.
  AgentHarborInboxReadChannel* = "CODETRACER::agent-harbor-inbox-read"
    ## Renderer -> main: `{loadId, cursorName}`, the window's own read id.
  AgentHarborInboxPostChannel* = "CODETRACER::agent-harbor-inbox-post"
    ## Renderer -> main: `{postId, cursorName, direction, expectedVersion,
    ## landedOn}`: one press, `direction` "next" or "prev", `landedOn` ""
    ## when the press waits for its answer.
  AgentHarborActionChannel* = "CODETRACER::agent-harbor-action"
    ## Renderer -> main: `{text}`, one operator action's request as
    ## `encodeActionRequest` writes it (CTF-M13): built by the window with no
    ## server and no key, under the window's own id. Main sends it with the
    ## server's key and answers that window alone with `hmActionAnswer` on
    ## `AgentHarborMessageChannel`.

  OpContentId* = "content-id"
  OpDeclaredScopes* = "declared-scopes"
    ## The `op` of a request to the worker.

type
  ContentIdRequest* = object
    ## One question for the worker. `op` is `OpContentId` or
    ## `OpDeclaredScopes`; the other fields are what that operation takes.
    op*: string
    repository*: string
    state*: VcsBlobSource
    algorithm*: string
    scope*: seq[string]
    tempRoot*: string
      ## Where the recipe's temporary index directories go; empty for the
      ## worker's `os.tmpdir()`. `ct host`'s endpoint passes its own.

proc encodeRequest*(request: ContentIdRequest): JsonNode =
  result = %*{"op": request.op, "repository": request.repository}
  if request.tempRoot.len > 0:
    result["tempRoot"] = %request.tempRoot
  if request.op == OpContentId:
    result["state"] = encodeVcsBlobSource(request.state)
    result["algorithm"] = %request.algorithm
    result["scope"] = jstrArray(request.scope)

proc requestText*(request: ContentIdRequest): string =
  ## `encodeRequest` as the text a message carries.
  $encodeRequest(request)

proc decodeRequest*(node: JsonNode): ContentIdRequest =
  ## Raises `ProtocolError` (or a JSON error) for a malformed request; the
  ## worker answers that as a failure for the request's `id`.
  result.op = jstr(node, "op")
  result.repository = jstr(node, "repository")
  result.tempRoot = jstr(node, "tempRoot")
  if result.op == OpContentId:
    result.state = decodeVcsBlobSource(jrequire(node, "state"))
    result.algorithm = jstr(node, "algorithm")
    result.scope = jstrSeq(node, "scope")
  elif result.op != OpDeclaredScopes:
    raise newException(ProtocolError, "unknown content-id operation `" &
      result.op & "`")

proc encodeOutcome*[T](outcome: PlatformOutcome[T];
                       encode: proc(value: T): JsonNode): JsonNode =
  if outcome.ok:
    %*{"ok": true, "value": encode(outcome.value)}
  else:
    %*{"ok": false, "kind": errorKindName(outcome.error.kind),
       "message": outcome.error.message, "detail": outcome.error.detail}

proc decodeOutcome*[T](node: JsonNode;
                       decode: proc(node: JsonNode): T): PlatformOutcome[T] =
  ## The outcome `encodeOutcome` wrote, or a `pkTransport` failure naming
  ## what was wrong with it.
  try:
    if node.isNil or node.kind != JObject:
      return failed[T](pkTransport, "the content-id answer is not an object")
    if jbool(node, "ok"):
      return succeeded(decode(jrequire(node, "value")))
    failed[T](parseErrorKind(jstr(node, "kind")), jstr(node, "message"),
              jstr(node, "detail"))
  except:
    # Bare: on the JS backend `JSON.parse` throws a JS `SyntaxError`,
    # which a typed arm re-throws.
    failed[T](pkTransport, "the content-id answer could not be read",
              getCurrentExceptionMsg())

proc encodeContentIdOutcome*(outcome: PlatformOutcome[VcsContentId]): string =
  $encodeOutcome(outcome, proc(value: VcsContentId): JsonNode =
    encodeVcsContentId(value))

proc decodeContentIdOutcome*(text: string): PlatformOutcome[VcsContentId] =
  var node: JsonNode = nil
  try:
    node = parseJson(text)
  except:
    # Bare: on the JS backend `JSON.parse` throws a JS `SyntaxError`,
    # which a typed arm re-throws.
    return failed[VcsContentId](pkTransport,
      "the content-id answer is not JSON", getCurrentExceptionMsg())
  decodeOutcome(node, proc(n: JsonNode): VcsContentId = decodeVcsContentId(n))

proc encodeDeclaredScopesOutcome*(
    outcome: PlatformOutcome[VcsDeclaredScopes]): string =
  $encodeOutcome(outcome, proc(value: VcsDeclaredScopes): JsonNode =
    encodeVcsDeclaredScopes(value))

proc decodeDeclaredScopesOutcome*(
    text: string): PlatformOutcome[VcsDeclaredScopes] =
  var node: JsonNode = nil
  try:
    node = parseJson(text)
  except:
    # Bare: on the JS backend `JSON.parse` throws a JS `SyntaxError`,
    # which a typed arm re-throws.
    return failed[VcsDeclaredScopes](pkTransport,
      "the declared-scopes answer is not JSON", getCurrentExceptionMsg())
  decodeOutcome(node, proc(n: JsonNode): VcsDeclaredScopes =
    decodeVcsDeclaredScopes(n))
