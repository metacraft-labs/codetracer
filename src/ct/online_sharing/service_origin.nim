## service_origin.nim — which service a request goes to, and the ONE rule for
## where CodeTracer sends credentials.
##
## A credential is anything that lets a service act for the user: the sign-in
## `ct login` stores in `remote.config`, a `--token`, the CI token
## (`CODETRACER_TOKEN`), a shared trace's control id. Every command that sends
## one asks `chooseCredentialService` where it may go before it opens a
## connection (through `remote_config.credentialServiceFor`, which reads the
## user's settings), and sends it only to:
##
## * the CONFIGURED service: `CODETRACER_REMOTE_BASE_URL`, else the base the
##   user's own `remote.config` names, else the default
##   (https://api.codetracer.com). A requested base (`--base-url`) on the same
##   origin is that service;
## * a service the user ALLOWED in their own `remote.config`, under
##   `CodeTracer-Allowed-Remote-Urls` (`AllowedRemoteUrlsKey`). The list is
##   read from that file only — never from a repository's `.config.yaml` or
##   the command line, which can name a service but cannot vouch for it;
## * for `ct download` only, a different service the user confirmed for that
##   one run (`--confirm-base-url`, `crConfirmedOnce`). Such a service is sent
##   only a credential given on the same command line, never the stored
##   sign-in (`storedSignInMayGo`).
##
## Anything else is refused before any request is made, with a message that
## names the origin and says how to allow it.
##
## Services are compared by ORIGIN — scheme, host and port (RFC 6454 §4,
## https://www.rfc-editor.org/rfc/rfc6454#section-4), the scheme and host
## without case and a scheme's default port counting as none (RFC 3986
## §6.2.2–6.2.3, https://www.rfc-editor.org/rfc/rfc3986#section-6.2.2). A
## request goes to an origin; a path on it does not change which server
## receives what is sent.
##
## Pure and JS-safe (std/strutils and std/uri only): `download_input`, which
## the desktop app also runs, reads share links with the same parser.

import std/[strutils, uri]

const
  AllowedRemoteUrlsKey* = "CodeTracer-Allowed-Remote-Urls"
    ## The `remote.config` key listing the services, besides the configured
    ## one, that may be sent credentials: base URLs or origins separated by
    ## commas or spaces. The key may be written on several lines.
  LinkChars* = {'A'..'Z', 'a'..'z', '0'..'9', '-', '.', '_', '~', ':', '/',
    '!', '$', '&', '\'', '(', ')', '*', '+', ',', ';', '=', '%'}
    ## RFC 3986's unreserved, sub-delims, `:`, `/` and `%` — every character a
    ## service base, share link, key or invite can contain. `?`, `#`, `@`,
    ## `[`, `]` and `\` are not in it: CodeTracer's bases and links carry no
    ## query, fragment, user information or IP-literal host.
  HostChars = {'a'..'z', '0'..'9', '.', '-'}
    ## A host name after lower-casing (no percent-encoding, no IP literal).

type
  ServiceBase* = object
    ## A base URL or link taken apart for comparison (`parseServiceBase`).
    valid*: bool
      ## False for anything that is not a plain `http(s)://host[:port][/path]`.
    scheme*, host*: string
      ## Lower-cased.
    port*: string
      ## Without leading zeros, and "" for the scheme's default port.
    path*: seq[string]
      ## The non-empty path segments.

  CredentialRoute* = enum
    crConfigured     ## the configured service
    crAllowed        ## a service the user's own `remote.config` allows
    crConfirmedOnce  ## a different service confirmed for one `ct download`

  CredentialService* = object
    ## Where a command may send credentials (`chooseCredentialService`).
    ok*: bool
    baseUrl*: string
      ## The base the requests go to; set only when `ok`.
    configuredBase*: string
      ## The configured service, as configured.
    route*: CredentialRoute
      ## Why `baseUrl` may be used; meaningful only when `ok`.
    error*: string
      ## Why the requested service was refused, in words the user is shown.

proc defaultPort(scheme: string): string =
  case scheme
  of "https": "443"
  of "http": "80"
  else: ""

proc parseServiceBase*(url: string): ServiceBase =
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

proc originOf*(base: ServiceBase): string =
  ## `scheme://host[:port]`, the way `parseServiceBase` normalised them.
  base.scheme & "://" & base.host &
    (if base.port.len > 0: ":" & base.port else: "")

proc sameOrigin*(a, b: string): bool =
  ## Whether `a` and `b` are on the same origin: the same scheme, host and
  ## port. A base that is not a plain `http(s)://host[:port][/path]` is on no
  ## origin, so it is the same as nothing.
  let x = parseServiceBase(a)
  let y = parseServiceBase(b)
  x.valid and y.valid and x.scheme == y.scheme and x.host == y.host and
    x.port == y.port

proc sameServiceBase*(a, b: string): bool =
  ## Whether `a` and `b` name the same base: the same origin and the same
  ## path.
  sameOrigin(a, b) and parseServiceBase(a).path == parseServiceBase(b).path

proc storedSignInMayGo*(service: CredentialService): bool =
  ## Whether the sign-in `ct login` stored may be sent to `service`: to the
  ## configured service or one the user allowed, never to one confirmed for a
  ## single run, which is sent only a credential given for it.
  service.ok and service.route in {crConfigured, crAllowed}

proc chooseCredentialService*(command, configuredBase: string,
    allowedBases: openArray[string], requestedBase: string,
    allowListFile: string, confirmedOnce = false,
    confirmHint = ""): CredentialService =
  ## THE rule (see the module comment). `command` names what is asking, for
  ## the refusal (`ct upload`); `configuredBase` is the configured service;
  ## `allowedBases` are the services the user's own `remote.config` lists and
  ## `allowListFile` is that file's path, both for the refusal; an empty
  ## `requestedBase` asks for the configured service. `confirmedOnce` (only
  ## `ct download --confirm-base-url`) accepts any other base for this one
  ## run, and `confirmHint` is appended to the refusal to say so.
  let configured = configuredBase.strip()
  let requested = requestedBase.strip()
  result = CredentialService(configuredBase: configured)
  if requested.len == 0 or requested == configured or
      sameServiceBase(requested, configured):
    # Nothing else was asked for, or the configured base itself (written the
    # same way — even one `parseServiceBase` cannot take apart, such as an
    # IP-literal host — or another way): the configured base, as configured.
    result.ok = true
    result.baseUrl = configured
    result.route = crConfigured
  elif sameOrigin(requested, configured):
    # Another path on the configured service's origin reaches the same server.
    result.ok = true
    result.baseUrl = requested
    result.route = crConfigured
  else:
    for allowed in allowedBases:
      if sameOrigin(requested, allowed):
        result.ok = true
        result.baseUrl = requested
        result.route = crAllowed
        return
    if confirmedOnce:
      result.ok = true
      result.baseUrl = requested
      result.route = crConfirmedOnce
      return
    let asked = parseServiceBase(requested)
    result.error = command & " sends credentials only to the service it is " &
      "configured for (" & configured & ") or to a service listed in " &
      allowListFile & ", and '" & requested & "' is a different one."
    if asked.valid:
      result.error &= " To allow " & asked.originOf & ", add the line " &
        AllowedRemoteUrlsKey & "=" & asked.originOf & " to " & allowListFile &
        ", or make it the configured service with CODETRACER_REMOTE_BASE_URL."
    else:
      result.error &= " It is not a plain http(s)://host[:port] address."
    result.error &= confirmHint
