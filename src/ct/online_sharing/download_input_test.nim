## download_input_test.nim
##
## How `ct download` reads the link or key it is given, and which service it
## uses for it.
##
## * `checkDownloadInput` takes ONE value. With the configured service's bases
##   it accepts a share link only when the link was issued on that service
##   (same scheme, host, port and path prefix), and a key
##   (`<organization>/<artifact id>`) always, since a key names no host.
## * The rule every command that sends credentials follows
##   (`service_origin.chooseCredentialService`) keeps a download on the
##   configured service: a different base is used only when the user allowed
##   it in their own `remote.config` (`service_origin_test.nim`) or confirms
##   it for this download (`--confirm-base-url`).
## * With that confirmation, a download from the other service works with the
##   token given for it, and the configured service is not contacted (the
##   stand-ins of `test_support/fake_sharing_service` record every request);
##   without a token for it, the stored sign-in is not sent there.
##
## The refusals without confirmation, and the controls on the configured
## service, are in `download_base_pin_test.nim`.
##
## Lane: `mcr-enrichment-units` (discovered by `src/ct/online_sharing/*_test.nim`).

import std/[options, os, strutils, unittest]
import ../../common/paths
import artifact, remote_config, download, download_input, service_origin
import test_support/fake_sharing_service

const
  ArtifactId = "0194a000-1111-7abc-8def-000000000001"
  DefaultLink = "https://ide.codetracer.com/acme/" & ArtifactId & "/download"
  DefaultBases = [DefaultBaseRemoteUrl, DefaultShareBaseUrl]

proc refusedFor(text: string, bases: openArray[string]): string =
  let checked = checkDownloadInput(text, bases)
  if checked.ok: "" else: checked.error

suite "checkDownloadInput: a link must come from the configured service":
  test "a link on the default share origin is accepted for the default service":
    let checked = checkDownloadInput(DefaultLink, DefaultBases)
    check checked.ok
    check checked.input.kind == dikShareLink
    check checked.input.origin == "https://ide.codetracer.com"
    check checked.input.orgSlug == "acme"
    check checked.input.artifactId == ArtifactId

  test "the host is compared without case, and a default port is the same origin":
    check checkDownloadInput("https://IDE.codetracer.com:443/acme/" & ArtifactId,
      DefaultBases).ok

  test "a link on another host is refused":
    let error = refusedFor("https://x.example.test/acme/" & ArtifactId &
      "/download", DefaultBases)
    check error.len > 0
    check "--confirm-base-url" in error

  test "a host that only starts or ends like the service is refused":
    check refusedFor("https://ide.codetracer.com.x.example.test/acme/" &
      ArtifactId, DefaultBases).len > 0
    check refusedFor("https://xide.codetracer.com/acme/" & ArtifactId,
      DefaultBases).len > 0

  test "another scheme or port on the same host is refused":
    check refusedFor("http://ide.codetracer.com/acme/" & ArtifactId,
      DefaultBases).len > 0
    check refusedFor("https://ide.codetracer.com:8443/acme/" & ArtifactId,
      DefaultBases).len > 0

  test "a self-hosted base issues links under its own path prefix":
    let bases = ["https://codetracer.example.test/sharing"]
    check checkDownloadInput("https://codetracer.example.test/sharing/acme/" &
      ArtifactId & "/download", bases).ok
    check refusedFor("https://codetracer.example.test/acme/" & ArtifactId &
      "/download", bases).len > 0

  test "a key is accepted whatever the service":
    let checked = checkDownloadInput("acme/" & ArtifactId,
      ["http://127.0.0.1:1"])
    check checked.ok
    check checked.input.kind == dikKey

  test "an invite on the configured service is recognised as one":
    let checked = checkDownloadInput(
      "https://ide.codetracer.com/collab/join/abc_123-x", DefaultBases)
    check checked.ok
    check checked.input.kind == dikInviteLink
    check checked.input.inviteToken == "abc_123-x"

  test "pasted text after a link is refused here too":
    check refusedFor(DefaultLink & " --base-url=https://x.example.test",
      DefaultBases).len > 0

suite "the service a download uses: the shared rule with ct download's confirmation":
  # `ct download` asks the rule every command that sends credentials follows
  # (`service_origin.chooseCredentialService`, through
  # `remote_config.credentialServiceFor`); it alone may confirm another
  # service for one run, and its refusal says how.
  const Hint = " To download from it this once, add --confirm-base-url " &
    "and a --token for it."
  proc pinned(configured, requested: string,
      confirmed: bool): CredentialService =
    chooseCredentialService("ct download", configured, [], requested,
      "remote.config", confirmed, Hint)

  test "no requested base uses the configured one":
    let service = pinned("https://api.codetracer.com", "", false)
    check service.error.len == 0
    check service.baseUrl == "https://api.codetracer.com"
    check service.route == crConfigured

  test "the configured base, written differently, is accepted":
    let service = pinned("https://api.codetracer.com",
      "HTTPS://API.codetracer.com:443/", false)
    check service.error.len == 0
    check service.route == crConfigured

  test "a different base is refused without confirmation":
    let service = pinned("https://api.codetracer.com",
      "https://x.example.test", false)
    check service.error.len > 0
    check "--confirm-base-url" in service.error
    check service.baseUrl.len == 0

  test "a base with a user name or query is not the configured one":
    check pinned("https://api.codetracer.com",
      "https://u@api.codetracer.com", false).error.len > 0
    check pinned("https://api.codetracer.com",
      "https://api.codetracer.com/?x=1", false).error.len > 0

  test "a different base is used when confirmed":
    let service = pinned("https://api.codetracer.com",
      "https://x.example.test", true)
    check service.error.len == 0
    check service.baseUrl == "https://x.example.test"
    check service.route == crConfirmedOnce
    check not service.storedSignInMayGo

  test "a configured base that is not a plain URL is still the configured one":
    # Nothing compares equal to such a base, but with no --base-url it is
    # the service the user configured, not another one.
    let service = pinned("api.example.test", "", false)
    check service.error.len == 0
    check service.baseUrl == "api.example.test"
    check service.route == crConfigured

suite "ct download --base-url=<other> --confirm-base-url":
  const
    StoredToken = "stored-sign-in-token-for-the-configured-service"
    Payload = "plain artifact bytes, not an encrypted envelope"
  var configured = startFakeSharingService(Payload)
  var other = startFakeSharingService(Payload)
  putEnv("CODETRACER_REMOTE_BASE_URL", configured.baseUrl)
  initRemoteConfig().saveConfigValue(BearerTokenKey, StoredToken)
  createDir(codetracerTmpPath)

  test "the confirmed service is used, and the configured one is not contacted":
    let downloaded = downloadArtifact(other.shareLink(ArtifactId),
      token = some("token-for-the-other-service"),
      baseUrl = some(other.baseUrl), confirmBaseUrl = true)
    checkpoint "error: " & downloaded.error
    checkpoint "other received:\n" & describe(other.requests)
    check downloaded.error.len == 0
    check downloaded.kind == akRecording
    check other.requestsCarrying("token-for-the-other-service").len >= 2
    check configured.requests.len == 0

  test "without the confirmation the same line is refused before any request":
    other.clearRequests()
    let downloaded = downloadArtifact(other.shareLink(ArtifactId),
      token = some("token-for-the-other-service"),
      baseUrl = some(other.baseUrl))
    check downloaded.error.len > 0
    check other.requests.len == 0
    check configured.requests.len == 0

  test "with the confirmation but no --token, the stored sign-in stays with the configured service":
    # The stored token belongs to the configured service: a confirmed other
    # service needs its own token, and without one nothing is sent anywhere.
    other.clearRequests()
    let downloaded = downloadArtifact(other.shareLink(ArtifactId),
      baseUrl = some(other.baseUrl), confirmBaseUrl = true)
    checkpoint "error: " & downloaded.error
    checkpoint "other received:\n" & describe(other.requests)
    check downloaded.error.len > 0
    check "--token" in downloaded.error
    check other.requestsCarrying(StoredToken).len == 0
    check other.requests.len == 0
    check configured.requests.len == 0

  delEnv("CODETRACER_REMOTE_BASE_URL")
  configured.stop()
  other.stop()
