## `resolveCtPrint` finds the `ct-print` program in exactly three places:
## `$CT_PRINT`, `PATH`, and the folder of the running program (an installed
## suite ships its programs side by side).
##
## No mocks: the programs are real files that leave a mark when they run, and
## the reader that would start `ct-print` is called through its public entry.

import std/[unittest, os, strutils, tempfiles]

import ctfs_trace

when not defined(windows):
  proc writeProgram(path, mark: string) =
    writeFile(path, "#!/bin/sh\necho started >> " & quoteShell(mark) & "\necho '{}'\n")
    setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec})

  template withLookupEnv(ctPrint, searchPath: string; body: untyped) =
    ## Run `body` with `$CT_PRINT` (unset when empty) and `PATH` as given.
    let oldPath = getEnv("PATH")
    let hadCtPrint = existsEnv(CtPrintEnvVar)
    let oldCtPrint = getEnv(CtPrintEnvVar)
    if ctPrint.len > 0: putEnv(CtPrintEnvVar, ctPrint)
    else: delEnv(CtPrintEnvVar)
    putEnv("PATH", searchPath)
    try:
      body
    finally:
      putEnv("PATH", oldPath)
      if hadCtPrint: putEnv(CtPrintEnvVar, oldCtPrint)
      else: delEnv(CtPrintEnvVar)

  suite "where ct-print is looked for":
    setup:
      let dir = createTempDir("ct_print_lookup_", "")
      let mark = dir / "started"
      let emptyDir = dir / "empty"
      createDir(emptyDir)
    teardown:
      removeDir(dir)

    test "a program in a shared temporary folder is not started":
      let folder = "/tmp" / "ctprint_build"
      let program = folder / CtPrintExeName
      if existsOrCreateDir(folder):
        # Left by somebody else: nothing in it is written or deleted.
        withLookupEnv("", emptyDir):
          let found = resolveCtPrint()
          check found.isErr or found.value != program
      else:
        try:
          writeProgram(program, mark)
          withLookupEnv("", emptyDir):
            let bundle = dir / "legacy.ct"
            writeFile(bundle, "not read by the program")
            check readExecutedFunctionsCtfsViaCtPrint(bundle).isErr
            check resolveCtPrint().isErr
          check not fileExists(mark)
        finally:
          removeFile(program)
          removeDir(folder)

    test "a missing program names the places that were searched":
      withLookupEnv("", emptyDir):
        let found = resolveCtPrint()
        require found.isErr
        check CtPrintEnvVar in found.error
        check "PATH" in found.error
        check getAppDir() in found.error

    test "$CT_PRINT wins, then PATH, then the program's own folder":
      let byEnv = dir / "by-env"
      let onPathDir = dir / "on-path"
      createDir(onPathDir)
      let onPath = onPathDir / CtPrintExeName
      let beside = getAppDir() / CtPrintExeName
      writeProgram(byEnv, mark)
      writeProgram(onPath, mark)
      require not fileExists(beside)
      writeProgram(beside, mark)
      try:
        withLookupEnv(byEnv, onPathDir): check resolveCtPrint().value == byEnv
        withLookupEnv("", onPathDir): check resolveCtPrint().value == onPath
        withLookupEnv("", emptyDir): check resolveCtPrint().value == beside
      finally:
        removeFile(beside)
      # Looking for the program does not start it.
      check not fileExists(mark)
