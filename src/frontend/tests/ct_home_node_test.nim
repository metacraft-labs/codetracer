## ct_home_node_test.nim — `common/ct_home` on Node, the backend the
## desktop's main process resolves the user's configuration directory on
## (SEC-895).
##
## node's `os.homedir()` returns `$HOME` verbatim whenever it is set, so an
## empty or relative `HOME` must be refused by `ct_home` itself: the user's
## config dir must never become a path below the working directory. The
## password database's home (`os.userInfo().homedir`) is used instead. Also
## checked here for the JS backend: relative or empty `CODETRACER_HOME` and
## `XDG_CONFIG_HOME` are ignored, and absolute ones are honoured (control).
##
## Real process environment, no mocks.
##
## Lane: `main-process` — `nim js -d:nodejs -d:ctIndex -d:server`, run under
## node.

import std/[jsffi, os, unittest]

import ../../common/[ct_home, user_config_location]

proc setEnvVar(name, value: cstring) {.importjs: "process.env[#] = #".}
proc delEnvVar(name: cstring) {.importjs: "delete process.env[#]".}
proc envVar(name: cstring): JsObject {.importjs: "process.env[#]".}
proc passwdHome(): cstring {.importjs: "require('os').userInfo().homedir".}

proc saved(name: cstring): tuple[present: bool; value: cstring] =
  let v = envVar(name)
  if v.isUndefined: (false, cstring"") else: (true, v.to(cstring))

proc restore(name: cstring; s: tuple[present: bool; value: cstring]) =
  if s.present: setEnvVar(name, s.value) else: delEnvVar(name)

suite "SEC-895: ct_home on Node never resolves below the working directory":

  let savedHome = saved("HOME")
  let savedCtHome = saved("CODETRACER_HOME")
  let savedXdg = saved("XDG_CONFIG_HOME")

  teardown:
    restore("HOME", savedHome)
    restore("CODETRACER_HOME", savedCtHome)
    restore("XDG_CONFIG_HOME", savedXdg)

  test "an empty or relative HOME falls back to the password database's home":
    delEnvVar("CODETRACER_HOME")
    delEnvVar("XDG_CONFIG_HOME")
    let pw = $passwdHome()
    check pw.isAbsolute                                  # control: the fallback exists
    for bad in [cstring"", cstring"rel-home", cstring"./x"]:
      checkpoint $bad
      setEnvVar("HOME", bad)
      check userHomeDir().isAbsolute
      check userHomeDir() == pw
      check ctConfigDir() == pw / ".config" / "codetracer"
      check userConfigTomlFile().isAbsolute
    # Control: an absolute HOME is honoured.
    setEnvVar("HOME", "/abs-home")
    check userHomeDir() == "/abs-home"
    check ctConfigDir() == "/abs-home" / ".config" / "codetracer"

  test "relative or empty CODETRACER_HOME and XDG_CONFIG_HOME are ignored":
    setEnvVar("HOME", "/abs-home")
    for bad in [cstring"", cstring"ct-home", cstring"../x"]:
      checkpoint $bad
      setEnvVar("CODETRACER_HOME", bad)
      check codetracerHome() == ""
      delEnvVar("CODETRACER_HOME")
      setEnvVar("XDG_CONFIG_HOME", bad)
      check ctConfigDir() == "/abs-home" / ".config" / "codetracer"
      delEnvVar("XDG_CONFIG_HOME")
    # Controls: absolute values are honoured.
    setEnvVar("XDG_CONFIG_HOME", "/abs-xdg")
    check ctConfigDir() == "/abs-xdg" / "codetracer"
    setEnvVar("CODETRACER_HOME", "/abs-ct")
    check ctConfigDir() == "/abs-ct" / "config"
    check userConfigTomlFile() == "/abs-ct" / "config" / "config.toml"
