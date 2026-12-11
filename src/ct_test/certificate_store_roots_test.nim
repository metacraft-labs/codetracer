## The two resolvers of the local certificate store's roots agree.
##
## The native process resolves Transport.md §2.1 through the reference
## library (test-certificates-tools ``test_certificates/roots``, via
## ``certificate_store_roots_native``); the Electron renderer and the container
## endpoint use ``certificate_store_roots``' pure resolver, which has to
## compile for the JS backend and so cannot link the library. Two answers to
## "where is the store" would be two stores, so this suite holds the pure
## resolver to the library's answer for every row of §2.1 and for the inputs
## that are easy to get wrong (relative values, drive-relative Windows paths,
## a trailing separator, an invalid account id).
##
## NO MOCKS: both resolvers are pure functions of (platform, environment,
## account); the environment is a table. The cases that drive the native
## resolver set this process's variables and restore them afterwards.

import std/[os, strutils, tables, unittest]

when not defined(windows):
  import std/posix

import certificate_store_roots_native

proc envOf(pairs: openArray[(string, string)]): StoreEnvironment =
  let table = pairs.toTable
  result = proc(name: string): string = table.getOrDefault(name, "")

proc setVariables(assignments: openArray[(string, string)]):
    seq[(string, bool, string)] =
  ## Set each PROCESS variable to its value ("" unsets it) for a case that
  ## drives the native resolver, returning what `restoreVariables` needs to
  ## put every one back as it was, set or unset.
  for (name, value) in assignments:
    result.add((name, existsEnv(name), getEnv(name)))
    if value.len == 0: delEnv(name) else: putEnv(name, value)

proc restoreVariables(saved: seq[(string, bool, string)]) =
  for (name, existed, previous) in saved:
    if existed: putEnv(name, previous) else: delEnv(name)

suite "the local certificate store's roots (Transport.md §2.1)":

  test "the JS-shared resolver agrees with the reference library on every row":
    # ct-home-sweep: not codetracer state -- HOME / XDG_STATE_HOME /
    # LOCALAPPDATA are inputs to the cross-tool test-certificates store's own
    # §2.1 rules, which CODETRACER_HOME deliberately does not override.
    let cases: seq[(StoreRootPlatform, seq[(string, string)], string)] = @[
      (srpUnix, @[("HOME", "/home/u")], "1000"),
      (srpUnix, @[("HOME", "/home/u"), ("XDG_STATE_HOME", "/xdg")], "1000"),
      (srpUnix, @[("HOME", "/home/u"), ("XDG_STATE_HOME", "relative")], "1000"),
      (srpUnix, @[("TEST_CERTIFICATES_DIR", "/explicit/"),
                  ("TEST_CERTIFICATES_SYSTEM_DIR", "/sys")], "1000"),
      (srpUnix, @[("TEST_CERTIFICATES_DIR", "relative"), ("HOME", "rel")], "0"),
      (srpUnix, @[("HOME", "/home/u")], ""),
      (srpUnix, @[("HOME", "/home/u")], "../1000"),
      (srpUnix, @[("HOME", "/home/u")], "S-1-5-21-1"),
      (srpMacos, @[("HOME", "/Users/u")], "501"),
      (srpMacos, @[("TEST_CERTIFICATES_SYSTEM_DIR", "relative")], "501"),
      (srpWindows, @[("LOCALAPPDATA", "C:\\Users\\u\\AppData\\Local"),
                     ("ProgramData", "C:\\ProgramData")],
                   "S-1-5-21-1004336348-1177238915-682003330-512"),
      (srpWindows, @[("LOCALAPPDATA", "C:state"),
                     ("ProgramData", "\\\\server\\share")], "S-1-5-18"),
      (srpWindows, @[("LOCALAPPDATA", "C:/Users/u/"),
                     ("ProgramData", "C:\\ProgramData")], "1000"),
      (srpWindows, @[("ProgramData", "C:\\ProgramData")], "S-1-"),
      (srpWindows, @[("ProgramData", "C:\\ProgramData")], ""),
    ]
    for (platform, pairs, account) in cases:
      let env = envOf(pairs)
      let pure = resolveCertificateStoreRoots(platform, env, account)
      let library = libraryResolvedRoots(platform, env, account)
      checkpoint $platform & " " & $pairs & " account=" & account
      check pure.user == library.user
      check pure.system == library.system
      # A root left unresolved is explained, by both.
      if pure.user.len == 0 or pure.system.len == 0:
        check pure.problems.len > 0
        check library.problems.len > 0

  test "an account id that could name another path leaves the system root unresolved":
    ## A uid that is not decimal, or a SID that is not `S-1-…`, could escape
    ## the system root (`../`), so neither resolver accepts one.
    for (platform, account) in [(srpUnix, "../0"), (srpUnix, "10a"),
                                (srpWindows, "S-1-5-..\\x"),
                                (srpWindows, "1000")]:
      let roots = resolveCertificateStoreRoots(platform,
        envOf([("HOME", "/h"), ("LOCALAPPDATA", "C:\\l"),
               ("ProgramData", "C:\\p")]), account)
      checkpoint account
      check roots.system == ""
      check roots.problems.len > 0
    # Control: a valid one resolves.
    check resolveCertificateStoreRoots(srpUnix, envOf([("HOME", "/h")]),
                                       "1000").system ==
      "/var/lib/test-certificates/1000"

  test "the native process knows its account":
    ## On POSIX the uid; on Windows the token user's SID through the
    ## library's GetTokenInformation binding — which is what makes the
    ## Windows system root resolvable on a native host (SB-2a).
    let account = nativeStoreAccount()
    check account.len > 0
    when defined(windows):
      check account.len > 4 and account[0 .. 3] == "S-1-"
    else:
      check account == $getuid()
    let roots = nativeCertificateStoreRoots()
    check roots.available
    check roots.system.len > 0
    check roots.system.endsWith(account)

  test "a host that resolves its roots has a local store":
    ## `available = false` is the answer of a host with no local store at all
    ## (`noLocalStore`, a browser tab), and a reader then reports that it
    ## could not look anywhere. A host that runs the resolver has one on
    ## every platform, also when only one root resolves: §2.1 resolves the
    ## two independently, and an unresolved root is reported, not fatal.
    let cases: seq[(StoreRootPlatform, seq[(string, string)], string)] = @[
      (srpUnix, @[("HOME", "/home/u")], "1000"),
      (srpMacos, @[("HOME", "/Users/u")], "501"),
      (srpWindows, @[("LOCALAPPDATA", "C:\\Users\\u\\AppData\\Local"),
                     ("ProgramData", "C:\\ProgramData")], "S-1-5-18"),
      (srpUnix, @[("HOME", "/home/u")], ""),
    ]
    for (platform, pairs, account) in cases:
      let roots = resolveCertificateStoreRoots(platform, envOf(pairs),
                                               account)
      checkpoint $platform & " " & $pairs & " account=" & account
      check roots.available
      check roots.user.len > 0
    check not noLocalStore("no per-user directory here").available

  test "every OS that is neither macOS nor Windows is in the Unix family":
    ## A host names its OS (Nim's `hostOS`, node's `process.platform`), and
    ## §2.1's tables have three families: Linux and the other Unix-likes
    ## resolve the XDG / `~/.local/state` and `/var/lib` rows, and only macOS
    ## resolves `~/Library`.
    for name in ["linux", "freebsd", "netbsd", "openbsd", "solaris", "sunos",
                 "aix"]:
      checkpoint name
      check storeRootPlatformFor(name) == srpUnix
    for name in ["macosx", "darwin", "macos"]:
      check storeRootPlatformFor(name) == srpMacos
    for name in ["windows", "win32"]:
      check storeRootPlatformFor(name) == srpWindows

  when defined(posix) and not defined(macosx):
    test "this Unix host's native defaults are the XDG and /var/lib rows":
      ## With neither store variable set, the native process resolves §2.1's
      ## defaults for its own family, `$XDG_STATE_HOME/test-certificates` and
      ## `/var/lib/test-certificates/<uid>`, not macOS's `Library` rows. No
      ## directory is read; every variable set here is restored.
      let saved = setVariables({"TEST_CERTIFICATES_DIR": "",
                                "TEST_CERTIFICATES_SYSTEM_DIR": "",
                                "XDG_STATE_HOME": "/ct-test-xdg-state"})
      try:
        let roots = nativeCertificateStoreRoots()
        checkpoint $roots
        check roots.user == "/ct-test-xdg-state/test-certificates"
        check roots.system == "/var/lib/test-certificates/" & $getuid()
      finally:
        restoreVariables(saved)

  test "the native resolver reports no problem when both roots resolve":
    ## `problems` is documented empty when both roots resolved from the first
    ## rule that applied, and readers hand every entry to an operator as a
    ## fault (`CertificateStore.problems`): an entry there would be a fault
    ## with nothing to act on. Both variables are restored afterwards.
    when defined(windows):
      const userRoot = "C:\\ct-test-user-root"
      const systemBase = "C:\\ct-test-system-root"
    else:
      const userRoot = "/ct-test-user-root"
      const systemBase = "/ct-test-system-root"
    let saved = setVariables({"TEST_CERTIFICATES_DIR": userRoot,
                              "TEST_CERTIFICATES_SYSTEM_DIR": systemBase})
    try:
      let roots = nativeCertificateStoreRoots()
      checkpoint $roots
      check roots.available
      check roots.user == userRoot
      check roots.system == systemBase & $DirSep & nativeStoreAccount()
      check roots.problems.len == 0
    finally:
      restoreVariables(saved)
