## download_base_pin_test.nim
##
## Which service `ct download` talks to, and so which host receives the
## sign-in token.
##
## The token `ct login` stored belongs to the service the user configured:
## `CODETRACER_REMOTE_BASE_URL`, else the `remote.config` value, else the
## default. A download talks to that service and to nothing else:
##
## * a base URL that differs from it (`--base-url`, or the API base a script
##   passes) is refused unless the user confirms it explicitly, and refused
##   BEFORE any request is made;
## * a share link issued on another host is refused the same way, instead of
##   being quietly resolved against the configured service;
## * a link or key for the configured service downloads (the control).
##
## Two loopback stand-ins for the service (`test_support/fake_sharing_service`)
## record every request with its `Authorization` header. One of them is the
## configured service; the other is a host the user never configured, and the
## assertion that matters is that it receives no request at all.
##
## The explicit confirmation is covered by `download_input_test.nim`.
##
## Lane: `mcr-enrichment-units` (discovered by `src/ct/online_sharing/*_test.nim`).

import std/[options, os, strutils, unittest]
import ../../common/paths
import artifact, remote_config, download
import test_support/fake_sharing_service

const
  StoredToken = "stored-sign-in-token-for-the-configured-service"
  ArtifactId = "0194a000-1111-7abc-8def-000000000001"
  Payload = "plain artifact bytes, not an encrypted envelope"

var configured, other: FakeSharingService

proc setUpServices() =
  configured = startFakeSharingService(Payload)
  other = startFakeSharingService(Payload)
  # The configured service, the way a self-hosted user configures one.
  putEnv("CODETRACER_REMOTE_BASE_URL", configured.baseUrl)
  # The token `ct login` stored, in this test program's own scratch
  # `CODETRACER_HOME` (the force-imported state isolation gives it one).
  initRemoteConfig().saveConfigValue(BearerTokenKey, StoredToken)
  createDir(codetracerTmpPath)

proc tearDownServices() =
  delEnv("CODETRACER_REMOTE_BASE_URL")
  configured.stop()
  other.stop()

proc showRequests() =
  checkpoint "configured service received:\n" & describe(configured.requests)
  checkpoint "other host received:\n" & describe(other.requests)

setUpServices()

suite "ct download talks to the configured service only":
  setup:
    configured.clearRequests()
    other.clearRequests()

  test "a --base-url that differs from the configured service is refused before any request":
    let downloaded = downloadArtifact(configured.shareLink(ArtifactId),
      baseUrl = some(other.baseUrl))
    showRequests()
    checkpoint "error: " & downloaded.error
    check downloaded.error.len > 0
    # The base URL itself is refused — not only the link, which was issued
    # on the configured service and so does not match the other base either.
    check "is a different one" in downloaded.error
    check "--confirm-base-url" in downloaded.error
    check other.requests.len == 0
    check other.requestsCarrying(StoredToken).len == 0
    check configured.requests.len == 0

  test "an explicit --token is not sent to a base that differs either":
    let downloaded = downloadArtifact(FakeOrgSlug & "/" & ArtifactId,
      token = some("explicit-token"), baseUrl = some(other.baseUrl))
    showRequests()
    check downloaded.error.len > 0
    check other.requests.len == 0
    check other.requestsCarrying("explicit-token").len == 0

  test "a share link issued on another host is refused before any request":
    let downloaded = downloadArtifact(other.shareLink(ArtifactId))
    showRequests()
    checkpoint "error: " & downloaded.error
    check downloaded.error.len > 0
    check other.requests.len == 0
    check configured.requests.len == 0

  test "a share link on the configured service downloads (control)":
    let downloaded = downloadArtifact(configured.shareLink(ArtifactId))
    showRequests()
    checkpoint "error: " & downloaded.error
    check downloaded.error.len == 0
    check downloaded.kind == akRecording
    check downloaded.artifactId == ArtifactId
    check fileExists(downloaded.archivePath)
    if fileExists(downloaded.archivePath):
      check readFile(downloaded.archivePath) == Payload
    # The token went to the configured service (tenants, then the download
    # URL) and nowhere else; the object itself is fetched without it.
    check configured.requestsCarrying(StoredToken).len >= 2
    for request in configured.requests:
      if request.path.startsWith("/object/"):
        check request.authorization.len == 0
    check other.requests.len == 0

  test "a key downloads from the configured service (control)":
    let downloaded = downloadArtifact(FakeOrgSlug & "/" & ArtifactId)
    showRequests()
    check downloaded.error.len == 0
    check downloaded.kind == akRecording
    check configured.requestsCarrying(StoredToken).len >= 2
    check other.requests.len == 0

  test "a --base-url that names the configured service is accepted (control)":
    let downloaded = downloadArtifact(configured.shareLink(ArtifactId),
      baseUrl = some(configured.baseUrl & "/"))
    showRequests()
    check downloaded.error.len == 0
    check other.requests.len == 0

tearDownServices()
