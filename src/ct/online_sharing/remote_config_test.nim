## Which address the client talks to, and which address it hands out.
##
## Two origins are in play for online sharing:
##
## * the **API base** — where every ``/api/v1/*`` call and the ``ct login``
##   sign-in page (``/auth/desktop``) go.  The default is
##   ``https://api.codetracer.com``; ``--base-url``,
##   ``CODETRACER_REMOTE_BASE_URL`` and ``remote.config`` override it, in that
##   order.
## * the **share base** — the origin of the link ``ct upload`` prints.  For
##   the default API base that is the product's web address,
##   ``https://ide.codetracer.com``; for an overridden base it is that base,
##   because a self-hosted deployment has no separate web origin.
##
## No mocks: every case runs the real resolver against a real
## ``remote.config`` file in a scratch directory and the real process
## environment.
##
## Run with:
##   LD_LIBRARY_PATH="$CT_LD_LIBRARY_PATH:$LD_LIBRARY_PATH" \
##     nim r --hints:off --warnings:off --mm:refc -d:ssl -d:useOpenssl3 \
##       src/ct/online_sharing/remote_config_test.nim

import std/[monotimes, os, strutils, times, unittest]

import ../../common/config_file_write
import ../utilities/file_lock
import ./remote_config, ./artifact, ./authenticate, ./collab_invite_url
from ./remote import loginTarget, LoginTarget

const SampleId = "01949fcc-7d92-7e9c-aaaa-bbbbbbbbbbbb"

let scratch = getTempDir() / ("ct-remote-config-test-" & $getCurrentProcessId())
removeDir(scratch)
createDir(scratch)

proc configWith(name: string, lines: seq[string]): RemoteConfig =
  let path = scratch / name / "remote.config"
  createDir(parentDir(path))
  if lines.len > 0:
    writeFile(path, lines.join("\n") & "\n")
  initRemoteConfig(path)

suite "online sharing — its sign-in beside the licence's":
  test "--base-url reaches the sharing service wherever a licence sign-in exists":
    check loginTarget(baseUrlGiven = true, licensingGiven = false,
                      licensingConfigured = true) == ltSharing
    check loginTarget(false, false, true) == ltLicence
    check loginTarget(false, true, false) == ltLicence
    check loginTarget(false, false, false) == ltSharing
    check loginTarget(true, true, true) == ltContradiction

  test "a missing sharing token names the command that gets one":
    template message(conf: RemoteConfig): string =
      var said = ""
      try: discard conf.getBearerToken()
      except ValueError as e: said = e.msg
      said
    check configWith("no-token", @[]).message.endsWith("with: ct login")
    check configWith("licence-only",
      @[LicensingIssuerKey & "=https://issuer.test"]).message.endsWith(
        "with: ct login --base-url https://api.codetracer.com")

  test "several values are stored together, and other lines are kept":
    let conf = configWith("several", @["# mine", "Other=1", "A=old"])
    conf.saveConfigValues({"A": "1", "B": "2"})
    check readFile(conf.configFilePath) == "# mine\nOther=1\nA=1\nB=2\n"

  test "a write that a crash interrupted is finished before it is read":
    let conf = configWith("interrupted", @["A=half"])
    writeFile(journalPath(conf.configFilePath), "A=whole\nB=2\n")
    check conf.readConfigValues(["a", "B", "C"]) == ["whole", "2", ""]
    check readFile(conf.configFilePath) == "A=whole\nB=2\n"

  test "only a lock that somebody holds is waited for":
    proc waited(path: string): (bool, int64) =
      let started = getMonoTime()
      var lock = acquireFileLock(path, 400)
      result = (lock.held, (getMonoTime() - started).inMilliseconds)
      lock.release()
    let path = scratch / "one.lock"
    var holder = acquireFileLock(path, 0)
    check holder.held
    let busy = waited(path)
    check not busy[0]
    check busy[1] >= 400
    holder.release()
    check waited(path)[0]
    # A directory of that name can be locked by nobody, however long one waits.
    createDir(scratch / "folder.lock")
    let never = waited(scratch / "folder.lock")
    check not never[0]
    check never[1] < 400

suite "online sharing — API base":

  setup:
    delEnv("CODETRACER_REMOTE_BASE_URL")
  teardown:
    delEnv("CODETRACER_REMOTE_BASE_URL")

  test "the default API base is api.codetracer.com":
    check DefaultBaseRemoteUrl == "https://api.codetracer.com"
    check configWith("empty", @[]).resolveBaseRemoteUrl() ==
      "https://api.codetracer.com"

  test "--base-url, then the environment, then remote.config override it":
    let conf = configWith("stored",
      @[RemoteUrlKey & "=https://stored.example.test"])
    check conf.resolveBaseRemoteUrl() == "https://stored.example.test"
    putEnv("CODETRACER_REMOTE_BASE_URL", "https://env.example.test")
    check conf.resolveBaseRemoteUrl() == "https://env.example.test"
    check conf.resolveBaseRemoteUrl("https://cli.example.test") ==
      "https://cli.example.test"

  test "ct login opens /auth/desktop on the API base":
    check authDesktopUrlFor(
      configWith("login", @[]).resolveBaseRemoteUrl(), 4242) ==
      "https://api.codetracer.com/auth/desktop?desktop-port=4242"
    check authDesktopUrlFor("https://ct.example.test/", 1) ==
      "https://ct.example.test/auth/desktop?desktop-port=1"

suite "online sharing — share links":

  test "the default API base issues links on ide.codetracer.com":
    check shareBaseUrlFor(DefaultBaseRemoteUrl) == "https://ide.codetracer.com"
    check shareLinkFor(DefaultBaseRemoteUrl, "acme", SampleId) ==
      "https://ide.codetracer.com/acme/" & SampleId & "/download"

  test "the default is recognised regardless of case and a trailing slash":
    check isDefaultBaseRemoteUrl("https://api.codetracer.com/")
    check isDefaultBaseRemoteUrl("HTTPS://API.CodeTracer.com")
    check shareBaseUrlFor("https://api.codetracer.com/") ==
      "https://ide.codetracer.com"
    check not isDefaultBaseRemoteUrl("http://api.codetracer.com")
    check not isDefaultBaseRemoteUrl("https://api.codetracer.com:8443")

  test "an overridden API base issues links on that base":
    check shareLinkFor("https://ct.example.test:8443/", "acme", SampleId) ==
      "https://ct.example.test:8443/acme/" & SampleId & "/download"
    check shareLinkFor("https://ide.codetracer.com", "acme", SampleId) ==
      "https://ide.codetracer.com/acme/" & SampleId & "/download"

  test "an issued link parses back to the same org and id":
    for base in [DefaultBaseRemoteUrl, "https://ct.example.test"]:
      let parsed = parseArtifactShareUrl(shareLinkFor(base, "acme", SampleId))
      check parsed.orgSlug == "acme"
      check parsed.artifactId == SampleId

suite "online sharing — links issued on the web address use the API base":

  test "an invite on ide.codetracer.com is exchanged through the default API base":
    let invite = parseCollabInviteUrl(
      "https://ide.codetracer.com/collab/join/token-1")
    check apiBaseUrlForWebOrigin(invite.baseUrl) == DefaultBaseRemoteUrl

  test "an invite on any other origin is exchanged through that origin":
    let invite = parseCollabInviteUrl(
      "http://127.0.0.1:5000/collab/join/token-2")
    check apiBaseUrlForWebOrigin(invite.baseUrl) == "http://127.0.0.1:5000"

when not defined(windows):
  suite "remote.config lives only in the user's configuration (SEC-895)":

    const Vars = ["CODETRACER_REMOTE_CONFIG_DIR", "CODETRACER_HOME",
                  "XDG_CONFIG_HOME", "HOME"]
    var saved: seq[(string, bool, string)]
    let home = scratch / "home"
    let work = scratch / "work"
    let prevDir = getCurrentDir()

    setup:
      saved = @[]
      for v in Vars: saved.add((v, existsEnv(v), getEnv(v)))
      delEnv("CODETRACER_REMOTE_CONFIG_DIR")
      delEnv("CODETRACER_HOME")
      putEnv("HOME", home)
      createDir(work)
      setCurrentDir(work)
    teardown:
      setCurrentDir(prevDir)
      for (v, had, val) in saved:
        if had: putEnv(v, val) else: delEnv(v)

    test "an EMPTY or RELATIVE XDG_CONFIG_HOME never resolves under the cwd":
      let expected = home / ".config" / "codetracer" / "remote.config"
      for xdg in ["", "rel", "./rel", "codetracer"]:
        putEnv("XDG_CONFIG_HOME", xdg)
        let path = initRemoteConfig().configFilePath
        check path == expected
        check path.isAbsolute
        check not path.startsWith(work)

    test "an absolute XDG_CONFIG_HOME is honoured":
      putEnv("XDG_CONFIG_HOME", scratch / "xdg")
      check initRemoteConfig().configFilePath ==
        scratch / "xdg" / "codetracer" / "remote.config"

    test "a new remote.config is created 0600":
      putEnv("XDG_CONFIG_HOME", "")
      let conf = initRemoteConfig()
      check conf.configFilePath == home / ".config" / "codetracer" / "remote.config"
      removeFile(conf.configFilePath)
      conf.saveConfigValue(BearerTokenKey, "tok")
      check getFilePermissions(conf.configFilePath) == {fpUserRead, fpUserWrite}
      check not fileExists(work / "codetracer" / "remote.config")
      removeFile(conf.configFilePath)

    test "a stored value is still read with an empty XDG_CONFIG_HOME":
      putEnv("XDG_CONFIG_HOME", "")
      let path = home / ".config" / "codetracer" / "remote.config"
      createDir(path.parentDir)
      writeFile(path, BearerTokenKey & "=tok\n")
      setFilePermissions(path, {fpUserRead, fpUserWrite, fpGroupRead, fpOthersRead})
      check initRemoteConfig().getBearerToken() == "tok"
      # The token file is tightened to owner-only on read.
      check getFilePermissions(path) == {fpUserRead, fpUserWrite}
      removeFile(path)

removeDir(scratch)
