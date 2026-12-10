## ct_home_export_test — `ct_home.exportAbsoluteCodetracerHome`, the start-up
## duty of every program a user starts directly, and the programs that do it.
##
## ## Why
##
## A relative `CODETRACER_HOME` names a directory only together with a working
## directory, and every process has its own. Each resolver used to resolve it
## against its own, and no program wrote the result back, so a child started
## in another directory (a replay server, a recorder, a component) used
## another profile than the program the user started. The entry point now
## resolves it once and exports the absolute value; children inherit it.
##
## ## What this pins
##
##   1. BEHAVIOUR, in this process: a relative value is resolved against the
##      working directory and the absolute value written back; an absolute one
##      is kept as it is; an unset one stays unset; a blank one is removed (a
##      Rust child does not trim, and would otherwise read the blanks as a
##      directory); a second call, from another directory, changes nothing.
##   2. A CHILD started in another directory after the export resolves the
##      parent's directory: this program runs itself again there, as a probe.
##   3. THE ENTRY POINTS: every program in `EntryPoints` calls it in code. The
##      behaviour through the real `ct` binary is
##      `src/ct/launch/ct_home_entry_point_test.nim`; this source check also
##      covers the front-ends and tools that suite cannot start headless.

import std/[os, osproc, strtabs, strutils, tempfiles, unittest]

import ct_home

const
  repoRoot = currentSourcePath.parentDir.parentDir.parentDir
  ProbeEnvVar = "CT_HOME_EXPORT_PROBE"
    ## Set in the child this suite starts: it prints what it resolved and
    ## exits before any suite runs.

  EntryPoints = [
    ("src/ct/codetracer.nim", "ct, before the --ui handoff and every command"),
    ("src/ct/launch/launch.nim",
     "ct again, after --env-file and --cwd, before the command starts a child"),
    ("src/ct/db_backend_record.nim", "db-backend-record, a recorder run directly"),
    ("src/ct_test/ct_test.nim", "ct-test"),
    ("src/frontend/tui/main.nim", "the terminal front-end"),
    ("src/frontend/gpui/main.nim", "the GPUI front-end"),
    ("src/frontend/zgui/main.nim", "the zgui front-end"),
    ("src/frontend/index.nim",
     "the Electron main process, and `ct host`'s server (the same module)")]
    ## Every program a user starts directly that starts children, and why it
    ## is one. A new one belongs here.

if existsEnv(ProbeEnvVar):
  # The child of the "another directory" case: report and stop.
  echo "CT-HOME-INHERITED ", getEnv(CodetracerHomeEnvVar)
  echo "CT-HOME-RESOLVED ", codetracerHome()
  quit(QuitSuccess)

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

template withHomeAndCwd(home: string; cwd: string; body: untyped) =
  ## Run `body` with `CODETRACER_HOME` set to `home` ("" = unset) in the
  ## working directory `cwd`, then restore both.
  block:
    let savedCwd = getCurrentDir()
    let hadHome = existsEnv(CodetracerHomeEnvVar)
    let savedHome = getEnv(CodetracerHomeEnvVar)
    if home.len == 0: delEnv(CodetracerHomeEnvVar)
    else: putEnv(CodetracerHomeEnvVar, home)
    setCurrentDir(cwd)
    try:
      body
    finally:
      setCurrentDir(savedCwd)
      if hadHome: putEnv(CodetracerHomeEnvVar, savedHome)
      else: delEnv(CodetracerHomeEnvVar)

proc physical(dir: string): string =
  ## `dir` as a working directory reports it (symbolic links resolved).
  expandFilename(dir)

proc codeLines(path: string): seq[string] =
  ## The lines of a Nim source that are not comments.
  for line in readFile(path).splitLines:
    let s = line.strip
    if s.len > 0 and not s.startsWith("#"):
      result.add line

let scratch = createTempDir("ct-home-export-", "")
let dirA = scratch / "A"
let dirB = scratch / "B"
createDir(dirA)
createDir(dirB)

suite "exportAbsoluteCodetracerHome — this process":

  test "a relative value is resolved against the working directory and written back":
    withHomeAndCwd("rel", dirA):
      let expected = physical(dirA) / "rel"
      ck exportAbsoluteCodetracerHome() == expected
      ck getEnv(CodetracerHomeEnvVar) == expected
      ck codetracerHome() == expected
      # From another directory, the second call changes nothing: the value is
      # absolute now, and B is not where it was given.
      setCurrentDir(dirB)
      ck exportAbsoluteCodetracerHome() == expected
      ck getEnv(CodetracerHomeEnvVar) == expected
      ck ctHomeArea(chaData) == expected / "data"

  test "an absolute value is kept exactly as it is":
    let absolute = scratch / "absolute-home"
    withHomeAndCwd(absolute, dirB):
      ck exportAbsoluteCodetracerHome() == absolute
      ck getEnv(CodetracerHomeEnvVar) == absolute

  test "surrounding blanks are dropped: what is exported is what was resolved":
    withHomeAndCwd("  rel  ", dirA):
      let expected = physical(dirA) / "rel"
      ck exportAbsoluteCodetracerHome() == expected
      ck getEnv(CodetracerHomeEnvVar) == expected

  test "an unset value stays unset, and nothing is invented":
    withHomeAndCwd("", dirA):
      ck exportAbsoluteCodetracerHome() == ""
      ck not existsEnv(CodetracerHomeEnvVar)
      ck codetracerHome() == ""

  test "a blank value is removed, so no child reads the blanks as a directory":
    withHomeAndCwd("   ", dirA):
      ck exportAbsoluteCodetracerHome() == ""
      ck not existsEnv(CodetracerHomeEnvVar)

suite "exportAbsoluteCodetracerHome — a child in another directory":

  test "after the export, a child running elsewhere resolves the parent's directory":
    withHomeAndCwd("rel", dirA):
      let expected = physical(dirA) / "rel"
      discard exportAbsoluteCodetracerHome()
      let env = newStringTable(modeCaseSensitive)
      for k, v in envPairs():
        env[k] = v
      env[ProbeEnvVar] = "1"
      let (output, code) = execCmdEx(quoteShell(getAppFilename()), env = env,
                                     workingDir = dirB)
      checkpoint("the child, run in " & dirB & ", printed:\n" & output)
      ck code == 0
      ck ("CT-HOME-INHERITED " & expected) in output.splitLines
      ck ("CT-HOME-RESOLVED " & expected) in output.splitLines

suite "exportAbsoluteCodetracerHome — every entry point calls it":

  test "each program a user starts directly exports an absolute CODETRACER_HOME":
    for (rel, what) in EntryPoints:
      let path = repoRoot / rel
      ck fileExists(path)
      if not fileExists(path):
        checkpoint(rel & " (" & what & ") is gone; update EntryPoints")
        continue
      var calls = false
      for line in codeLines(path):
        if "exportAbsoluteCodetracerHome()" in line:
          calls = true
          break
      if not calls:
        checkpoint(rel & " (" & what & ") no longer calls " &
                   "exportAbsoluteCodetracerHome(): a relative CODETRACER_HOME " &
                   "reaches its children unresolved, and each resolves it " &
                   "against its own working directory")
      ck calls

removeDir(scratch)
echo "CHECKS: " & $countedAssertions
