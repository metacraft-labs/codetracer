## test_cs_m8d_ct_install_system_completion: `ct install --system` /
## `ct uninstall --system` on Windows, against a throwaway stand-in for the
## machine (`CODETRACER_COMPLETION_TEST_ROOT`), never the real `$PSHOME`.
##
## Not covered elsewhere: `cs_m8d_ct_install_registers_completion_test.nim`
## is POSIX-only and explicitly skips `--system` ("it writes the machine's
## own locations, which a test must not touch"); nim-cli-spec's own
## `test_cs_m8d_completion_register` drives the writer's system scope
## directly but never through `ct`'s CLI. This is the missing link: `ct
## install --system`/`ct uninstall --system`, exercised end to end through
## the built `ct` binary, with the real pwsh and Windows PowerShell 5.1 on
## this machine, their `$PSHOME` re-rooted under a scratch directory by
## `CODETRACER_COMPLETION_TEST_ROOT` (`ctCompletionRegistration`,
## `src/ct/cli/ct_completion.nim`) so nothing lands in the real
## `$PSHOME\Profile.ps1`.
##
## Checked: a fresh install registers the block (and the script it loads)
## for both PowerShells found on `PATH`, including when the install
## directory's own path holds a space; a second install is unchanged;
## `ct uninstall --system` restores each profile exactly (byte for byte
## when it held only the block: removed outright) and takes the script out;
## a profile marked read-only is left untouched, `ct install --system`
## still exits 0, and the stderr warning names the reason and the manual
## fix (requirement 52.7, "A36": registration failures are never fatal).
##
## The binary is `$CODETRACER_E2E_CT_PATH`, else
## `$CODETRACER_BUILD_DIR/bin/ct.exe`, else
## `non-nix-build/CodeTracer-win/bin/ct.exe`. Skipped loudly when neither
## PowerShell is found on `PATH` (there is always at least Windows
## PowerShell 5.1 on a real Windows machine; this only guards a stripped
## container image).
##
## Lane: `cli-record` (`ci/lib/test-lane-files.sh` globs `src/tests/cli`).

when not defined(windows):
  {.error: "cs_m8d_ct_install_system_completion_test: Windows only".}

import std/[os, osproc, sequtils, strtabs, strutils, tempfiles, unittest]

const
  ThisDir = currentSourcePath.parentDir
  RepoRoot = ThisDir.parentDir.parentDir.parentDir

proc ctBinary(): string =
  result = getEnv("CODETRACER_E2E_CT_PATH", "")
  if result.len == 0:
    result = getEnv("CODETRACER_BUILD_DIR", "") / "bin" / "ct.exe"
  if not fileExists(result):
    result = RepoRoot / "non-nix-build" / "CodeTracer-win" / "bin" / "ct.exe"
  result = absolutePath(result)

let havePowerShell = findExe("pwsh").len > 0 or findExe("powershell").len > 0

type World = object
  root, installDir: string

proc newWorld(name: string): World =
  let dir = createTempDir("cs_m8d_install_system_" & name & "_", "")
  # The install directory's own path holds a space (requirement: "Install
  # again to a folder whose path has spaces").
  result.installDir = dir / "CT Install" / "CodeTracer"
  result.root = dir / "root"
  createDir(result.installDir / "bin")
  createDir(result.root)

proc childEnv(w: World): StringTableRef =
  ## The whole process environment (so ``PATH``, which ``ct`` and the
  ## PowerShells it finds both need, is still there), plus the two
  ## redirects ``execCmdEx``'s ``env`` replaces rather than extends.
  result = newStringTable(modeCaseSensitive)
  for k, v in envPairs():
    result[k] = v
  result["CODETRACER_PREFIX"] = w.installDir
  result["CODETRACER_COMPLETION_TEST_ROOT"] = w.root

proc run(w: World; args: varargs[string]): tuple[output: string; exitCode: int] =
  execCmdEx(quoteShellCommand(@[ctBinary()] & @args), env = w.childEnv())

proc install(w: World): tuple[output: string; exitCode: int] =
  w.run("install", "--system", "--path=false", "--desktop=false",
    "--bpf=false", "--agent-harbor=false", "--json")

proc uninstall(w: World): tuple[output: string; exitCode: int] =
  w.run("uninstall", "--system", "--json")

proc rootedProfiles(w: World): seq[string] =
  ## Every ``Profile.ps1`` the test root now holds, wherever under it a
  ## real PowerShell's re-rooted ``$PSHOME`` put one.
  for path in walkDirRec(w.root):
    if path.extractFilename.toLowerAscii == "profile.ps1":
      result.add path

proc rootedScript(w: World): string =
  ## ``ct.ps1``'s path under the test root: the install prefix is itself
  ## re-rooted alongside ``$PSHOME``, so it is not simply
  ## ``w.installDir / "share" / "ct" / "completions" / "ct.ps1"``.
  for path in walkDirRec(w.root):
    if path.extractFilename.toLowerAscii == "ct.ps1":
      return path
  ""

suite "test_cs_m8d_ct_install_system_completion":
  if not havePowerShell:
    echo "SKIP-LOUD: no PowerShell on PATH; ct install --system's only " &
      "target on this platform did not run"

  test "a fresh system-wide install registers for every PowerShell found, into a space-holding install dir":
    if not havePowerShell:
      skip()
    else:
      let w = newWorld("fresh")
      let r = w.install()
      checkpoint r.output
      check r.exitCode == 0
      check "\"status\":\"failed\"" notin r.output
      let profiles = w.rootedProfiles()
      check profiles.len > 0
      for p in profiles:
        let text = readFile(p)
        check "# >>> clispec-completion:ct >>>" in text
        check "# <<< clispec-completion:ct <<<" in text
        # The space-holding install dir's own components, unmangled: the
        # embedded path is re-rooted (a test-root prefix ahead of it), so
        # it is not literally ``w.installDir``.
        check "CT Install" in text and "CodeTracer" in text

  test "a second install changes nothing":
    if not havePowerShell:
      skip()
    else:
      let w = newWorld("reinstall")
      discard w.install()
      let before = w.rootedProfiles().mapIt(readFile(it))
      let r = w.install()
      check r.exitCode == 0
      check "\"status\":\"completed\"" in r.output
      check w.rootedProfiles().mapIt(readFile(it)) == before

  test "uninstall restores every profile and removes the script":
    if not havePowerShell:
      skip()
    else:
      let w = newWorld("uninstall")
      discard w.install()
      let scriptPath = w.rootedScript()
      check scriptPath.len > 0 and fileExists(scriptPath)
      let r = w.uninstall()
      checkpoint r.output
      check r.exitCode == 0
      check w.rootedProfiles().len == 0  # each held only the block
      check not fileExists(scriptPath)

  test "the user's own profile content survives install and uninstall":
    if not havePowerShell:
      skip()
    else:
      let w = newWorld("preexisting")
      # Pre-seed every location a PowerShell's re-rooted $PSHOME could
      # resolve to, so the one actually used already holds the user's own
      # line regardless of which PowerShell editions are on this machine.
      let before = "Set-Alias g git\r\n"
      var seeded: seq[string] = @[]
      discard w.install()  # learn the resolved locations once
      for p in w.rootedProfiles():
        seeded.add p
      discard w.uninstall()
      for p in seeded:
        createDir(p.parentDir)
        writeFile(p, before)
      let r = w.install()
      checkpoint r.output
      check r.exitCode == 0
      for p in seeded:
        check readFile(p).startsWith(before)
      discard w.uninstall()
      for p in seeded:
        check readFile(p) == before

  test "a read-only profile is refused, not written, and ct install --system still exits 0":
    if not havePowerShell:
      skip()
    else:
      let w = newWorld("readonly")
      discard w.install()
      let profiles = w.rootedProfiles()
      check profiles.len > 0
      discard w.uninstall()
      let target = profiles[0]
      createDir(target.parentDir)
      let before = "Write-Host 'existing profile'\r\n"
      writeFile(target, before)
      setFilePermissions(target, {fpUserRead})
      let r = w.install()
      checkpoint r.output
      try:
        check r.exitCode == 0
        check "warning: ct install: REFUSED" in r.output
        check "is read-only" in r.output
        check "or fix the cause above and run `ct install --system` again." in
          r.output
        check readFile(target) == before
      finally:
        setFilePermissions(target, {fpUserRead, fpUserWrite})
