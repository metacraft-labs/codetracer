## ct_home_entry_point_test — `ct` makes a relative `CODETRACER_HOME` absolute
## before it starts a child, so a child that runs in another directory uses
## the same profile as `ct`.
##
## ## Why
##
## Every resolver turns a relative `CODETRACER_HOME` into a directory against
## its OWN working directory (`common/ct_home.codetracerHome`). A child that
## `ct` starts somewhere else — a replay server, a recorder, a component —
## therefore used a different profile from its parent: after
## `cd A && CODETRACER_HOME=rel ct …`, `ct` resolved `A/rel` and a child that
## ran in `B` resolved `B/rel`, and read and wrote recordings, configuration,
## licence state and the trace index there. The entry point the user started
## resolves the value once, against its own directory, and writes the
## absolute value back to the environment before it starts any child
## (`ct_home.exportAbsoluteCodetracerHome`); every child then inherits the one
## directory, wherever it runs.
##
## ## How
##
## The real built `ct` is started in directory A with `CODETRACER_HOME=rel` and
## `--cwd=B`, so it moves to B before it starts anything. `ct ct-help` then runs
## every installed component's binary (`launch/help_delegate`), and the only
## component installed here (`CODETRACER_COMPONENTS_ROOT`) is a probe,
## `ct_home_entry_point_test_helper.nim`, compiled by this suite. It reports
## where it ran, the `CODETRACER_HOME` it inherited and what
## `ct_home.codetracerHome()` resolves for it. The child has to resolve `A/rel`,
## and its environment has to hold that absolute path already. The control
## case gives `ct` an absolute value, which the child must get unchanged.
##
## `ct` is `$CT_BIN` when that is set, else this checkout's debug build
## (`src/build-debug-repro/bin/ct`, from `just build-once`). A missing binary
## fails the suite and says how to build one.
##
## Build/run:
##   nim c -r --hints:off --warnings:off --mm:refc \
##       src/ct/launch/ct_home_entry_point_test.nim

import std/[json, os, osproc, streams, strtabs, strutils, tempfiles, unittest]

const
  repoRoot = currentSourcePath().parentDir.parentDir.parentDir.parentDir
    ## `src/ct/launch/ct_home_entry_point_test.nim` -> the checkout.
  probeSource = currentSourcePath().parentDir /
                "ct_home_entry_point_test_helper.nim"
  probeName = "ct-home-probe"
  probeReportEnvVar = "CT_HOME_PROBE_REPORT"
    ## The helper's `ProbeReportEnvVar`, spelt here because importing the
    ## helper would also run its program body in this process.
  nimCompiler = getCurrentCompilerExe()
    ## The compiler that compiled this suite compiles the probe too.

proc ctBinary(): string =
  ## `$CT_BIN`, else the checkout's debug build.
  result = getEnv("CT_BIN")
  if result.len == 0:
    result = repoRoot / "src" / "build-debug-repro" / "bin" / "ct"

proc requireCt(): string =
  result = ctBinary()
  if not fileExists(result):
    raise newException(IOError,
      "ct binary missing at " & result & " -- build it with " &
      "`just build-once`, or point CT_BIN at a built ct")

proc comparable(path: string): string =
  ## `path` with its symbolic links resolved where it exists, so a temp
  ## directory reached through a link (macOS's /var -> /private/var) compares
  ## equal to the working directory a process reports for it.
  result = normalizedPath(path)
  if result.len > 0 and (dirExists(result) or fileExists(result)):
    result = expandFilename(result)

type
  Fixture = object
    root, dirA, dirB, componentsRoot, registryRoot, reportPath: string

  ChildReport = object
    ran: bool    ## the probe wrote its report
    cwd: string  ## where the child ran
    envSet: bool ## whether `CODETRACER_HOME` was in its environment
    env: string  ## `CODETRACER_HOME` as the child inherited it
    home: string ## `ct_home.codetracerHome()` in the child

proc compileProbe(dir: string): string =
  ## Compile the probe with the compiler that compiled this suite; returns
  ## the binary.
  result = dir / probeName
  let cmd = quoteShellCommand([
    nimCompiler, "c", "--hints:off", "--warnings:off",
    "--nimcache:" & (dir / "nimcache"), "-o:" & result, probeSource])
  let (output, code) = execCmdEx(cmd)
  if code != 0 or not fileExists(result):
    raise newException(OSError,
      "the probe component did not compile (" & cmd & "):\n" & output)

proc newFixture(probe: string): Fixture =
  ## A fresh directory holding A, B, a components root whose one component
  ## is the probe, and an empty registry.
  result.root = createTempDir("ct-home-entry-point-", "")
  result.dirA = result.root / "A"
  result.dirB = result.root / "B"
  result.componentsRoot = result.root / "components"
  result.registryRoot = result.root / "registry"
  result.reportPath = result.root / "child-report.json"
  createDir(result.dirA)
  createDir(result.dirB)
  createDir(result.registryRoot)
  # The layout `help_delegate.scanInstalledComponents` reads:
  # `<name>@<version>/capabilities` naming `bin <file>`, the file being under
  # `<name>@<version>/bin/`.
  let component = result.componentsRoot / (probeName & "@1.0.0")
  createDir(component / "bin")
  copyFileWithPermissions(probe, component / "bin" / probeName)
  writeFile(component / "capabilities",
            "name " & probeName & "\nversion 1.0.0\nbin " & probeName & "\n")

proc runCtFromA(fx: Fixture; codetracerHome: string):
    tuple[code: int; output: string; child: ChildReport] =
  ## Start `ct --cwd=<B> ct-help` in A with `CODETRACER_HOME=codetracerHome`
  ## and read what the probe it started reported.
  let ct = requireCt()
  let env = newStringTable(modeCaseSensitive)
  for k, v in envPairs():
    env[k] = v
  # ct loads the libraries the dev shell names in CODETRACER_LD_LIBRARY_PATH
  # through LD_LIBRARY_PATH (src/ct/codetracer.nim), as help_delegate_test
  # gives it them.
  let ctLibs = getEnv("CODETRACER_LD_LIBRARY_PATH")
  if ctLibs.len > 0:
    let current = getEnv("LD_LIBRARY_PATH")
    env["LD_LIBRARY_PATH"] =
      if current.len == 0: ctLibs else: ctLibs & ":" & current
  env["CODETRACER_HOME"] = codetracerHome
  # Only the probe is installed, and no registry is read.
  env["CODETRACER_COMPONENTS_ROOT"] = fx.componentsRoot
  env.del("CODETRACER_COMPONENTS_PATH")
  env["CODETRACER_REGISTRY_PATH"] = fx.registryRoot
  env[probeReportEnvVar] = fx.reportPath
  removeFile(fx.reportPath)
  let p = startProcess(ct, workingDir = fx.dirA,
                       args = ["--cwd=" & fx.dirB, "ct-help"], env = env,
                       options = {poStdErrToStdOut})
  result.output = p.outputStream.readAll()
  result.code = p.waitForExit()
  p.close()
  if fileExists(fx.reportPath):
    let report = parseJson(readFile(fx.reportPath))
    result.child = ChildReport(
      ran: true,
      cwd: report["cwd"].getStr,
      envSet: report["envSet"].getBool,
      env: report["env"].getStr,
      home: report["home"].getStr)

var probeDir, probeBinary: string

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

proc probeBin(): string =
  ## The compiled probe, built on first use so that a compile failure fails
  ## the case that needed it, with the compiler's output.
  if probeBinary.len == 0:
    probeDir = createTempDir("ct-home-entry-point-probe-", "")
    probeBinary = compileProbe(probeDir)
  probeBinary

suite "CODETRACER_HOME — ct hands its children an absolute value":

  test "a relative CODETRACER_HOME reaches a child in another directory as ct's own, absolute":
    let fx = newFixture(probeBin())
    defer: removeDir(fx.root)
    let expected = comparable(fx.dirA) / "rel"
    let run = runCtFromA(fx, "rel")
    checkpoint("ct --cwd=" & fx.dirB & " ct-help, in " & fx.dirA &
               ", exited " & $run.code & ":\n" & run.output)
    ck run.code == 0
    # ct started the child, and the child ran in B: the setting that makes
    # a relative value resolve differently there.
    ck run.child.ran
    ck comparable(run.child.cwd) == comparable(fx.dirB)
    checkpoint("the child inherited CODETRACER_HOME=" & run.child.env &
               " and resolved " & run.child.home & "; ct's directory is " &
               expected)
    # The directory the child resolves is ct's own, A/rel -- not B/rel.
    ck normalizedPath(run.child.home) == expected
    # ...because the value it inherited was already that absolute path, so
    # every process below it agrees as well, wherever it runs.
    ck run.child.envSet
    ck run.child.env.isAbsolute
    ck normalizedPath(run.child.env) == expected

  test "control: an absolute CODETRACER_HOME reaches the child unchanged":
    let fx = newFixture(probeBin())
    defer: removeDir(fx.root)
    let absolute = comparable(fx.root) / "absolute-home"
    let run = runCtFromA(fx, absolute)
    checkpoint("ct exited " & $run.code & ":\n" & run.output)
    ck run.code == 0
    ck run.child.ran
    ck comparable(run.child.cwd) == comparable(fx.dirB)
    ck run.child.env == absolute
    ck run.child.home == absolute

if probeDir.len > 0:
  removeDir(probeDir)
echo "CHECKS: " & $countedAssertions
