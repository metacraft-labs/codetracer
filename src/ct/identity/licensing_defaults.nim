## THE ONE PLACE a released CodeTracer's licensing sign-in values are set.
##
## A customer types `ct login` with no options, so a released build carries
## where to sign in: the issuer, the CodeTracer client id, the licensing
## audience and the licensing server's origin. They are public identifiers,
## not secrets. Specification: codetracer-pm
## `spec/Planned-Features/CodeTracer-End-User-Licensing.md` §3.3.2a and
## CTSS-M1 in `milestones/2026-12-21-CodeTracer-Shared-Services.milestones.org`.
##
## THEY ARE SET AT THE RELEASE STEP, not here: the release workflow passes
## them as `CT_LICENSING_ISSUER`, `CT_LICENSING_CLIENT_ID`,
## `CT_LICENSING_AUDIENCE` and `CT_LICENSING_SERVER`, and
## `appimage-scripts/licensing_values.sh` turns them into the defines below. So
## a changed value needs no commit, and no other file names one.
##
## Without them they are empty, and an empty default is not a guess: `ct login`
## then needs the `--licensing-*` options (or a stored sign-in) and names what
## is missing.
##
## A RELEASE BUILD IS REFUSED while one of them is missing, malformed or a test
## value: it is compiled with `-d:ctRequireLicensingDefaults`.
##
## A test or staging build sets its own with `-d:ctLicensingIssuer=...` and so
## on, without that define.

const
  DefaultLicensingIssuer* {.strdefine: "ctLicensingIssuer".} = ""
  DefaultLicensingClientId* {.strdefine: "ctLicensingClientId".} = ""
  DefaultLicensingAudience* {.strdefine: "ctLicensingAudience".} = ""
  DefaultLicensingServer* {.strdefine: "ctLicensingServer".} = ""

func productionProblems*(issuer, clientId, audience, server: string): seq[string] =
  ## Why these values cannot be a released build's defaults; empty when they can.
  func isPublicHttps(url: string): bool =
    const prefix = "https://"
    if url.len <= prefix.len or url[0 ..< prefix.len] != prefix: return false
    var host = ""
    for c in url[prefix.len .. ^1]:
      if c in {'/', ':'}: break
      host.add c
    if '.' notin host: return false
    for suffix in [".test", ".local", ".localhost", ".example", ".invalid"]:
      if host.len >= suffix.len and host[^suffix.len .. ^1] == suffix: return false
    for c in host:
      if c notin {'0' .. '9', '.'}: return true
    false
  if not isPublicHttps(issuer):
    result.add "the issuer is not a public https URL: \"" & issuer & "\""
  if not isPublicHttps(server):
    result.add "the licensing server is not a public https URL: \"" & server & "\""
  if clientId.len == 0: result.add "the client id is empty"
  if audience.len == 0: result.add "the audience is empty"
  for (name, value) in {"issuer": issuer, "client id": clientId,
                        "audience": audience, "licensing server": server}:
    for c in value:
      if c <= ' ' or c >= '\x7F':
        # A line break copied along with a value, for one.
        result.add "the " & name & " holds a space or another character that cannot be in it"
        break

when defined(ctRequireLicensingDefaults):
  const ReleaseProblems = productionProblems(DefaultLicensingIssuer,
    DefaultLicensingClientId, DefaultLicensingAudience, DefaultLicensingServer)
  static:
    for problem in ReleaseProblems:
      echo "this release build is refused: " & problem
    doAssert ReleaseProblems.len == 0,
      "a release build needs the four licensing sign-in values (licensing_defaults.nim)"
