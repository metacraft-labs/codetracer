## What a released `ct` signs in with when the customer types `ct login` and
## nothing else (`licensing_defaults.nim`), and how a release gets it.
##
## Lane: `ct-cli-units` (discovered by `src/ct/**/*_test.nim`).

import std/[options, os, osproc, strtabs, strutils, unittest]
import ../../common/assertion_tally
import ../online_sharing/remote_config
import ./[licensing_defaults, licensing_session]

const ExpectedAssertions = when defined(windows): 32 else: 48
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
    ck productionProblems(Good.issuer & "\n", Good.client, Good.audience, Good.server).len == 1
    ck productionProblems(Good.issuer, " ", Good.audience, Good.server).len == 1
    ck productionProblems(Good.issuer, Good.client, Good.audience & " ", Good.server).len == 1
    ck productionProblems(Good.issuer, Good.client, Good.audience, Good.server & "\t").len == 1

  test "a build carries all four values or none":
    var empty = 0
    for value in [DefaultLicensingIssuer, DefaultLicensingClientId,
                  DefaultLicensingAudience, DefaultLicensingServer]:
      if value.len == 0: inc empty
    ck empty in [0, 4]

  test "a release build is refused while a value is missing or a test value":
    proc compiles(issuer, client, audience, server: string;
                  release = true): tuple[output: string, exitCode: int] =
      var args = @["check", "--hints:off", "--warnings:off"]
      if release: args.add "-d:ctRequireLicensingDefaults"
      args.add ["-d:ctLicensingIssuer=" & issuer, "-d:ctLicensingClientId=" & client,
                "-d:ctLicensingAudience=" & audience, "-d:ctLicensingServer=" & server,
                currentSourcePath().parentDir / "licensing_defaults.nim"]
      execCmdEx(quoteShellCommand(@[getCurrentCompilerExe()] & args))
    ck compiles(Good.issuer, Good.client, Good.audience, Good.server).exitCode == 0
    let noAudience = compiles(Good.issuer, Good.client, "", Good.server)
    ck noAudience.exitCode != 0
    ck noAudience.output.contains("the audience is empty")
    ck compiles("https://login.metacraft-labs.test", Good.client, Good.audience,
                Good.server).exitCode != 0
    # Negative control: the same gap is allowed in a build that is no release.
    ck compiles(Good.issuer, Good.client, "", Good.server, release = false).exitCode == 0

  when not defined(windows):
    test "the release step's four settings become the build's flags":
      const Script = currentSourcePath().parentDir / "../../../appimage-scripts/licensing_values.sh"
      proc flags(settings: openArray[(string, string)]): tuple[output: string, exitCode: int] =
        let env = newStringTable({"PATH": getEnv("PATH")})
        for (name, value) in settings: env[name] = value
        execCmdEx("bash -c " & quoteShell("source " & quoteShell(Script) &
          " && licensing_values && printf '%s\n' \"${LICENSING_VALUES[@]}\""), env = env)
      let four = @{"CT_LICENSING_ISSUER": Good.issuer, "CT_LICENSING_CLIENT_ID": Good.client,
                   "CT_LICENSING_AUDIENCE": Good.audience, "CT_LICENSING_SERVER": Good.server}
      let wanted = "-d:ctLicensingIssuer=" & Good.issuer &
        "\n-d:ctLicensingClientId=" & Good.client &
        "\n-d:ctLicensingAudience=" & Good.audience &
        "\n-d:ctLicensingServer=" & Good.server & "\n"
      const Required = ("CT_REQUIRE_LICENSING_DEFAULTS", "true")
      # Values that are set are checked in a dry run as in a release.
      const Checked = "-d:ctRequireLicensingDefaults\n"
      ck flags(four) == (wanted & Checked, 0)
      ck flags(four & @[Required]) == (wanted & Checked, 0)
      for left in 0 .. 3:
        var three = four
        three.delete(left)
        let refused = flags(three & @[Required])
        ck refused.exitCode != 0
        ck refused.output.contains(four[left][0])
        # Three of the four are a mistake in any build.
        ck flags(three).exitCode != 0
      ck flags([Required]).exitCode != 0
      ck flags([]).exitCode == 0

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
