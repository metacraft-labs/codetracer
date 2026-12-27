## What a released `ct` signs in with when the customer types `ct login` and
## nothing else (`licensing_defaults.nim`, "THE SWITCH").
##
## Lane: `ct-cli-units` (discovered by `src/ct/**/*_test.nim`).

import std/[options, os, strutils, unittest]
import ../../common/assertion_tally
import ../online_sharing/remote_config
import ./[licensing_defaults, licensing_session]

const ExpectedAssertions = 23
var counted = 0
template ck(cond: untyped) =
  inc counted
  check cond

const Good = (issuer: "https://login.metacraft-labs.com", client: "1@codetracer",
              audience: "2", server: "https://licences.metacraft-labs.com")

proc emptyConfig(name: string): RemoteConfig =
  let dir = getTempDir() / ("ct-licensing-defaults-test-" &
                            $getCurrentProcessId() & "-" & name)
  createDir(dir)
  initRemoteConfig(dir / "remote.config")

suite "the released build's licensing sign-in values":
  test "production values pass, and each way they can be wrong is named":
    ck productionProblems(Good.issuer, Good.client, Good.audience, Good.server).len == 0
    ck productionProblems("", "", "", "").len == 4
    ck productionProblems("http://login.metacraft-labs.com", Good.client,
                          Good.audience, Good.server).len == 1
    ck productionProblems("https://127.0.0.1:8443", Good.client,
                          Good.audience, Good.server).len == 1
    ck productionProblems("https://localhost:8443", Good.client,
                          Good.audience, Good.server).len == 1
    ck productionProblems(Good.issuer, Good.client, Good.audience,
                          "https://licensing.test").len == 1
    ck productionProblems(Good.issuer, "", Good.audience, Good.server) ==
      @["the client id is empty"]

  test "once handed over, this build carries all four":
    let problems = productionProblems(DefaultLicensingIssuer,
      DefaultLicensingClientId, DefaultLicensingAudience, DefaultLicensingServer)
    when ProductionValuesHandedOver:
      ck problems.join("; ") == ""
    else:
      echo "NOT YET SWITCHED ON: the production sign-in values have not been " &
        "handed over (licensing_defaults.nim, THE SWITCH)"
      ck problems.len > 0 # handed over without the switch: set it

  test "nothing stored: the build's defaults, as one set":
    let settings = emptyConfig("fresh").loadLicensingSettings()
    ck settings.issuer == DefaultLicensingIssuer
    ck settings.clientId == DefaultLicensingClientId
    ck settings.audience == DefaultLicensingAudience
    ck settings.serverUrl == DefaultLicensingServer

  test "a stored sign-in is never completed with another issuer's values":
    let defaults = LicensingSettings(issuer: Good.issuer, clientId: Good.client,
      audience: Good.audience, serverUrl: Good.server)
    let demo = LicensingSettings(issuer: "https://issuer.test", audience: "9")
    let partial = settingsOrDefaults(demo, defaults)
    ck partial.issuer == "https://issuer.test"
    ck partial.audience == "9"
    ck partial.clientId == ""
    ck partial.serverUrl == ""
    ck partial.missingSettings.len == 2
    ck settingsOrDefaults(LicensingSettings(), defaults) == defaults

  test "naming another issuer on the command line starts from nothing":
    let defaults = LicensingSettings(issuer: Good.issuer, clientId: Good.client,
      audience: Good.audience, serverUrl: Good.server)
    let absent = none(string)
    let other = defaults.withOptions(some("https://issuer.test"), absent,
                                     absent, absent, absent)
    ck other.issuer == "https://issuer.test"
    ck other.missingSettings.len == 3
    ck not other.isConfigured
    let sameIssuer = defaults.withOptions(some(Good.issuer), absent, absent,
      absent, some("https://other.metacraft-labs.com"))
    ck sameIssuer.isConfigured
    ck sameIssuer.serverUrl == "https://other.metacraft-labs.com"

whenEveryTestRan "assertion count":
  echo "CHECKS: " & $counted
  check counted == ExpectedAssertions
