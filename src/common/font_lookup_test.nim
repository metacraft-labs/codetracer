## The fonts of `loadDefaultFontPack` come from `$CODETRACER_FONT_DIR`, the
## checkout the caller names, and the installed program's own folders; those of
## the GPUI front-end from the first and the last. No other folder of CodeTracer
## fonts is searched.
##
## No mocks: this program is copied into a small installation, started there as
## a child with its own environment and working folder, and prints the name and
## the size of the monospace face it loaded. The font files are real faces of
## this repository under the name that is looked for; the one put where nothing
## may be searched is another face, so the size says which file was loaded.

import std/[os, osproc, strtabs, strutils, tempfiles, unittest]

import font_folders
import rich_html/truetype_raster

const
  ProbeArg = "--print-loaded-font"
  RepoRoot = currentSourcePath().parentDir.parentDir.parentDir
  RealFace = RepoRoot / "src/public/resources/fonts/FiraMono-Regular.ttf"
  OtherFace = RepoRoot / "src/public/resources/fonts/CommitMono/CommitMono-400-Regular.ttf"
  FaceName = "SpaceMono-Regular.ttf"
  SystemFace = "DejaVuSansMono.ttf"
  SystemFolders = ["/run/current-system/sw/share/X11/fonts",
                   "/usr/share/fonts/truetype/dejavu",
                   "/usr/share/fonts/truetype/liberation", "/usr/share/fonts/TTF"]
  InDesignSystem = "SpaceGrotesk_Complete/Fonts/Space_Mono"
  DesignSystem = "libs/codetracer-design-system"

if paramCount() >= 1 and paramStr(1) == ProbeArg:
  let pack = loadDefaultFontPack(if paramCount() >= 2: paramStr(2) else: "")
  let face = pack.faces[frMonoRegular]
  echo "face=", pack.loadedNames[frMonoRegular], " ", (if face.isNil: 0 else: face.data.len)
  quit 0

proc putFace(folder: string; face = RealFace) =
  createDir(folder)
  copyFile(face, folder / FaceName)

template withFontDir(folder: string; body: untyped) =
  let had = existsEnv("CODETRACER_FONT_DIR")
  let old = getEnv("CODETRACER_FONT_DIR")
  putEnv("CODETRACER_FONT_DIR", folder)
  try:
    body
  finally:
    if had: putEnv("CODETRACER_FONT_DIR", old)
    else: delEnv("CODETRACER_FONT_DIR")

proc loadedAs(face: string): string = "face=" & FaceName & " " & $getFileSize(face)

suite "where the fonts are looked for":
  setup:
    let dir = createTempDir("font_lookup_", "")
    let program = dir / "app" / "bin" / "probe".addFileExt(ExeExt)
    let work = dir / "work"
    let others = dir / "others"
    createDir(program.parentDir)
    createDir(work)
    # The other faces are given, so that only the one looked at is searched for.
    createDir(others)
    for name in ["SpaceGrotesk-Regular.ttf", "SpaceGrotesk-Bold.ttf",
                 "SpaceMono-Bold.ttf", "SpaceMono-Italic.ttf"]:
      copyFile(RealFace, others / name)
    copyFileWithPermissions(getAppFilename(), program)

    proc started(args: seq[string]; fontDir: string): string =
      var env = newStringTable()
      for k, v in envPairs():
        env[k] = v
      env["CODETRACER_FONT_DIR"] = fontDir
      let (output, code) = execCmdEx(quoteShellCommand(@[program] & args),
                                     env = env, workingDir = work)
      check code == 0
      check "face=" in output
      output.strip

    proc loaded(hint = ""): string =
      started(if hint.len > 0: @[ProbeArg, hint] else: @[ProbeArg], others)
  teardown:
    removeDir(dir)

  test "$CODETRACER_FONT_DIR":
    putFace(others)
    check loaded() == loadedAs(RealFace)

  test "the checkout the caller names":
    putFace(dir / "checkout" / DesignSystem / InDesignSystem)
    check loaded(hint = dir / "checkout") == loadedAs(RealFace)

  test "the folders a package installs them in":
    for folder in ["app/share/codetracer/fonts",
                   "app/frontend/styles/design-system-fonts" / InDesignSystem,
                   "app/bin/frontend/styles/design-system-fonts" / InDesignSystem]:
      checkpoint folder
      putFace(dir / folder)
      check loaded() == loadedAs(RealFace)
      removeFile(dir / folder / FaceName)

  test "a font in the current folder is not used":
    # The file itself is a face that can be loaded.
    putFace(others, OtherFace)
    check loaded() == loadedAs(OtherFace)
    removeFile(others / FaceName)
    for folder in [work / DesignSystem / InDesignSystem, work / DesignSystem, work]:
      putFace(folder, OtherFace)
    check loaded() != loadedAs(OtherFace)
    # Nor does it hide the installed one.
    putFace(dir / "app/share/codetracer/fonts")
    check loaded() == loadedAs(RealFace)

  test "the system's font when no other is there":
    let found = loaded()
    var there = false
    for folder in SystemFolders:
      if fileExists(folder / SystemFace): there = true
    checkpoint found
    if there: check found.startsWith("face=" & SystemFace & " ")
    else: check found == "face= 0" or found.startsWith("face=" & SystemFace & " ") or
      # Without one, the monospace face is the proportional one given above.
      found == "face= " & $getFileSize(RealFace)

  test "only the configured and installed folders are searched":
    for folder in [dir / "elsewhere", dir / "app", dir / "app/bin"]:
      putFace(folder / DesignSystem / InDesignSystem, OtherFace)
    check loaded() != loadedAs(OtherFace)

  test "a relative $CODETRACER_FONT_DIR is ignored, with one warning":
    putFace(work / "given", OtherFace)
    putFace(dir / "app/share/codetracer/fonts")
    let output = started(@[ProbeArg], fontDir = "given")
    check loadedAs(RealFace) in output
    check output.count("CODETRACER_FONT_DIR=given is ignored") == 1

suite "where the GPUI front-end looks for a font":
  test "the configured folder, then the package's":
    withFontDir(getTempDir() / "given"):
      check designFontCandidates(FaceName)[0 .. 1] == @[
        getTempDir() / "given" / FaceName,
        getAppDir().parentDir / "share/codetracer/fonts" / FaceName]

  test "the checkout it was built from only when the build asks for it":
    for file in [FaceName, "SpaceGrotesk-Regular.otf"]:
      var fromCheckout = 0
      for path in designFontCandidates(file):
        if path.startsWith(RepoRoot / DesignSystem): inc fromCheckout
      check fromCheckout == (when defined(ctCheckoutFonts): 1 else: 0)

  test "a relative $CODETRACER_FONT_DIR is ignored":
    withFontDir("given"):
      for path in designFontCandidates(FaceName):
        check path.isAbsolute
        check "given" notin path.splitPath.head.splitPath.tail
