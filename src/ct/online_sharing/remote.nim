## Remote sharing commands.
##
## Previously this module was a thin wrapper that shelled out to the external
## ``ct-remote`` binary. Now the functionality is implemented natively in Nim.
## The ``runCtRemote`` proc is kept for the deprecated ``ct remote`` passthrough.

import ../utilities/ct_output
import ../../common/tool_lookup
import
  std/[ os, osproc, options, sequtils, strutils ],
  ../../common/[ paths ],
  ../cli/[ logging ],
  remote_config, authenticate as auth_module, desktop_capability,
  ../identity/[licensing_session, oidc]

import std/asyncdispatch

proc runCtRemote*(args: seq[string]): int {.deprecated: "Use native commands instead".} =
  ## Deprecated: shells out to the external ct-remote binary.
  ## Kept only for the ``ct remote <args>`` escape hatch.
  var execPath = ctRemoteExe
  if not fileExists(execPath):
    execPath = findTool("ct-remote")

  if execPath.len == 0 or not fileExists(execPath):
    outputLine "ct-remote is no longer required. Use native commands instead:"
    outputLine "  ct upload, ct download, ct login, ct set-default-org,"
    outputLine "  ct get-default-org, ct activate, ct check-license"
    return 1

  try:
    let fullArgs = args.concat(@["--binary-name", "ct remote"])
    var options = {poParentStreams}
    if getEnv("CODETRACER_DEBUG_CT_REMOTE", "0") == "1":
      options.incl(poEchoCmd)
    let process = startProcess(execPath, args = fullArgs, options = options)
    result = waitForExit(process)
  except CatchableError as err:
    outputLine "Failed to launch ct-remote (" & execPath & "): " & err.msg
    result = 1

type
  LicensingLoginOptions* = object
    ## `ct login --licensing-*`: where the licensing sign-in happens. Each
    ## given value is stored and replaces the stored one; what is not given
    ## stays as stored, unless the issuer changes (`withOptions`).
    issuer*, clientId*, audience*, caFile*, serverUrl*: Option[string]

func anyGiven(o: LicensingLoginOptions): bool =
  o.issuer.isSome or o.clientId.isSome or o.audience.isSome or
    o.caFile.isSome or o.serverUrl.isSome

proc mergedLicensingSettings(rc: RemoteConfig;
                             o: LicensingLoginOptions): LicensingSettings =
  rc.loadLicensingSettings().withOptions(o.issuer, o.clientId, o.audience,
                                         o.caFile, o.serverUrl)

proc licensingLogin(rc: RemoteConfig; settings: LicensingSettings) =
  ## The sign-in for CodeTracer licences, at the licensing issuer
  ## (`identity/licensing_session.nim`). CodeTracer-Identity.md §5 selects
  ## loopback where it can run and the device grant where it cannot; the
  ## device grant runs on every host until the loopback half of this issuer's
  ## sign-in is built, because it is the flow that works on all of them.
  var error = ""
  try:
    error = waitFor rc.deviceLogin(settings, newLicensingTransport(settings),
      realNowUnix, realSleepSeconds, proc(line: string) =
        outputLine line
        flushFile(stdout))
  except CatchableError as e:
    # Such as a configuration file that cannot be written. An asynchronous
    # exception's text carries its traceback after the first line.
    error = e.msg.splitLines()[0]
  if error.len > 0:
    outputLine "Login failed: " & error
    quit(1)

type
  LoginTarget* = enum
    ltLicence        ## the licensing issuer's sign-in
    ltSharing        ## the sharing service's sign-in
    ltContradiction  ## options of both were given

func loginTarget*(baseUrlGiven, licensingGiven, licensingConfigured: bool): LoginTarget =
  ## Which sign-in `ct login` runs. `--base-url` names the sharing service, so
  ## it selects that service's; plain `ct login` is the licence's wherever one
  ## is configured.
  if baseUrlGiven and licensingGiven: ltContradiction
  elif baseUrlGiven: ltSharing
  elif licensingConfigured or licensingGiven: ltLicence
  else: ltSharing

proc loginCommand*(defaultOrg: Option[string], baseUrl: Option[string] = none(string),
                   licensing = LicensingLoginOptions()) =
  ## Authenticate, by whichever flow this host can actually run.
  ##
  ## `CodeTracer-Identity.md` §5: loopback redirect by default, device
  ## authorization grant where loopback CANNOT run. The choice is a
  ## MEASUREMENT — `probeDesktopCapabilities` binds a real socket and looks for
  ## a real browser — and there is deliberately no flag, environment variable
  ## or config key that can override it. §5.3 gives the reason: an environment
  ## variable that changes which authentication path runs is one line from one
  ## that disables authentication.
  ##
  ## WHAT THIS FIXES TODAY, independently of the device grant. Before this,
  ## `ct login` over SSH or in a container opened a browser that could not
  ## appear and then BLOCKED on a loopback socket no browser could ever reach —
  ## a hang with no diagnosis. It now says which half of the measurement
  ## failed, before doing anything.
  let licensingConfig = initRemoteConfig()
  let licensingSettings = mergedLicensingSettings(licensingConfig, licensing)
  let target = loginTarget(baseUrl.isSome, licensing.anyGiven,
                           licensingSettings.isConfigured)
  if target == ltContradiction:
    outputLine "Login failed: --base-url signs in to the sharing service and " &
      "--licensing-* to your licence. Run `ct login` once for each."
    quit(1)
  if target == ltLicence:
    if not licensingSettings.isConfigured:
      outputLine "Login failed: the licensing sign-in needs " &
        licensingSettings.missingSettings.join(", ") & " as well."
      quit(1)
    licensingLogin(licensingConfig, licensingSettings)
    if defaultOrg.isSome:
      licensingConfig.saveConfigValue(DefaultOrganizationKey, defaultOrg.get)
      outputLine "Default organization set to: " & defaultOrg.get
    return

  let probe = probeDesktopCapabilities()
  var capability = DesktopCapability(canBindLoopback: false,
                                     canLaunchBrowser: false)
  if not probe.determinedCapability(capability):
    # "We did not check" is not "it does not work", and defaulting to the
    # browser flow here is exactly what would strand a headless user.
    outputLine "Cannot determine how to sign in on this host: " &
      probe.verdictReason() & "."
    outputLine "Refusing to guess: the browser flow would block on a callback that"
    outputLine "may never arrive. Please report this, with your platform."
    quit(1)

  case selectFlow(capability)
  of sfDeviceGrant:
    outputLine "This host cannot use the browser redirect sign-in: " &
      probe.verdictReason() & "."
    outputLine "The device authorization grant is the flow for exactly this case."
    outputLine "Its client is implemented (RFC 8628) but the authorization server"
    outputLine "endpoint does not exist yet — CodeTracer-Identity ID2. Until it does,"
    outputLine "sign in on a machine with a browser and copy the remote config over."
    quit(1)
  of sfLoopbackRedirect:
    discard

  let remoteConfig = initRemoteConfig()
  let resolvedBaseUrl = remoteConfig.resolveBaseRemoteUrl(
    baseUrl.get(""))
  try:
    auth_module.authenticate(remoteConfig, resolvedBaseUrl)
  except CatchableError as e:
    outputLine "Login failed: " & e.msg
    quit(1)
  if defaultOrg.isSome:
    remoteConfig.saveConfigValue(DefaultOrganizationKey, defaultOrg.get)
    outputLine "Default organization set to: " & defaultOrg.get

proc setDefaultOrg*(newOrg: string) =
  ## Set the default organization in the remote config file.
  let remoteConfig = initRemoteConfig()
  remoteConfig.saveConfigValue(DefaultOrganizationKey, newOrg)
  outputLine "Default organization set to: " & newOrg

proc getDefaultOrg*() =
  ## Print the current default organization from the remote config file.
  let remoteConfig = initRemoteConfig()
  let org = remoteConfig.readConfigValue(DefaultOrganizationKey)
  if org.len == 0:
    outputLine "No default organization set. Use 'ct set-default-org <name>' to set one."
  else:
    outputLine org
