## Background renewal of the CodeTracer licence, and the expiry warning.
##
## codetracer-pm `spec/Planned-Features/CodeTracer-End-User-Licensing.md`
## §3.3.1a divides a licence's life into bands: from `renew_after` the client
## renews "in the background whenever connectivity exists", silently; from
## `warn_after` it "tells the user plainly that the licence expires on a
## specific date and that connecting once will renew it"; after `expires_at`
## the paid features stop. The licensing server serves a renewal as soon as
## the back office has issued it (pre-issued, staged by `not_before`).
##
## So whenever `ct` starts a command that uses the licence, this module:
##
## - reads the licence file's windows. UNVERIFIED, for timing only: whether
##   the licence is genuine is decided by `ct-native-replay`, every time it is
##   used, and by `license install`, which the renewal runs. A forged
##   `renew_after` can only make this client ask for its own renewal early;
## - with a renewal already on this computer whose `not_before` has come, or
##   another licence held for when the present one ends, has
##   `ct-native-replay license install --staged-only` apply it AT ONCE: it is
##   local and quick, and the command about to start runs under it;
## - inside the renewal band, and with a licensing session, starts
##   `ct activate` DETACHED, at most once per `RenewalRetrySeconds`, so the
##   command the person asked for never waits for the network;
## - inside the warning band, returns the sentence to print;
## - KEEPS THE LOGIN ALIVE. The issuer expires a refresh token left idle (the
##   client builds in no number for that), and an annual licence renews only after about 50 weeks. So
##   during ordinary use, at most once per `SessionTouchSeconds`, the same
##   detached `ct activate` runs: it renews the access token with the refresh
##   token, which resets the idle clock (and may rotate the token), and fetches
##   the licence on the way. Offline it fails silently and is tried again; once
##   the issuer refuses the session, `ct activate` and the warning below say
##   "run `ct login` again", and the licence in force keeps running meanwhile.

import std/[json, options, os, osproc, strutils, times]
import ../../common/[ct_home, paths]
import ./remote_config
import ./licensing_activate
import ../identity/licensing_session

const
  RenewalRetrySeconds* = 3600
    ## One attempt an hour while due. A renewal the server does not have yet
    ## (the back office issues it when the band opens) is asked for again
    ## soon enough to arrive within the band, which is days long.
  SessionTouchSeconds* = 7 * 24 * 3600
    ## The login keep-alive's period (header): far inside any idle expiry an
    ## issuer would set for a desktop client, and rare enough to cost nothing.
  UnverifiedPrefix = "unverified#"
  HeldDirName* = "license-held"
    ## Licences in force beside the applied one, which
    ## `ct-native-replay license install` keeps for when it ends.
  RenewalStampFileName = "licence-renewal.last"
  SessionTouchStampFileName = "licence-session.touched"
  StagingDirName* = "license-staged"

type
  LicenceWindows* = object
    present*: bool
    notBefore*, renewAfter*, warnAfter*, expiresAt*: int64

proc licencePath*(): string =
  ## The licence file `ct-native-replay` reads: `$CODETRACER_LICENSE_FILE`,
  ## else `license.dat` in CodeTracer's config directory.
  let explicit = getEnv("CODETRACER_LICENSE_FILE", "")
  if explicit.len > 0: explicit else: ctConfigDir() / "license.dat"

proc windowsOf*(bytes: string): LicenceWindows =
  ## The windows of a CTL file's payload (`CTL\x01` or `CTL\x02`), or
  ## `present: false` for anything else. No signature is checked (header).
  if bytes.len < 8 or not bytes.startsWith("CTL") or bytes[3] notin {'\x01', '\x02'}:
    return
  let n = int(uint32(bytes[4].uint8) or (uint32(bytes[5].uint8) shl 8) or
              (uint32(bytes[6].uint8) shl 16) or (uint32(bytes[7].uint8) shl 24))
  if n <= 0 or 8 + n > bytes.len:
    return
  try:
    let doc = parseJson(bytes[8 ..< 8 + n])
    if doc.kind != JObject: return
    func num(key: string): int64 =
      let v = doc{key}
      if v != nil and v.kind == JInt: v.getBiggestInt else: 0
    result = LicenceWindows(present: true, notBefore: num("not_before"),
      renewAfter: num("renew_after"), warnAfter: num("warn_after"),
      expiresAt: num("expires_at"))
  except CatchableError:
    discard

proc readWindows*(path: string): LicenceWindows =
  try: windowsOf(readFile(path))
  except CatchableError: LicenceWindows()

func renewalDue*(w: LicenceWindows; nowUnix: int64): bool =
  w.present and w.renewAfter > 0 and nowUnix >= w.renewAfter

proc expiryWarning*(w: LicenceWindows; nowUnix: int64): string =
  ## The warning band's sentence, naming the date (§3.3.1a: "The message
  ## names the date, not a countdown"), or "".
  if not w.present or w.warnAfter <= 0 or w.expiresAt <= 0: return ""
  if nowUnix < w.warnAfter or nowUnix >= w.expiresAt: return ""
  "Your CodeTracer licence expires on " &
    fromUnix(w.expiresAt).utc.format("yyyy-MM-dd") &
    ". Connect to the internet once and run `ct activate` to renew it."

proc stagedDue*(licence: string; nowUnix: int64): bool =
  ## A staged renewal beside `licence` whose `not_before` has come.
  let dir = licence.parentDir / StagingDirName
  if not dirExists(dir): return false
  for kind, path in walkDir(dir):
    if kind == pcFile and path.endsWith(".ctl"):
      let w = readWindows(path)
      if w.present and w.notBefore > 0 and nowUnix >= w.notBefore:
        return true
  false

func isUsableHeld*(path: string): bool =
  ## A held licence, not a copy the installer kept because its build could not
  ## verify it: that one is there to be found, not to be used.
  path.endsWith(".ctl") and
    not path.extractFilename.startsWith(UnverifiedPrefix)

proc heldDue*(licence: string; nowUnix: int64): bool =
  ## The licence file holds nothing in force, and one held beside it does.
  func inForce(w: LicenceWindows): bool =
    w.present and nowUnix >= w.notBefore and
      (w.expiresAt == 0 or nowUnix < w.expiresAt)
  if readWindows(licence).inForce: return false
  let dir = licence.parentDir / HeldDirName
  if not dirExists(dir): return false
  for kind, path in walkDir(dir):
    if kind == pcFile and path.isUsableHeld and readWindows(path).inForce:
      return true
  false

proc lapsedLoginWarning*(rc: RemoteConfig; w: LicenceWindows; nowUnix: int64): string =
  ## The sentence for a login the issuer refused (header), or "".
  if not rc.licensingSessionLapsed: return ""
  "Your CodeTracer sign-in has lapsed: run `ct login` again so your licence " &
    "can renew." &
    (if w.present and w.expiresAt > nowUnix:
       " Your current licence keeps working until " &
         fromUnix(w.expiresAt).utc.format("yyyy-MM-dd") & "."
     else: "")

type
  Spawner* = proc()
    ## Starts the renewal. Injected so a test can see whether it would run.

proc detachedActivate*(): Spawner =
  ## `ct activate`, detached from this process and its terminal.
  ## `ctAppFilename`, not `getAppFilename`: in the AppImage the latter names
  ## the dynamic loader.
  result = proc() =
    try:
      let p = startProcess(ctAppFilename(), args = @["activate"],
                           options = {poDaemon})
      p.close()
    except CatchableError:
      discard

proc stampIfAllowed(stamp: string; period, nowUnix: int64): bool =
  ## Whether `period` has passed since the time in `stamp`; if so, records now.
  if fileExists(stamp):
    try:
      # A time in the future was written under a wrong clock: not a reason to
      # wait until it comes.
      if nowUnix - parseBiggestInt(readFile(stamp).strip()) in 0'i64 ..< period:
        return false
    except CatchableError:
      discard
  try:
    createDir(stamp.parentDir)
    writeFile(stamp, $nowUnix)
    true
  except CatchableError:
    false

proc renewInBackgroundIfDue*(rc: RemoteConfig; licence: string; nowUnix: int64;
                             spawn: Spawner): bool =
  ## Starts `ct activate` detached in the renewal band, or when the login
  ## has not been used for `SessionTouchSeconds` (header). Returns whether it
  ## did.
  if not rc.hasLicensingSession: return false
  let w = readWindows(licence)
  let renewal = renewalDue(w, nowUnix)
  let renewalStamp = rc.configDir / RenewalStampFileName
  let touchStamp = rc.configDir / SessionTouchStampFileName
  var start = false
  if renewal and stampIfAllowed(renewalStamp, RenewalRetrySeconds, nowUnix):
    start = true
  if stampIfAllowed(touchStamp, SessionTouchSeconds, nowUnix):
    start = true
  if start:
    spawn()
  start

proc applyWhatIsHere*(licence: string; nowUnix: int64; installer: Installer): bool =
  ## Applies a staged or held licence whose turn has come (header). Returns
  ## whether there was one. Needs no sign-in and no network.
  if not (stagedDue(licence, nowUnix) or heldDue(licence, nowUnix)): return false
  discard installer("", true)
  true

proc licenceHousekeeping*() =
  ## What a licence-using command does first: apply what is due and already
  ## here, renew in the background when due, and warn on stderr inside the
  ## warning band. Never fails the command.
  try:
    let now = epochTime().int64
    let licence = licencePath()
    let rc = initRemoteConfig()
    discard applyWhatIsHere(licence, now, nativeReplayInstaller())
    discard renewInBackgroundIfDue(rc, licence, now, detachedActivate())
    let lapsed = lapsedLoginWarning(rc, readWindows(licence), now)
    if lapsed.len > 0:
      stderr.writeLine lapsed
    let warning = expiryWarning(readWindows(licence), now)
    if warning.len > 0:
      stderr.writeLine warning
  except CatchableError:
    discard
