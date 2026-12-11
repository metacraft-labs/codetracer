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
## prefix must be those of one of the bases. Which base a download uses is
## decided by the rule every command that sends credentials follows
## (`service_origin.chooseCredentialService`): the configured one, one the
## user allowed in their own `remote.config`, or one the user confirmed for
## this download with `--confirm-base-url`.
##
## Pure and JS-safe (std/strutils, std/uri and `service_origin` only): the
## renderer and the Electron main process run `downloadBoxSubmission` on the
## box's text.
##
## URL syntax: RFC 3986 (https://www.rfc-editor.org/rfc/rfc3986) — §3.1 the
## scheme, §3.2 the authority (user information, host, port), §3.3 the path
## characters, §6.2.2.1 case-insensitive scheme and host, §6.2.3 a default
## port being the same as no port.

import std/[strutils, uri]
import service_origin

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

const
  MaxDownloadInputLen* = 2048
    ## Far longer than any share link, key or invite CodeTracer issues.
  MaxOrgSlugLen = 128
  MaxInviteTokenLen = 1024
  ExpectedShapes* = "Paste one share link " &
    "(https://<host>/<organization>/<artifact id>/download) or key " &
    "(<organization>/<artifact id>)."
  SlugChars = {'A'..'Z', 'a'..'z', '0'..'9', '_', '-'}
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
  var input = DownloadInput(text: text, origin: link.originOf)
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
  refusal("This link was issued by " & link.originOf &
    ", which is not the service ct download is configured for (" &
    (if configured.valid: configured.originOf else: linkBases[0].strip()) &
    "). To download from " & link.originOf & " anyway, run: ct download " &
    "--base-url=" & link.originOf & " --confirm-base-url --token=<token> " &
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
