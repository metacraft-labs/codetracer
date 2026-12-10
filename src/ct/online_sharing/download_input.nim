## download_input.nim — the link or key `ct download` is given, read as ONE
## value and checked before anything is fetched.
##
## What to download is named in one of three shapes:
##
## * a share link, `https://<host>[/<prefix>]/<organization>/<artifact id>[/download]`
##   (the path `artifact.parseArtifactShareUrl` reads);
## * a key, `<organization>/<artifact id>`, which names no host;
## * a collaboration invite, `https://<host>[/<prefix>]/collab/join/<token>`
##   (the path `collab_invite_url.parseCollabInviteUrl` reads).
##
## The text is one value from its first character to its last. Whitespace
## inside it, control characters, a leading `-`, or a character that no such
## link contains are refused rather than split or skipped. That is what lets
## the desktop app hand the download box's text to `ct download` as the
## single argument `--url=<text>` (`downloadCommandArgs`), with nothing in it
## read as an option, and what makes the box and `ct download` agree about
## what the text means.
##
## Which service a link belongs to is checked when the caller names the
## configured service (`linkBases`): the link's scheme, host, port and path
## prefix must be those of one of the bases. `pinBaseUrl` decides which base a
## download uses — the configured one, unless the user explicitly confirmed
## another one.
##
## Pure and JS-safe (std/strutils and std/uri only): the
## renderer and the Electron main process run `downloadBoxSubmission` on the
## box's text.
##
## URL syntax: RFC 3986 (https://www.rfc-editor.org/rfc/rfc3986) — §3.1 the
## scheme, §3.2 the authority (user information, host, port), §3.3 the path
## characters, §6.2.2.1 case-insensitive scheme and host, §6.2.3 a default
## port being the same as no port.

import std/[strutils, uri]

type
  DownloadInputKind* = enum
    dikShareLink   ## `https://<host>/<organization>/<artifact id>[/download]`
    dikKey         ## `<organization>/<artifact id>`
    dikInviteLink  ## `https://<host>/collab/join/<token>`

  DownloadInput* = object
    kind*: DownloadInputKind
    text*: string
      ## The accepted text, trimmed: the ONE value handed on.
    origin*: string
      ## A link's `scheme://host[:port]`, lower-cased and without a default
      ## port; "" for a key.
    orgSlug*: string
    artifactId*: string
    inviteToken*: string
      ## A collaboration invite's token, percent-decoded the way
      ## `parseCollabInviteUrl` decodes it.

  DownloadInputCheck* = object
    ok*: bool
    input*: DownloadInput
      ## Set only when `ok`.
    error*: string
      ## Why the text was refused, in words the user is shown.

  ServiceBase = object
    ## A base URL taken apart for comparison (`parseServiceBase`).
    valid: bool
    scheme, host, port: string
    path: seq[string]

const
  MaxDownloadInputLen* = 2048
    ## Far longer than any share link, key or invite CodeTracer issues.
  MaxOrgSlugLen = 128
  MaxInviteTokenLen = 1024
  ExpectedShapes* = "Paste one share link " &
    "(https://<host>/<organization>/<artifact id>/download) or key " &
    "(<organization>/<artifact id>)."
  LinkChars = {'A'..'Z', 'a'..'z', '0'..'9', '-', '.', '_', '~', ':', '/',
    '!', '$', '&', '\'', '(', ')', '*', '+', ',', ';', '=', '%'}
    ## RFC 3986's unreserved, sub-delims, `:`, `/` and `%` — every character
    ## a share link, key or invite can contain. `?`, `#`, `@`, `[`, `]` and
    ## `\` are not in it: CodeTracer's links carry no query, fragment, user
    ## information or IP-literal host.
  SlugChars = {'A'..'Z', 'a'..'z', '0'..'9', '_', '-'}
  HostChars = {'a'..'z', '0'..'9', '.', '-'}
    ## A host name after lower-casing (no percent-encoding, no IP literal).
  TokenChars = {'A'..'Z', 'a'..'z', '0'..'9', '-', '.', '_', '~', '%', '+',
    '!', '$', '&', '\'', '(', ')', '*', ',', ';', '=', ':'}
    ## An invite token as `encodeUrl` writes it (RFC 3986 pchar without `@`).

proc refusal(reason: string): DownloadInputCheck =
  DownloadInputCheck(ok: false, error: reason & " " & ExpectedShapes)

proc isOrgSlug(s: string): bool =
  s.len in 1 .. MaxOrgSlugLen and s[0] != '-' and s.allCharsInSet(SlugChars)

proc isArtifactIdText(s: string): bool =
  ## A UUID in its 8-4-4-4-12 hexadecimal form, in either case — the shape
  ## of every artifact id a share link has carried (UUIDv7 since M-REC-8).
  if s.len != 36:
    return false
  for i, ch in s:
    if i in [8, 13, 18, 23]:
      if ch != '-':
        return false
    elif ch notin HexDigits:
      return false
  true

proc defaultPort(scheme: string): string =
  case scheme
  of "https": "443"
  of "http": "80"
  else: ""

proc parseServiceBase(url: string): ServiceBase =
  ## `url` taken apart into its lower-cased scheme and host, its port (empty
  ## for the scheme's default) and its path segments; `valid` is false for
  ## anything that is not a plain `http(s)://host[:port][/path]`.
  let text = url.strip()
  if text.len == 0 or not text.allCharsInSet(LinkChars) or
      "://" notin text:
    return
  let parsed = parseUri(text)
  result.scheme = parsed.scheme.toLowerAscii()
  result.host = parsed.hostname.toLowerAscii()
  if result.scheme notin ["http", "https"] or result.host.len == 0 or
      not result.host.allCharsInSet(HostChars) or
      result.host[0] in {'.', '-'} or result.host[^1] in {'.', '-'} or
      parsed.username.len > 0 or parsed.password.len > 0:
    return
  result.port = parsed.port
  if result.port.len > 0:
    if result.port.len > 5 or not result.port.allCharsInSet(Digits) or
        parseInt(result.port) notin 1 .. 65535:
      return
    if result.port.strip(trailing = false, chars = {'0'}) ==
        defaultPort(result.scheme):
      result.port = ""
    else:
      result.port = $parseInt(result.port)
  for segment in parsed.path.split('/'):
    if segment.len > 0:
      result.path.add segment
  result.valid = true

proc origin(base: ServiceBase): string =
  base.scheme & "://" & base.host &
    (if base.port.len > 0: ":" & base.port else: "")

proc sameServiceBase*(a, b: string): bool =
  ## Whether `a` and `b` name the same service: the same scheme, host, port
  ## (a default port counting as none) and path, compared the way RFC 3986
  ## §6.2.2 and §6.2.3 compare them. A base that is not a plain
  ## `http(s)://host[:port][/path]` is the same as nothing.
  let x = parseServiceBase(a)
  let y = parseServiceBase(b)
  x.valid and y.valid and x.scheme == y.scheme and x.host == y.host and
    x.port == y.port and x.path == y.path

proc checkTextShape(text: string): string =
  ## The refusal for text that cannot be ONE link or key, or "".
  if text.len == 0:
    return "Nothing was pasted."
  if text.len > MaxDownloadInputLen:
    return "The text is longer than any share link or key."
  for ch in text:
    if ch in Whitespace:
      return "The text contains spaces or line breaks, so it is more " &
        "than one link or key."
    if ch < ' ' or ch == '\x7F':
      return "The text contains control characters."
  if text[0] == '-':
    return "A share link or key does not start with '-'."
  for ch in text:
    if ch notin LinkChars:
      return (if ch.ord < 0x80: "The text contains '" & $ch &
                "', which no share link or key contains."
              else: "The text contains characters that no share link or " &
                "key contains.")
  ""

proc checkKey(text: string): DownloadInputCheck =
  let parts = text.split('/')
  if parts.len != 2 or not isOrgSlug(parts[0]):
    return refusal("This is neither a share link nor a key.")
  if not isArtifactIdText(parts[1]):
    return refusal("'" & parts[1] & "' is not an artifact id.")
  DownloadInputCheck(ok: true, input: DownloadInput(kind: dikKey, text: text,
    orgSlug: parts[0], artifactId: parts[1]))

proc readLinkPath(segments: openArray[string];
    input: var DownloadInput): string =
  ## Fill `input` from a link's path after the service's prefix: either
  ## `<organization>/<artifact id>[/download]` or `collab/join/<token>`.
  ## Returns the refusal, or "".
  if segments.len == 3 and segments[0] == "collab" and segments[1] == "join":
    let token = segments[2]
    if token.len == 0 or token.len > MaxInviteTokenLen or
        not token.allCharsInSet(TokenChars):
      return "The invite in this link is not valid."
    input.kind = dikInviteLink
    input.inviteToken = decodeUrl(token)
    return ""
  if segments.len notin 2 .. 3 or
      (segments.len == 3 and segments[2].toLowerAscii() != "download") or
      not isOrgSlug(segments[0]):
    return "This link is not a share link: its path is not " &
      "/<organization>/<artifact id>/download."
  if not isArtifactIdText(segments[1]):
    return "'" & segments[1] & "' is not an artifact id."
  input.kind = dikShareLink
  input.orgSlug = segments[0]
  input.artifactId = segments[1]
  ""

proc checkLink(text: string, linkBases: openArray[string]): DownloadInputCheck =
  let link = parseServiceBase(text)
  if not link.valid:
    let scheme = text.split("://")[0].toLowerAscii()
    if scheme notin ["http", "https"]:
      return refusal("Share links start with https://.")
    return refusal("The host name in this link is not valid.")
  var input = DownloadInput(text: text, origin: link.origin)
  if linkBases.len == 0:
    # No service named: the shape alone. The configured service is checked
    # where it is known — by `ct download`.
    if link.scheme != "https":
      return refusal("Share links start with https://.")
    # The service's path prefix is unknown here, so the link's path is read
    # from its end: `.../<organization>/<artifact id>[/download]` or
    # `.../collab/join/<token>`.
    var lastError = ""
    for tail in [3, 2]:
      if link.path.len >= tail:
        var candidate = input
        let problem = readLinkPath(link.path[^tail .. ^1], candidate)
        if problem.len == 0:
          for prefixSegment in link.path[0 ..< link.path.len - tail]:
            if not prefixSegment.allCharsInSet(SlugChars + {'.', '~'}):
              return refusal("This link is not a share link.")
          return DownloadInputCheck(ok: true, input: candidate)
        if lastError.len == 0:
          lastError = problem
    return refusal(if lastError.len > 0: lastError
                   else: "This link is not a share link.")
  for baseText in linkBases:
    let base = parseServiceBase(baseText)
    if not base.valid or base.scheme != link.scheme or
        base.host != link.host or base.port != link.port or
        link.path.len < base.path.len or
        link.path[0 ..< base.path.len] != base.path:
      continue
    let problem = readLinkPath(link.path[base.path.len .. ^1], input)
    if problem.len > 0:
      return refusal(problem)
    return DownloadInputCheck(ok: true, input: input)
  let configured = parseServiceBase(linkBases[0])
  refusal("This link was issued by " & link.origin &
    ", which is not the service ct download is configured for (" &
    (if configured.valid: configured.origin else: linkBases[0].strip()) &
    "). To download from " & link.origin & " anyway, run: ct download " &
    "--base-url=" & link.origin & " --confirm-base-url --token=<token> " &
    "--url=" & text)

proc checkDownloadInput*(text: string,
    linkBases: openArray[string] = []): DownloadInputCheck =
  ## Read `text` as ONE share link, key or invite.
  ##
  ## Surrounding whitespace (a paste's trailing newline) is trimmed; anything
  ## else that cannot be part of one link or key is refused. With
  ## `linkBases` — the configured API base and the origin its share links are
  ## issued on — a link must have been issued on one of them; without, any
  ## https link of the right shape is accepted and the service is checked
  ## later, by `ct download`.
  let trimmed = text.strip()
  let shapeProblem = checkTextShape(trimmed)
  if shapeProblem.len > 0:
    return refusal(shapeProblem)
  if "://" in trimmed:
    checkLink(trimmed, linkBases)
  elif ':' in trimmed:
    refusal("Share links start with https://.")
  else:
    checkKey(trimmed)

proc downloadBoxSubmission*(text: string): DownloadInputCheck =
  ## The welcome screen's "Download URL or key" box: ONE share link or key.
  ## Run by the renderer when Download is pressed and again by the main
  ## process on what it receives, before `ct download` is started.
  result = checkDownloadInput(text)
  if result.ok and result.input.kind == dikInviteLink:
    return refusal("This is a collaboration invite, which the download " &
      "box does not open.")

proc downloadCommandArgs*(input: DownloadInput): seq[string] =
  ## The `ct download` argument vector for an accepted value: the value is
  ## ONE argument, given to `--url`, so nothing in it is read as an option.
  @["download", "--url=" & input.text]

proc pinBaseUrl*(configuredBase, requestedBase: string,
    confirmed: bool): tuple[baseUrl: string, otherService: bool,
    error: string] =
  ## The API base a download uses.
  ##
  ## The configured one (`CODETRACER_REMOTE_BASE_URL`, else `remote.config`,
  ## else the default) is what the stored sign-in token belongs to. A
  ## requested base (`--base-url`) that names the same service is accepted;
  ## a different one is used only when the user confirmed it explicitly
  ## (`--confirm-base-url`), and refused otherwise — before any request is
  ## made. `otherService` says that a confirmed different one was chosen:
  ## it is sent only an explicit `--token`, never the stored one
  ## (`download.downloadToken`).
  let requested = requestedBase.strip()
  if requested.len == 0 or sameServiceBase(requested, configuredBase):
    return (configuredBase, false, "")
  if confirmed:
    return (requested, true, "")
  ("", false, "ct download uses the service it is configured for (" &
    configuredBase.strip() & "), and '" & requested &
    "' is a different one. To download from it, add --confirm-base-url " &
    "and a --token for it; to use it for every download, set " &
    "CODETRACER_REMOTE_BASE_URL.")
